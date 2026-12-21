/// Catalogue: features/atsc/atsc.feature
library;

import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
// ignore: implementation_imports
import 'package:noports_core/src/srvd/srvd_impl.dart';
import 'package:noports_core/utils.dart';
import 'package:noports_core/version.dart' as core;
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/srvd.dart' as srvd;
import 'package:sshnoports/src/version.dart' as binaries;
import 'package:test/test.dart';

class _MockAtClient extends Mock implements AtClient {}

void main() {
  test('srvd reports its own name and version to relay telemetry', () async {
    binaryName = 'srvd';
    addTearDown(() => binaryName = null);
    final Directory dir = Directory.systemTemp.createTempSync('srvd_command');
    addTearDown(() => dir.deleteSync(recursive: true));
    final File keys = File(path.join(dir.path, '@relay_key.atKeys'))
      ..writeAsStringSync('{}');

    final relay = await srvd.createSrvd([
      '-a',
      '@relay',
      '-k',
      keys.path,
      '-i',
      '127.0.0.1',
      '--telemetry-collector-atsign',
      '@telemetry',
    ], (_) => _MockAtClient()) as SrvdImpl;

    final Object? version = relay.telemetry!.serviceVersion;
    expect(
      version,
      'srvd ${binaries.packageVersion} (core ${core.packageVersion})',
    );
    expect(
      version,
      matches(r'^srvd \d+\.\d+\.\d+\S* \(core \d+\.\d+\.\d+\S*\)$'),
    );
  });

  /// Runs srvd in a child process whose atClient fails as [failure] names,
  /// and checks that it exits naming [error] and leaves no per-session
  /// storage behind.
  Future<void> failsToStart(String failure, String error) async {
    final Directory home = Directory(
      Directory.systemTemp
          .createTempSync('srvd_failed_start')
          .resolveSymbolicLinksSync(),
    );
    addTearDown(() => home.deleteSync(recursive: true));
    final File keys = File(path.join(home.path, '@relay_key.atKeys'))
      ..writeAsStringSync('{}');

    final ProcessResult result = await Process.run(
      Platform.resolvedExecutable,
      [
        path.join('test', 'srvd_failed_start.dart'),
        failure,
        '-a',
        '@relay',
        '-k',
        keys.path,
        '-i',
        '127.0.0.1',
        '--per-session-storage',
      ],
      environment: {'HOME': home.path},
    ).timeout(const Duration(minutes: 2));
    final String output = '${result.stdout}${result.stderr}';

    expect(result.exitCode, 1, reason: output);
    expect(output, contains(error));
    final Match? used =
        RegExp(r"Using local storage directory Directory: '([^']+)'")
            .firstMatch(output);
    expect(used, isNotNull, reason: output);
    final Directory storage = Directory(used!.group(1)!);
    expect(path.isWithin(home.path, storage.path), isTrue, reason: output);
    expect(storage.existsSync(), isFalse,
        reason: 'per-session storage left behind: ${storage.path}');
  }

  test('srvd deletes its per-session storage when it cannot start', () async {
    await failsToStart('init', "Could not learn this relay's grants");
  });

  test(
      'srvd deletes its per-session storage when its atClient cannot be'
      ' created', () async {
    await failsToStart('client', 'Error: the keys file could not be loaded');
  });

  test(
      'srvd deletes its per-session storage when creating its atClient'
      ' throws an ArgumentError', () async {
    await failsToStart('argument', 'Using local storage directory');
  });

  test(
      'srvd deletes its per-session storage when creating its atClient'
      ' throws any other exception', () async {
    await failsToStart('other', 'Error: FormatException: the keys file is not');
  });
}
