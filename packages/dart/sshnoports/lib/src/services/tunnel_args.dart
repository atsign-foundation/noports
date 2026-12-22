import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';
import 'npt_args.dart';
import 'saved_config.dart';

/// A tunnel cannot be run.
final class TunnelException implements Exception {
  /// Why.
  final String message;

  /// Creates the exception.
  const TunnelException(this.message);

  @override
  String toString() => message;
}

/// The npt arguments of the tunnel [name] in the saved configuration
/// [appliedText], for the endpoint [settings] describe.
///
/// Throws [TunnelException] when there is no saved configuration, it is not
/// for this endpoint ([SavedConfig.isFor]), it lists no such tunnel, or the
/// tunnel is switched off.
List<String> tunnelNptArgs({
  required String? appliedText,
  required DaemonSettings settings,
  required String name,
}) {
  final SavedConfig? saved =
      appliedText == null ? null : SavedConfig.decode(appliedText);
  if (saved == null) {
    throw const TunnelException(
      'There is no saved configuration: run atsc services apply first',
    );
  }
  if (!saved.isFor(settings)) {
    throw const TunnelException(
      "The saved configuration is another device's, is from another config"
      ' Atsign, or names no device: atsc services apply starts this tunnel only'
      ' once the config Atsign has shared a configuration that lists it',
    );
  }
  final TunnelConfig? tunnel =
      saved.config.tunnels.where((t) => t.name == name).firstOrNull;
  if (tunnel == null) {
    throw TunnelException(
      'Configuration version ${saved.config.version} lists no tunnel "$name"',
    );
  }
  if (!tunnel.on) {
    throw TunnelException(
      'Configuration version ${saved.config.version} has the tunnel "$name"'
      ' switched off',
    );
  }
  return nptArgs(tunnel, settings);
}
