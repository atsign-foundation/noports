import 'dart:io';

import 'package:npe2e/language.dart';
import 'package:npe2e/noports_version.dart';

/// The option that makes a NoPorts v6 program refuse to send with the
/// encryption earlier releases use, which it otherwise does to a peer that has
/// no post-quantum key.
const String noAllowLegacyEncryptionOption = '--no-allow-legacy-encryption';

/// The first Dart release that is a NoPorts v6 program.
final NoPortsVersion firstV6Release = NoPortsVersion(
  language: Language.dart,
  version: 'v6.0.0',
);

/// The first C daemon release that opens a session whose ML-DSA-65 signature
/// it cannot check, rather than refusing it.
final NoPortsVersion firstCDaemonForV6 = NoPortsVersion(
  language: Language.c,
  version: 'c1.2.2',
);

final RegExp _releaseTag = RegExp(r'^[vc]\d+\.\d+\.\d+$');

/// Whether [version] is this checkout's build or a release at or after
/// [first]; any other build, such as `trunk` or a commit, counts as older.
bool _isAtLeast(NoPortsVersion version, NoPortsVersion first) =>
    version.version == 'current' ||
    (_releaseTag.hasMatch(version.version) &&
        versionIsAtLeast(version, first));

/// Whether a program of [version] is a NoPorts v6 program: this checkout's
/// Dart build, or a Dart release from [firstV6Release] on.
bool runsNoPortsV6(NoPortsVersion version) =>
    version.language == Language.dart && _isAtLeast(version, firstV6Release);

/// Whether a client of [client] can open a session to a daemon of [daemon]
/// run without `--require-enrollment-signature`. A v6 client signs its
/// requests with ML-DSA-65: a C daemon from [firstCDaemonForV6] on cannot
/// check that signature and opens the session unwatched, and any earlier C
/// daemon refuses it.
bool clientReachesDaemon(NoPortsVersion client, NoPortsVersion daemon) =>
    !(runsNoPortsV6(client) &&
        daemon.language == Language.c &&
        !_isAtLeast(daemon, firstCDaemonForV6));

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
/// post-quantum posture, for a v6 program; [legacy], an enrollment at the
/// legacy posture, for an earlier release or a C daemon.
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
