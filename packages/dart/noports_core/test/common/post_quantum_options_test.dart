/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'package:args/args.dart';
import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/utils.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show legacyEncryptionAllowed, postQuantumStartLine;
import 'package:test/test.dart';

class _MockAtClient extends Mock implements AtClient {}

/// The options a program parses from [args] with the parser every
/// argument-parsing program adds them to, as a [client] (sshnp, npt) adds
/// them when [client].
PostQuantumOptions parsed(List<String> args, {bool client = false}) {
  final parser = ArgParser();
  PostQuantumOptions.addTo(parser, client: client);
  return PostQuantumOptions.fromArgResults(parser.parse(args));
}

void main() {
  group('2a. Every program allows legacy unless started strict', () {
    for (final client in [true, false]) {
      for (final (args, allowed) in [
        (<String>[], true),
        (['--no-allow-legacy-encryption'], false),
        (['--allow-legacy-encryption'], true),
      ]) {
        final String options = args.isEmpty ? 'neither option' : args.single;
        test('2a. Every program allows legacy unless started strict:'
            ' ${client ? 'a client' : 'any other program'}, $options', () {
          final parsedOptions = parsed(args, client: client);
          expect(parsedOptions.allowLegacyEncryption, allowed);
          expect(
            CryptoRuntime.mayFallBackToLegacy(parsedOptions.preference()),
            allowed,
          );
          expect(
            postQuantumStartLine(parsedOptions.preference()),
            'Post-quantum posture pqActive; legacy encryption'
            ' ${allowed ? 'allowed' : 'not allowed'}'
            ' (--[no-]allow-legacy-encryption);'
            ' KEMs ml-kem-1024,x-wing (--kems)',
            reason: 'its start line says so',
          );
        });
      }
    }

    test('the default every parser takes is the one constant', () {
      expect(PostQuantumOptions.defaultAllowLegacyEncryption, isTrue);
      expect(parsed([]).allowLegacyEncryption,
          PostQuantumOptions.defaultAllowLegacyEncryption);
    });
  });

  group('5. "--kems" takes these lists', () {
    void starts(String list, List<String> kems) {
      final preference = parsed(['--kems', list]).preference();
      expect(
        preference.keyEstablishmentAlgorithms,
        kems,
        reason: 'it mints these, the first preferred',
      );
      expect(
        preference.sealsToKeyAlgorithms,
        kems,
        reason: 'and seals to these, the first preferred',
      );
    }

    test('5. "--kems" takes these lists: ml-kem-1024,x-wing starts, preferring'
        ' ML-KEM-1024', () {
      starts('ml-kem-1024,x-wing', ['ml-kem-1024', 'x-wing']);
    });

    test('5. "--kems" takes these lists: x-wing,ml-kem-1024 starts, preferring'
        ' X-Wing', () {
      starts('x-wing,ml-kem-1024', ['x-wing', 'ml-kem-1024']);
    });

    test('5. "--kems" takes these lists: ml-kem-1024 starts, with ML-KEM-1024'
        ' only', () {
      starts('ml-kem-1024', ['ml-kem-1024']);
    });

    test('5. "--kems" takes these lists: ml-kem-1024,xwing starts, reading'
        ' "xwing" as "x-wing"', () {
      starts('ml-kem-1024,xwing', ['ml-kem-1024', 'x-wing']);
    });
  });

  group('PostQuantumOptions', () {
    test('without --kems, a program mints and seals to ML-KEM-1024, then'
        ' X-Wing', () {
      final options = parsed([]);
      expect(options.kems, ['ml-kem-1024', 'x-wing']);
      expect(
        options.kems,
        PostQuantumOptions(allowLegacyEncryption: false).kems,
      );
    });

    test('refuses a list without ml-kem-1024, saying a list must hold it', () {
      expect(
        () => parsed(['--kems', 'x-wing']),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('a list must hold ml-kem-1024'),
          ),
        ),
      );
    });

    test('refuses a KEM it does not know, naming it and the values it'
        ' accepts', () {
      expect(
        () => parsed(['--kems', 'ml-kem-1024,ml-kem-768']),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            allOf(
              contains('"ml-kem-768"'),
              contains('ml-kem-1024, x-wing, xwing'),
            ),
          ),
        ),
      );
    });

    test('skips empty entries, counts a repeated KEM once, and reads entries'
        ' trimmed and folded', () {
      expect(PostQuantumOptions.parseKems(' ML-KEM-1024 , ,xwing,x-wing,'), [
        'ml-kem-1024',
        'x-wing',
      ]);
      expect(PostQuantumOptions.parseKems('ml-kem-1024,ml-kem-1024'), [
        'ml-kem-1024',
      ]);
    });

    test('refuses an empty list as one without ml-kem-1024', () {
      expect(
        () => PostQuantumOptions.parseKems(' , '),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('with --no-allow-legacy-encryption, the preference is plain pqActive'
        ' with no legacy fallback', () {
      final preference =
          parsed(['--no-allow-legacy-encryption']).preference();
      expect(preference.posture, same(PqPosture.pqActive));
      expect(preference.disallowLegacyEncryption, isTrue);
      expect(preference.allowLegacyCryptoFallback, isFalse);
      expect(CryptoRuntime.mayFallBackToLegacy(preference), isFalse);
    });

    test('the preference seeds namespace keys unless the options say not', () {
      expect(parsed([]).preference().seedNamespaceKeys, isTrue);
      expect(
        PostQuantumOptions(allowLegacyEncryption: false).preference()
            .seedNamespaceKeys,
        isTrue,
      );
      final preference = PostQuantumOptions(
        allowLegacyEncryption: false,
        seedNamespaceKeys: false,
      ).preference();
      expect(preference.seedNamespaceKeys, isFalse);
      expect(preference.posture, same(PqPosture.pqActive));
    });

    test('by default, the preference is pqActive allowing legacy, with the'
        ' legacy fallback on', () {
      final preference = parsed([]).preference();
      expect(preference.posture.writesPqByDefault, isTrue);
      expect(preference.posture.configuresPqProviders, isTrue);
      expect(preference.authenticationKeyAlgorithm, SigningAlgoType.mldsa65);
      expect(preference.dataSigningKeyAlgorithms, {SigningAlgoType.mldsa65});
      expect(preference.disallowLegacyEncryption, isFalse);
      expect(preference.allowLegacyCryptoFallback, isTrue);
      expect(CryptoRuntime.mayFallBackToLegacy(preference), isTrue);
    });
  });

  group('legacyEncryptionAllowed', () {
    test('answers from the preference the client runs with', () {
      for (final flag in [false, true]) {
        final atClient = _MockAtClient();
        when(() => atClient.getPreferences()).thenReturn(
          PostQuantumOptions(allowLegacyEncryption: flag).preference(),
        );
        expect(legacyEncryptionAllowed(atClient), flag);
      }
    });
  });

  group('postQuantumStartLine', () {
    test('names the posture a preference runs at', () {
      String named(AtClientPreference p) =>
          postQuantumStartLine(p).split(';').first;
      expect(named(AtClientPreference()), 'Post-quantum posture legacy');
      expect(
        named(AtClientPreference(posture: PqPosture.pqReady)),
        'Post-quantum posture pqReady',
      );
      expect(
        named(PostQuantumOptions(allowLegacyEncryption: false).preference()),
        'Post-quantum posture pqActive',
      );
    });
  });
}
