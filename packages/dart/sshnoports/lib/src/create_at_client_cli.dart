import 'dart:io' show Platform;

import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_utils/at_utils.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/version.dart';

/// Opens [atsign] from its keyfile, naming [appName] as its app and running
/// with [postQuantum], waits for it to come online, and makes it the manager's
/// current client. Programs that share the keyfile retrofit it one at a
/// time.
///
/// Throws [UnAuthenticatedException] carrying the atServer's reason when it
/// refuses the atSign, whether on this device's first open or on a later
/// one; [SecondaryNotFoundException] when the atDirectory has no atServer for
/// it; and [SecondaryServerConnectivityException] when the client is still
/// offline [onlineBudget] after its first attempt, retrying every three
/// seconds.
Future<AtClient> createAtClientCli({
  required String atsign,
  required String atKeysFilePath,
  String? passPhrase = '',
  required AtServiceFactory atServiceFactory,
  required String storagePath,
  required String namespace,
  required String appName,
  required PostQuantumOptions postQuantum,
  String rootDomain = DefaultArgs.rootDomain,
  Duration onlineBudget = const Duration(seconds: 15),
  ApkamHardware? apkamHardware,
}) async {
  atsign = AtUtils.fixAtSign(atsign);
  final AtClientPreference preference = cliPreference(
    namespace: namespace,
    rootDomain: rootDomain,
    appName: appName,
    postQuantum: postQuantum,
  );

  // NOTE open refuses while a client for the atSign is live in this process
  for (final live in AtClientImpl.liveClientsFor(atsign)) {
    await live.stop();
  }

  final AtClient client;
  try {
    client = await Atsign(atsign).open(
      keys: CliKeys.fileFor(
        atsign,
        path: atKeysFilePath,
        passPhrase: passPhrase,
        // SPIKE: signs for a keyfile whose APKAM key is held in hardware.
        apkamHardware: apkamHardware ?? apkamHardwareFromEnvironment(),
      ),
      preference: preference,
      storage: HiveAtClientStorage(
        atSign: atsign,
        storagePath: storagePath,
        closedByClient: true,
      ),
      serviceFactory: atServiceFactory,
      lookUps: secureSocketLookUps(),
      secondaryAddressFinder: CacheableSecondaryAddressFinder(
        preference.rootDomain,
        preference.rootPort,
      ),
    );
  } on AtOpenRefusedException catch (e) {
    if (e.state.cause == AtConnectionCause.noAtServer) {
      throw _notInAtDirectory(atsign, rootDomain);
    }
    throw UnAuthenticatedException(
      'Unable to authenticate $atsign: ${e.message}',
    );
  }

  await onlineOrThrow(client, atsign, onlineBudget, rootDomain: rootDomain);
  AtClientManager.getInstance().use(client);
  return client;
}

/// The preference a program's client opens with: [postQuantum]'s,
/// [namespace], the atDirectory at [rootDomain], no notifications replayed
/// from before it connects, and [cliParticulars] for [appName].
AtClientPreference cliPreference({
  required String namespace,
  required String rootDomain,
  required String appName,
  required PostQuantumOptions postQuantum,
}) {
  final AtRootDomain parsedRootDomain = AtRootDomain.parse(rootDomain);
  return postQuantum.preference()
    ..namespace = namespace
    ..notificationReplay = const NotificationReplay.connect()
    ..rootDomain = parsedRootDomain.rootDomain
    ..rootPort = parsedRootDomain.rootPort
    ..atClientParticulars = cliParticulars(appName);
}

/// What a program's client tells its atServer about itself: [appName], at
/// this release's version.
AtClientParticulars cliParticulars(String appName) => AtClientParticulars()
  ..appName = appName
  ..appVersion = packageVersion;

/// Waits up to [onlineBudget] for [client] to come online, retrying every
/// three seconds. Stops the client and throws [UnAuthenticatedException]
/// with the atServer's reason when it is refused,
/// [SecondaryNotFoundException] when the atDirectory at [rootDomain] has no
/// atServer for [atsign], or [SecondaryServerConnectivityException] when it
/// is still offline.
Future<void> onlineOrThrow(
  AtClient client,
  String atsign,
  Duration onlineBudget, {
  required String rootDomain,
}) async {
  final state = await client.connection.awaitOnline(
    budget: onlineBudget,
    retryInterval: const Duration(seconds: 3),
  );
  if (state.isOnline) return;

  await client.stop();
  final reason = '${state.cause == null ? '' : ' (${state.cause!.name})'}'
      '${state.error == null ? '' : ': ${state.error}'}';
  if (state.isRefused) {
    throw UnAuthenticatedException(
      'Unable to authenticate $atsign: the atServer refused it$reason',
    );
  }
  if (state.cause == AtConnectionCause.noAtServer) {
    throw _notInAtDirectory(atsign, rootDomain);
  }
  throw SecondaryServerConnectivityException(
    '$atsign could not connect to its atServer within'
    ' ${onlineBudget.inSeconds} seconds: ${state.outcome.name}$reason',
  );
}

SecondaryNotFoundException _notInAtDirectory(
  String atsign,
  String rootDomain,
) =>
    SecondaryNotFoundException(
      '$atsign is not in the atDirectory at $rootDomain: check the atSign,'
      ' and that it has been activated',
    );

/// SPIKE. The environment variable that names where this device's APKAM key
/// is held. `tpm2` is the only value.
const String apkamCustodyEnvironmentVariable = 'NOPORTS_APKAM_CUSTODY';

/// SPIKE. The key store [apkamCustodyEnvironmentVariable] names, or null
/// when it is unset.
///
/// An environment variable so that every command picks it up without each
/// growing an option; a release would make it an option, or read the
/// custody the keyfile already records.
ApkamHardware? apkamHardwareFromEnvironment() {
  final custody = Platform.environment[apkamCustodyEnvironmentVariable];
  if (custody == null || custody.isEmpty) return null;
  if (custody == 'tpm2') return Tpm2ApkamHardware();
  throw ArgumentError.value(
    custody,
    apkamCustodyEnvironmentVariable,
    'the only key store is tpm2',
  );
}
