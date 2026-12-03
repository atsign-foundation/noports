import 'dart:io';

import 'package:noports_core/src/common/validation_utils.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

void main() {
  group('isValidSessionId', () {
    const fixedUuid = '6ba7b810-9dad-11d1-80b4-00c04fd430c8';

    test('accepts the UUIDs clients generate', () {
      final generated = Uuid().v4();
      expect(isValidSessionId(generated), isTrue);
      expect(isValidSessionId(generated.toUpperCase()), isTrue);
    });

    test('accepts a UUID of any version', () {
      expect(isValidSessionId(fixedUuid), isTrue);
    });

    test('refuses anything else', () {
      for (final v in [
        '',
        'ssh',
        'abc',
        'abc\nssh-ed25519 AAAAattackerKey attacker',
        '$fixedUuid\n',
        '\n$fixedUuid',
        '$fixedUuid\r',
        '$fixedUuid ',
        ' $fixedUuid',
        '{$fixedUuid}',
        fixedUuid.replaceAll('-', ''),
        '../../$fixedUuid',
        'g${fixedUuid.substring(1)}',
      ]) {
        expect(isValidSessionId(v), isFalse, reason: 'accepted "$v"');
      }
    });

    test('refuses a value which is not a String', () {
      expect(isValidSessionId(null), isFalse);
      expect(isValidSessionId(42), isFalse);
      expect(isValidSessionId([fixedUuid]), isFalse);
    });
  });

  group('assertValidSessionId', () {
    test('passes a UUID', () {
      assertValidSessionId(Uuid().v4());
    });

    test('throws an ArgumentError naming sessionId for anything else', () {
      expect(
        () => assertValidSessionId('ssh'),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'sessionId'),
        ),
      );
    });
  });

  group('reservedDeviceNameRule', () {
    test(
      'the label list is the one scenario 29 of the device grants spec names',
      () {
        final List<String> lines = File(
          '../../../features/device_grants/device_grants.feature',
        ).readAsLinesSync();
        final int start = lines.indexWhere(
          (l) => l.startsWith('  Scenario: 29 '),
        );
        expect(start, isNot(-1), reason: 'the spec has no scenario 29');
        final int end = lines.indexWhere(
          (l) => l.startsWith('    And '),
          start,
        );
        expect(end, isNot(-1), reason: 'scenario 29 has no And step');
        final String given = lines.sublist(start + 1, end).join(' ');
        expect(given, contains('one of'), reason: 'scenario 29 has no list');
        final Set<String> spec = RegExp(r'"([^"]+)"')
            .allMatches(given.substring(given.indexOf('one of')))
            .map((m) => m.group(1)!)
            .toSet();
        expect(spec, isNotEmpty, reason: 'scenario 29 names no labels');
        expect(
          reservedDeviceNames,
          spec,
          reason: 'reservedDeviceNames differs from scenario 29',
        );
      },
    );

    test('a name with a dot breaks the rule against dots', () {
      expect(reservedDeviceNameRule('a.b'), contains('"."'));
    });

    test('a name starting "__" breaks the rule against a leading "__"', () {
      for (final name in ['__e', '__rpcs', '__x', '__']) {
        expect(reservedDeviceNameRule(name), contains('"__"'), reason: name);
      }
    });

    test('each label NoPorts keys use is refused, in any case', () {
      for (final name in [
        'policy',
        'logging',
        'relays',
        'session_mutexes',
        'profiles',
        'cached_pks',
        'policy_v2',
        'heartbeat',
        'RELAYS',
        'Policy',
      ]) {
        expect(
          reservedDeviceNameRule(name),
          contains('"${name.toLowerCase()}"'),
          reason: name,
        );
      }
    });

    test('any other name breaks no rule', () {
      for (final name in [
        'pump',
        'valve',
        'relay',
        'policies',
        'mypolicy',
        '_x',
        'a_b',
        'a__b',
        'harness',
        'default',
      ]) {
        expect(reservedDeviceNameRule(name), isNull, reason: name);
      }
    });
  });
}
