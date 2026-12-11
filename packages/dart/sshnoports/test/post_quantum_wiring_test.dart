/// Catalogue: features/post_quantum/post_quantum.feature
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/extended_arg_parser.dart';
import 'package:test/test.dart';

import 'npt_on_an_unopened_client.dart' show clientWarning;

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

    for (final (title, options, line) in [
      (
        '2a. sshnp and npt allow legacy unless started strict, and no other'
            ' program does: npt, neither option',
        <String>[],
        'Post-quantum posture pqActive; legacy encryption allowed'
            ' (--[no-]allow-legacy-encryption); KEMs ml-kem-1024,x-wing'
            ' (--kems)',
      ),
      (
        '2a. sshnp and npt allow legacy unless started strict, and no other'
            ' program does: npt, "--no-allow-legacy-encryption"',
        ['--no-allow-legacy-encryption'],
        'Post-quantum posture pqActive; legacy encryption not allowed'
            ' (--[no-]allow-legacy-encryption); KEMs ml-kem-1024,x-wing'
            ' (--kems)',
      ),
      (
        'npt completes its post-quantum start-up on the client it opens:'
            ' --kems ml-kem-1024 --allow-legacy-encryption',
        ['--kems', 'ml-kem-1024', '--allow-legacy-encryption'],
        'Post-quantum posture pqActive; legacy encryption allowed'
            ' (--[no-]allow-legacy-encryption); KEMs ml-kem-1024 (--kems)',
      ),
    ]) {
      test(title, () async {
        final String said = await nptSays(options);
        expect(said, contains(line), reason: said);
        expect(said, isNot(contains('root.atsign.org:64')));
      });
    }

    for (final (options, shown) in [
      (<String>[], false),
      (['-v'], true),
    ]) {
      test(
          '12a. A v6 client says, without "-v", when a send went legacy: npt'
          ' shows at_client\'s warnings ${shown ? 'with' : 'only with'} -v',
          () async {
        final String said = await nptSays(options);
        expect(said, contains('Post-quantum posture'), reason: said);
        expect(said,
            shown ? contains(clientWarning) : isNot(contains(clientWarning)),
            reason: said);
      });
    }
  });

  group(
      '2a. sshnp and npt allow legacy unless started strict, and no other'
      ' program does', () {
    for (final (options, allowed) in [
      (<String>[], true),
      (['--no-allow-legacy-encryption'], false),
      (['--allow-legacy-encryption'], true),
    ]) {
      test(
          '2a. sshnp and npt allow legacy unless started strict, and no other'
          ' program does: sshnp,'
          ' ${options.isEmpty ? 'neither option' : '"${options.single}"'}', () {
        const core = ['-f', '@client', '-t', '@daemon', '-d', 'pump'];
        final results = ExtendedArgParser().parse([...core, ...options]);
        expect(
          PostQuantumOptions.fromArgResults(results).allowLegacyEncryption,
          allowed,
        );
      });
    }
  });

  group('sshnp passes its post-quantum options to no one else', () {
    for (final options in [
      ['--kems', 'ml-kem-1024', '--allow-legacy-encryption'],
      ['--allow-legacy-encryption', '--kems=ml-kem-1024,x-wing'],
      ['--no-allow-legacy-encryption', '--kems', 'ml-kem-1024'],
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
          !options.contains('--no-allow-legacy-encryption'),
        );
      });
    }
  });
}
