import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';
import 'npt_args.dart';
import 'saved_config.dart';

/// The npt arguments of the tunnel [name] in the saved configuration
/// [appliedText], for the endpoint [settings] describe.
///
/// Throws [SettingsException] when there is no saved configuration that
/// [decodeSavedConfig] reads for these settings, it lists no such tunnel, or
/// the tunnel is switched off.
List<String> tunnelNptArgs({
  required String? appliedText,
  required DaemonSettings settings,
  required String name,
}) {
  final ServicesConfig? saved = decodeSavedConfig(appliedText, settings);
  if (saved == null) {
    throw const SettingsException(
      "The saved configuration is missing, not valid, another device's or from"
      ' another config Atsign: atsc services apply starts this tunnel only once'
      ' the config Atsign has shared a configuration that lists it',
    );
  }
  final TunnelConfig? tunnel =
      saved.tunnels.where((t) => t.name == name).firstOrNull;
  if (tunnel == null) {
    throw SettingsException(
      'Configuration version ${saved.version} lists no tunnel "$name"',
    );
  }
  if (!tunnel.on) {
    throw SettingsException(
      'Configuration version ${saved.version} has the tunnel "$name"'
      ' switched off',
    );
  }
  return nptArgs(tunnel, settings);
}
