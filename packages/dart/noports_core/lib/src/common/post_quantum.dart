import 'dart:async';

import 'package:args/args.dart';
import 'package:at_client/at_client.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/noports_exception.dart';
import 'package:noports_core/src/srvd/srvd.dart' show Srvd;

/// The post-quantum settings a NoPorts program runs with: whether it may send
/// with legacy encryption to a peer that has no post-quantum key, and the KEMs
/// it mints and seals to, preferred first.
class PostQuantumOptions {
  /// The flag that lets a program send with legacy encryption.
  static const String allowLegacyEncryptionOption = 'allow-legacy-encryption';

  /// The option naming the KEMs a program mints and seals to.
  static const String kemsOption = 'kems';

  /// The KEMs a program runs with when `--kems` is not given.
  static const List<String> defaultKems = [
    SecretSharingAlgos.mlKem1024,
    SecretSharingAlgos.xWing,
  ];

  /// [defaultKems] as `--kems` spells them.
  static const String defaultKemsValue = 'ml-kem-1024,x-wing';

  /// The KEM every list must hold, so that two programs always share one.
  static const String requiredKem = SecretSharingAlgos.mlKem1024;

  static const Map<String, String> _kemSpellings = {
    'ml-kem-1024': SecretSharingAlgos.mlKem1024,
    'x-wing': SecretSharingAlgos.xWing,
    'xwing': SecretSharingAlgos.xWing,
  };

  /// What `--allow-legacy-encryption` and `--kems` say in a program's usage.
  static const String allowLegacyEncryptionHelp =
      'Also send with the encryption earlier releases use, to a peer that'
      ' has no post-quantum key. Off by default.';

  /// The help text of `--kems`.
  static const String kemsHelp =
      'The KEMs this program mints keys for and seals to, preferred first:'
      ' a comma-separated list of ml-kem-1024 and x-wing (or xwing), which'
      ' must hold ml-kem-1024. Give every program on one Atsign the same'
      ' list.';

  final bool allowLegacyEncryption;

  /// The KEMs, preferred first, as at_client names them.
  final List<String> kems;

  /// Throws an [ArgumentError] when [kems] is not a list [parseKems] accepts.
  PostQuantumOptions({
    this.allowLegacyEncryption = false,
    List<String> kems = defaultKems,
  }) : kems = List.unmodifiable(parseKems(kems.join(',')));

  /// The options [results] parsed with a parser [addTo] added them to.
  ///
  /// Throws an [ArgumentError] when `--kems` is refused.
  factory PostQuantumOptions.fromArgResults(ArgResults results) =>
      PostQuantumOptions(
        allowLegacyEncryption: results[allowLegacyEncryptionOption] as bool,
        kems: parseKems(results[kemsOption] as String),
      );

  /// Adds `--allow-legacy-encryption` and `--kems` to [parser].
  static void addTo(ArgParser parser) {
    parser.addFlag(
      allowLegacyEncryptionOption,
      defaultsTo: false,
      negatable: false,
      help: allowLegacyEncryptionHelp,
    );
    parser.addOption(kemsOption, defaultsTo: defaultKemsValue, help: kemsHelp);
  }

  /// The KEMs [value] names, in its order, as at_client names them.
  ///
  /// Entries are trimmed and compared folded, `xwing` is read as `x-wing`,
  /// empty entries are skipped and a repeated KEM counts once. Throws an
  /// [ArgumentError] naming an entry that is not a KEM this release knows, or
  /// when the list does not hold [requiredKem].
  static List<String> parseKems(String value) {
    final kems = <String>[];
    for (final entry in value.split(',')) {
      final spelt = entry.trim().toLowerCase();
      if (spelt.isEmpty) continue;
      final kem = _kemSpellings[spelt];
      if (kem == null) {
        throw ArgumentError(
          '--$kemsOption: "${entry.trim()}" is not a KEM'
          ' this release knows; it accepts ${_kemSpellings.keys.join(', ')}',
        );
      }
      if (!kems.contains(kem)) kems.add(kem);
    }
    if (!kems.contains(requiredKem)) {
      throw ArgumentError(
        '--$kemsOption "$value": a list must hold'
        ' $requiredKem, which every NoPorts program mints, so that any two'
        ' of them have a KEM in common',
      );
    }
    return kems;
  }

  /// The preference a program's client opens with: posture
  /// [PqPosture.pqActive], allowing legacy encryption only with
  /// [allowLegacyEncryption], minting and sealing to [kems] in their order.
  AtClientPreference preference() => AtClientPreference(
    posture: allowLegacyEncryption
        ? PqPosture.pqActive.copyWith(disallowLegacyEncryption: false)
        : PqPosture.pqActive,
    keyEstablishmentAlgorithms: kems,
    sealsToKeyAlgorithms: kems,
  )..allowLegacyCryptoFallback = allowLegacyEncryption;
}

/// Whether [atClient] may send with legacy encryption to a peer that has no
/// post-quantum key.
bool legacyEncryptionAllowed(AtClient atClient) =>
    CryptoRuntime.mayFallBackToLegacy(atClient.getPreferences());

/// The line a program logs at start naming what [preference] makes its client
/// send: its posture, whether legacy encryption is allowed, and its KEMs.
String postQuantumStartLine(AtClientPreference preference) {
  final PqPosture posture = preference.posture;
  final String name = !posture.configuresPqProviders
      ? 'legacy'
      : posture.writesPqByDefault
      ? 'pqActive'
      : 'pqReady';
  final bool legacy = CryptoRuntime.mayFallBackToLegacy(preference);
  return 'Post-quantum posture $name;'
      ' legacy encryption ${legacy ? 'allowed' : 'not allowed'}'
      ' (--${PostQuantumOptions.allowLegacyEncryptionOption});'
      ' KEMs ${preference.keyEstablishmentAlgorithms.join(',')}'
      ' (--${PostQuantumOptions.kemsOption})';
}

/// The namespaces a client publishes the post-quantum keys its daemons and
/// relays seal their answers to.
const List<String> clientPostQuantumNamespaces = [
  DefaultArgs.namespace,
  Srvd.namespace,
];

/// The namespaces a policy service publishes the post-quantum key its daemons
/// seal their questions to.
const List<String> policyServicePostQuantumNamespaces = [DefaultArgs.namespace];

/// How long a program waits at start for its post-quantum start-up, and then
/// for each key it publishes. Only a test changes it.
@visibleForTesting
Duration postQuantumStartUpLimit = const Duration(seconds: 30);

/// How long a program that cannot complete its post-quantum start-up waits
/// before it gives up, so that a service manager restarting it does not reach
/// its start limit.
const Duration refusedStartDelay = Duration(seconds: 5);

/// What a program waits on before it gives up starting. Only a test changes
/// it.
@visibleForTesting
Future<void> Function(Duration) waitBeforeRefusing = Future.delayed;

/// Completes the post-quantum start-up of [atClient], which is open and
/// online, for the [program] named ("daemon", "relay", "client", "policy
/// service" and so on), and makes sure it publishes a key in each of
/// [publishes]; does nothing for a client whose posture configures no
/// post-quantum providers.
///
/// Logs [postQuantumStartLine] first. Throws an [SshnpException] saying why,
/// [refusedStartDelay] after logging it, when the client still authenticates
/// with a key other than ML-DSA-65, when its start-up has not completed
/// within [postQuantumStartUpLimit], or when a key in [publishes] is not
/// published within that limit.
Future<void> completePostQuantumStartUp(
  AtClient atClient, {
  required String program,
  required Iterable<String> publishes,
}) async {
  final AtClientPreference? preference = atClient.getPreferences();
  if (preference == null || !preference.posture.configuresPqProviders) return;
  final AtSignLogger logger = AtSignLogger(' post-quantum ');
  logger.shout(postQuantumStartLine(preference));

  final SigningAlgoType authenticatesWith = AtClientImpl.signingAlgoOf(
    atClient,
  );
  if (authenticatesWith != SigningAlgoType.mldsa65) {
    await _refuse(
      logger,
      await _notReplaced(atClient, program, authenticatesWith),
    );
  }

  final Duration limit = postQuantumStartUpLimit;
  final Future<void>? startUp = atClient is AtClientImpl
      ? atClient.pqBootstrap?.startupComplete
      : null;
  try {
    await startUp?.timeout(limit);
  } on TimeoutException {
    await _refuse(
      logger,
      'This $program did not start: its post-quantum start-up'
      ' did not complete within ${limit.inSeconds} seconds',
    );
  }

  for (final namespace in publishes) {
    final AtReachabilityResult result = await atClient.ensureReachable(
      namespace,
      timeout: limit,
    );
    if (!result.isReachable) {
      await _refuse(
        logger,
        'This $program did not start: it could not publish its'
        ' post-quantum key at "$namespace" (${result.outcome.name}'
        '${result.error == null ? '' : ': ${result.error}'})',
      );
    }
    if (!result.holdsPrivate) {
      logger.warning(
        'This $program\'s post-quantum key at "$namespace" is'
        ' published, but this enrollment does not yet hold its private'
        ' half, so it cannot open what peers seal there until another'
        ' enrollment of its Atsign conveys it',
      );
    }
  }
}

/// Why [atClient] still authenticates with [held]: that it could not write
/// its keyfile, when writing it back unchanged fails, else that its
/// enrollment was not replaced.
Future<String> _notReplaced(
  AtClient atClient,
  String program,
  SigningAlgoType held,
) async {
  final AtKeysIo? keys = atClient.atKeysIo;
  final String atSign = atClient.getCurrentAtSign()!;
  final String prefix = 'This $program did not start:';
  if (keys is WrittenAtKeysIo) {
    try {
      await keys.update(atSign.toAtsign(), (_) => true);
    } catch (e) {
      return '$prefix it could not write its keyfile'
          ' ${keys.describeSource(atSign)}, so its enrollment was not replaced'
          ' by one with an ML-DSA-65 key and it still authenticates with'
          ' ${held.name}: $e';
    }
  }
  return '$prefix its enrollment was not replaced by one with an ML-DSA-65'
      ' key, so it still authenticates with ${held.name}; the warning above'
      ' says why';
}

Future<Never> _refuse(AtSignLogger logger, String message) async {
  logger.shout(message);
  await waitBeforeRefusing(refusedStartDelay);
  throw SshnpException(message);
}
