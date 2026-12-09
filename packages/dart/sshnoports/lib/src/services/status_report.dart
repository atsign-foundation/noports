import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'saved_config.dart';

/// What `atsc services status` prints, from the saved configuration's text
/// [appliedText] and the last status's text [statusText], either of which
/// may be absent.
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

  if (saved == null) {
    out.writeln('Configuration: none yet');
  } else {
    final String from = switch (saved.from) {
      ConfigSource.atserver => "the endpoint's atServer",
      ConfigSource.file => 'a file on the endpoint',
    };
    out.writeln('Configuration: version ${saved.config.version}, from $from');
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
  if (saved == null) return out.toString();

  final Map<String, TunnelStatus> tunnels = {
    for (final TunnelStatus t in status.tunnels) t.name: t,
  };
  final List<(String, bool, ServiceState?, int?, LastExit?)> rows = [
    (
      'sshnpd',
      saved.config.sshnpd,
      status.sshnpd?.state,
      status.sshnpd?.restarts,
      status.sshnpd?.lastExit,
    ),
    for (final TunnelConfig t in saved.config.tunnels)
      (
        'tunnel ${t.name}',
        t.on,
        tunnels[t.name]?.state,
        tunnels[t.name]?.restarts,
        tunnels[t.name]?.lastExit,
      ),
  ];
  final int width =
      rows.map((r) => r.$1.length).reduce((a, b) => a > b ? a : b);
  for (final (name, on, state, restarts, lastExit) in rows) {
    final String exit =
        lastExit == null ? 'none' : '${lastExit.how.name} ${lastExit.status}';
    out.writeln(
      '${name.padRight(width)}  asked ${on ? 'on ' : 'off'}'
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
