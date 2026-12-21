import 'dart:convert';

import 'package:at_utils/at_logger.dart';
import 'package:noports_services/noports_services.dart';

import 'clock.dart';
import 'daemon_settings.dart';
import 'npt_args.dart';
import 'record_store.dart';
import 'saved_config.dart';
import 'service_manager.dart';
import 'state_dir.dart';

/// A configuration given by hand, from the file at [path].
typedef ConfigFile = ({String path, String text});

/// What a run of [Reconciler.apply] ended with.
final class ApplyResult {
  /// The process exit code: 0 when the run did its job, 1 when it could not
  /// run, when the settings file names no config Atsign and no configuration
  /// was given by hand, or when the configuration given by hand was turned
  /// down.
  final int exitCode;

  /// Why the exit code is 1; null when it is 0.
  final String? error;

  /// Whether the run got as far as writing a status.
  final bool ran;

  const ApplyResult._(this.exitCode, this.error, {this.ran = false});
}

enum _Action { started, retried, restarted, failed }

_Action _startFrom(UnitState state) =>
    state.activeState == 'failed' ? _Action.retried : _Action.started;

/// The most problems the local status keeps; the journal has every one.
const int maxProblems = 20;

/// The most characters of one problem the local status keeps.
const int maxProblemLength = 200;

final List<int> _readsSchemas = supportedSchemas.toList()..sort();

const String _namesNoConfigAtsign =
    'The settings file names no config Atsign at $configAtsignSettingsKey';

/// The warning for a saved configuration that is not for the endpoint
/// [settings] describe.
String _notForThisEndpoint(SavedConfig saved, DaemonSettings settings) {
  if (!saved.namesIdentity) {
    return '$appliedFile names no Atsign or device, so NoPorts 6.0.1 or'
        ' earlier wrote it; it is removed, and the endpoint must be created'
        ' again';
  }
  if (!saved.isForEndpoint(settings)) {
    return '$appliedFile is for another Atsign or device; it is removed';
  }
  final String? from = saved.configAtsign;
  return from == null
      ? '$appliedFile names no config Atsign, so an earlier NoPorts saved it'
          ' or the settings file named none then; it is removed'
      : '$appliedFile is from config Atsign $from, not'
          ' ${settings.configAtsign}; it is removed';
}

/// How long a run waits for another run to finish before it gives up.
const Duration defaultLockWait = Duration(seconds: 60);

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

  /// Runs once: takes the lock, reads the configuration from [file] when
  /// given or else from the record the config Atsign shares, saves it when
  /// it is new and valid, starts and stops units to match the configuration
  /// in force, and shares the status with the config Atsign. With no config
  /// Atsign it reads and shares nothing and keeps the saved configuration in
  /// force. Closes the record store before it lets the next run start.
  Future<ApplyResult> apply({ConfigFile? file}) async {
    if (!await _takeLock()) {
      return ApplyResult._(
        1,
        'another atsc services apply run has held the lock for'
        ' ${_lockWait.inSeconds} seconds; nothing was changed',
      );
    }
    try {
      final DaemonSettings settings;
      try {
        settings = _settings();
      } on SettingsException catch (e) {
        return ApplyResult._(1, e.message);
      }
      _problems.clear();
      final TurnedDown? turnedDown = await _run(settings, file);
      if (file != null && turnedDown != null) {
        return ApplyResult._(1, 'Turned down: ${turnedDown.reason}', ran: true);
      }
      if (file == null && settings.configAtsign == null) {
        return const ApplyResult._(1, _namesNoConfigAtsign, ran: true);
      }
      return const ApplyResult._(0, null, ran: true);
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

  Future<TurnedDown?> _run(DaemonSettings settings, ConfigFile? file) async {
    final String? configAtsign = settings.configAtsign;
    final String? savedText = await _state.read(appliedFile);
    SavedConfig? saved =
        savedText == null ? null : SavedConfig.decode(savedText);
    bool setAside = false;
    if (savedText != null && saved == null) {
      _warn('$appliedFile could not be read; it is ignored');
      setAside = true;
    } else if (saved != null && !saved.isFor(settings)) {
      await _state.delete(appliedFile);
      _warn(_notForThisEndpoint(saved, settings));
      saved = null;
      setAside = true;
    }

    final ConfigFetch? fetch = file != null
        ? ConfigText(file.text)
        : configAtsign == null
            ? null
            : await _records.readConfig(settings, configAtsign);
    SavedConfig? inForce = saved;
    TurnedDown? turnedDown;
    ConfigUnreadable? configUnreadable;
    switch (fetch) {
      case null:
        break;
      case ConfigText(:final text):
        final ConfigSource from =
            file != null ? ConfigSource.file : ConfigSource.atserver;
        switch (ServicesConfig.parse(text)) {
          case Parsed(:final value):
            inForce = SavedConfig(
              value,
              from,
              atsign: settings.atsign,
              device: settings.device,
              configAtsign: configAtsign,
            );
            if (inForce != saved) {
              await _state.write(appliedFile, inForce.encode());
            }
          case Refused(:final problems, :final version):
            turnedDown = TurnedDown(
              version: version,
              reason: '${file == null ? '' : '${file.path}: '}'
                  '${problems.join('; ')}',
            );
        }
      case NoConfigRecord():
        break;
      case AtServerUnreachable(:final reason):
        _warn("The endpoint's atServer could not be reached: $reason");
      case ConfigAtsignUnreachable(
          configAtsign: final unreached,
          :final reason
        ):
        _warn("$unreached's atServer could not be reached, so the"
            ' configuration was not read and no status was shared: $reason');
        configUnreadable = ConfigUnreadable.other;
      case NoAnswerInTime(:final message):
        _warn(message);
        configUnreadable = ConfigUnreadable.other;
      case RecordReadFailed(:final reason, :final missingKey):
        _warn('The configuration record could not be read: $reason');
        configUnreadable =
            missingKey ? ConfigUnreadable.missingKey : ConfigUnreadable.other;
    }

    if (configAtsign == null) {
      final String fileWas = turnedDown == null ? 'applied' : 'turned down';
      _warn(file == null
          ? '$_namesNoConfigAtsign; no configuration was read and no status'
              ' was shared'
          : '$_namesNoConfigAtsign; ${file.path} was $fileWas and no status'
              ' was shared');
    }

    if (inForce == null && (fetch != null || setAside)) {
      await _stopTunnels();
      if (fetch is NoConfigRecord) await _startDaemon(settings);
    }

    final DateTime? installedAt = _installedAt();
    final ServicesStatus status = inForce == null
        ? ServicesStatus(
            at: _clock.now(),
            readsSchemas: _readsSchemas,
            packageVersion: _packageVersion,
            packageInstalledAt: installedAt,
            turnedDown: turnedDown,
            configUnreadable: configUnreadable,
          )
        : await _converge(
            settings,
            inForce,
            turnedDown,
            configUnreadable,
            installedAt,
          );

    // NOTE sealing the status looks up the config Atsign's key on its atServer
    if (configAtsign != null &&
        fetch is! AtServerUnreachable &&
        fetch is! ConfigAtsignUnreachable &&
        fetch is! NoAnswerInTime) {
      try {
        await _records.writeStatus(settings, configAtsign, status.encode());
      } on StatusNotWritten catch (e) {
        _warn(e.unreachable
            ? "The status was not written: the endpoint's atServer could not be"
                ' reached: $e'
            : 'The status was not written: $e');
      }
    }
    await _state.write(
      statusFile,
      jsonEncode({
        ...status.toJson(),
        'problems': [
          for (final String p in _problems.take(maxProblems))
            p.length > maxProblemLength
                ? p.substring(0, maxProblemLength)
                : p,
        ],
      }),
    );
    return turnedDown;
  }

  Future<ServicesStatus> _converge(
    DaemonSettings settings,
    SavedConfig inForce,
    TurnedDown? turnedDown,
    ConfigUnreadable? configUnreadable,
    DateTime? installedAt,
  ) async {
    final ServicesConfig config = inForce.config;
    final Map<String, _Action> actions = {};

    Future<bool> act(
      String unit,
      Future<void> Function(String) action, [
      _Action? done,
    ]) async {
      try {
        await action(unit);
        if (done != null) actions[unit] = done;
        return true;
      } on UnitActionException catch (e) {
        _warn('$unit: $e');
        actions[unit] = _Action.failed;
        return false;
      }
    }

    Future<void> stop(String unit, UnitState state) async {
      if (!await _stopUnit(unit, state)) actions[unit] = _Action.failed;
    }

    final UnitState daemon = await _show(sshnpdUnit);
    if (config.sshnpd && !daemon.isUp) {
      await act(sshnpdUnit, _services.start, _startFrom(daemon));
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
          ? await act(unit, _services.start, _startFrom(state))
          : same || await act(unit, _services.restart, _Action.restarted);
      if (done && !same) {
        await _state.write(startedFile(name), jsonEncode(args));
      }
    }

    final Map<String, int> seen = await _readSeen();
    final Map<String, Map<String, Object?>> nextSeen = {};

    Future<(ServiceState, int)> report(String unit, bool on) async {
      final UnitState state = await _show(unit);
      final int baseline = seen[unit] ?? 0;
      final int rise = state.restarts >= baseline
          ? state.restarts - baseline
          : state.restarts;
      nextSeen[unit] = {'restarts': state.restarts};
      final _Action? action = actions[unit];
      final ServiceState reported;
      if (rise > 0 || action == _Action.failed || action == _Action.retried) {
        reported = ServiceState.failing;
      } else if (action == _Action.started || action == _Action.restarted) {
        reported = ServiceState.starting;
      } else if (!on) {
        reported = ServiceState.off;
      } else {
        reported = ServiceState.running;
      }
      return (reported, rise);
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

    return ServicesStatus(
      at: _clock.now(),
      readsSchemas: _readsSchemas,
      packageVersion: _packageVersion,
      packageInstalledAt: installedAt,
      running: RunningConfig(
        version: config.version,
        from: inForce.from,
        sshnpd: ServiceStatus(state: daemonState, restarts: daemonRestarts),
        tunnels: tunnels,
      ),
      turnedDown: turnedDown,
      configUnreadable: configUnreadable,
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

  Future<Map<String, int>> _readSeen() async {
    final String? text = await _state.read(restartsFile);
    if (text == null) return {};
    try {
      final Object? tree = jsonDecode(text);
      if (tree is Map<String, Object?>) {
        return {
          for (final MapEntry(:key, :value) in tree.entries)
            if (value case {'restarts': final int restarts})
              key: restarts,
        };
      }
    } on FormatException {
      // NOTE an unreadable restarts file counts as none.
    }
    return {};
  }
}

final RegExp _startedName = RegExp(r'^npt@(.+)\.args$');
