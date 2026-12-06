/// Catalogue: features/post_quantum/post_quantum.feature
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/extended_arg_parser.dart';
import 'package:test/test.dart';

void main() {
  group('npt completes its post-quantum start-up on the client it opens', () {
    late Directory home;
    setUp(() {
      home = Directory.systemTemp.createTempSync('npt_wiring');
      addTearDown(() => home.deleteSync(recursive: true));
    });

    /// What npt prints when run with [options] on a client that opens
    /// nothing. Its root names this machine, refusing connections, though
    /// the client never asks it.
    Future<String> nptSays(List<String> options) async {
      final result = await Process.run(
        Platform.resolvedExecutable,
        [
          'test/npt_on_an_unopened_client.dart',
          ...['-f', '@client', '-t', '@daemon', '-d', 'pump', '-p', '22'],
          ...['-r', '@relay', '--root-server', 'localhost:1'],
          ...options,
        ],
        environment: {'HOME': home.path},
      ).timeout(const Duration(minutes: 2));
      return '${result.stdout}${result.stderr}';
    }

    for (final (options, line) in [
      (
        <String>[],
        'Post-quantum posture pqActive; legacy encryption not allowed'
            ' (--allow-legacy-encryption); KEMs ml-kem-1024,x-wing (--kems)',
      ),
      (
        ['--kems', 'ml-kem-1024', '--allow-legacy-encryption'],
        'Post-quantum posture pqActive; legacy encryption allowed'
            ' (--allow-legacy-encryption); KEMs ml-kem-1024 (--kems)',
      ),
    ]) {
      test(
          'npt completes its post-quantum start-up on the client it opens:'
          ' ${options.isEmpty ? 'defaults' : options.join(' ')}', () async {
        final String said = await nptSays(options);
        expect(said, contains(line), reason: said);
        expect(said, isNot(contains('root.atsign.org:64')));
      });
    }
  });

  group('sshnp passes its post-quantum options to no one else', () {
    for (final options in [
      ['--kems', 'ml-kem-1024', '--allow-legacy-encryption'],
      ['--allow-legacy-encryption', '--kems=ml-kem-1024,x-wing'],
    ]) {
      test(
          'sshnp passes its post-quantum options to no one else:'
          ' ${options.join(' ')}', () {
        const core = ['-f', '@client', '-t', '@daemon', '-d', 'pump'];
        final parser = ExtendedArgParser();
        final results = parser.parse([...core, ...options]);

        expect(parser.extractCoreArgs([...core, ...options]), core);
        expect(
          () => SshnpPartialParams.fromArgList(
            parser.extractCoreArgs([...core, ...options]),
            parserType: ParserType.commandLine,
          ),
          returnsNormally,
        );
        expect(
          PostQuantumOptions.fromArgResults(results).allowLegacyEncryption,
          isTrue,
        );
      });
    }
  });
}
