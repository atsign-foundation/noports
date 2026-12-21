import 'dart:io';

import 'package:npe2e/core_tests/tests/npt_to_port_22.dart'
    show nptToPort22CaseName, v6ClientToCDaemonTitle;
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/revocation_tests/revocation_tests.dart'
    show uncheckableSignatureRefusedTitle;
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  final NoPortsVersion branch = NoPortsVersion(
    language: Language.dart,
    version: 'current',
  );
  final NoPortsVersion release = NoPortsVersion(
    language: Language.dart,
    version: 'v5.20.0',
  );
  final NoPortsVersion branchC = NoPortsVersion(
    language: Language.c,
    version: 'current',
  );
  final NoPortsVersion v6Release = NoPortsVersion(
    language: Language.dart,
    version: 'v6.0.1',
  );

  test('a v5 release and a C daemon read the legacy keyfile, the branch '
      'build and a v6 release the v6 one', () {
    final File v6 = File('v6.atKeys');
    final File legacy = File('legacy.atKeys');
    expect(keyfileFor(branch, v6: v6, legacy: legacy), v6);
    expect(keyfileFor(release, v6: v6, legacy: legacy), legacy);
    expect(keyfileFor(branchC, v6: v6, legacy: legacy), legacy);
    expect(keyfileFor(v6Release, v6: v6, legacy: legacy), v6);
    for (final String v in ['d:v6.0.0', 'd:v6.1.0', 'd:v7.0.0']) {
      expect(
        runsNoPortsV6(NoPortsVersion.fromLanguageVersionString(v)),
        isTrue,
        reason: v,
      );
    }
    for (final String v in ['d:v5.20.0', 'd:trunk', 'd:3015269a', 'c:c6.0.0']) {
      expect(
        runsNoPortsV6(NoPortsVersion.fromLanguageVersionString(v)),
        isFalse,
        reason: v,
      );
    }
  });

  test(
    'a relay before v5.20.0 refuses a v6 program\'s relay authentication',
    () {
      NoPortsVersion relay(String v) =>
          NoPortsVersion(language: Language.dart, version: v);
      for (final String old in ['v5.10.0', 'v5.14.13', 'v5.19.9']) {
        expect(relayAuthenticatesV6(branch, release, relay(old)), isFalse);
        expect(relayAuthenticatesV6(release, branch, relay(old)), isFalse);
        expect(
          relayAuthenticatesV6(release, release, relay(old)),
          isTrue,
          reason: 'no v6 program in the session',
        );
      }
      expect(relayAuthenticatesV6(branch, branch, relay('v5.20.0')), isTrue);
      expect(relayAuthenticatesV6(branch, branch, relay('current')), isTrue);
    },
  );

  final NoPortsVersion releasedC = NoPortsVersion.fromLanguageVersionString(
    'c:c1.2.1',
  );

  test('a v6 client reaches every Dart daemon, the branch C daemon and a C '
      'release from c1.2.2, and no earlier C daemon', () {
    expect(clientReachesDaemon(branch, release), isTrue);
    expect(clientReachesDaemon(branch, branch), isTrue);
    expect(clientReachesDaemon(branch, branchC), isTrue);
    expect(clientReachesDaemon(release, branchC), isTrue);
    expect(clientReachesDaemon(release, releasedC), isTrue);
    for (final NoPortsVersion client in [branch, v6Release]) {
      expect(
        clientReachesDaemon(client, releasedC),
        isFalse,
        reason: 'c1.2.1 refuses an ML-DSA-65 signature',
      );
      for (final String v in ['c:c1.2.2', 'c:c1.2.3', 'c:c1.3.0']) {
        expect(
          clientReachesDaemon(
            client,
            NoPortsVersion.fromLanguageVersionString(v),
          ),
          isTrue,
          reason: '$v opens a session it cannot check',
        );
      }
    }
    for (final String v in ['c:trunk', 'c:c3015269a']) {
      expect(
        clientReachesDaemon(
          branch,
          NoPortsVersion.fromLanguageVersionString(v),
        ),
        isFalse,
        reason: '$v is treated as a release',
      );
    }
  });

  test('no C daemon verifies a v6 client\'s enrollment signature', () {
    expect(daemonVerifiesEnrollmentSignature(branch, release), isTrue);
    expect(daemonVerifiesEnrollmentSignature(branch, branch), isTrue);
    expect(daemonVerifiesEnrollmentSignature(release, branchC), isTrue);
    expect(daemonVerifiesEnrollmentSignature(release, releasedC), isTrue);
    expect(daemonVerifiesEnrollmentSignature(branch, branchC), isFalse);
    expect(daemonVerifiesEnrollmentSignature(branch, releasedC), isFalse);
    expect(daemonVerifiesEnrollmentSignature(v6Release, branchC), isFalse);
    expect(daemonVerifiesEnrollmentSignature(v6Release, release), isTrue);
  });

  test('the packs name their v6-client-to-C-daemon cases by their '
      'scenarios\' titles, word for word', () {
    final String feature = File(
      '../../features/sshnpd/unverifiable_enrollment_signature.feature',
    ).readAsStringSync();
    for (final String title in [
      v6ClientToCDaemonTitle,
      uncheckableSignatureRefusedTitle,
    ]) {
      expect(
        feature,
        matches(
          RegExp('^  Scenario: ${RegExp.escape(title)}\$', multiLine: true),
        ),
      );
    }
    expect(
      nptToPort22CaseName(branch, branchC),
      contains(v6ClientToCDaemonTitle),
    );
    expect(nptToPort22CaseName(release, branchC), 'npt_to_port_22');
    expect(nptToPort22CaseName(branch, branch), 'npt_to_port_22');
  });

  test('each container gets a writable copy of its keyfile in a directory '
      'of its own, at the name it is given', () {
    final Directory dir = Directory.systemTemp.createTempSync('keyfile_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final File keys = File(path.join(dir.path, '@alice.app.dev.atKeys'))
      ..writeAsStringSync('{"keys":1}');

    final VolumeMapping first = keyfileVolume(keys);
    final VolumeMapping second = keyfileVolume(keys);

    expect(first.container, containerKeysDirectory);
    expect(
      first.local,
      isNot(second.local),
      reason: 'two containers never write one copy',
    );
    for (final VolumeMapping mapping in [first, second]) {
      final File copy = File(path.join(mapping.local, '@alice.app.dev.atKeys'));
      expect(copy.readAsStringSync(), '{"keys":1}');
      expect(
        Directory(mapping.local).statSync().mode & 0x1ff,
        0x1ff,
        reason: 'the container user renames a new keyfile into the directory',
      );
      expect(copy.statSync().mode & 0x1b6, 0x1b6);
    }
    File(
      path.join(first.local, '@alice.app.dev.atKeys'),
    ).writeAsStringSync('changed');
    expect(
      keys.readAsStringSync(),
      '{"keys":1}',
      reason: 'a container writes its copy, never the enrollment it came from',
    );
  });
}
