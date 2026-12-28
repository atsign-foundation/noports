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

/// How long after a restart is seen a service configured on is still reported
/// failing.
const Duration failingWindow = Duration(minutes: 10);

/// How old the accepted status is when a run shares its status though nothing
/// but the time has changed.
const Duration statusRefresh = Duration(hours: 4);

/// Brings the endpoint's daemon and tunnels to the configuration in force,
/// and reports what they are doing.
final class Reconciler {
  final ServiceManager _services;
  final RecordStore _records;
  final StateDir _state;
  final Clock _clock;
  final DaemonSettings Function() _settings;
  final String _packageVersion;
  final DateTime? Function() _installedAt;
  final Duration _lockWait;
  final Duration _lockPoll;
  final AtSignLogger _logger = AtSignLogger('atsc services');
  final List<String> _problems = [];

  /// Creates a reconciler. [settings] reads the daemon's settings file and
  /// throws [SettingsException] when it cannot. A run waits at most
  /// [lockWait] for another run to finish, checking every [lockPoll]. Each
  /// status reports [packageVersion], and the time [installedAt] gives, or
  /// null when it gives none.
  Reconciler({
    required ServiceManager services,
    required RecordStore records,
    required StateDir state,
    required Clock clock,
    required DaemonSettings Function() settings,
    required String packageVersion,
    required DateTime? Function() installedAt,
    Duration lockWait = defaultLockWait,
    Duration lockPoll = const Duration(milliseconds: 250),
  })  : _services = services,
        _records = records,
        _state = state,
        _clock = clock,
        _settings = settings,
        _packageVersion = packageVersion,
        _installedAt = installedAt,
        _lockWait = lockWait,
        _lockPoll = lockPoll;

  /// Runs once: takes the lock, reads the configuration from the record the
  /// config Atsign shares, saves it when it is new and valid, starts and stops
  /// units to match the configuration in force, shares the status with the
  /// config Atsign when it has changed or the accepted one is [statusRefresh]
  /// old, and then sends it the heartbeat. With settings it cannot use it does
  /// none of these. Closes the record store before it lets the next run start.
  /// Answers why it could not run, or null when it ran.
  Future<String?> apply() async {
    if (!await _takeLock()) {
      return 'another atsc services apply run has held the lock for'
          ' ${_lockWait.inSeconds} seconds; nothing was changed';
    }
    try {
      final DaemonSettings settings;
      try {
        settings = _settings();
      } on SettingsException catch (e) {
        return '${e.message}; nothing was started or stopped';
      }
      _problems.clear();
      await _run(settings);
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

  Future<bool> _takeLock() async {
    final DateTime deadline = _clock.now().add(_lockWait);
    while (!await _state.tryLock()) {
      if (!_clock.now().isBefore(deadline)) return false;
      await _clock.sleep(_lockPoll);
    }
    return true;
  }

  void _warn(String message) {
    _logger.warning(message);
    _problems.add(message);
  }

  Future<void> _run(DaemonSettings settings) async {
    final _Reading reading = await _read(settings);
    final ServicesStatus status = await _converge(settings, reading);
    final String? accepted = await _share(settings, status.encode());
    await _sendHeartbeat(settings, accepted);
    await _state.write(statusFile, _localStatus(status));
  }

  /// Reads the configuration record, and saves the configuration it holds when
  /// that is new and valid.
  Future<_Reading> _read(DaemonSettings settings) async {
    final String? savedText = await _state.read(appliedFile);
    final ServicesConfig? saved = decodeSavedConfig(savedText, settings);
    if (savedText != null && saved == null) {
      await _state.delete(appliedFile);
      _warn('$appliedFile is not a saved configuration for this Atsign, device'
          ' and config Atsign; it is removed, and its tunnels stop unless this'
          ' run reads a configuration that lists them');
    }
    switch (await _records.readConfig(settings)) {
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
          for (final String p in _problems.take(maxProblems))
            p.length > maxProblemLength ? p.substring(0, maxProblemLength) : p,
        ],
      });

  /// Shares [text] as the status when it is due, and keeps it in
  /// [acceptedFile] once it is accepted. Answers the text of the accepted
  /// status the endpoint then keeps, or null when it keeps none.
  Future<String?> _share(DaemonSettings settings, String text) async {
    final AcceptedStatus? accepted = await _accepted(settings);
    if (accepted != null && !_isDue(text, accepted)) return accepted.status;
    // NOTE an unanswered write may have been stored, so none is kept until one is
    // accepted.
    await _state.delete(acceptedFile);
    final String? notShared = await _records.writeStatus(settings, text);
    if (notShared != null) {
      _warn('The status was not shared in this run: $notShared');
      return null;
    }
    await _state.write(
      acceptedFile,
      encodeAcceptedStatus(text, settings, acceptedAt: _clock.now()),
    );
    return text;
  }

  /// Sends the config Atsign the heartbeat, with the hash of [accepted], the
  /// accepted status the endpoint keeps.
  Future<void> _sendHeartbeat(DaemonSettings settings, String? accepted) async {
    final String? notSent = await _records.sendHeartbeat(
      settings,
      accepted == null ? null : statusHash(accepted),
    );
    if (notSent != null) {
      _warn('The heartbeat was not sent to ${settings.configAtsign} in this'
          ' run: $notSent');
    }
  }

  /// Whether [text] differs from [accepted] in more than its time, or
  /// [accepted] is [statusRefresh] old or is from later than now.
  bool _isDue(String text, AcceptedStatus accepted) {
    final Duration age = _clock.now().difference(accepted.acceptedAt);
    return age.isNegative ||
        age >= statusRefresh ||
        !sameStatusButForTime(accepted.status, text);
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

  /// Starts and stops units to match what [reading] left in force, and answers
  /// the status they then have.
  Future<ServicesStatus> _converge(
    DaemonSettings settings,
    _Reading reading,
  ) async {
    final DateTime? installedAt = _installedAt();
    final ServicesConfig? config = reading.inForce;
    final RunningConfig? running;
    if (config == null) {
      await _stopTunnels();
      if (reading.noRecord) await _startDaemon(settings);
      running = null;
    } else {
      running = await _convergeTo(config, settings);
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

  Future<RunningConfig> _convergeTo(
    ServicesConfig config,
    DaemonSettings settings,
  ) async {
    final Set<String> failed = {};
    bool startedAny = false;

    Future<bool> act(String unit, Future<void> Function(String) action) async {
      try {
        await action(unit);
        startedAny = true;
        return true;
      } on UnitActionException catch (e) {
        _warn('$unit: $e');
        failed.add(unit);
        return false;
      }
    }

    Future<void> stop(String unit, UnitState state) async {
      if (!await _stopUnit(unit, state)) failed.add(unit);
    }

    final UnitState daemon = await _show(sshnpdUnit);
    if (config.sshnpd && !daemon.isUp) {
      await act(sshnpdUnit, _services.start);
    } else if (!config.sshnpd) {
      await stop(sshnpdUnit, daemon);
    }

    final Map<String, List<String>> wanted = {
      for (final TunnelConfig t in config.tunnels)
        if (t.on) t.name: nptArgs(t, settings),
    };
    final Set<String> names = {
      ...await _knownTunnels(),
      for (final TunnelConfig t in config.tunnels) t.name,
    };
    for (final String name in names) {
      final String unit = tunnelUnit(name);
      final List<String>? args = wanted[name];
      final UnitState state = await _show(unit);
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
      if (done && !same) {
        await _state.write(startedFile(name), jsonEncode(args));
      }
    }

    if (startedAny) await _clock.sleep(settleTime);

    final Map<String, _Restarts>? seen = await _readSeen();
    final Map<String, Map<String, Object?>> nextSeen = {};

    Future<(ServiceState, int)> report(String unit, bool on) async {
      final UnitState state = await _show(unit);
      final DateTime now = _clock.now();
      final _Restarts last = seen == null
          ? _Restarts(count: state.restarts)
          : seen[unit] ?? const _Restarts();
      // NOTE a unit that could not be read has no count to measure a rise from.
      final _Restarts restarts = state.activeState == 'unknown'
          ? last
          : last.seeing(state.restarts, now);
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
        await report(sshnpdUnit, config.sshnpd);
    final List<TunnelStatus> tunnels = [];
    for (final TunnelConfig tunnel in config.tunnels) {
      final (state, restarts) =
          await report(tunnelUnit(tunnel.name), tunnel.on);
      tunnels.add(TunnelStatus(
        name: tunnel.name,
        state: state,
        restarts: restarts,
      ));
    }
    await _state.write(restartsFile, jsonEncode(nextSeen));

    return RunningConfig(
      version: config.version,
      sshnpd: ServiceStatus(state: daemonState, restarts: daemonRestarts),
      tunnels: tunnels,
    );
  }

  Future<void> _startDaemon(DaemonSettings settings) async {
    if ((await _show(sshnpdUnit)).isUp) return;
    _logger.warning('No configuration is in force for ${settings.device}, so'
        ' apply starts sshnpd');
    try {
      await _services.start(sshnpdUnit);
    } on UnitActionException catch (e) {
      _warn('$sshnpdUnit: $e');
    }
  }

  Future<void> _stopTunnels() async {
    for (final String name in await _knownTunnels()) {
      final String unit = tunnelUnit(name);
      await _state.delete(startedFile(name));
      await _stopUnit(unit, await _show(unit));
    }
  }

  Future<Set<String>> _knownTunnels() async =>
      {...await _tunnelsLoaded(), ...await _tunnelsStarted()};

  /// Stops [unit] and clears its failed state; false when it is up or failed
  /// and could not be stopped.
  Future<bool> _stopUnit(String unit, UnitState state) async {
    final bool failed = state.activeState == 'failed';
    if (!state.isUp && !failed) return true;
    try {
      await _services.stop(unit);
    } on UnitActionException catch (e) {
      final String still = failed ? 'is still failed' : 'is still running';
      _warn('$unit is asked off but $still, because it could'
          ' not be stopped: $e');
      return false;
    }
    try {
      await _services.resetFailed(unit);
    } on UnitActionException catch (e) {
      _warn('$unit: $e');
    }
    return true;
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

  Future<UnitState> _show(String unit) async {
    try {
      return await _services.show(unit);
    } on UnitActionException catch (e) {
      _warn('$unit: $e');
      return const UnitState(activeState: 'unknown', restarts: 0);
    }
  }

  /// The entries of [restartsFile] by unit, or null when there is no file that
  /// can be read.
  Future<Map<String, _Restarts>?> _readSeen() async {
    final String? text = await _state.read(restartsFile);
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
  /// systemd's restart count as last seen.
  final int count;

  /// The restarts seen in total.
  final int total;

  /// When the count was last seen to rise, or null when it never was.
  final DateTime? roseAt;

  const _Restarts({this.count = 0, this.total = 0, this.roseAt});

  /// The entry [value] holds, or null when it holds no count.
  static _Restarts? fromJson(Object? value) {
    if (value
        case final Map<String, Object?> entry && {'restarts': final int count}) {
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
  /// the last one has started again from zero.
  _Restarts seeing(int seen, DateTime now) {
    final int rise = seen >= count ? seen - count : seen;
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
