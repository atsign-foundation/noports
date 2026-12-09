import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'saved_config.dart';

/// What `atsc services status` prints, from the saved configuration's text
/// [appliedText] and the last status's text [statusText], either of which
/// may be absent. Without the saved configuration it shows the status alone,
/// with no column for what the configuration asks.
String describeServices({String? appliedText, String? statusText}) {
  final SavedConfig? saved =
      appliedText == null ? null : SavedConfig.decode(appliedText);
  final ServicesStatus? status = switch (statusText) {
    null => null,
    final text => switch (ServicesStatus.parse(text)) {
        Parsed(:final value) => value,
        Refused() => null,
      },
  };
  final StringBuffer out = StringBuffer();

  final RunningConfig? running = saved == null
      ? status?.running
      : RunningConfig(version: saved.config.version, from: saved.from);
  if (running == null) {
    out.writeln('Configuration: none yet');
  } else {
    final String from = switch (running.from) {
      ConfigSource.atserver => "the endpoint's atServer",
      ConfigSource.file => 'a file on the endpoint',
    };
    out.writeln('Configuration: version ${running.version}, from $from');
  }
  if (status == null) {
    out.writeln(statusText == null
        ? 'Status: none yet; atsc services apply has not run'
        : 'Status: the last one could not be read');
    return out.toString();
  }
  out.writeln('Last run: ${status.at.toIso8601String()}');
  for (final Object? problem in _problems(statusText!)) {
    out.writeln('Problem: $problem');
  }
  final TurnedDown? turnedDown = status.turnedDown;
  if (turnedDown != null) {
    final int? version = turnedDown.version;
    out.writeln('Turned down${version == null ? '' : ' version $version'}:'
        ' ${turnedDown.reason}');
  }
  final Map<String, TunnelStatus> tunnels = {
    for (final TunnelStatus t in status.tunnels) t.name: t,
  };
  final List<(String, bool?, ServiceState?, int?, LastExit?)> rows = [
    if (saved != null || status.sshnpd != null)
      (
        'sshnpd',
        saved?.config.sshnpd,
        status.sshnpd?.state,
        status.sshnpd?.restarts,
        status.sshnpd?.lastExit,
      ),
    for (final (String name, bool? on) in saved == null
        ? [for (final TunnelStatus t in status.tunnels) (t.name, null)]
        : [for (final TunnelConfig t in saved.config.tunnels) (t.name, t.on)])
      (
        'tunnel $name',
        on,
        tunnels[name]?.state,
        tunnels[name]?.restarts,
        tunnels[name]?.lastExit,
      ),
  ];
  if (rows.isEmpty) return out.toString();
  final int width =
      rows.map((r) => r.$1.length).reduce((a, b) => a > b ? a : b);
  for (final (name, on, state, restarts, lastExit) in rows) {
    final String exit =
        lastExit == null ? 'none' : '${lastExit.how.name} ${lastExit.status}';
    out.writeln(
      '${name.padRight(width)}'
      '${on == null ? '' : '  asked ${on ? 'on ' : 'off'}'}'
      '  state ${state?.name ?? 'unknown'}'
      '  restarts ${restarts ?? 0}'
      '  last exit $exit',
    );
  }
  return out.toString();
}

List<Object?> _problems(String statusText) => switch (jsonDecode(statusText)) {
      {'problems': final List<Object?> problems} => problems,
      _ => const [],
    };
