import 'dart:io';

import 'package:yaml/yaml.dart';

import 'daemon_processes.dart';

class ServiceExitInfo {
  final int exitCode;
  final String result;
  final String activeState;
  final String subState;

  ServiceExitInfo({
    this.exitCode = -1,
    this.result = 'unknown',
    this.activeState = 'unknown',
    this.subState = 'unknown',
  });

  bool get hasFailed => exitCode > 0 || activeState == 'failed';
}

/// Abstract class defining platform-specific operations
abstract class PlatformUtils {
  /// current instance
  static PlatformUtils? _instance;

  /// Factory to get the correct instance based on the current OS
  static PlatformUtils get instance {
    if (_instance == null) {
      if (Platform.isWindows) {
        _instance = WindowsUtils();
      } else if (Platform.isLinux) {
        _instance = LinuxUtils();
      } else if (Platform.isMacOS) {
        _instance = MacOSUtils();
      } else {
        // Default fallback (Unix-like)
        _instance = LinuxUtils();
      }
    }
    return _instance!;
  }

  /// Platform name for display
  String get name;

  /// User Home Directory
  String get homeDirectory;

  /// Check if a command is available (e.g. 'curl', 'ssh')
  Future<bool> isCommandAvailable(String command);

  /// Whether another process runs the daemon [daemonName], as
  /// `daemonName ...` or `atsc daemonName ...`, other than a `--doctor` run;
  /// a run from source, such as `dart run bin/atsc.dart sshnpd`, is not
  /// counted.
  Future<bool> isDaemonRunning(String daemonName);

  /// Get list of potential config file paths
  List<String> getPotentialConfigPaths();

  /// Check if the service is installed/registered
  Future<bool> isServiceInstalled(String serviceName);

  /// Check if the service is active/running (different from process check)
  Future<bool> isServiceRunning(String serviceName);

  /// Get recent logs for the service
  Future<String> getServiceLogs(String serviceName, {int lines = 50});

  /// Get the system architecture (e.g. x64, arm64)
  Future<String> getArchitecture();

  Future<String> getAtKeys(String content);

  /// Get structured exit info for the service (exit code, result, states).
  /// Returns defaults if not applicable on this platform.
  Future<ServiceExitInfo> getServiceExitInfo(String serviceName);
}

/// The atsigns named in a config, whatever its shape. [content] that
/// parses as sshnpd.yaml is read exactly, through the parsed keys: that
/// takes every quoting style, an atsign written without its `@`
/// (`atsign: alice`, which the daemon accepts), and keeps template
/// comments and the keys path (`@x_key.atKeys`) out of the answer. A
/// macOS LaunchAgent plist or a systemd unit does not parse as that map,
/// and falls back to pulling `@` tokens from the text.
String extractAtsigns(String content) {
  final found = <String>{};
  void add(Object? v) {
    if (v is! String) return;
    final t = v.trim();
    if (t.isEmpty) return;
    found.add(t.startsWith('@') ? t : '@$t');
  }

  var parsedAsMap = false;
  try {
    final doc = loadYaml(content);
    if (doc is YamlMap) {
      parsedAsMap = true;
      final atsign = doc['atsign'];
      // Nested, as sshnpd.yaml nests it, or flat.
      add(atsign is YamlMap ? atsign['atsign'] : atsign);
      final access = doc['access'];
      if (access is YamlMap) {
        final managers = access['managers'];
        if (managers is YamlList) managers.forEach(add);
        if (managers is String) managers.split(',').forEach(add);
        // The daemon's key is access/policy; policy-manager is only the
        // command-line flag's name.
        add(access['policy']);
      }
    }
  } catch (_) {
    // Not YAML: a plist or a unit file. The tokens below cover those.
  }
  // The token scan is only for content that is not a config map (a plist,
  // a unit file). A parsed map with nothing filled in — the untouched
  // template — stays empty: scanning it would return its comments'
  // example atsigns and the keys path as if they were configured.
  if (!parsedAsMap) {
    final token = RegExp(r"""@[^\s"'<>,]+""");
    found.addAll(token.allMatches(content).map((m) => m.group(0)!));
  }
  return found.join(', ');
}

/// MacOS Implementation
class MacOSUtils implements PlatformUtils {
  /// Creates the macOS utilities; [listProcesses] lists the running
  /// processes, by default from `ps`.
  MacOSUtils({Future<List<ListedProcess>> Function()? listProcesses})
    : _listProcesses = listProcesses ?? _listFromPs;

  final Future<List<ListedProcess>> Function() _listProcesses;

  static Future<List<ListedProcess>> _listFromPs() async {
    final names = await Process.run(
      macOSCommandNameListing.first,
      macOSCommandNameListing.sublist(1),
    );
    final arguments = await Process.run(
      macOSArgumentsListing.first,
      macOSArgumentsListing.sublist(1),
    );
    return parsePsListing(names.stdout.toString(), arguments.stdout.toString());
  }

  @override
  String get name => 'MacOS';

  @override
  String get homeDirectory => Platform.environment['HOME'] ?? '/';

  @override
  Future<bool> isCommandAvailable(String command) async {
    final result = await Process.run('which', [command]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> isDaemonRunning(String daemonName) async {
    return isDaemonListed(
      await _listProcesses(),
      daemonName,
      selfPid: pid,
      windows: false,
    );
  }

  @override
  List<String> getPotentialConfigPaths() {
    return [
      // Where universal.sh and the NoPorts Configuration app put the
      // config the LaunchAgent's --config flag names.
      '$homeDirectory/Library/Application Support/NoPorts/sshnpd.yaml',
      '$homeDirectory/Library/LaunchAgents/com.atsign.sshnpd.plist',
    ];
  }

  @override
  Future<bool> isServiceInstalled(String serviceName) async {
    // launchctl list | grep serviceName
    final result = await Process.run('launchctl', ['list']);
    return result.stdout.toString().contains(serviceName);
  }

  @override
  Future<bool> isServiceRunning(String serviceName) async {
    // On macOS, launchctl list shows status. If it appears in list, it is loaded.
    // We can check if it has a PID.
    final result = await Process.run('launchctl', ['list']);
    final lines = result.stdout.toString().split('\n');
    for (var line in lines) {
      if (line.contains(serviceName)) {
        // Format: PID Status Label
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.isNotEmpty && parts[0] != '-') {
          // PID is present
          return true;
        }
      }
    }
    return false;
  }

  /// The `log show` predicate for the entries of [serviceName], which runs as
  /// atsc, or under its own name in releases before atsc.
  ///
  /// The log does not record arguments, so it also matches the other programs
  /// that atsc runs.
  static String logPredicate(String serviceName) =>
      'process == "atsc" OR process CONTAINS "$serviceName"';

  @override
  Future<String> getServiceLogs(String serviceName, {int lines = 50}) async {
    try {
      final result = await Process.run('log', [
        'show',
        '--predicate',
        logPredicate(serviceName),
        '--last',
        '10m',
        '--style',
        'syslog',
      ]);
      if (result.exitCode != 0) {
        return 'Error fetching logs: ${result.stderr}';
      }
      return result.stdout.toString();
    } catch (e) {
      return 'Error running log command: $e';
    }
  }

  @override
  Future<String> getArchitecture() async {
    final result = await Process.run('uname', ['-m']);
    String arch = result.stdout.toString().trim();
    if (arch == 'x86_64') return 'x64';
    if (arch == 'arm64') return 'arm64';
    return arch;
  }

  @override
  Future<String> getAtKeys(String content) async => extractAtsigns(content);

  @override
  Future<ServiceExitInfo> getServiceExitInfo(String serviceName) async {
    try {
      final listResult = await Process.run('launchctl', ['list']);
      final lines = listResult.stdout.toString().split('\n');
      String? actualLabel;

      for (var line in lines) {
        if (line.contains(serviceName)) {
          final parts = line.trim().split(RegExp(r'\s+'));
          if (parts.length >= 3) {
            actualLabel = parts[2];
            break;
          }
        }
      }

      if (actualLabel == null) return ServiceExitInfo();

      final result = await Process.run('launchctl', ['list', actualLabel]);
      final output = result.stdout.toString();

      final exitMatch = RegExp(
        r'"LastExitStatus"\s*=\s*(\d+);',
      ).firstMatch(output);
      int exitCode = -1;
      if (exitMatch != null) {
        exitCode = int.tryParse(exitMatch.group(1)!) ?? -1;
        if (exitCode > 255) {
          exitCode = exitCode >> 8;
        }
      }

      final pidMatch = RegExp(r'"PID"\s*=\s*(\d+);').firstMatch(output);
      String activeState = 'unknown';
      if (pidMatch != null) {
        activeState = 'active';
      } else if (exitCode > 0) {
        activeState = 'failed';
      } else {
        activeState = 'inactive';
      }

      return ServiceExitInfo(
        exitCode: exitCode,
        result: exitCode == 0 ? 'success' : 'failed',
        activeState: activeState,
        subState: 'unknown',
      );
    } catch (_) {
      return ServiceExitInfo();
    }
  }
}

/// Linux Implementation (Very similar to MacOS)
class LinuxUtils implements PlatformUtils {
  /// Creates the Linux utilities; [listProcesses] lists the running
  /// processes, by default from `/proc`.
  LinuxUtils({Future<List<ListedProcess>> Function()? listProcesses})
    : _listProcesses = listProcesses ?? _listFromProc;

  final Future<List<ListedProcess>> Function() _listProcesses;

  static Future<List<ListedProcess>> _listFromProc() =>
      listProcDirectory(Directory(linuxProcDirectory));

  @override
  String get name => 'Linux';

  @override
  String get homeDirectory => Platform.environment['HOME'] ?? '/';

  @override
  Future<bool> isCommandAvailable(String command) async {
    final result = await Process.run('which', [command]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> isDaemonRunning(String daemonName) async {
    return isDaemonListed(
      await _listProcesses(),
      daemonName,
      selfPid: pid,
      windows: false,
    );
  }

  @override
  List<String> getPotentialConfigPaths() {
    return [
      // Where the deb and rpm packages, and universal.sh, put the config.
      '/etc/noports/sshnpd.yaml',
      '/etc/systemd/system/sshnpd.service.d/override.conf',
    ];
  }

  @override
  Future<bool> isServiceInstalled(String serviceName) async {
    // systemctl list-unit-files | grep serviceName
    final result = await Process.run('systemctl', [
      'list-unit-files',
      '$serviceName.service',
    ]);
    return result.stdout.toString().contains('$serviceName.service');
  }

  @override
  Future<bool> isServiceRunning(String serviceName) async {
    // systemctl is-active serviceName
    final result = await Process.run('systemctl', ['is-active', serviceName]);
    return result.stdout.toString().trim() == 'active';
  }

  @override
  Future<String> getServiceLogs(String serviceName, {int lines = 50}) async {
    // journalctl -u serviceName -n lines --no-pager
    try {
      final result = await Process.run('journalctl', [
        '-u',
        '$serviceName.service',
        '-n',
        '$lines',
        '--no-pager',
      ]);
      if (result.exitCode != 0) {
        return 'Error fetching logs: ${result.stderr}';
      }
      return result.stdout.toString();
    } catch (e) {
      return 'Error running journalctl: $e';
    }
  }

  @override
  Future<String> getArchitecture() async {
    final result = await Process.run('uname', ['-m']);
    String arch = result.stdout.toString().trim();
    if (arch == 'x86_64') return 'x64';
    if (arch == 'aarch64' || arch == 'arm64') return 'arm64';
    if (arch.startsWith('arm')) return 'arm';
    return arch;
  }

  @override
  Future<String> getAtKeys(String content) async => extractAtsigns(content);

  @override
  Future<ServiceExitInfo> getServiceExitInfo(String serviceName) async {
    try {
      final result = await Process.run('systemctl', [
        'show',
        '$serviceName.service',
        '--property=ExecMainStatus,Result,ActiveState,SubState',
      ]);
      final props = <String, String>{};
      for (final line in result.stdout.toString().trim().split('\n')) {
        final idx = line.indexOf('=');
        if (idx > 0) {
          props[line.substring(0, idx)] = line.substring(idx + 1);
        }
      }
      return ServiceExitInfo(
        exitCode: int.tryParse(props['ExecMainStatus'] ?? '') ?? -1,
        result: props['Result'] ?? 'unknown',
        activeState: props['ActiveState'] ?? 'unknown',
        subState: props['SubState'] ?? 'unknown',
      );
    } catch (_) {
      return ServiceExitInfo();
    }
  }
}

/// Windows Implementation
class WindowsUtils implements PlatformUtils {
  /// Creates the Windows utilities; [listProcesses] lists the running
  /// processes, by default from PowerShell's `Win32_Process`.
  WindowsUtils({Future<List<ListedProcess>> Function()? listProcesses})
    : _listProcesses = listProcesses ?? _listFromPowerShell;

  final Future<List<ListedProcess>> Function() _listProcesses;

  static Future<List<ListedProcess>> _listFromPowerShell() async {
    final result = await Process.run(
      windowsProcessListing.first,
      windowsProcessListing.sublist(1),
    );
    return parseWin32ProcessListing(result.stdout.toString());
  }

  @override
  String get name => 'Windows';

  @override
  String get homeDirectory => Platform.environment['USERPROFILE'] ?? 'C:\\';

  @override
  Future<bool> isCommandAvailable(String command) async {
    // 'where' is the windows equivalent of 'which'
    final result = await Process.run('where', [command]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> isDaemonRunning(String daemonName) async {
    return isDaemonListed(
      await _listProcesses(),
      daemonName,
      selfPid: pid,
      windows: true,
    );
  }

  @override
  List<String> getPotentialConfigPaths() {
    return [r'C:\ProgramData\NoPorts\sshnpd.yaml'];
  }

  @override
  Future<bool> isServiceInstalled(String serviceName) async {
    final result = await Process.run('sc', ['query', serviceName]);
    return result.exitCode == 0;
  }

  @override
  Future<bool> isServiceRunning(String serviceName) async {
    final result = await Process.run('sc', ['query', serviceName]);
    return result.stdout.toString().contains('RUNNING');
  }

  @override
  Future<String> getServiceLogs(String serviceName, {int lines = 50}) async {
    try {
      // Use PowerShell Get-WinEvent to query the Application event log
      // filtered by ProviderName (source) matching sshnpd
      final result = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        'Get-WinEvent -FilterHashtable @{LogName=\'Application\'; ProviderName=\'$serviceName\'} -MaxEvents $lines | Format-List TimeCreated, Id, LevelDisplayName, Message',
      ]);

      if (result.exitCode != 0) {
        final stderr = result.stderr.toString();
        if (stderr.contains('No events were found')) {
          return 'No event log entries found for source "$serviceName"';
        }
        return 'Error fetching logs: $stderr';
      }

      final output = result.stdout.toString().trim();
      if (output.isEmpty) {
        return 'No event log entries found for source "$serviceName"';
      }
      return output;
    } catch (e) {
      return 'Error reading Windows Event Log: $e';
    }
  }

  @override
  Future<String> getArchitecture() async {
    String arch = Platform.environment['PROCESSOR_ARCHITECTURE'] ?? 'unknown';
    if (arch == 'AMD64') return 'x64';
    if (arch == 'ARM64') return 'arm64';
    return arch;
  }

  @override
  Future<String> getAtKeys(String content) async => extractAtsigns(content);

  @override
  Future<ServiceExitInfo> getServiceExitInfo(String serviceName) async {
    try {
      final result = await Process.run('sc', ['query', serviceName]);
      final output = result.stdout.toString();

      int exitCode = -1;

      final win32Match = RegExp(
        r'WIN32_EXIT_CODE\s*:\s*(\d+)',
      ).firstMatch(output);
      final serviceMatch = RegExp(
        r'SERVICE_EXIT_CODE\s*:\s*(\d+)',
      ).firstMatch(output);

      if (win32Match != null) {
        exitCode = int.tryParse(win32Match.group(1)!) ?? -1;
      }
      if (exitCode == 1066 && serviceMatch != null) {
        exitCode = int.tryParse(serviceMatch.group(1)!) ?? exitCode;
      }

      final stateMatch = RegExp(r'STATE\s*:\s*\d+\s+(\w+)').firstMatch(output);
      String activeState = 'unknown';
      if (stateMatch != null) {
        activeState = stateMatch.group(1)!.toLowerCase();
      }

      bool hasFailed = exitCode > 0;
      return ServiceExitInfo(
        exitCode: exitCode,
        result: hasFailed ? 'failed' : 'success',
        activeState: activeState,
        subState: 'unknown',
      );
    } catch (_) {
      return ServiceExitInfo();
    }
  }
}
