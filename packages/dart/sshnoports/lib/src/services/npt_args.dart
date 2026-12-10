import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';

/// The npt arguments that open [tunnel] for the endpoint [settings] describe.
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
      if (settings.passPhrase != null)
        '$_passPhraseOption${settings.passPhrase}',
    ];

const String _passPhraseOption = '--passPhrase=';

/// The arguments [args] as `npt@<name>.args` keeps them: without the keys
/// passphrase, so that a new passphrase alone does not restart a tunnel.
List<String> recordedNptArgs(List<String> args) => [
      for (final String arg in args)
        if (!arg.startsWith(_passPhraseOption)) arg,
    ];
