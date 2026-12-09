import 'dart:io';

import 'package:noports_services/noports_services.dart';

/// The systemd unit of the endpoint's own daemon.
const String sshnpdUnit = 'sshnpd.service';

/// The systemd unit of the tunnel called [name].
String tunnelUnit(String name) => 'npt@$name.service';

/// What systemd reports about one unit.
final class UnitState {
  /// systemd's `ActiveState`, such as `active`, `activating` or `failed`.
  final String activeState;

  /// systemd's `NRestarts`: how many times systemd has restarted the unit.
  final int restarts;

  /// systemd's `ExecMainCode`: 0 while the main process has not exited,
  /// else 1 (exited), 2 (killed) or 3 (dumped core).
  final int execMainCode;

  /// systemd's `ExecMainStatus`: the exit code, or the signal number.
  final int execMainStatus;

  /// Creates a unit state.
  const UnitState({
    required this.activeState,
    required this.restarts,
    required this.execMainCode,
    required this.execMainStatus,
  });

  /// Whether the unit is running, or systemd is bringing it up or
  /// restarting it.
  bool get isUp => activeState == 'active' || activeState == 'activating';

  /// How the unit's main process last ended, or null when it has not.
  LastExit? get lastExit => switch (execMainCode) {
        1 => LastExit(how: ExitHow.exited, status: execMainStatus),
        2 => LastExit(how: ExitHow.killed, status: execMainStatus),
        3 => LastExit(how: ExitHow.dumped, status: execMainStatus),
        _ => null,
      };
}

/// A unit action that systemd refused or that failed.
final class UnitActionException implements Exception {
  /// What failed and why.
  final String message;

  /// Creates the exception.
  const UnitActionException(this.message);

  @override
  String toString() => message;
}

/// Starts, stops and reads the endpoint's systemd units.
abstract interface class ServiceManager {
  /// Starts [unit]; throws [UnitActionException] when that fails.
  Future<void> start(String unit);

  /// Stops [unit]; throws [UnitActionException] when that fails.
  Future<void> stop(String unit);

  /// Restarts [unit]; throws [UnitActionException] when that fails.
  Future<void> restart(String unit);

  /// Clears [unit]'s failed state; throws [UnitActionException] when that
  /// fails.
  Future<void> resetFailed(String unit);

  /// What systemd reports about [unit]; throws [UnitActionException] when it
  /// cannot be read.
  Future<UnitState> show(String unit);

  /// The names of the tunnels whose `npt@<name>.service` units systemd has
  /// loaded, running or not; throws [UnitActionException] when they cannot
  /// be listed.
  Future<List<String>> tunnelsLoaded();
}

/// The words a refused unit action is reported with.
const String notPermitted = 'not permitted to manage units';

/// Runs a program with an argument list, as [Process.run] does.
typedef ProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// A [ServiceManager] that runs `systemctl`.
final class SystemctlServiceManager implements ServiceManager {
  final ProcessRunner _run;

  /// Creates a manager running `systemctl` through [run].
  const SystemctlServiceManager({ProcessRunner run = Process.run}) : _run = run;

  Future<String> _systemctl(List<String> args) async {
    final ProcessResult result;
    try {
      result = await _run('systemctl', args);
    } on ProcessException catch (e) {
      throw UnitActionException('systemctl ${args.join(' ')}: ${e.message}');
    }
    if (result.exitCode != 0) {
      final String stderr = '${result.stderr}'.trim();
      throw UnitActionException(
        stderr.contains('Access denied') ||
                stderr.contains('authentication required')
            ? 'systemctl ${args.join(' ')}: $notPermitted; this needs polkit'
                ' 0.106 or later and /etc/polkit-1/rules.d/'
                '50-noports-services.rules naming this user'
            : 'systemctl ${args.join(' ')} exited ${result.exitCode}: $stderr',
      );
    }
    return '${result.stdout}';
  }

  @override
  Future<void> start(String unit) => _systemctl(['start', unit]);

  @override
  Future<void> stop(String unit) => _systemctl(['stop', unit]);

  @override
  Future<void> restart(String unit) => _systemctl(['restart', unit]);

  @override
  Future<void> resetFailed(String unit) async {
    try {
      await _systemctl(['reset-failed', unit]);
    } on UnitActionException catch (e) {
      // NOTE a unit systemd has already unloaded has no failed state.
      if (!e.message.contains('not loaded')) rethrow;
    }
  }

  @override
  Future<UnitState> show(String unit) async {
    final String out = await _systemctl([
      'show',
      '--property=ActiveState,NRestarts,ExecMainCode,ExecMainStatus',
      unit,
    ]);
    final Map<String, String> values = {
      for (final String line in out.split('\n'))
        if (line.contains('='))
          line.substring(0, line.indexOf('=')):
              line.substring(line.indexOf('=') + 1).trim(),
    };
    return UnitState(
      activeState: values['ActiveState'] ?? 'unknown',
      restarts: int.tryParse(values['NRestarts'] ?? '') ?? 0,
      execMainCode: int.tryParse(values['ExecMainCode'] ?? '') ?? 0,
      execMainStatus: int.tryParse(values['ExecMainStatus'] ?? '') ?? 0,
    );
  }

  @override
  Future<List<String>> tunnelsLoaded() async {
    final String out = await _systemctl(
      ['list-units', '--all', '--plain', '--no-legend', 'npt@*.service'],
    );
    return [
      for (final String line in out.split('\n'))
        for (final String word in line.split(' '))
          if (_tunnelUnit.firstMatch(word) case final match?) match.group(1)!,
    ];
  }
}

final RegExp _tunnelUnit = RegExp(r'^npt@(.+)\.service$');
