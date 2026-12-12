import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/srv/relay_authenticators.dart';
import 'package:noports_core/src/srvd/isolates/port_pair_isolate.dart';
import 'package:noports_core/src/srvd/isolates/shared_single_port_isolate.dart';
import 'package:noports_core/src/srvd/isolates/types.dart';
import 'package:noports_core/src/srvd/srvd_impl.dart';
import 'package:noports_core/src/srvd/srvd_params.dart';
import 'package:noports_core/src/srvd/srvd_session_params.dart';
import 'package:socket_connector/socket_connector.dart';
import 'package:test/test.dart';

import '../sshnp/sshnp_mocks.dart';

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

  /// Registers the scenarios about srvd started from the command line, which
  /// share a rig.
  void srvdStartedFromTheCommandLine() {
    const pairSession = 'S';
    const session443 = '51000000-0000-4000-8000-000000000001';
    final signingKP = RsaKeyPair.generate(keySize: 2048);
    final sockets = <Socket>[];
    late MockAtClient atClient;
    late Directory dir;

    void buildRig() {
      atClient = MockAtClient();
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference());
      final notificationService = MockNotificationService();
      when(
        () => notificationService.subscribe(
          regex: any(named: 'regex'),
          shouldDecrypt: any(named: 'shouldDecrypt'),
        ),
      ).thenAnswer((_) => StreamController<AtNotification>().stream);
      when(() => atClient.notificationService).thenReturn(notificationService);
      dir = Directory.systemTemp.createTempSync('half_close_timeout');
    }

    void disposeRig() {
      for (final s in sockets) {
        s.destroy();
      }
      sockets.clear();
      dir.deleteSync(recursive: true);
    }

    /// A relay started as `srvd` is, from [flags] and the options that
    /// bind its port-443 worker to a port that was free a moment ago.
    Future<SrvdImpl> relayStartedWith(List<String> flags) async {
      final keys = File('${dir.path}/@relay_key.atKeys')..createSync();
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port443 = probe.port;
      await probe.close();
      final relay = await SrvdImpl.fromCommandLineArgs([
        '-a', '@relay', '-i', '127.0.0.1', '-k', keys.path,
        '--443', '--443-bind-port', '$port443', ...flags,
      ], atClient: atClient) as SrvdImpl;
      await relay.init();
      await relay.run();
      addTearDown(relay.stop);
      return relay;
    }

    /// What [client] receives once it has sent a request and finished
    /// sending, from a device which answers when its request has ended.
    Future<String> answerReceivedBy(
      Stream<Uint8List> clientReads,
      Socket client,
      Stream<Uint8List> deviceReads,
      Socket device,
    ) async {
      deviceReads.listen(
        (_) {},
        onError: (_) {},
        onDone: () {
          device.write('answer');
          unawaited(device.close().catchError((_) {}));
        },
      );
      final answer = utf8.decoder
          .bind(clientReads)
          .join()
          .catchError((Object e) => 'error: $e')
          .timeout(
            const Duration(seconds: 5),
            onTimeout: () => 'still open after 5 seconds',
          );
      client.write('request');
      unawaited(client.close().catchError((_) {}));
      return answer;
    }

    /// The worker binds its port after it has told main it exists, so this
    /// connects as soon as the port accepts.
    Future<Socket> connectWhenListening(int port) async {
      final giveUp = DateTime.now().add(const Duration(seconds: 5));
      while (true) {
        try {
          return await Socket.connect(InternetAddress.loopbackIPv4, port);
        } on SocketException {
          if (DateTime.now().isAfter(giveUp)) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
    }

    Future<String> answerViaPortPair(SrvdImpl relay) async {
      final ((portA, portB), _, _) = await relay.spawnNewPortPairIsolate(
        SrvdSessionParams(
          sessionId: pairSession,
          atSignA: '@alice',
          atSignB: '@bob',
          rvdNonce: 'rvd nonce',
          relayAuthModes: null,
          only443: false,
          multipleAcksOk: true,
          preFetch: const [],
          sendJsonResponse: true,
        ),
      );
      final client = await Socket.connect(InternetAddress.loopbackIPv4, portA);
      final device = await Socket.connect(InternetAddress.loopbackIPv4, portB);
      sockets.addAll([client, device]);
      return answerReceivedBy(client, client, device, device);
    }

    Future<String> answerVia443(SrvdImpl relay) async {
      final relayAuthAesKey = AESKey.generate(32).key;
      relay.preFetched[session443] = {
        for (final atSign in ['@alice', '@bob'])
          '_apsk.e.a.__e$atSign': signingKP.atPublicKey.publicKey,
      };
      relay.toIsolate443!.send(
        IIRequest.create(
          'start',
          SrvdSessionParams(
            sessionId: session443,
            atSignA: '@alice',
            atSignB: '@bob',
            authenticateSocketA: true,
            authenticateSocketB: true,
            rvdNonce: 'rvd nonce',
            relayAuthMode: RelayAuthMode.escr,
            relayAuthAesKey: relayAuthAesKey,
            relayAuthModes: null,
            only443: true,
            multipleAcksOk: true,
            preFetch: const [],
            sendJsonResponse: true,
          ),
        ),
      );
      Future<(Socket, Stream<Uint8List>)> connectAs(
        String signer, {
        required bool isSideA,
      }) async {
        final socket = await connectWhenListening(relay.localBindPort443);
        sockets.add(socket);
        final (_, stream) = await RelayAuthenticatorESCR(
          sessionId: session443,
          relayAuthAesKey: relayAuthAesKey,
          publicSigningKeyUri: '_apsk.e.a.__e$signer',
          publicSigningKey: signingKP.atPublicKey.publicKey,
          privateSigningKey: signingKP.atPrivateKey.privateKey,
          signingAlgo: SigningAlgoType.rsa2048,
          isSideA: isSideA,
        ).authenticate(socket);
        return (socket, stream!);
      }

      final (client, clientReads) = await connectAs('@alice', isSideA: true);
      final (device, deviceReads) = await connectAs('@bob', isSideA: false);
      return answerReceivedBy(clientReads, client, deviceReads, device);
    }

    group(
      'Given srvd started from the command line with no'
      ' `--half-close-timeout-secs`,',
      () {
        setUp(buildRig);
        tearDown(disposeRig);

        test(
          'when a client finishes sending, then an answer sent afterwards is'
          ' relayed.',
          () async {
            final relay = await relayStartedWith([]);

            expect(await answerViaPortPair(relay), 'answer');
            expect(await answerVia443(relay), 'answer');
          },
        );
      },
    );

    group(
      'Given srvd started from the command line with'
      ' `--half-close-timeout-secs 0`,',
      () {
        setUp(buildRig);
        tearDown(disposeRig);

        test(
          'when a client finishes sending, then the connection closes and an'
          ' answer sent afterwards is not relayed.',
          () async {
            final relay = await relayStartedWith([
              '--half-close-timeout-secs',
              '0',
            ]);

            expect(await answerViaPortPair(relay), isEmpty);
            expect(await answerVia443(relay), isEmpty);
          },
        );
      },
    );
  }

  srvdStartedFromTheCommandLine();
}
