import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:math';

import 'package:at_utils/at_logger.dart';
import 'package:noports_services/noports_services.dart';

import 'accepted_status.dart';
import 'clock.dart';
import 'daemon_settings.dart';
import 'npt_args.dart';
import 'record_store.dart';
import 'saved_config.dart';
import 'service_manager.dart';
import 'state_dir.dart';
import 'status_id.dart';

/// The most problems the local status keeps; the journal has every one.
const int maxProblems = 20;

/// The most characters of one problem the local status keeps.
const int maxProblemLength = 200;

final List<int> _readsSchemas = supportedSchemas.toList()..sort();

/// How long a run waits for another run to finish before it gives up.
const Duration defaultLockWait = Duration(seconds: 60);

/// How long a run that started or restarted a unit waits before it takes the
/// states its status reports.
const Duration settleTime = Duration(seconds: 5);

/// How long after its start a run that stays goes on watching.
const Duration stayTime = Duration(minutes: 10);

/// How long a run that stays leaves between the end of one look at the units
/// and the next.
const Duration watchTick = Duration(seconds: 5);

/// How long after one heartbeat a run that stays sends the next.
const Duration heartbeatPeriod = Duration(minutes: 5);

/// The least time a run that stays leaves between two reads of the
/// configuration record, however often it is told the record was written.
const Duration configReadGap = Duration(seconds: 5);

/// How long a run that stays sleeps when nothing is due.
const Duration _watchPoll = Duration(seconds: 1);

/// How long after a restart is seen a service configured on is still reported
/// failing.
const Duration failingWindow = Duration(minutes: 10);

/// How old the accepted status is when a run shares its status though nothing
/// but the time has changed.
const Duration statusRefresh = Duration(hours: 4);

/// Brings the endpoint's daemon and tunnels to the configuration in force,
/// reports what they are doing, and keeps doing both for as long as a run
/// stays.
final class Reconciler {
  final ServiceManager _services;
  final RecordStore _records;
  final StateDir _state;
  final Clock _clock;
  final DaemonSettings Function() _settings;
  final String? Function() _settingsBytes;
  final String _packageVersion;
  final DateTime? Function() _installedAt;
  final Future<void> Function() _stopAsked;
  final String Function() _newStatusId;
  final Duration _lockWait;
  final Duration _lockPoll;
  final AtSignLogger _logger = AtSignLogger('atsc services');
  final Map<_Step, List<String>> _problems = {};
  List<String> _known = const [];
  List<String> _found = [];

  /// Creates a reconciler. [settings] reads the daemon's settings file and
  /// throws [SettingsException] when it cannot, and [settingsBytes] gives what
  /// the file holds, to tell when it has changed. A run waits at most
  /// [lockWait] for another run to finish, checking every [lockPoll]. Each
  /// status reports [packageVersion], and the time [installedAt] gives, or
  /// null when it gives none. Each status it shares has a new id, which
  /// [newStatusId] gives. A run that stays ends early once the future
  /// [stopAsked] gives completes; no other run calls it.
  Reconciler({
    required ServiceManager services,
    required RecordStore records,
    required StateDir state,
    required Clock clock,
    required DaemonSettings Function() settings,
    required String? Function() settingsBytes,
    required String packageVersion,
    required DateTime? Function() installedAt,
    required Future<void> Function() stopAsked,
    String Function() newStatusId = randomStatusId,
    Duration lockWait = defaultLockWait,
    Duration lockPoll = const Duration(milliseconds: 250),
  })  : _services = services,
        _records = records,
        _state = state,
        _clock = clock,
        _settings = settings,
        _settingsBytes = settingsBytes,
        _packageVersion = packageVersion,
        _installedAt = installedAt,
        _newStatusId = newStatusId,
        _stopAsked = stopAsked,
        _lockWait = lockWait,
        _lockPoll = lockPoll;

  /// Makes one run: takes the lock, reads the configuration from the record the
  /// config Atsign shares, saves it when it is new and valid, starts and stops
  /// units to match the configuration in force, shares the status with the
  /// config Atsign when it has changed or the accepted one is [statusRefresh]
  /// old, and then sends it the heartbeat. When the settings say that a run
  /// stays, it then watches until [stayTime] after its start, or until it is
  /// asked to stop, which it does after the pass in hand, or until the settings
  /// file changes; it does not stay when it cannot watch the configuration
  /// record. With settings it cannot use it does none of these. Closes the
  /// record store before it lets the next run start. Answers why it could not
  /// run, or null when it ran. Throws [FileSystemException] when it cannot
  /// write its files, unless it was asked to stop.
  Future<String?> apply() async {
    final Duration startedAt = _clock.elapsed;
    if (!await _takeLock()) {
      return 'another atsc services apply run has held the lock for'
          ' ${_lockWait.inSeconds} seconds, and a run that stays holds it until'
          ' it ends; nothing was changed';
    }
    try {
      // NOTE taken before the settings, so that a change between the two is seen.
      final String? settingsBytes = _settingsBytes();
      final DaemonSettings settings;
      try {
        settings = _settings();
      } on SettingsException catch (e) {
        return '${e.message}; nothing was started or stopped';
      }
      _problems.clear();
      final _Run run = _Run(settings, settingsBytes, startedAt: startedAt);
      try {
        await _run(run);
      } on FileSystemException {
        // NOTE systemd's stop ends the chmod of a file being written too.
        if (!run.stopAsked) rethrow;
      }
      return null;
    } finally {
      // NOTE the next run opens the same local storage once it has the lock
      try {
        await _records.close();
      } finally {
        await _state.unlock();
      }
    }
  }

  Future<void> _run(_Run run) async {
    final bool stay = run.settings.stay;
    if (stay) unawaited(_stopAsked().then((_) => run.stopAsked = true));
    // NOTE watched before the first read, so that a write after it is seen.
    final bool stays = stay && await _watchConfig(run);
    await _pass(run, read: true, beat: true);
    if (stays) await _watch(run);
  }

  Future<bool> _takeLock() async {
    final Duration since = _clock.elapsed;
    while (!await _state.tryLock()) {
      if (_hasPassed(_lockWait, since)) return false;
      await _clock.sleep(_lockPoll);
    }
    return true;
  }

  /// Does [work], the part [step] of a pass; the problems it meets replace
  /// those that part met when it was last done.
  Future<T> _during<T>(_Step step, Future<T> Function() work) {
    _known = _problems[step] ?? const [];
    _found = _problems[step] = [];
    return work();
  }

  /// Keeps [message] as a problem of the step being done, and logs it unless
  /// that step met it the last time too and [again] is false.
  void _warn(String message, {bool again = false}) {
    if (again || !_known.contains(message)) _logger.warning(message);
    _found.add(message);
  }

  /// Has [run] told when the configuration record is written; answers whether
  /// it can be.
  Future<bool> _watchConfig(_Run run) async {
    final String? notWatched = await _records.watchConfig(
      run.settings,
      () => run.readAsked = true,
    );
    if (notWatched == null) return true;
    _logger.warning('The run does not stay, because the configuration cannot be'
        ' watched: $notWatched');
    return false;
  }

  /// Reads the configuration record again when it is written and at each
  /// heartbeat, looks at the units in between, and acts on what it finds,
  /// until [run] is over or the settings file has changed.
  Future<void> _watch(_Run run) async {
    while (!_isOver(run)) {
      // NOTE one pass at a time, and a read takes a heartbeat that is due with
      // it: a record written over and over must not keep that from its turn.
      final bool beat = _hasPassed(heartbeatPeriod, run.beatAt);
      final bool read =
          (beat || run.readAsked) && _hasPassed(configReadGap, run.readAt);
      if (!read && !_hasPassed(watchTick, run.passedAt)) {
        await _clock.sleep(_watchPoll);
        continue;
      }
      // NOTE before the pass: a tunnel started since the change has arguments
      // from the new settings, which this run would take for wrong.
      if (_settingsBytes() != run.settingsBytes) {
        _logger.warning('The settings file has changed, so this run ends and'
            ' the next one uses it');
        return;
      }
      await _pass(run, read: read, beat: read && beat);
    }
  }

  bool _isOver(_Run run) =>
      run.stopAsked || _hasPassed(stayTime, run.startedAt);

  /// Whether [period] has passed since [_clock]'s elapsed time was [since].
  bool _hasPassed(Duration period, Duration since) =>
      _clock.elapsed - since >= period;

  /// Brings the units to the configuration in force and shares the status when
  /// it is due. With [read] it reads the configuration record first, from the
  /// config Atsign's atServer when [run] was told that it was written; without,
  /// what the last read left stands, and a unit [run] has started since that
  /// read, or could not stop, is not started or stopped again. With [beat],
  /// which is for a pass with [read], it tries again to share a status that was
  /// not accepted, sends the heartbeat and writes the local status; without, a
  /// status in which only restart totals have risen is not due, and the local
  /// status is written only when more than its time has changed. A pass in which
  /// a stop is asked for shares and sends nothing more, and leaves [statusFile],
  /// [restartsFile], [acceptedFile] and each [startedFile] for the next run to
  /// bring up to date.
  Future<void> _pass(_Run run, {bool read = false, bool beat = false}) async {
    if (read) {
      // NOTE cleared before the read, so that a write during it is read too.
      final bool fresh = run.readAsked;
      run.readAsked = false;
      run.reading = await _during(
        _Step.read,
        () => _read(run.settings, fresh: fresh),
      );
      run.readAt = _clock.elapsed;
    }
    if (read) {
      run.started.clear();
      run.notStopped.clear();
    }
    final ServicesStatus status = await _during(
      _Step.units,
      () => _converge(run),
    );
    if (beat) run.notAccepted = null;
    final String? acceptedId = await _share(
      run,
      status,
      same: beat ? sameStatusButForTime : sameStatusButForRestarts,
    );
    if (run.stopAsked) return;
    if (beat) {
      run.beatAt = _clock.elapsed;
      await _during(
        _Step.heartbeat,
        () => _sendHeartbeat(run.settings, acceptedId),
      );
      if (run.stopAsked) return;
    }
    final String local = _localStatus(status);
    if (beat || !sameStatusButForTime(run.localStatus, local)) {
      await _state.write(statusFile, local);
      run.localStatus = local;
    }
    run.passedAt = _clock.elapsed;
  }

  /// Reads the configuration record, and saves the configuration it holds when
  /// that is new and valid. [fresh] is as [RecordStore.readConfig] has it.
  Future<_Reading> _read(DaemonSettings settings, {required bool fresh}) async {
    final String? savedText = await _state.read(appliedFile);
    final ServicesConfig? saved = decodeSavedConfig(savedText, settings);
    if (savedText != null && saved == null) {
      await _state.delete(appliedFile);
      _warn('$appliedFile is not a saved configuration for this Atsign, device'
          ' and config Atsign; it is removed, and its tunnels stop unless this'
          ' run reads a configuration that lists them');
    }
    switch (await _records.readConfig(settings, fresh: fresh)) {
      case ConfigText(:final text):
        switch (ServicesConfig.parse(text)) {
          case Parsed(:final value):
            if (value != saved) {
              await _state.write(
                  appliedFile, encodeSavedConfig(value, settings));
            }
            return _Reading(inForce: value);
          case Refused(:final problems, :final version):
            return _Reading(
              inForce: saved,
              turnedDown: TurnedDown(
                version: version,
                reason: problems.join('; '),
              ),
            );
        }
      case NoConfigRecord():
        return _Reading(inForce: saved, noRecord: true);
      case RecordReadFailed(:final reason, :final missingKey):
        _warn('The configuration could not be read in this run: $reason');
        return _Reading(
          inForce: saved,
          unreadable:
              missingKey ? ConfigUnreadable.missingKey : ConfigUnreadable.other,
        );
    }
  }

  /// The text [statusFile] keeps of [status], with the run's problems.
  String _localStatus(ServicesStatus status) => jsonEncode({
        ...status.toJson(),
        'problems': [
          for (final String p in _Step.values
              .expand((step) => _problems[step] ?? const <String>[])
              .take(maxProblems))
            p.length > maxProblemLength ? p.substring(0, maxProblemLength) : p,
        ],
      });

  /// Shares [status], under a new id, when it is due and is not the [same] as
  /// the status [run] last failed to share, and keeps it in [acceptedFile] once
  /// it is accepted. Answers the id of the accepted status the endpoint then
  /// keeps, or null when it keeps none.
  Future<String?> _share(
    _Run run,
    ServicesStatus status, {
    required bool Function(String a, String b) same,
  }) async {
    final AcceptedStatus? accepted = await _accepted(run.settings);
    final String unnamed = status.encode();
    if (accepted != null && !_isDue(unnamed, accepted, same: same)) {
      return accepted.id;
    }
    final String? notAccepted = run.notAccepted;
    if (notAccepted != null && same(notAccepted, unnamed)) return null;
    // NOTE systemd's stop ends the systemctl calls in hand too, so what a pass
    // saw of the units is told to nobody once a stop is asked for.
    if (run.stopAsked) return null;
    // NOTE an unanswered write may have been stored, so none is kept until one is
    // accepted.
    await _state.delete(acceptedFile);
    final String id = _newStatusId();
    final String text = status.withId(id).encode();
    final bool shared = await _during(
      _Step.share,
      () => _writeStatus(run.settings, text),
    );
    run.notAccepted = shared ? null : unnamed;
    if (!shared || run.stopAsked) return null;
    await _state.write(
      acceptedFile,
      encodeAcceptedStatus(text, run.settings, acceptedAt: _clock.now()),
    );
    return id;
  }

  /// Writes [text] as the status record; answers whether it was accepted.
  Future<bool> _writeStatus(DaemonSettings settings, String text) async {
    final String? notShared = await _records.writeStatus(settings, text);
    if (notShared == null) return true;
    _warn('The status was not shared in this run: $notShared');
    return false;
  }

  /// Sends the config Atsign the heartbeat, with [statusId], the id of the
  /// accepted status the endpoint keeps.
  Future<void> _sendHeartbeat(DaemonSettings settings, String? statusId) async {
    final String? notSent = await _records.sendHeartbeat(settings, statusId);
    if (notSent != null) {
      _warn(
        'The heartbeat was not sent to ${settings.configAtsign} in this run:'
        ' $notSent',
        again: true,
      );
    }
  }

  /// Whether [text] is not the [same] as [accepted], or [accepted] is
  /// [statusRefresh] old or is from later than now.
  bool _isDue(
    String text,
    AcceptedStatus accepted, {
    required bool Function(String a, String b) same,
  }) {
    final Duration age = _clock.now().difference(accepted.acceptedAt);
    return age.isNegative ||
        age >= statusRefresh ||
        !same(accepted.status, text);
  }

  /// The accepted status [acceptedFile] holds for this endpoint, or null when
  /// it gives none.
  Future<AcceptedStatus?> _accepted(DaemonSettings settings) async {
    try {
      return decodeAcceptedStatus(await _state.read(acceptedFile), settings);
    } on FileSystemException {
      return null;
    }
  }

  /// Starts and stops units to match what the last read of [run] left in force,
  /// and answers the status they then have.
  Future<ServicesStatus> _converge(_Run run) async {
    final _Reading reading = run.reading;
    final DateTime? installedAt = _installedAt();
    final ServicesConfig? config = reading.inForce;
    final RunningConfig? running;
    if (config == null) {
      await _withoutConfig(run);
      running = null;
    } else {
      running = await _convergeTo(run, config);
    }
    return ServicesStatus(
      at: _clock.now(),
      readsSchemas: _readsSchemas,
      packageVersion: _packageVersion,
      packageInstalledAt: installedAt,
      running: running,
      turnedDown: reading.turnedDown,
      configUnreadable: reading.unreadable,
    );
  }

  Future<RunningConfig> _convergeTo(_Run run, ServicesConfig config) async {
    final Set<String> failed = {};
    bool startedAny = false;

    Future<bool> act(String unit, Future<void> Function(String) action) async {
      final bool started = await _start(run, unit, action);
      started ? startedAny = true : failed.add(unit);
      return started;
    }

    Future<void> stop(String unit, UnitState state) async {
      if (!await _stopUnit(run, unit, state)) failed.add(unit);
    }

    final Set<String> names = {
      ...await _knownTunnels(),
      for (final TunnelConfig t in config.tunnels) t.name,
    };
    Map<String, UnitState> states =
        await _look({sshnpdUnit, ...names.map(tunnelUnit)});

    final UnitState daemon = states[sshnpdUnit]!;
    if (config.sshnpd && !daemon.isUp) {
      await act(sshnpdUnit, _services.start);
    } else if (!config.sshnpd) {
      await stop(sshnpdUnit, daemon);
    }

    final Map<String, List<String>> wanted = {
      for (final TunnelConfig t in config.tunnels)
        if (t.on) t.name: nptArgs(t, run.settings),
    };
    for (final String name in names) {
      final String unit = tunnelUnit(name);
      final List<String>? args = wanted[name];
      final UnitState state = states[unit]!;
      final bool up = state.isUp;
      if (args == null) {
        await _state.delete(startedFile(name));
        await stop(unit, state);
        continue;
      }
      final bool same = await _startedWith(name) == jsonEncode(args);
      final bool done = !up
          ? await act(unit, _services.start)
          : same || await act(unit, _services.restart);
      // NOTE a start does nothing to a tunnel that is up but could not be seen,
      // so none is recorded once a stop is asked for. A tunnel that does start
      // records its own.
      if (done && !same && !run.stopAsked) {
        await _state.write(startedFile(name), jsonEncode(args));
      }
    }

    if (startedAny && !run.stopAsked) await _clock.sleep(settleTime);
    if (startedAny) {
      states = await _look({
        sshnpdUnit,
        for (final TunnelConfig t in config.tunnels) tunnelUnit(t.name),
      });
    }

    final String? seenText = await _state.read(restartsFile);
    final Map<String, _Restarts>? seen = _decodeSeen(seenText);
    final Map<String, Map<String, Object?>> nextSeen = {};

    (ServiceState, int) report(String unit, bool on) {
      final UnitState state = states[unit]!;
      final DateTime now = _clock.now();
      final bool unread = state.activeState == 'unknown';
      final _Restarts last =
          seen?[unit] ?? _Restarts(count: seen == null || unread ? null : 0);
      // NOTE a unit that could not be read has no count to measure a rise from.
      final _Restarts restarts =
          unread ? last : last.seeing(state.restarts, now);
      nextSeen[unit] = restarts.toJson();
      final ServiceState reported;
      if (failed.contains(unit)) {
        reported = ServiceState.failing;
      } else if (!on) {
        reported = ServiceState.off;
      } else if (!state.isActive || restarts.roseWithin(failingWindow, now)) {
        reported = ServiceState.failing;
      } else {
        reported = ServiceState.running;
      }
      return (reported, restarts.total);
    }

    final (daemonState, daemonRestarts) =
        report(sshnpdUnit, config.sshnpd);
    final List<TunnelStatus> tunnels = [];
    for (final TunnelConfig tunnel in config.tunnels) {
      final (state, restarts) =
          report(tunnelUnit(tunnel.name), tunnel.on);
      tunnels.add(TunnelStatus(
        name: tunnel.name,
        state: state,
        restarts: restarts,
      ));
    }
    final String nextText = jsonEncode(nextSeen);
    if (!run.stopAsked && nextText != seenText) {
      await _state.write(restartsFile, nextText);
    }

    return RunningConfig(
      version: config.version,
      sshnpd: ServiceStatus(state: daemonState, restarts: daemonRestarts),
      tunnels: tunnels,
    );
  }

  /// Stops every tunnel, and starts the daemon when the config Atsign has
  /// shared no configuration.
  Future<void> _withoutConfig(_Run run) async {
    final Set<String> names = await _knownTunnels();
    final bool startsDaemon = run.reading.noRecord;
    final Map<String, UnitState> states = await _look({
      ...names.map(tunnelUnit),
      if (startsDaemon) sshnpdUnit,
    });
    for (final String name in names) {
      await _state.delete(startedFile(name));
      await _stopUnit(run, tunnelUnit(name), states[tunnelUnit(name)]!);
    }
    if (startsDaemon && !states[sshnpdUnit]!.isUp) await _startDaemon(run);
  }

  Future<void> _startDaemon(_Run run) async {
    if (!run.started.containsKey(sshnpdUnit)) {
      _logger.warning('No configuration is in force for'
          ' ${run.settings.device}, so apply starts sshnpd');
    }
    await _start(run, sshnpdUnit, _services.start);
  }

  /// Does [action], a start or a restart, to [unit], unless [run] has already
  /// tried one that still stands in [_Run.started]; answers whether it did it.
  Future<bool> _start(
    _Run run,
    String unit,
    Future<void> Function(String) action,
  ) async {
    if (run.started.containsKey(unit)) {
      if (run.started[unit] case final String refused) _warn(refused);
      return false;
    }
    try {
      await action(unit);
      run.started[unit] = null;
      return true;
    } on UnitActionException catch (e) {
      final String refused = run.started[unit] = '$unit: $e';
      _warn(refused);
      return false;
    }
  }

  Future<Set<String>> _knownTunnels() async =>
      {...await _tunnelsLoaded(), ...await _tunnelsStarted()};

  /// Stops [unit] and clears its failed state, unless [run] has already failed
  /// to in a way that still stands in [_Run.notStopped], which one that stopped
  /// it does not once it is up again; false when it is up or failed and could
  /// not be stopped.
  Future<bool> _stopUnit(_Run run, String unit, UnitState state) async {
    final bool failed = state.hasFailed;
    if (!state.isUp && !failed) return true;
    if (run.notStopped[unit] case (:final problem, :final stopped)
        when !(stopped && state.isUp)) {
      _warn(problem);
      return stopped;
    }
    run.notStopped.remove(unit);
    bool stopped = false;
    try {
      await _services.stop(unit);
      stopped = true;
      await _services.resetFailed(unit);
    } on UnitActionException catch (e) {
      final String still = failed ? 'is still failed' : 'is still running';
      final String problem = stopped
          ? '$unit: $e'
          : '$unit is asked off but $still, because it could'
              ' not be stopped: $e';
      run.notStopped[unit] = (problem: problem, stopped: stopped);
      _warn(problem);
    }
    return stopped;
  }

  Future<String?> _startedWith(String name) async {
    final String? text = await _state.read(startedFile(name));
    return text?.trim();
  }

  Future<List<String>> _tunnelsLoaded() async {
    try {
      return await _services.tunnelsLoaded();
    } on UnitActionException catch (e) {
      _warn('The tunnel units could not be listed: $e');
      return const [];
    }
  }

  Future<Iterable<String>> _tunnelsStarted() async => [
        for (final String file in await _state.names())
          if (_startedName.firstMatch(file) case final m?) m.group(1)!,
      ];

  /// What systemd shows of each of [units]; one it does not show is unknown.
  Future<Map<String, UnitState>> _look(Set<String> units) async {
    if (units.isEmpty) return const {};
    const UnitState unknown = UnitState(activeState: 'unknown', restarts: 0);
    final Map<String, UnitState> shown;
    try {
      shown = await _services.show(units);
    } on UnitActionException catch (e) {
      _warn('The services could not be looked at: $e');
      return {for (final String unit in units) unit: unknown};
    }
    for (final String unit in units.difference(shown.keys.toSet())) {
      _warn('$unit: systemctl show said nothing of it');
    }
    return {for (final String unit in units) unit: shown[unit] ?? unknown};
  }

  /// The entries of [restartsFile] by unit, from its [text], or null when
  /// there is no file or it cannot be read.
  Map<String, _Restarts>? _decodeSeen(String? text) {
    if (text == null) return null;
    try {
      final Object? tree = jsonDecode(text);
      if (tree is Map<String, Object?>) {
        return {
          for (final MapEntry(:key, :value) in tree.entries)
            if (_Restarts.fromJson(value) case final restarts?) key: restarts,
        };
      }
    } on FormatException {
      // NOTE an unreadable restarts file counts as none.
    }
    return null;
  }
}

/// The parts of a run that meet problems, in the order the local status lists
/// them.
enum _Step { read, units, share, heartbeat }

/// What a run remembers from one pass to the next; each moment is the clock's
/// elapsed time then.
final class _Run {
  final DaemonSettings settings;

  /// What the settings file held when [settings] were read from it.
  final String? settingsBytes;

  /// When the run started.
  final Duration startedAt;

  /// What the last read of the configuration record left.
  late _Reading reading;

  /// When the configuration record was last read.
  late Duration readAt;

  /// When the last heartbeat was sent.
  late Duration beatAt;

  /// When the last pass ended.
  late Duration passedAt;

  /// What [statusFile] was last given.
  late String localStatus;

  /// The status that was not accepted when it was last shared, or null when
  /// the last one was.
  String? notAccepted;

  /// The units that could not be stopped or cleared since the last read, each
  /// with what was wrong and whether it is stopped all the same.
  final Map<String, ({String problem, bool stopped})> notStopped = {};

  /// The units started or restarted since the last read, each with why that
  /// was refused, or null when it was not.
  final Map<String, String?> started = {};

  /// Whether the configuration record was written since the last read began.
  bool readAsked = false;

  /// Whether the run was asked to stop.
  bool stopAsked = false;

  _Run(this.settings, this.settingsBytes, {required this.startedAt});
}

/// What a read of the configuration record leaves.
final class _Reading {
  /// The configuration to run, or null when none is in force.
  final ServicesConfig? inForce;

  /// The configuration that was turned down, or null when none was.
  final TurnedDown? turnedDown;

  /// Why the record could not be read, or null when it was read or there is
  /// none.
  final ConfigUnreadable? unreadable;

  /// Whether the config Atsign has shared no configuration.
  final bool noRecord;

  const _Reading({
    this.inForce,
    this.turnedDown,
    this.unreadable,
    this.noRecord = false,
  });
}

/// One unit's entry in [restartsFile].
final class _Restarts {
  /// systemd's restart count as last seen, or null when none is known.
  final int? count;

  /// The restarts seen in total.
  final int total;

  /// When the count was last seen to rise, or null when it never was.
  final DateTime? roseAt;

  const _Restarts({this.count = 0, this.total = 0, this.roseAt});

  /// The entry [value] holds, or null when it does not say what the count is.
  static _Restarts? fromJson(Object? value) {
    if (value
        case final Map<String, Object?> entry && {'restarts': final int? count}) {
      final Object? total = entry['total'];
      final Object? roseAt = entry['lastRestartAt'];
      return _Restarts(
        count: count,
        total: total is int ? total : 0,
        roseAt: roseAt is String ? DateTime.tryParse(roseAt) : null,
      );
    }
    return null;
  }

  /// The entry once systemd's count is [seen] at [now]; a count lower than
  /// the last one has started again from zero, and the first one known is no
  /// rise.
  _Restarts seeing(int seen, DateTime now) {
    final int last = count ?? seen;
    final int rise = seen >= last ? seen - last : seen;
    return _Restarts(
      count: seen,
      total: min(total + rise, maxRestarts),
      roseAt: rise > 0 ? now.toUtc() : roseAt,
    );
  }

  /// Whether the count last rose less than [window] from [now], before or
  /// after it.
  bool roseWithin(Duration window, DateTime now) => switch (roseAt) {
        final DateTime at => now.difference(at).abs() < window,
        null => false,
      };

  /// The entry as [restartsFile] keeps it.
  Map<String, Object?> toJson() => {
        'restarts': count,
        'total': total,
        if (roseAt case final DateTime at) 'lastRestartAt': at.toIso8601String(),
      };
}

final RegExp _startedName = RegExp(r'^npt@(.+)\.args$');
