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

/// What a run of [Reconciler.apply] ended with.
final class ApplyResult {
  /// The process exit code: 0 when the run worked through.
  final int exitCode;

  /// Why the run stopped early; null when it worked through.
  final String? error;

  /// The status the run reported; null when it stopped early.
  final ServicesStatus? status;

  const ApplyResult._(this.exitCode, this.error, this.status);
}

enum _Action { started, restarted, failed }

/// Brings the endpoint's daemon and tunnels to the configuration in force,
/// and reports what they are doing.
final class Reconciler {
  final ServiceManager _services;
  final RecordStore _records;
  final StateDir _state;
  final Clock _clock;
  final DaemonSettings Function() _settings;
  final Duration _lockWait;
  final Duration _lockPoll;
  final AtSignLogger _logger = AtSignLogger('atsc services');

  /// Creates a reconciler. [settings] reads the daemon's settings file and
  /// throws [SettingsException] when it cannot. A run waits at most
  /// [lockWait] for another run to finish, checking every [lockPoll].
  Reconciler({
    required ServiceManager services,
    required RecordStore records,
    required StateDir state,
    required Clock clock,
    required DaemonSettings Function() settings,
    Duration lockWait = const Duration(seconds: 60),
    Duration lockPoll = const Duration(milliseconds: 250),
  })  : _services = services,
        _records = records,
        _state = state,
        _clock = clock,
        _settings = settings,
        _lockWait = lockWait,
        _lockPoll = lockPoll;

  /// Runs once: takes the lock, reads the configuration from [fileText] when
  /// given or else from the atServer, saves it when it is new and valid,
  /// starts and stops units to match the configuration in force, and
  /// writes the status.
  Future<ApplyResult> apply({String? fileText}) async {
    if (!await _takeLock()) {
      return ApplyResult._(
        1,
        'another atsc services apply run has held the lock for'
        ' ${_lockWait.inSeconds} seconds; nothing was changed',
        null,
      );
    }
    try {
      final DaemonSettings settings;
      try {
        settings = _settings();
      } on SettingsException catch (e) {
        return ApplyResult._(1, e.message, null);
      }
      return ApplyResult._(0, null, await _run(settings, fileText));
    } finally {
      await _state.unlock();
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

  Future<ServicesStatus> _run(DaemonSettings settings, String? fileText) async {
    final String? savedText = await _state.read(appliedFile);
    final SavedConfig? saved =
        savedText == null ? null : SavedConfig.decode(savedText);
    if (savedText != null && saved == null) {
      _logger.warning('$appliedFile could not be read; it is ignored');
    }

    final ConfigFetch fetch = fileText != null
        ? ConfigText(fileText)
        : await _records.readConfig(settings);
    SavedConfig? inForce = saved;
    TurnedDown? turnedDown;
    switch (fetch) {
      case ConfigText(:final text):
        final ConfigSource from =
            fileText != null ? ConfigSource.file : ConfigSource.atserver;
        switch (ServicesConfig.parse(text)) {
          case Parsed(:final value):
            inForce = SavedConfig(value, from);
            if (inForce != saved) {
              await _state.write(appliedFile, inForce.encode());
            }
          case Refused(:final problems, :final version):
            turnedDown = TurnedDown(
              version: version,
              reason: problems.join('; '),
            );
        }
      case NoConfigRecord():
        break;
      case AtServerUnreachable(:final reason):
        _logger.warning('The atServer could not be reached: $reason');
    }

    final ServicesStatus status = inForce == null
        ? ServicesStatus(at: _clock.now(), turnedDown: turnedDown)
        : await _converge(settings, saved?.config, inForce, turnedDown);

    final String statusText = status.encode();
    await _state.write(statusFile, statusText);
    if (fetch is! AtServerUnreachable) {
      try {
        await _records.writeStatus(settings, statusText);
      } catch (e) {
        _logger.warning('The status was not written to the atServer: $e');
      }
    }
    return status;
  }

  Future<ServicesStatus> _converge(
    DaemonSettings settings,
    ServicesConfig? previous,
    SavedConfig inForce,
    TurnedDown? turnedDown,
  ) async {
    final ServicesConfig config = inForce.config;
    final Map<String, _Action> actions = {};

    Future<void> act(
      String unit,
      Future<void> Function(String) action,
      _Action done,
    ) async {
      try {
        await action(unit);
        actions[unit] = done;
      } on UnitActionException catch (e) {
        _logger.warning('$unit: $e');
        actions[unit] = _Action.failed;
      }
    }

    final UnitState daemon = await _show(sshnpdUnit);
    if (config.sshnpd && !daemon.isUp) {
      await act(sshnpdUnit, _services.start, _Action.started);
    } else if (!config.sshnpd && daemon.isUp) {
      await _stop(sshnpdUnit, resetFailed: false);
    }

    final Map<String, TunnelConfig> before = {
      for (final TunnelConfig t in previous?.tunnels ?? const []) t.name: t,
    };
    for (final TunnelConfig tunnel in config.tunnels) {
      final String unit = tunnelUnit(tunnel.name);
      final UnitState state = await _show(unit);
      if (tunnel.on) {
        final TunnelConfig? was = before[tunnel.name];
        if (!state.isUp) {
          await act(unit, _services.start, _Action.started);
        } else if (was == null || _argsDiffer(was, tunnel, settings)) {
          await act(unit, _services.restart, _Action.restarted);
        }
      } else if (state.isUp) {
        await _stop(unit);
      }
    }
    final Set<String> names = {for (final t in config.tunnels) t.name};
    final List<String> removed = [
      for (final String name in before.keys)
        if (!names.contains(name)) tunnelUnit(name),
    ];
    for (final String unit in removed) {
      if ((await _show(unit)).isUp) {
        await _stop(unit);
      } else {
        await _resetFailed(unit);
      }
    }

    final Map<String, int> baselines = await _readBaselines();
    final Map<String, int> nextBaselines = {};

    Future<(ServiceState, int, LastExit?)> report(String unit, bool on) async {
      final UnitState state = await _show(unit);
      final int baseline = baselines[unit] ?? 0;
      final int rise = state.restarts >= baseline
          ? state.restarts - baseline
          : state.restarts;
      nextBaselines[unit] = state.restarts;
      final _Action? action = actions[unit];
      final ServiceState reported;
      if (rise > 0 || action == _Action.failed) {
        reported = ServiceState.failing;
      } else if (action == _Action.started || action == _Action.restarted) {
        reported = ServiceState.starting;
      } else if (!on) {
        reported = ServiceState.off;
      } else {
        reported = ServiceState.running;
      }
      return (reported, rise, state.lastExit);
    }

    final (daemonState, daemonRestarts, daemonExit) =
        await report(sshnpdUnit, config.sshnpd);
    final List<TunnelStatus> tunnels = [];
    for (final TunnelConfig tunnel in config.tunnels) {
      final (state, restarts, lastExit) =
          await report(tunnelUnit(tunnel.name), tunnel.on);
      tunnels.add(TunnelStatus(
        name: tunnel.name,
        state: state,
        restarts: restarts,
        lastExit: lastExit,
      ));
    }
    await _state.write(restartsFile, jsonEncode(nextBaselines));

    return ServicesStatus(
      at: _clock.now(),
      running: RunningConfig(version: config.version, from: inForce.from),
      turnedDown: turnedDown,
      sshnpd: ServiceStatus(
        state: daemonState,
        restarts: daemonRestarts,
        lastExit: daemonExit,
      ),
      tunnels: tunnels,
    );
  }

  bool _argsDiffer(TunnelConfig a, TunnelConfig b, DaemonSettings settings) {
    final List<String> x = nptArgs(a, settings);
    final List<String> y = nptArgs(b, settings);
    if (x.length != y.length) return true;
    for (var i = 0; i < x.length; i++) {
      if (x[i] != y[i]) return true;
    }
    return false;
  }

  Future<void> _stop(String unit, {bool resetFailed = true}) async {
    try {
      await _services.stop(unit);
    } on UnitActionException catch (e) {
      _logger.warning('$unit: $e');
      return;
    }
    if (resetFailed) await _resetFailed(unit);
  }

  Future<void> _resetFailed(String unit) async {
    try {
      await _services.resetFailed(unit);
    } on UnitActionException catch (e) {
      _logger.warning('$unit: $e');
    }
  }

  Future<UnitState> _show(String unit) async {
    try {
      return await _services.show(unit);
    } on UnitActionException catch (e) {
      _logger.warning('$unit: $e');
      return const UnitState(
        activeState: 'unknown',
        restarts: 0,
        execMainCode: 0,
        execMainStatus: 0,
      );
    }
  }

  Future<Map<String, int>> _readBaselines() async {
    final String? text = await _state.read(restartsFile);
    if (text == null) return {};
    try {
      final Object? tree = jsonDecode(text);
      if (tree is Map<String, Object?>) {
        return {
          for (final MapEntry(:key, :value) in tree.entries)
            if (value is int) key: value,
        };
      }
    } on FormatException {
      // NOTE an unreadable baseline file counts as none.
    }
    return {};
  }
}
