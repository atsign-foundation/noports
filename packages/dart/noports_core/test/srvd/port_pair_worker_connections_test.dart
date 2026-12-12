import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/srvd/isolates/port_pair_isolate.dart';
import 'package:noports_core/src/srvd/isolates/shared_single_port_isolate.dart';
import 'package:noports_core/src/srvd/isolates/types.dart';
import 'package:noports_core/src/srvd/srvd_session_params.dart';
import 'package:socket_connector/socket_connector.dart';
import 'package:test/test.dart';

void main() {
  const flush = Duration(milliseconds: 500);
  late ReceivePort toMain;
  late List<IIRequest> reports;
  late PortPairWorker worker;
  final sockets = <Socket>[];

  SrvdSessionParams session() => SrvdSessionParams(
        sessionId: 'S',
        atSignA: '@alice',
        atSignB: '@bob',
        rvdNonce: 'rvd nonce',
        relayAuthModes: null,
        only443: false,
        multipleAcksOk: true,
        preFetch: const [],
        sendJsonResponse: true,
      );

  /// A worker for session S whose reports land in [reports] once [listen]
  /// has been called.
  Future<void> start({
    bool listen = true,
    Duration closeFlushTimeout = flush,
    Duration connectorTimeout = const Duration(seconds: 1),
    Duration halfCloseTimeout = tunnelHalfCloseTimeout,
  }) async {
    toMain = ReceivePort();
    reports = [];
    if (listen) {
      toMain.listen((m) {
        if (m is IIRequest) reports.add(m);
      });
    }
    worker = PortPairWorker(
      toMain: toMain.sendPort,
      logTraffic: false,
      verbose: false,
      loggingTag: 'port pair connections test',
      closeFlushTimeout: closeFlushTimeout,
      connectorTimeout: connectorTimeout,
      halfCloseTimeout: halfCloseTimeout,
    );
    await worker.startSession(IIRequest.create('start', session()));
  }

  tearDown(() async {
    for (final s in sockets) {
      s.destroy();
    }
    sockets.clear();
    worker.connector?.close();
    worker.fromMain.close();
    toMain.close();
  });

  /// A client socket on side A and a device socket on side B, which the
  /// connector pairs.
  Future<(Socket, Socket)> pair() async {
    final client =
        await Socket.connect(InternetAddress.loopbackIPv4, worker.portA!);
    final device =
        await Socket.connect(InternetAddress.loopbackIPv4, worker.portB!);
    sockets.addAll([client, device]);
    return (client, device);
  }

  /// The [nth] report of [type], waiting up to 5 seconds for it.
  Future<IIRequest> report(String type, {int nth = 1}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      final of = reports.where((r) => r.type == type).toList();
      if (of.length >= nth) return of[nth - 1];
      await Future.delayed(const Duration(milliseconds: 10));
    }
    fail('no $type report (${reports.map((r) => r.type).toList()})');
  }

  /// Completes once [socket] has received [count] bytes.
  Future<void> received(Socket socket, int count) {
    final done = Completer<void>();
    var got = 0;
    socket.listen((data) {
      got += data.length;
      if (got >= count && !done.isCompleted) done.complete();
    });
    return done.future.timeout(const Duration(seconds: 5));
  }

  /// A session one of whose sides has stopped reading, with [sent] bytes
  /// from the other on their way to it, in a worker that gives a closing
  /// side the default 30 seconds to take its pending data. Returns the side
  /// that sends, then the one that has stopped reading.
  Future<(Socket, Socket)> withDataWaiting(
    int sent, {
    bool forTheDevice = true,
  }) async {
    await start(closeFlushTimeout: SocketConnector.defaultCloseFlushTimeout);
    final (client, device) = await pair();
    await report('newConnection');
    final (sender, stalled) = forTheDevice ? (client, device) : (device, client);
    unawaited(sender.done.then((_) {}, onError: (_) {}));
    sender.add(List<int>.filled(sent, 7));
    await Future<void>.delayed(const Duration(seconds: 1));
    return (sender, stalled);
  }

  /// Whether [socket], which reads nothing, finds within [within], a second
  /// unless given, that its far end has gone: a write to it fails.
  Future<bool> findsItsSocketClosed(
    Socket socket, {
    Duration within = const Duration(seconds: 1),
  }) async {
    var gone = false;
    unawaited(socket.done.then((_) => gone = true, onError: (_) => gone = true));
    final DateTime giveUp = DateTime.now().add(within);
    while (!gone && DateTime.now().isBefore(giveUp)) {
      try {
        socket.add([0]);
      } catch (_) {
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return gone;
  }

  Future<void> endForAWithdrawnKey() =>
      worker.reqHandlers['end']!(IIRequest.create('end', null));

  test(
      'A session ended for a withdrawn key has its sockets closed at once',
      () async {
    const int sent = 64 * 1024 * 1024;
    final (client, device) = await withDataWaiting(sent);
    final clientClosed = client
        .listen((_) {}, onError: (_) {})
        .asFuture<void>()
        .catchError((_) {});

    final stopwatch = Stopwatch()..start();
    await endForAWithdrawnKey();
    await clientClosed.timeout(const Duration(seconds: 5));
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(
        await findsItsSocketClosed(device,
            within: const Duration(seconds: 1) - stopwatch.elapsed),
        isTrue,
        reason: 'the side that reads nothing has lost its socket too, within'
            ' the same second');
    var took = 0;
    await device
        .listen((data) => took += data.length, onError: (_) {})
        .asFuture<void>()
        .catchError((_) {})
        .timeout(const Duration(seconds: 5));

    expect(took, lessThan(sent),
        reason: 'what was still waiting for the device was dropped');
  });

  test(
      'A session stopped without ending gives a side that has stopped reading'
      ' the data already waiting for it', () async {
    const int sent = 64 * 1024 * 1024;
    final (_, device) = await withDataWaiting(sent);

    await worker.stop();

    expect(await findsItsSocketClosed(device), isFalse,
        reason: 'its socket is still open a second after the stop');
    var took = 0;
    await device
        .listen((data) => took += data.length, onError: (_) {})
        .asFuture<void>()
        .catchError((_) {})
        .timeout(const Duration(seconds: 20));
    expect(took, greaterThan(0),
        reason: 'the device took the data that was waiting for it, which an end'
            ' drops');
  });

  test(
      'Given a live session whose client side has stopped reading, when it'
      ' is ended for a withdrawn key, then the client side\'s socket is'
      ' closed within a second', () async {
    final (_, client) =
        await withDataWaiting(64 * 1024 * 1024, forTheDevice: false);

    await endForAWithdrawnKey();

    expect(await findsItsSocketClosed(client), isTrue);
  });

  Future<void> waitUntil(bool Function() condition) async {
    final DateTime giveUp = DateTime.now().add(const Duration(seconds: 5));
    while (!condition() && DateTime.now().isBefore(giveUp)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  group('Given a port-pair worker with a connection one side has half-closed,',
      () {
    test(
        'when the session is ended, then that connection is cut short (its'
        ' read side has ended) rather than left to the half-close timeout.',
        () async {
      await start();
      final (client, _) = await pair();
      await report('newConnection');
      await client.close();
      bool halfClosed() =>
          worker.connector!.connections.isNotEmpty &&
          worker.connector!.connections.every((c) => c.sideA.readEnded);
      await waitUntil(halfClosed);
      expect(halfClosed(), isTrue,
          reason: 'the client has finished and the connection stays open,'
              ' waiting on its device for up to the half-close timeout');
      expect(reports.where((r) => r.type == 'connectionClosed'), isEmpty,
          reason: 'the control: nothing has closed it yet');

      final stopwatch = Stopwatch()..start();
      await endForAWithdrawnKey();
      await report('connectionClosed');

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)),
          reason: 'ending the session closes it without waiting out the'
              ' half-close timeout');
    });
  });

  group(
      'Given a port-pair worker with a zero half-close timeout and a'
      ' connection whose client has closed while data still waits for its'
      ' device,', () {
    test(
        'when the session is ended for a withdrawn key, then the connection is'
        ' closed within a second.', () async {
      // NOTE: this relies on two things: the host's socket buffers hold less
      // than 32 MiB, so the device side cannot drain what the device does not
      // read; and the relay reads all 32 MiB within socket_connector's
      // one-second flush window, since it stops reading when that runs out.
      final int highWaterMark = SocketConnector.bufferHighWaterMark;
      SocketConnector.bufferHighWaterMark = 1 << 30;
      addTearDown(() => SocketConnector.bufferHighWaterMark = highWaterMark);
      const int sent = 32 * 1024 * 1024;
      await start(
        closeFlushTimeout: SocketConnector.defaultCloseFlushTimeout,
        halfCloseTimeout: Duration.zero,
      );
      final (client, _) = await pair();
      await report('newConnection');
      final connection = worker.connector!.connections.single;
      client.add(Uint8List(sent));
      unawaited(client.close().catchError((_) {}));
      await waitUntil(() => connection.sideA.closedAt != null);
      expect(connection.sideA.rcvd, sent,
          reason: 'the relay has read everything the client sent');
      expect(connection.sideA.closedAt, isNotNull);
      expect(connection.sideB.closedAt, isNull,
          reason: 'the device side is still draining what the device has not'
              ' read');
      expect(worker.connector!.connections, isEmpty,
          reason: 'the connection is ending');
      expect(reports.where((r) => r.type == 'connectionClosed'), isEmpty,
          reason: 'the control: nothing has closed it yet');

      final stopwatch = Stopwatch()..start();
      await endForAWithdrawnKey();
      await report('connectionClosed');

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)),
          reason: 'its 30 seconds to drain are cut short');
    });
  });

  test(
      'Given a session whose connector waits 30 seconds for a connection,'
      ' when it is ended for a withdrawn key, then its connector closes at'
      ' once', () async {
    await start(connectorTimeout: SocketConnector.defaultTimeout);
    await pair();
    await report('newConnection');

    await endForAWithdrawnKey();

    expect(worker.connector!.closed, isTrue,
        reason: 'no further socket is accepted on its ports');
  });

  test(
      'A session ended for a withdrawn key is reported complete within a'
      ' second', () async {
    await withDataWaiting(64 * 1024 * 1024);

    final stopwatch = Stopwatch()..start();
    await endForAWithdrawnKey();
    await worker.connector!.done;
    unawaited(worker.tracker!.complete());
    final complete = (await report('sessionComplete')).payload;

    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(complete['bytesClientToDevice'], greaterThan(0));
    expect(complete['connectionsUnclosed'], 0);
  });

  test('A worker reports a connection when its sides pair', () async {
    await start();
    final before = DateTime.timestamp().millisecondsSinceEpoch;

    final (client, device) = await pair();

    final r = await report('newConnection');
    final after = DateTime.timestamp().millisecondsSinceEpoch;
    expect(r.payload['sessionId'], 'S');
    expect(r.payload['index'], 1);
    expect(r.payload['at'], inInclusiveRange(before, after));
    expect(r.payload['client'], {'ip': '127.0.0.1', 'port': client.port});
    expect(r.payload['device'], {'ip': '127.0.0.1', 'port': device.port});
  });

  test('A worker reports a connection when both its sides are destroyed',
      () async {
    await start();
    final (client, device) = await pair();
    final paired = await report('newConnection');
    final deviceGot = received(device, 10);
    final clientGot = received(client, 20);
    client.add(Uint8List(10));
    device.add(Uint8List(20));
    await Future.wait([deviceGot, clientGot]);

    client.destroy();
    device.destroy();

    final r = await report('connectionClosed');
    expect(r.payload['sessionId'], 'S');
    expect(r.payload['index'], 1);
    expect(r.payload['openedAt'], paired.payload['at']);
    expect(r.payload['closedAt'], greaterThanOrEqualTo(paired.payload['at']));
    expect(r.payload['at'], r.payload['closedAt']);
    expect(r.payload['bytesClientToDevice'], 10);
    expect(r.payload['bytesDeviceToClient'], 20);
  });

  test(
      'Connections are numbered in the order they pair and an end names its'
      ' own start', () async {
    await start();
    final (client1, device1) = await pair();
    await report('newConnection');
    await pair();
    final second = await report('newConnection', nth: 2);
    expect(second.payload['index'], 2);

    client1.destroy();
    device1.destroy();

    final r = await report('connectionClosed');
    expect(r.payload['index'], 1);
    await Future.delayed(const Duration(milliseconds: 300));
    expect(reports.where((r) => r.type == 'connectionClosed'), hasLength(1));
    expect(worker.tracker!.openConnections, 1);
  });

  test('Event times are taken in the worker, not when main reads them',
      () async {
    await start(listen: false);
    final t0 = DateTime.timestamp().millisecondsSinceEpoch;
    final (client, device) = await pair();
    await Future.delayed(const Duration(milliseconds: 100));
    client.destroy();
    device.destroy();
    await Future.delayed(const Duration(milliseconds: 300));
    final t1 = DateTime.timestamp().millisecondsSinceEpoch;

    await Future.delayed(const Duration(seconds: 2));
    toMain.listen((m) {
      if (m is IIRequest) reports.add(m);
    });

    final paired = await report('newConnection');
    final closed = await report('connectionClosed');
    expect(paired.payload['at'], inInclusiveRange(t0, t1));
    expect(closed.payload['at'], inInclusiveRange(t0, t1));
  });

  test(
      "sessionComplete follows the last connectionClosed once the connector's"
      ' grace period has passed', () async {
    await start();
    final pairs = [await pair(), await pair(), await pair()];
    await report('newConnection', nth: 3);
    for (final (client, device) in pairs) {
      client.destroy();
      device.destroy();
    }
    await report('connectionClosed', nth: 3);

    await worker.connector!.done.timeout(const Duration(seconds: 5));
    await worker.tracker!.complete();

    final r = await report('sessionComplete');
    expect(r.payload['connections'], 3);
    expect(r.payload['connectionsUnclosed'], 0);
    expect(r.payload['bytesClientToDevice'], 0);
    expect(r.payload['bytesDeviceToClient'], 0);
    final types = reports.map((r) => r.type).toList();
    expect(types.lastIndexOf('connectionClosed'),
        lessThan(types.indexOf('sessionComplete')));
  });

  test(
      'A side whose peer has stopped reading is destroyed within the flush'
      ' bound when the relay closes the connector', () async {
    expect(
      PortPairWorker(
        halfCloseTimeout: tunnelHalfCloseTimeout,
        toMain: ReceivePort().sendPort,
        logTraffic: false,
        verbose: false,
        loggingTag: 'default bound',
      ).closeFlushTimeout,
      SocketConnector.defaultCloseFlushTimeout,
      reason: "a port-pair worker keeps socket_connector's close flush bound",
    );
    expect(
      SinglePortWorker(
        halfCloseTimeout: tunnelHalfCloseTimeout,
        toMain: ReceivePort().sendPort,
        logTraffic: false,
        verbose: false,
        loggingTag: 'default bound',
        address: '127.0.0.1',
        useTLS: false,
        bindPort: 0,
      ).closeFlushTimeout,
      SocketConnector.defaultCloseFlushTimeout,
      reason: "the port-443 worker keeps socket_connector's close flush bound",
    );
    await start();
    final (client, _) = await pair();
    await report('newConnection');
    for (var i = 0; i < 4; i++) {
      client.add(Uint8List(1 << 20));
    }
    await Future.delayed(const Duration(milliseconds: 500));

    final stopwatch = Stopwatch()..start();
    worker.connector!.close();

    final r = await report('connectionClosed');
    stopwatch.stop();
    expect(r.payload['index'], 1);
    expect(stopwatch.elapsed, lessThan(flush + const Duration(seconds: 2)));
  });

  test(
      'A half-closed connection is closed once nothing has been relayed for'
      ' the half-close timeout', () async {
    const halfClose = Duration(seconds: 2);
    await start(halfCloseTimeout: halfClose);
    final (client, device) = await pair();
    await report('newConnection');
    Future<void> ends(Socket socket) => socket
        .listen((_) {}, onError: (_) {})
        .asFuture<void>()
        .catchError((_) {});
    final bothEnded = Future.wait([ends(client), ends(device)]);

    final stopwatch = Stopwatch()..start();
    await client.close();
    await waitUntil(() => worker.connector!.connections
        .every((c) => c.sideA.readEnded));
    expect(worker.connector!.connections, hasLength(1));
    expect(reports.where((r) => r.type == 'connectionClosed'), isEmpty,
        reason: 'the control: a side has finished sending and nothing has'
            ' closed the connection yet');
    final r = await report('connectionClosed');
    stopwatch.stop();

    expect(r.payload['sessionId'], 'S');
    expect(r.payload['index'], 1);
    expect(stopwatch.elapsed, greaterThanOrEqualTo(halfClose),
        reason: 'the connection was held for the half-close timeout');
    expect(stopwatch.elapsed, lessThan(halfClose + const Duration(seconds: 3)),
        reason: 'and closed soon after it');
    await bothEnded.timeout(const Duration(seconds: 2));
  });
}
