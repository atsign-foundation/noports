import 'dart:io';

import 'package:npe2e/language.dart';
import 'package:npe2e/noports_version.dart';

/// The option that lets a NoPorts v6 program send with the encryption earlier
/// releases use, to a peer that has no post-quantum key.
const String allowLegacyEncryptionOption = '--allow-legacy-encryption';

/// Whether a program of [version] is this checkout's Dart build, the only
/// NoPorts v6 program the harness runs.
bool runsNoPortsV6(NoPortsVersion version) =>
    version.language == Language.dart && version.version == 'current';

/// The options that let a program of [version] reach peers with no
/// post-quantum key: [allowLegacyEncryptionOption] for a v6 build, and
/// nothing for a release or a C daemon, which would refuse it.
List<String> legacyEncryptionArgs(NoPortsVersion version) =>
    runsNoPortsV6(version) ? const [allowLegacyEncryptionOption] : const [];

/// Whether a client of [client] can open a session to a daemon of [daemon]
/// run without `--require-enrollment-signature`. A v6 client signs its
/// requests with ML-DSA-65: the C daemon built from this checkout cannot
/// check that signature and opens the session unwatched, and any other C
/// daemon refuses it.
bool clientReachesDaemon(NoPortsVersion client, NoPortsVersion daemon) =>
    !(runsNoPortsV6(client) &&
        daemon.language == Language.c &&
        daemon.version != 'current');

/// Whether a daemon of [daemon] verifies the enrollment signature on a
/// request from a client of [client], so it ends the session once the
/// client's enrollment is revoked and accepts the request under
/// `--require-enrollment-signature`. A C daemon verifies RSA-2048
/// signatures only, and a v6 client signs with ML-DSA-65.
bool daemonVerifiesEnrollmentSignature(
  NoPortsVersion client,
  NoPortsVersion daemon,
) => !(runsNoPortsV6(client) && daemon.language == Language.c);

/// The keyfile a program of [version] reads: [v6], an enrollment at the
/// post-quantum posture, for a v6 build; [legacy], an enrollment at the
/// legacy posture, for a release or a C daemon.
///
/// One keyfile is never read by both: a v6 program's first start rewrites the
/// keyfile, which the C daemon then cannot parse, and every later client of
/// it runs at the post-quantum posture.
File keyfileFor(
  NoPortsVersion version, {
  required File v6,
  required File legacy,
}) => runsNoPortsV6(version) ? v6 : legacy;

/// The line a daemon of [version] logs once it serves: for a v6 daemon, the
/// one after its post-quantum start-up, since it logs `monitor started`
/// before that start-up and may then refuse to start.
String daemonReadyLine(NoPortsVersion version) =>
    runsNoPortsV6(version) ? 'Daemon is running' : 'monitor started';

/// Why a pack skips a session through a relay older than [firstRelayForV6]
/// with a v6 client or daemon.
const String oldRelayRefusesV6 =
    'a relay this old refuses a v6 program\'s relay authentication; relays '
    'are upgraded first';

/// The first release whose relay accepts a v6 program's relay authentication:
/// ESCR, and a relay's socket authentication on port 443.
final NoPortsVersion firstRelayForV6 = NoPortsVersion(
  language: Language.dart,
  version: 'v5.20.0',
);

/// Whether a relay of [relay] accepts the relay authentication of a client of
/// [client] and a daemon of [daemon]. A relay before [firstRelayForV6] refuses
/// a v6 program's, which is larger than the 4096 bytes it reads.
bool relayAuthenticatesV6(
  NoPortsVersion client,
  NoPortsVersion daemon,
  NoPortsVersion relay,
) =>
    !(runsNoPortsV6(client) || runsNoPortsV6(daemon)) ||
    versionIsAtLeast(relay, firstRelayForV6);

/// Why a pack skips a case that needs a released and a v6 program on one
/// Atsign.
const String oneAtsignMovesTogether =
    'it needs a released and a v6 program on one Atsign, and every program of '
    'one Atsign moves to v6 together';
