import 'dart:io';

import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';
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

  test('only the branch Dart build is given --allow-legacy-encryption', () {
    expect(legacyEncryptionArgs(branch), ['--allow-legacy-encryption']);
    expect(
      legacyEncryptionArgs(release),
      isEmpty,
      reason: 'a release refuses an option it does not know',
    );
    expect(
      legacyEncryptionArgs(branchC),
      isEmpty,
      reason: 'the C daemon is not a NoPorts v6 program',
    );
  });

  test(
    'a release and a C daemon read the legacy keyfile, a v6 build its own',
    () {
      final File v6 = File('v6.atKeys');
      final File legacy = File('legacy.atKeys');
      expect(keyfileFor(branch, v6: v6, legacy: legacy), v6);
      expect(keyfileFor(release, v6: v6, legacy: legacy), legacy);
      expect(keyfileFor(branchC, v6: v6, legacy: legacy), legacy);
    },
  );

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

  test('a v6 client reaches every Dart daemon and no C daemon', () {
    expect(clientReachesDaemon(branch, release), isTrue);
    expect(clientReachesDaemon(branch, branch), isTrue);
    expect(clientReachesDaemon(branch, branchC), isFalse);
    expect(clientReachesDaemon(release, branchC), isTrue);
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
