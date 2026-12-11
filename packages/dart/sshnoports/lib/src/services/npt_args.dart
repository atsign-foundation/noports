import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';

/// The npt arguments that open [tunnel] for the endpoint [settings] describe.
///
/// The keys passphrase is not among them: it reaches npt only where the
/// tunnel is launched, so nothing recorded from these arguments holds it.
///
/// Every option is one `--name=value` argument, so no value is read as an
/// option.
List<String> nptArgs(TunnelConfig tunnel, DaemonSettings settings) => [
      '--from=${settings.atsign}',
      '--to=${tunnel.to}',
      '--device=${tunnel.device}',
      '--remote-host=${tunnel.remoteHost}',
      '--remote-port=${tunnel.remotePort}',
      '--local-port=${tunnel.localPort}',
      '--local-host=127.0.0.1',
      '--srvd=${tunnel.relays.join(',')}',
      '--timeout=0',
      '--key-file=${settings.keysFile}',
      '--root-server=${settings.rootServer}',
      '--kems=${settings.kems.join(',')}',
      settings.allowLegacyEncryption
          ? '--allow-legacy-encryption'
          : '--no-allow-legacy-encryption',
    ];
