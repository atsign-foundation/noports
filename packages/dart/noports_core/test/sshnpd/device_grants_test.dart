import 'package:at_client/at_client.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:test/test.dart';

class MockAtClient extends Mock implements AtClient {}

class MockAtNotification extends Mock implements AtNotification {}

/// Records each auth check a daemon asks for, and refuses it.
class RecordingAuthChecker implements AuthChecker {
  final List<String> asked = [];

  @override
  Future<NPAAuthCheckResponse> mayConnect({
    required String clientAtsign,
  }) async {
    asked.add(clientAtsign);
    return NPAAuthCheckResponse(
      authorized: false,
      message: 'refused by the test',
      permitOpen: [],
    );
  }
}

void main() {
  late MockAtClient atClient;
  late RecordingAuthChecker checker;
  late SshnpdImpl daemon;

  setUp(() {
    atClient = MockAtClient();
    when(() => atClient.getCurrentAtSign()).thenReturn('@d');
    checker = RecordingAuthChecker();
    daemon = SshnpdImpl(
      atClient: atClient,
      username: 'testuser',
      homeDirectory: '/home/testuser',
      device: 'pump',
      managerAtsigns: ['@manager'],
      policyManagerAtsign: '@p'.toAtsign(),
      authChecker: checker,
      sshClient: SupportedSshClient.openssh,
      makeDeviceInfoVisible: false,
      addSshPublicKeys: false,
      localSshdPort: 22,
      sshPublicKeyPermissions: '',
      ephemeralPermissions: '',
      sshAlgorithm: SupportedSshAlgorithm.rsa,
      deviceGroup: 'default',
      version: '1.0.0',
      permitOpen: ['*:*'],
      strict: false,
      clientKeyCheckInterval: Duration.zero,
      requireEnrollmentSignature: false,
    );
  });

  AtNotification notification(String from, String key) {
    final n = MockAtNotification();
    when(() => n.id).thenReturn('notification-1');
    when(() => n.from).thenReturn(from);
    when(() => n.to).thenReturn('@d');
    when(() => n.key).thenReturn(key);
    when(() => n.value).thenReturn('');
    return n;
  }

  group('Given a daemon for "pump" with a policy service', () {
    test(
      '13 A daemon asks no policy check about a message that is not a request',
      () async {
        daemon.logger.logger.level = Level.ALL;
        final records = <LogRecord>[];
        final sub = daemon.logger.logger.onRecord.listen(records.add);
        addTearDown(sub.cancel);
        final keys = [
          ('@p', '@d:ack.1.auth_checks.__rpcs.pump.sshnp@p'),
          ('@c', '@d:ack.1.auth_checks.__rpcs.pump.sshnp@c'),
          ('@c', '@d:x.ping.pump.sshnp@c'),
          ('@c', '@d:pump.sshnp@c'),
          ('@c', '@d:.pump.sshnp@c'),
        ];
        for (final (from, key) in keys) {
          await daemon.clientRequestNotificationHandler(
            notification(from, key),
          );
          expect(checker.asked, isEmpty, reason: key);
        }
        expect(
          records.where(
            (r) =>
                r.level == Level.WARNING &&
                r.message.contains('names no request this daemon handles'),
          ),
          hasLength(keys.length),
        );
      },
    );

    test(
      'a single-label type the daemon does not handle gets no auth check',
      () async {
        await daemon.clientRequestNotificationHandler(
          notification('@c', '@d:heartbeat.pump.sshnp@c'),
        );
        expect(checker.asked, isEmpty);
      },
    );

    test('every request type the daemon handles from a caller who is not a'
        ' manager gets an auth check', () async {
      const types = [
        'privatekey',
        'sshpublickey',
        'sshd',
        'ping',
        'ssh_request',
        'npt_request',
        'relay_latency_request',
      ];
      for (final type in types) {
        await daemon.clientRequestNotificationHandler(
          notification('@c', '@d:$type.pump.sshnp@c'),
        );
      }
      expect(checker.asked, List.filled(types.length, '@c'));
    });
  });
}
