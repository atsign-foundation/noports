import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:noports_core/src/srv/srv_impl.dart';
import 'package:socket_connector/socket_connector.dart';
import 'package:test/test.dart';

/// Each srv mode that relays a connection keeps it open after its client
/// finishes sending, so that an answer sent afterwards still arrives.
void main() {
  final servers = <ServerSocket>[];
  final sockets = <Socket>[];
  SocketConnector? connector;

  tearDown(() async {
    connector?.close();
    connector = null;
    for (final s in sockets) {
      s.destroy();
    }
    sockets.clear();
    for (final s in servers) {
      await s.close();
    }
    servers.clear();
  });

  /// Everything [socket] receives until its far end finishes sending, or
  /// what went wrong, within 5 seconds.
  Future<String> receivedBy(Socket socket) => utf8.decoder
      .bind(socket)
      .join()
      .catchError((Object e) => 'error: $e')
      .timeout(
        const Duration(seconds: 5),
        onTimeout: () => 'still open after 5 seconds',
      );

  /// Sends a request on [socket], finishes sending, and returns what it
  /// receives after that.
  Future<String> answerAfterFinishing(Socket socket) {
    final answer = receivedBy(socket);
    socket.write('request');
    unawaited(socket.close().catchError((_) {}));
    return answer;
  }

  /// A server whose connections, once their request has been read to its
  /// end, are sent `answer` and closed. With [controlFirst] the first
  /// connection is a control channel which only listens.
  Future<ServerSocket> answeringServer({bool controlFirst = false}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    servers.add(server);
    var accepted = 0;
    server.listen((socket) {
      sockets.add(socket);
      if (controlFirst && accepted++ == 0) {
        socket.listen((_) {}, onError: (_) {});
        return;
      }
      socket.listen(
        (_) {},
        onError: (_) {},
        onDone: () {
          socket.write('answer');
          unawaited(socket.close().catchError((_) {}));
        },
      );
    });
    return server;
  }

  Future<Socket> connectTo(int port) async {
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    sockets.add(socket);
    return socket;
  }

  SrvImplDart srv(
    int streamingPort, {
    required int localPort,
    required bool bindLocalPort,
    bool multi = false,
  }) => SrvImplDart(
    '127.0.0.1',
    streamingPort,
    localPort: localPort,
    localHost: '127.0.0.1',
    bindLocalPort: bindLocalPort,
    relayAuthenticator: null,
    multi: multi,
    detached: false,
    timeout: const Duration(seconds: 10),
  );

  group('Given an sshnp client\'s srv carrying one connection,', () {
    test('when the local client finishes sending, then an answer the far end'
        ' sends afterwards still reaches it.', () async {
      final far = await answeringServer();
      connector = await srv(far.port, localPort: 0, bindLocalPort: true).run();

      final client = await connectTo(connector!.sideAPort!);

      expect(await answerAfterFinishing(client), 'answer');
    });
  });

  group('Given an npt client\'s srv without end-to-end encryption,', () {
    test('when the local client finishes sending, then an answer the far end'
        ' sends afterwards still reaches it.', () async {
      final relay = await answeringServer(controlFirst: true);
      connector = await srv(
        relay.port,
        localPort: 0,
        bindLocalPort: true,
        multi: true,
      ).run();

      final client = await connectTo(connector!.sideAPort!);

      expect(await answerAfterFinishing(client), 'answer');
    });
  });

  group('Given a daemon\'s srv in single mode,', () {
    test('when the client finishes sending, then an answer the device\'s'
        ' service sends afterwards still reaches the client.', () async {
      final service = await answeringServer();
      final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      servers.add(relay);
      final arrived = relay.first;
      connector = await srv(
        relay.port,
        localPort: service.port,
        bindLocalPort: false,
      ).run();
      final client = await arrived;
      sockets.add(client);

      expect(await answerAfterFinishing(client), 'answer');
    });
  });
}
