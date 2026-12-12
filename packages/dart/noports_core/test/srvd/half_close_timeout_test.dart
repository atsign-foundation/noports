import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/srvd/isolates/port_pair_isolate.dart';
import 'package:noports_core/src/srvd/isolates/shared_single_port_isolate.dart';
import 'package:noports_core/src/srvd/isolates/types.dart';
import 'package:noports_core/src/srvd/srvd_params.dart';
import 'package:noports_core/src/srvd/srvd_session_params.dart';
import 'package:socket_connector/socket_connector.dart';
import 'package:test/test.dart';

void main() {
  group('--half-close-timeout-secs', () {
    Future<SrvdParams> parse([String? secs]) => SrvdParams.fromArgs([
      '-a',
      '@relay',
      '-i',
      '127.0.0.1',
      if (secs != null) ...['--half-close-timeout-secs', secs],
    ]);

    test('defaults to the 2 minutes the client and daemon wait', () async {
      expect(SrvdParams.maxHalfCloseTimeoutSecs, 120);
      expect((await parse()).halfCloseTimeoutSecs, 120);
    });

    test('waits no longer than socket_connector allows', () {
      // A socket_connector that lowered its cap would otherwise turn every
      // tunnel construction into a runtime ArgumentError.
      expect(tunnelHalfCloseTimeout,
          lessThanOrEqualTo(SocketConnector.maxHalfCloseTimeout));
    });

    test('accepts 0 to 120', () async {
      expect((await parse('0')).halfCloseTimeoutSecs, 0);
      expect((await parse('30')).halfCloseTimeoutSecs, 30);
      expect((await parse('120')).halfCloseTimeoutSecs, 120);
    });

    test('refuses more than 120, or a negative', () async {
      await expectLater(
        parse('121'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('must be at most 120'),
          ),
        ),
      );
      await expectLater(
        parse('-1'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('must not be negative'),
          ),
        ),
      );
    });
  });

  group('the relay workers', () {
    final ports = <ReceivePort>[];
    tearDown(() {
      for (final p in ports) {
        p.close();
      }
      ports.clear();
    });

    SendPort toMain() {
      final port = ReceivePort();
      ports.add(port);
      return port.sendPort;
    }

    test('checkedHalfCloseTimeout allows zero to 2 minutes only', () {
      expect(checkedHalfCloseTimeout(Duration.zero), Duration.zero);
      expect(
        checkedHalfCloseTimeout(tunnelHalfCloseTimeout),
        tunnelHalfCloseTimeout,
      );
      expect(
        () => checkedHalfCloseTimeout(const Duration(seconds: 121)),
        throwsArgumentError,
      );
      expect(
        () => checkedHalfCloseTimeout(const Duration(seconds: -1)),
        throwsArgumentError,
      );
    });

    test('a port pair worker refuses a half-close timeout over 2 minutes', () {
      expect(
        () => PortPairWorker(
          toMain: toMain(),
          logTraffic: false,
          verbose: false,
          loggingTag: 'half-close test',
          halfCloseTimeout: const Duration(minutes: 3),
        ),
        throwsArgumentError,
      );
    });

    test(
      'a single port worker refuses a half-close timeout over 2 minutes',
      () {
        expect(
          () => SinglePortWorker(
            toMain: toMain(),
            logTraffic: false,
            verbose: false,
            loggingTag: 'half-close test',
            address: '127.0.0.1',
            useTLS: false,
            bindPort: 0,
            halfCloseTimeout: const Duration(minutes: 3),
          ),
          throwsArgumentError,
        );
      },
    );
  });

  group('a port pair session whose client half-closes', () {
    late ReceivePort toMain;
    late PortPairWorker worker;
    final sockets = <Socket>[];

    tearDown(() {
      for (final s in sockets) {
        s.destroy();
      }
      sockets.clear();
      worker.connector?.close();
      worker.fromMain.close();
      toMain.close();
    });

    /// What the client reads back when it sends a request, half-closes, and
    /// the device answers once it has read the end of the request.
    Future<String> answerAfterHalfClose(Duration halfCloseTimeout) async {
      toMain = ReceivePort()..listen((_) {});
      worker = PortPairWorker(
        toMain: toMain.sendPort,
        logTraffic: false,
        verbose: false,
        loggingTag: 'half-close test',
        halfCloseTimeout: halfCloseTimeout,
      );
      await worker.startSession(
        IIRequest.create(
          'start',
          SrvdSessionParams(
            sessionId: 'S',
            atSignA: '@alice',
            atSignB: '@bob',
            rvdNonce: 'rvd nonce',
            relayAuthModes: null,
            only443: false,
            multipleAcksOk: true,
            preFetch: const [],
            sendJsonResponse: true,
          ),
        ),
      );
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        worker.portA!,
      );
      final device = await Socket.connect(
        InternetAddress.loopbackIPv4,
        worker.portB!,
      );
      sockets.addAll([client, device]);

      unawaited(
        device.drain<void>().then((_) async {
          // The whole request has arrived; answer it, a little later.
          await Future<void>.delayed(const Duration(milliseconds: 300));
          device.write('answer');
          await device.flush().catchError((_) {});
          await device.close().catchError((_) {});
        }, onError: (_) {}),
      );

      final answer = StringBuffer();
      final done = client
          .listen((d) => answer.write(String.fromCharCodes(d)))
          .asFuture<void>()
          .catchError((_) {});
      client.write('request');
      await client.close();
      await done.timeout(const Duration(seconds: 5), onTimeout: () {});
      return answer.toString();
    }

    test('gets the answer with the default timeout', () async {
      expect(await answerAfterHalfClose(tunnelHalfCloseTimeout), 'answer');
    });

    test(
      'gets nothing with a timeout of 0, which closes on the first end',
      () async {
        expect(await answerAfterHalfClose(Duration.zero), isEmpty);
      },
    );
  });
}
