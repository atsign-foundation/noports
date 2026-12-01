import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/common/enrollment_grants.dart';
import 'package:test/test.dart';

class MockAtClient extends Mock implements AtClient {}

class MockEnrollmentService extends Mock implements EnrollmentService {}

void main() {
  group('accessTo, as the atServer decides a key', () {
    test('a grant equal to the key\'s last label covers it', () {
      expect(
        accessTo({'sshnp': 'rw'}, 'pump.request_ports.relays.sshnp'),
        'rw',
      );
    });

    test('a grant the key ends with after a dot covers it', () {
      expect(
        accessTo({'relays.sshnp': 'rw'}, 'pump.request_ports.relays.sshnp'),
        'rw',
      );
      expect(accessTo({'pump.sshnp': 'rw'}, 'npt_request.pump.sshnp'), 'rw');
    });

    test('a grant covers no key in another namespace', () {
      expect(
        accessTo({'sshrvd': 'rw'}, 'pump.request_ports.relays.sshnp'),
        isNull,
      );
      expect(
        accessTo({'pump.sshnp': 'rw'}, 's1.session_mutexes.sshnp'),
        isNull,
      );
    });

    test('a grant does not cover the key that is the grant itself', () {
      expect(accessTo({'pump.sshnp': 'rw'}, 'pump.sshnp'), isNull);
    });

    test('the last label wins over a longer grant and over *', () {
      expect(
        accessTo({
          'relays.sshnp': 'rw',
          'sshnp': 'r',
          '*': 'rw',
        }, 'x.request_ports.relays.sshnp'),
        'r',
      );
    });

    test('of two longer grants the key ends with, the first listed wins', () {
      const key = 'logging.s1.pump.sessions.relays.sshnp';
      expect(
        accessTo({'sessions.relays.sshnp': 'r', 'relays.sshnp': 'rw'}, key),
        'r',
      );
      expect(
        accessTo({'relays.sshnp': 'rw', 'sessions.relays.sshnp': 'r'}, key),
        'rw',
      );
    });

    test('* covers what no other grant does', () {
      expect(accessTo({'*': 'rw'}, 'x.request_ports.sshrvd'), 'rw');
      expect(accessTo({'buzz': 'rw', '*': 'r'}, 'x.request_ports.sshrvd'), 'r');
    });

    test('a key with no namespace is covered only by *', () {
      expect(accessTo({'sshnp': 'rw'}, 'sshnp'), isNull);
      expect(accessTo({'*': 'rw'}, 'sshnp'), 'rw');
    });

    test('no grants at all (the primary credential) give rw', () {
      expect(accessTo(null, 'x.request_ports.relays.sshnp'), 'rw');
    });

    test('writesAll needs an access holding w on every key', () {
      expect(
        writesAll(
          {'relays.sshnp': 'rw'},
          ['a.request_ports.relays.sshnp', 's1.relays.sshnp'],
        ),
        isTrue,
      );
      expect(
        writesAll(
          {'request_ports.relays.sshnp': 'rw'},
          ['a.request_ports.relays.sshnp', 's1.relays.sshnp'],
        ),
        isFalse,
      );
      expect(writesAll({'relays.sshnp': 'r'}, ['s1.relays.sshnp']), isFalse);
      expect(writesAll({'relays.sshnp': 'w'}, ['s1.relays.sshnp']), isTrue);
    });

    test('readsAll needs an access holding r on every key', () {
      expect(readsAll({'relays.sshnp': 'r'}, ['s1.relays.sshnp']), isTrue);
      expect(readsAll({'relays.sshnp': 'w'}, ['s1.relays.sshnp']), isFalse);
      expect(
        readsAll(
          {'nack.s1.relays.sshnp': 'w', 'relays.sshnp': 'rw'},
          ['s1.relays.sshnp', 'x.nack.s1.relays.sshnp'],
        ),
        isFalse,
      );
    });
  });

  group('ownGrants', () {
    late MockAtClient atClient;
    late MockEnrollmentService enrollments;

    setUp(() {
      atClient = MockAtClient();
      enrollments = MockEnrollmentService();
      when(() => atClient.enrollmentService).thenReturn(enrollments);
    });

    Enrollment enrollment(String id, Map<String, dynamic> namespaces) =>
        Enrollment()
          ..enrollmentId = id
          ..namespace = namespaces;

    test('the primary credential has no grants to read', () async {
      for (final id in [null, '', 'primary']) {
        when(() => atClient.enrollmentId).thenReturn(id);
        expect(await ownGrants(atClient), isNull, reason: '$id');
      }
      verifyNever(
        () => enrollments.fetchEnrollmentRequests(
          enrollmentListParams: any(named: 'enrollmentListParams'),
        ),
      );
    });

    test('an enrollment reads its own record, in its order', () async {
      when(() => atClient.enrollmentId).thenReturn('e1');
      when(
        () => enrollments.fetchEnrollmentRequests(
          enrollmentListParams: any(named: 'enrollmentListParams'),
        ),
      ).thenAnswer(
        (_) async => [
          enrollment('e0', {'*': 'rw'}),
          enrollment('e1', {'sshrvd': 'rw', 'relays.sshnp': 'rw'}),
        ],
      );
      expect(
        (await ownGrants(atClient))!.entries.map((e) => '${e.key}:${e.value}'),
        ['sshrvd:rw', 'relays.sshnp:rw'],
      );
    });

    test('an enrollment whose record is not listed throws', () async {
      when(() => atClient.enrollmentId).thenReturn('e1');
      when(
        () => enrollments.fetchEnrollmentRequests(
          enrollmentListParams: any(named: 'enrollmentListParams'),
        ),
      ).thenAnswer(
        (_) async => [
          enrollment('e0', {'*': 'rw'}),
        ],
      );
      await expectLater(
        ownGrants(atClient),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'the atServer listed no record for enrollment e1',
          ),
        ),
      );
    });
  });
}
