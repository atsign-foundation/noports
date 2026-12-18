import 'dart:io';

import 'package:noports_core/src/common/validation_utils.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

const List<String> _sectionWords = [
  '@',
  'Scenario:',
  'Scenario Outline:',
  'Rule:',
  'Examples:',
];
const List<String> _stepWords = ['Given ', 'When ', 'Then ', 'And ', 'But '];

/// The labels in the table of the first step of the scenario whose line
/// starts "  Scenario: 29 ", each the first cell of a row after the header,
/// trimmed; null when that step has no table or a row has no closing "|".
List<String>? scenario29Labels(List<String> lines) {
  final int start = lines.indexWhere((l) => l.startsWith('  Scenario: 29 '));
  if (start == -1) return null;
  final List<String> labels = [];
  bool step = false;
  bool inTable = false;
  bool header = true;
  for (final String line in lines.skip(start + 1)) {
    final String t = line.trimLeft();
    final bool row = t.startsWith('|');
    final bool stepLine = _stepWords.any(t.startsWith);
    final bool section = _sectionWords.any(t.startsWith);
    if (!row && (inTable || section || (step && stepLine))) break;
    step = step || stepLine;
    if (row && !header) {
      final String cells = t.substring(1);
      if (!cells.contains('|')) return null;
      labels.add(cells.substring(0, cells.indexOf('|')).trim());
    }
    inTable = inTable || row;
    header = header && !row;
  }
  return inTable ? labels : null;
}

void main() {
  group('Given the device grants spec', () {
    test(
      'when scenario 29\'s first step has a table of labels, then the reader'
      ' gives its labels in order',
      () {
        expect(
          scenario29Labels([
            'Feature: f',
            '  Scenario: 29 A title',
            '    Given a name that is one of the labels in this table:',
            '      | label  |',
            '      | policy |',
            '      |  __rpcs|',
            '    And a step',
            '      | other |',
            '      | x     |',
            '',
            '  @tag',
            '  Scenario: 30 Next',
          ]),
          ['policy', '__rpcs'],
        );
      },
    );

    test(
      'when scenario 29\'s first step has no table of labels, then the reader'
      ' refuses the spec',
      () {
        expect(
          scenario29Labels([
            'Feature: f',
            '  Scenario: 30 No 29',
            '      | label |',
            '      | x     |',
          ]),
          isNull,
        );
        for (final String stop in [
          '@tag',
          'Scenario: 30 Next',
          'Scenario Outline: Next',
          'Rule: r',
          'Examples:',
          'Given a step',
          'When a step',
          'Then a step',
          'And a step',
          'But a step',
        ]) {
          expect(
            scenario29Labels([
              '  Scenario: 29 T',
              '    Given a step',
              '    $stop',
              '      | label |',
              '      | x     |',
            ]),
            isNull,
            reason: 'a table after "$stop" is not read',
          );
        }
      },
    );

    test(
      'when a row of scenario 29\'s table has no closing "|", then the reader'
      ' refuses the spec',
      () {
        expect(
          scenario29Labels([
            '  Scenario: 29 T',
            '      | label |',
            '      | policy',
          ]),
          isNull,
        );
      },
    );
  });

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

  group('invalidDeviceName', () {
    test('accepts names of 2 to 36 allowed characters', () {
      for (final name in ['ab', 'a_', '_a', '0-', 'a' * 36, 'a_b-c9']) {
        expect(invalidDeviceName(name), isFalse, reason: name);
      }
    });

    test('reports, rather than throws on, a name the pattern cannot match',
        () {
      for (final name in ['a', '', '-', '!', '#!', ' ']) {
        expect(invalidDeviceName(name), isTrue, reason: '"$name"');
      }
    });

    test(
        'rejects a name that is too long, upper case or has a disallowed '
        'character', () {
      for (final name in [
        'a' * 37,
        'ab!',
        '!ab',
        'a.b',
        'ab\n',
        'AB',
        '-ab',
      ]) {
        expect(invalidDeviceName(name), isTrue, reason: '"$name"');
      }
    });
  });

  group('reservedDeviceNameRule', () {
    test(
      'the label list is the one scenario 29 of the device grants spec names',
      () {
        final List<String>? spec = scenario29Labels(
          File(
            '../../../features/device_grants/device_grants.feature',
          ).readAsLinesSync(),
        );
        expect(spec, isNotNull, reason: 'scenario 29 has no table of labels');
        expect(spec, isNotEmpty, reason: 'scenario 29 names no labels');
        expect(
          reservedDeviceNames,
          spec!.toSet(),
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
