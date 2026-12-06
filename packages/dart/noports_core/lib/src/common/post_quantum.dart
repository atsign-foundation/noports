import 'dart:async';

import 'package:args/args.dart';
import 'package:at_client/at_client.dart';
// ignore: implementation_imports
import 'package:at_client/src/crypto/sealing_scheme_mismatch.dart'
    show SealingSchemeMismatchException;
import 'package:meta/meta.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/noports_exception.dart';
import 'package:noports_core/src/common/validation_utils.dart'
    show reservedDeviceNameRule, sameAtsign;
import 'package:noports_core/src/sshnp/models/sshnp_result.dart'
    show SshnpError;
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
      ' has no post-quantum key. What this program writes that no request'
      ' asked for (a daemon\'s device info and username, a policy service\'s'
      ' records and events config) is then always written that way. Off by'
      ' default.';

  /// What `--[no-]allow-legacy-encryption` says in a client's usage.
  static const String clientAllowLegacyEncryptionHelp =
      'Also send with the encryption earlier releases use, to a peer that'
      ' has no post-quantum key, saying so for each such peer. On by default;'
      ' --no-allow-legacy-encryption refuses such sends.';

  /// The help text of `--kems`.
  static const String kemsHelp =
      'The KEMs this program mints keys for and seals to, preferred first:'
      ' a comma-separated list of ml-kem-1024 and x-wing (or xwing), which'
      ' must hold ml-kem-1024. Give every program on one Atsign the same'
      ' list.';

  final bool allowLegacyEncryption;

  /// The KEMs, preferred first, as at_client names them.
  final List<String> kems;

  /// Takes [kems] as given: a list [parseKems] has read, or [defaultKems].
  PostQuantumOptions({
    this.allowLegacyEncryption = false,
    List<String> kems = defaultKems,
  }) : kems = List.unmodifiable(kems);

  /// The options [results] parsed with a parser [addTo] added them to.
  ///
  /// Throws an [ArgumentError] when `--kems` is refused.
  factory PostQuantumOptions.fromArgResults(ArgResults results) =>
      PostQuantumOptions(
        allowLegacyEncryption: results[allowLegacyEncryptionOption] as bool,
        kems: parseKems(results[kemsOption] as String),
      );

  /// Adds `--allow-legacy-encryption` and `--kems` to [parser]; for a
  /// [client] (sshnp, npt), legacy encryption is allowed unless
  /// `--no-allow-legacy-encryption` is given.
  static void addTo(ArgParser parser, {bool client = false}) {
    parser.addFlag(
      allowLegacyEncryptionOption,
      defaultsTo: client,
      negatable: client,
      help: client
          ? clientAllowLegacyEncryptionHelp
          : allowLegacyEncryptionHelp,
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
/// send: its posture, whether legacy encryption is allowed, and its KEMs; a
/// [client] names the option as it takes it, negatable.
String postQuantumStartLine(
  AtClientPreference preference, {
  bool client = false,
}) {
  final PqPosture posture = preference.posture;
  final String name = !posture.configuresPqProviders
      ? 'legacy'
      : posture.writesPqByDefault
      ? 'pqActive'
      : 'pqReady';
  final bool legacy = CryptoRuntime.mayFallBackToLegacy(preference);
  return 'Post-quantum posture $name;'
      ' legacy encryption ${legacy ? 'allowed' : 'not allowed'}'
      ' (--${client ? '[no-]' : ''}'
      '${PostQuantumOptions.allowLegacyEncryptionOption});'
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
/// Logs [postQuantumStartLine] first, and at SHOUT, which every program shows
/// without `-v`, a warning for each key in [publishes] whose private half the
/// client does not hold. Throws an [SshnpException] saying why,
/// [refusedStartDelay] after logging it, when the client still authenticates
/// with a key other than ML-DSA-65, when its start-up has not completed
/// within [postQuantumStartUpLimit], or when a key in [publishes] is not
/// published within that limit, asking again within it while another client
/// of the Atsign holds that key's mint lock.
Future<void> completePostQuantumStartUp(
  AtClient atClient, {
  required String program,
  required Iterable<String> publishes,
}) async {
  final bool client = program == 'client';
  if (client) _legacyPeersSaid[atClient] = <String>{};
  final AtClientPreference preference = atClient.getPreferences()!;
  if (!preference.posture.configuresPqProviders) return;
  final AtSignLogger logger = AtSignLogger(' post-quantum ');
  logger.shout(postQuantumStartLine(preference, client: client));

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
    final AtReachabilityResult result = await ensureReachableWithin(
      atClient,
      namespace,
      limit,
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
      (_privatesNotHeld[atClient] ??= {}).add(namespace);
      final String atSign = atClient.getCurrentAtSign()!;
      logger.shout(
        '$atSign publishes a post-quantum key at "$namespace" whose private'
        ' half this $program\'s keyfile does not hold, so this $program'
        ' cannot open what peers seal there until a program on a keyfile of'
        ' $atSign that holds the key has run; running "at_activate conveyor"'
        ' on such a keyfile is one way; see the v6 upgrade guide',
      );
    }
  }
}

final Expando<Set<String>> _privatesNotHeld = Expando();

/// The namespaces whose key [completePostQuantumStartUp] warned [atClient]'s
/// keyfile does not hold the private half of.
Set<String> privatesNotHeldAtStart(AtClient atClient) =>
    _privatesNotHeld[atClient] ?? const {};

/// How long a program waits before it asks again to publish a key whose mint
/// lock another client of its Atsign holds.
const Duration _mintLockRetryDelay = Duration(seconds: 1);

/// [atClient]'s [AtClient.ensureReachable] for [namespace] within [limit],
/// asked again [_mintLockRetryDelay] apart while another client of the Atsign
/// holds the mint lock there and has published nothing yet.
@visibleForTesting
Future<AtReachabilityResult> ensureReachableWithin(
  AtClient atClient,
  String namespace,
  Duration limit,
) async {
  final Stopwatch elapsed = Stopwatch()..start();
  while (true) {
    final Duration left = limit - elapsed.elapsed;
    final AtReachabilityResult result = await atClient.ensureReachable(
      namespace,
      timeout: left.isNegative ? Duration.zero : left,
    );
    if (!_mintLockHeld(result) ||
        elapsed.elapsed + _mintLockRetryDelay >= limit) {
      return result;
    }
    await Future.delayed(_mintLockRetryDelay);
  }
}

/// Whether [result] failed because another client of the Atsign holds the
/// mint lock and has published nothing yet, which its publish heals.
bool _mintLockHeld(AtReachabilityResult result) =>
    // NOTE: at_client 4.2 tells this case apart only by its message.
    result.outcome == AtReachability.failed &&
    result.error is StateError &&
    '${result.error}'.contains('holds the mint lock');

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
  throw StartRefusedException(message);
}

/// The namespace of the post-quantum key a daemon for [device] publishes,
/// which every client send to that daemon is sealed to.
String deviceKeyNamespace(String device) => '$device.${DefaultArgs.namespace}';

/// The metadata of a client's send to a daemon device, living [ttl]
/// milliseconds when given: not namespace-aware, so at_client sends it under
/// the key's own `<device>.sshnp` name whatever the client's preference
/// namespace is.
Metadata deviceSendMetadata({int? ttl}) => Metadata()
  ..namespaceAware = false
  ..ttl = ttl;

/// What a user is told when [failure] stopped a send from [atClient] to
/// [peer] ("device "pump" on @d", "relay @r"), or null when [failure] is not
/// one about [peer]'s post-quantum keys.
String? postQuantumRefusal(
  AtClient atClient,
  Object? failure, {
  required String peer,
}) => switch (failure) {
  NamespaceKeyUnavailableException() =>
    '$peer has no post-quantum key, so nothing was sent to it;'
        ' ${_legacyAdvice(atClient)}',
  SealingSchemeMismatchException() =>
    '$peer offers no post-quantum key under a KEM in'
        ' --${PostQuantumOptions.kemsOption}'
        ' ${atClient.getPreferences()?.sealsToKeyAlgorithms.join(',')},'
        ' so nothing was sent to it; give every program a'
        ' --${PostQuantumOptions.kemsOption} list they share',
  _ => null,
};

/// How a client seals a send to [device] on [daemonAtSign]: to that daemon's
/// key at [deviceKeyNamespace] and nowhere else, as [sendRouting] says.
Future<({String? sealToNamespace, String? cryptoProviderId})>
daemonSendRouting(
  AtClient atClient, {
  required String daemonAtSign,
  required String device,
}) => sendRouting(
  atClient,
  to: daemonAtSign,
  namespace: deviceKeyNamespace(device),
  peer: 'Device "$device" on $daemonAtSign',
);

/// How a client seals a send to [relayAtSign] in relay namespace
/// [relayNamespace]: to that relay's key there and nowhere else, as
/// [sendRouting] says.
Future<({String? sealToNamespace, String? cryptoProviderId})>
relaySendRouting(
  AtClient atClient, {
  required String relayAtSign,
  required String relayNamespace,
}) => sendRouting(
  atClient,
  to: relayAtSign,
  namespace: relayNamespace,
  peer: relayPeer(relayAtSign),
);

/// How a user is told which relay a send was for.
String relayPeer(String relayAtSign) => 'Relay $relayAtSign';

/// How a client seals a send to [to]: to its key at [namespace] and nowhere
/// else, with [peer] naming [to] when the send is refused.
///
/// On another Atsign the send is pinned there, and at_client refuses it, or
/// sends it legacy when [legacyEncryptionAllowed], when there is no key. On
/// the client's own Atsign, which at_client does not pin, it names no
/// provider when that key is published, the legacy provider when it is not
/// and [legacyEncryptionAllowed], and otherwise throws an [SshnpError] saying
/// so. A client whose posture configures no post-quantum providers names
/// neither.
Future<({String? sealToNamespace, String? cryptoProviderId})> sendRouting(
  AtClient atClient, {
  required String to,
  required String namespace,
  required String peer,
}) async {
  final AtClientPreference preference = atClient.getPreferences()!;
  if (!preference.posture.configuresPqProviders) {
    return (sealToNamespace: null, cryptoProviderId: null);
  }
  if (!sameAtsign(to, atClient.getCurrentAtSign())) {
    return (sealToNamespace: namespace, cryptoProviderId: null);
  }
  if (await CryptoRuntime(atClient).canSealTo(to, namespace)) {
    return (sealToNamespace: null, cryptoProviderId: null);
  }
  if (legacyEncryptionAllowed(atClient)) {
    return (sealToNamespace: null, cryptoProviderId: legacyCryptoProviderId);
  }
  throw SshnpError(
    postQuantumRefusal(
      atClient,
      NamespaceKeyUnavailableException(to, namespace),
      peer: peer,
    )!,
  );
}

/// The crypto provider a program names for a record it writes or sends that
/// no request asked for: the legacy provider when [legacyEncryptionAllowed],
/// which programs of earlier releases read, and otherwise none, so that it is
/// sealed post-quantum.
String? unaskedSendProvider(AtClient atClient) =>
    legacyEncryptionAllowed(atClient) ? legacyCryptoProviderId : null;

/// The line a program that reads or writes records shared with other
/// programs of its own Atsign logs at start, after [postQuantumStartLine],
/// when [atClient] runs at a post-quantum posture without
/// `--allow-legacy-encryption`, adding that rules kept on the atServer may
/// not load when [rulesOnAtServer]; null otherwise.
String? ownAtsignRecordsStartLine(
  AtClient atClient, {
  bool rulesOnAtServer = false,
}) {
  final AtClientPreference preference = atClient.getPreferences()!;
  if (!preference.posture.configuresPqProviders) {
    return null;
  }
  if (legacyEncryptionAllowed(atClient)) return null;
  final String atSign = atClient.getCurrentAtSign()!;
  const String flag = '--${PostQuantumOptions.allowLegacyEncryptionOption}';
  final String rules = rulesOnAtServer
      ? ' Policy rules kept on the atServer may not load at the next start.'
      : '';
  return 'Started without $flag. In this release another program of'
      ' $atSign (np_admin, a policy service, the desktop app) may not be able'
      ' to read what this one writes on $atSign, nor this one what another'
      ' writes. Start every program of $atSign with $flag.$rules';
}

/// How a program sends [record] to [to], a record that no request asked
/// for: with the legacy provider when [legacyEncryptionAllowed]; otherwise,
/// to another Atsign, as [sendRouting] seals it, to [to]'s key at
/// [namespace] alone, and to the program's own Atsign as [ownRecordRouting]
/// says.
///
/// Throws an [SshnpError] saying so when it is not to be sent.
Future<({String? sealToNamespace, String? cryptoProviderId})>
unaskedSendRouting(
  AtClient atClient, {
  required String to,
  required String namespace,
  required AtKey record,
}) async {
  if (legacyEncryptionAllowed(atClient)) {
    return (sealToNamespace: null, cryptoProviderId: legacyCryptoProviderId);
  }
  if (sameAtsign(to, atClient.getCurrentAtSign())) {
    return ownRecordRouting(atClient, record);
  }
  return sendRouting(atClient, to: to, namespace: namespace, peer: to);
}

/// How [atClient] writes [record] to its own Atsign: naming no provider, so
/// that at_client seals it to the first key published on the walk it makes
/// for that record, from the most specific namespace the record's name ends
/// with that [atClient]'s keyfile holds a private half for, or else the
/// record's own namespace, up through each namespace that one ends with.
/// A client whose posture configures no post-quantum providers names
/// nothing.
///
/// Throws an [SshnpError] naming the namespaces walked when none has a key.
Future<({String? sealToNamespace, String? cryptoProviderId})>
ownRecordRouting(AtClient atClient, AtKey record) async {
  const none = (sealToNamespace: null, cryptoProviderId: null);
  final AtClientPreference preference = atClient.getPreferences()!;
  if (!preference.posture.configuresPqProviders) {
    return none;
  }
  final String owner = atClient.getCurrentAtSign()!;
  final resolver = CryptoConfig.forClient(atClient).ckManager!.resolver;
  final String start = await resolver.startLevelOf(owner, record);
  try {
    if (await resolver.resolve(owner, start) != null) return none;
  } on SealingSchemeMismatchException catch (e) {
    throw SshnpError(postQuantumRefusal(atClient, e, peer: owner)!);
  }
  final List<String> walked = ['"$start"'];
  for (var level = start; level.contains('.');) {
    level = level.substring(level.indexOf('.') + 1);
    walked.add('"$level"');
  }
  throw SshnpError(
    '$owner has no post-quantum key at ${walked.join(' or ')}, so nothing was'
    ' sent to it; ${_legacyAdvice(atClient)}',
  );
}

/// The namespace of a client's key that a relay seals its answers to a
/// request in relay namespace [relayNamespace] to: [Srvd.namespace] for a
/// request in it, else [DefaultArgs.namespace].
String relayAnswerNamespace(String relayNamespace) =>
    relayNamespace == Srvd.namespace ? Srvd.namespace : DefaultArgs.namespace;

/// Why [result], a send of [what] to [peer], was not sent, or null when it
/// was sent: [postQuantumRefusal]'s words, else at_client's. When it was sent
/// with legacy encryption, says so as [sayIfSentLegacy] does, naming
/// [device]'s reason when it has one.
String? whyNotSent(
  AtClient atClient,
  NotificationResult result, {
  required String what,
  required String peer,
  String? device,
}) {
  final AtClientException? failure = result.atClientException;
  if (failure == null) {
    sayIfSentLegacy(atClient, result, peer: peer, device: device);
    return null;
  }
  return postQuantumRefusal(atClient, failure, peer: peer) ??
      'Could not send $what to $peer: $failure';
}

/// The peers each client has said it sent legacy to; set only for a client.
final Expando<Set<String>> _legacyPeersSaid = Expando('legacy peers said');

/// How [atClient]'s user would have sent legacy what it refused: by leaving
/// out `--no-allow-legacy-encryption` for a client's session, else by
/// starting the program with `--allow-legacy-encryption`.
String _legacyAdvice(AtClient atClient) => _legacyPeersSaid[atClient] != null
    ? 'leaving out --no-${PostQuantumOptions.allowLegacyEncryptionOption}'
          ' allows the session, sending with the encryption earlier releases'
          ' use'
    : '--${PostQuantumOptions.allowLegacyEncryptionOption} sends it with the'
          ' encryption earlier releases use';

/// Why a v6 daemon for [device] cannot have a post-quantum key, and so
/// answers no legacy request unless started with `--allow-legacy-encryption`;
/// null when its name can carry one.
String? unkeyableDeviceReason(String device) {
  final String? rule = reservedDeviceNameRule(device);
  if (rule == null) return null;
  return 'a v6 daemon named "$device" cannot have a post-quantum key ($rule),'
      ' so it answers only when started with'
      ' --${PostQuantumOptions.allowLegacyEncryptionOption}, or once'
      ' re-enrolled under another name';
}

/// Says once for each [peer], at SHOUT, when a client's [result] was sent to
/// [peer] with legacy encryption, adding [unkeyableDeviceReason] for
/// [device]; says nothing for a program other than a client.
void sayIfSentLegacy(
  AtClient atClient,
  NotificationResult result, {
  required String peer,
  String? device,
}) {
  final Set<String>? said = _legacyPeersSaid[atClient];
  if (said == null || result.atClientException != null) return;
  final String? providerId = result.atKey?.metadata.appMetadata?.providerId;
  if (providerId != legacyCryptoProviderId || !said.add(peer)) return;
  final String? reason = device == null ? null : unkeyableDeviceReason(device);
  AtSignLogger(' post-quantum ').shout(
    '$peer has not been upgraded to NoPorts v6 (it has no post-quantum key),'
    ' so this session uses the encryption earlier releases use;'
    ' --no-${PostQuantumOptions.allowLegacyEncryptionOption} refuses this'
    '${reason == null ? '' : '; $reason'}',
  );
}

/// Whether [result], a send of [what] to [peer], was sent; when it was not,
/// logs at SHOUT, which every program shows without `-v`, that [what] was not
/// sent, and why: [postQuantumRefusal]'s words when they apply, else
/// at_client's.
bool sentOrSaidWhy(
  AtSignLogger logger,
  AtClient atClient,
  NotificationResult result, {
  required String what,
  required String peer,
}) {
  final AtClientException? failure = result.atClientException;
  if (failure == null) return true;
  final String why =
      postQuantumRefusal(atClient, failure, peer: peer) ?? '$failure';
  logger.shout('Did not send $what: $why');
  return false;
}

/// Whether [sending], a send of [what] to [peer], was sent, saying why when
/// it was not as [sentOrSaidWhy] does, and saying so with the stack trace
/// when it threw rather than answering a result.
Future<bool> sendOrSayWhy(
  AtSignLogger logger,
  AtClient atClient,
  Future<NotificationResult> sending, {
  required String what,
  required String peer,
}) async {
  try {
    return sentOrSaidWhy(
      logger,
      atClient,
      await sending,
      what: what,
      peer: peer,
    );
  } catch (e, st) {
    logger.shout('Did not send $what: $e');
    logger.shout('Stack Trace:\n$st');
    return false;
  }
}

/// Whether [atClient] can answer [request] under the encryption it arrived
/// under: the legacy provider, or one [atClient]'s crypto configuration
/// registers.
bool answersUnder(AtClient atClient, AtNotification request) {
  final String scheme = request.receivedUnder;
  return scheme == legacyCryptoProviderId ||
      CryptoConfig.forClient(atClient).lookup(scheme) != null;
}

/// The encryption [request] names, as a log line may show it: without
/// control, format, line separator or paragraph separator characters, and
/// cut to 40 code points.
String shownEncryption(AtNotification request) {
  final List<int> named = request.receivedUnder
      .replaceAll(RegExp(r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', unicode: true), '')
      .runes
      .toList();
  return named.length > 40
      ? '${String.fromCharCodes(named.take(40))}...'
      : String.fromCharCodes(named);
}

/// How a program answers [request]: under the provider it arrived under,
/// and, when that is post-quantum and the asker is another Atsign, sealed to
/// the asker's key at [askerNamespace] alone.
({String cryptoProviderId, String? sealToNamespace}) answerRouting(
  AtClient atClient,
  AtNotification request, {
  required String askerNamespace,
}) {
  final String scheme = request.receivedUnder;
  final bool pinned =
      scheme != legacyCryptoProviderId &&
      !sameAtsign(request.from, atClient.getCurrentAtSign());
  return (
    cryptoProviderId: scheme,
    sealToNamespace: pinned ? askerNamespace : null,
  );
}

/// Whether [atClient] cannot answer a request that arrived with legacy
/// encryption, as a program started without the flag cannot.
bool refusesLegacyAnswers(AtClient atClient) =>
    atClient.getPreferences()?.disallowLegacyEncryption == true;

/// Decides when a program that cannot answer legacy requests says it dropped
/// one: at most once per [interval] for each sender, remembering at most
/// [capacity] senders, and saying nothing about a new sender while all of
/// them were told about within [interval].
class LegacyRequestWarnings {
  /// The most senders remembered at once.
  static const int defaultCapacity = 256;

  LegacyRequestWarnings({
    this.interval = const Duration(minutes: 1),
    this.capacity = defaultCapacity,
  });

  final Duration interval;
  final int capacity;

  /// What the time is. Only a test changes it.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  final Map<Atsign, DateTime> _warned = {};

  /// Whether to warn now about a legacy request from [sender], recording
  /// that it was warned about when so.
  bool shouldWarn(Atsign sender) {
    final DateTime at = now();
    final DateTime? last = _warned[sender];
    if (last != null && at.difference(last) < interval) return false;
    _warned.remove(sender);
    if (_warned.length >= capacity) {
      _warned.removeWhere((_, warned) => at.difference(warned) >= interval);
    }
    if (_warned.length >= capacity) return false;
    _warned[sender] = at;
    return true;
  }
}
