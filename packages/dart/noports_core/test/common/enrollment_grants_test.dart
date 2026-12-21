import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/common/enrollment_grants.dart';
import 'package:noports_core/src/common/noports_exception.dart';
import 'package:test/test.dart';

import 'own_grants_stub.dart';

class MockAtClient extends Mock implements AtClient {}

void main() {
  group('writesAll and readsAll', () {
    test('writesAll needs an access holding w on every key', () {
      expect(
        writesAll(
          {'relays.sshnp': 'rw'},
          ['s1.relays.sshnp', 'x.session_mutexes.relays.sshnp'],
          atSign: '@relay',
        ),
        isTrue,
      );
      expect(
        writesAll(
          {'relays.sshnp': 'rw'},
          ['s1.relays.sshnp', 's1.sshrvd'],
          atSign: '@relay',
        ),
        isFalse,
      );
      expect(
        writesAll({'relays.sshnp': 'r'}, ['s1.relays.sshnp'], atSign: '@relay'),
        isFalse,
      );
      expect(
        writesAll({'relays.sshnp': 'w'}, ['s1.relays.sshnp'], atSign: '@relay'),
        isTrue,
      );
    });

    test('readsAll needs an access holding r on every key', () {
      expect(
        readsAll({'relays.sshnp': 'r'}, ['s1.relays.sshnp'], atSign: '@relay'),
        isTrue,
      );
      expect(
        readsAll({'relays.sshnp': 'w'}, ['s1.relays.sshnp'], atSign: '@relay'),
        isFalse,
      );
      expect(
        readsAll(
          {'relays.sshnp': 'rw'},
          ['s1.relays.sshnp', 's1.sshrvd'],
          atSign: '@relay',
        ),
        isFalse,
      );
    });

    test('a device\'s grant covers its own key and not the shared one', () {
      const grants = {'pump.sshnp': 'rw'};
      expect(
        writesAll(grants, [
          'request.1.auth_checks.__rpcs.pump.sshnp',
        ], atSign: '@d'),
        isTrue,
      );
      expect(
        writesAll(grants, ['request.1.auth_checks.__rpcs.sshnp'], atSign: '@d'),
        isFalse,
      );
    });

    test('no grants cover no key', () {
      expect(writesAll({}, ['s1.sshrvd'], atSign: '@relay'), isFalse);
      expect(readsAll({}, ['s1.sshrvd'], atSign: '@relay'), isFalse);
    });
  });

  group('learnOwnGrants', () {
    late MockAtClient atClient;
    late Duration limit;

    setUp(() {
      atClient = MockAtClient();
      limit = ownGrantsLimit;
    });
    tearDown(() => ownGrantsLimit = limit);

    test('a program waits 10 seconds for its grants', () {
      expect(ownGrantsLimit, const Duration(seconds: 10));
    });

    test('primary keys give every namespace, with nothing read', () async {
      final grants = await learnOwnGrants(atClient, program: 'relay');
      expect(grants.isPrimary, isTrue);
      expect(grants.namespaces, {'*': 'rw', '__manage': 'rw'});
      verifyNever(() => atClient.getLocalSecondary());
    });

    test('an enrollment gives its grants, in their order', () async {
      stubOwnGrants(atClient, {'sshrvd': 'rw', 'relays.sshnp': 'r'});
      final grants = await learnOwnGrants(atClient, program: 'relay');
      expect(grants.isPrimary, isFalse);
      expect(grants.namespaces.entries.map((e) => '${e.key}:${e.value}'), [
        'sshrvd:rw',
        'relays.sshnp:r',
      ]);
    });

    test(
      'grants that cannot be read fail, naming the program and the cause',
      () async {
        stubOwnGrantsRead(
          atClient,
          () async => throw AtClientException.message('the atServer refused'),
        );
        await expectLater(
          learnOwnGrants(atClient, program: 'daemon'),
          throwsA(
            isA<SshnpException>().having(
              (e) => '$e',
              'message',
              'Could not learn this daemon\'s grants: the atServer refused',
            ),
          ),
        );
      },
    );

    test(
      'a record holding no namespaces fails, and is not taken as no limit',
      () async {
        stubOwnGrantsRead(atClient, () async => Enrollment());
        await expectLater(
          learnOwnGrants(atClient, program: 'relay'),
          throwsA(
            isA<SshnpException>().having(
              (e) => '$e',
              'message',
              allOf(
                startsWith('Could not learn this relay\'s grants: '),
                contains('holds no namespaces'),
              ),
            ),
          ),
        );
      },
    );

    test('grants not learnt within the limit fail, naming the wait', () async {
      final never = Completer<Enrollment?>();
      stubOwnGrantsRead(atClient, () => never.future);
      ownGrantsLimit = const Duration(milliseconds: 50);
      await expectLater(
        learnOwnGrants(atClient, program: 'client'),
        throwsA(
          isA<SshnpException>().having(
            (e) => '$e',
            'message',
            'Could not learn this client\'s grants: its atServer gave no'
                ' answer in 0 seconds',
          ),
        ),
      );
    });
  });
}
