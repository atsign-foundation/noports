import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';
import 'saved_config.dart';

/// What `atsc services status` prints, from the saved configuration's text
/// [appliedText] and the last status's text [statusText], either of which
/// may be absent, for the endpoint [settings] describe, or null when they
/// cannot be read. A saved configuration that is not for the endpoint
/// ([SavedConfig.isFor]), or any when [settings] is null, counts as absent.
/// Without the saved configuration it shows the status alone, with no column
/// for what the configuration asks. With [settings] it names the config
/// Atsign, or says the settings file names none, or, when
/// [configAtsignProblem] is given, what is wrong with the one it names.
String describeServices({
  String? appliedText,
  String? statusText,
  required DaemonSettings? settings,
  String? configAtsignProblem,
}) {
  final SavedConfig? decoded =
      appliedText == null ? null : SavedConfig.decode(appliedText);
  final SavedConfig? saved =
      decoded != null && settings != null && decoded.isFor(settings)
          ? decoded
          : null;
  final Object? tree = statusText == null ? null : _decode(statusText);
  final ServicesStatus? status = switch (ServicesStatus.read(tree)) {
    Parsed(:final value) => value,
    Refused() => null,
  };
  final StringBuffer out = StringBuffer();

  final RunningConfig? inForce = status?.running;
  final ({int version, ConfigSource from})? running = saved != null
      ? (version: saved.config.version, from: saved.from)
      : inForce == null
          ? null
          : (version: inForce.version, from: inForce.from);
  if (running == null) {
    out.writeln('Configuration: none yet');
  } else {
    final String from = switch (running.from) {
      ConfigSource.atserver => switch (saved?.configAtsign) {
          final String configAtsign => 'config Atsign $configAtsign',
          null => 'the config Atsign',
        },
      ConfigSource.file => 'a file on the endpoint',
    };
    out.writeln('Configuration: version ${running.version}, from $from');
  }
  if (settings != null) {
    final String none = configAtsignProblem == null
        ? 'none; the settings file names none at $configAtsignSettingsKey'
        : 'none in use; $configAtsignProblem';
    out.writeln('Config Atsign: ${settings.configAtsign ?? none}');
  }
  if (status == null) {
    out.writeln(statusText == null
        ? 'Status: none yet; atsc services apply has not run'
        : 'Status: the last one could not be read');
    return out.toString();
  }
  out.writeln('Last run: ${status.at.toIso8601String()}');
  out.writeln('Reads configuration schemas: ${status.readsSchemas.join(', ')}');
  final DateTime? installedAt = status.packageInstalledAt;
  final String installed = installedAt == null
      ? 'install time not known'
      : 'installed ${installedAt.toIso8601String()}';
  out.writeln('NoPorts: version ${status.packageVersion}, $installed');
  for (final Object? problem in _problems(tree)) {
    out.writeln('Problem: $problem');
  }
  final TurnedDown? turnedDown = status.turnedDown;
  if (turnedDown != null) {
    final int? version = turnedDown.version;
    out.writeln('Turned down${version == null ? '' : ' version $version'}:'
        ' ${turnedDown.reason}');
  }
  final List<TunnelStatus> reported = inForce?.tunnels ?? const [];
  final Map<String, TunnelStatus> tunnels = {
    for (final TunnelStatus t in reported) t.name: t,
  };
  final ServiceStatus? daemon = inForce?.sshnpd;
  final List<(String, bool?, ServiceState?, int?)> rows = [
    if (saved != null || daemon != null)
      (
        'sshnpd',
        saved?.config.sshnpd,
        daemon?.state,
        daemon?.restarts,
      ),
    for (final (String name, bool? on) in saved == null
        ? [for (final TunnelStatus t in reported) (t.name, null)]
        : [for (final TunnelConfig t in saved.config.tunnels) (t.name, t.on)])
      (
        'tunnel $name',
        on,
        tunnels[name]?.state,
        tunnels[name]?.restarts,
      ),
  ];
  if (rows.isEmpty) return out.toString();
  final int width =
      rows.map((r) => r.$1.length).reduce((a, b) => a > b ? a : b);
  for (final (name, on, state, restarts) in rows) {
    out.writeln(
      '${name.padRight(width)}'
      '${on == null ? '' : '  asked ${on ? 'on ' : 'off'}'}'
      '  state ${state?.name ?? 'unknown'}'
      '  restarts ${restarts ?? 0}',
    );
  }
  return out.toString();
}

Object? _decode(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

List<Object?> _problems(Object? tree) => switch (tree) {
      {'problems': final List<Object?> problems} => problems,
      _ => const [],
    };
