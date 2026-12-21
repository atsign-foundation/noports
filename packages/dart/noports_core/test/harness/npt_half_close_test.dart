@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:noports_core/npt.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart';
import 'package:test/test.dart';

import 'noports_harness.dart';

/// A client which sends its request and shuts down the write half of its
/// socket is still relayed the answer, however long after it comes
/// (socket_connector issue 47).
void main() {
  Directory tempDir() {
    final dir = Directory(
      Directory.systemTemp.createTempSync('nph').resolveSymbolicLinksSync(),
    );
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    return dir;
  }

  InternetAddress unix(String path) =>
      InternetAddress(path, type: InternetAddressType.unix);

  /// A server which reads each request to its end, waits [delay], answers
  /// `reply to <request>` and closes.
  Future<ServerSocket> startReplyServer(
    InternetAddress address,
    Duration delay,
  ) async {
    final server = await ServerSocket.bind(address, 0);
    server.listen((socket) async {
      final request = await utf8.decoder.bind(socket).join();
      await Future<void>.delayed(delay);
      socket.write('reply to ${request.trim()}');
      await socket.close();
    });
    addTearDown(server.close);
    return server;
  }

  Future<Npt> nptTo(
    NoPortsHarness harness, {
    required String remoteHost,
    required int remotePort,
    required String localHost,
  }) async {
    final npt = Npt.create(
      params: NptParams(
        clientAtSign: NoPortsHarness.clientAtSign,
        sshnpdAtSign: NoPortsHarness.daemonAtSign,
        srvdAtSign: NoPortsHarness.relayAtSign,
        remoteHost: remoteHost,
        remotePort: remotePort,
        device: NoPortsHarness.device,
        localPort: 0,
        localHost: localHost,
        inline: true,
        timeout: const Duration(seconds: 30),
      ),
      atClient: await harness.openClient(
        NoPortsHarness.clientAtSign,
        namespace: DefaultArgs.namespace,
      ),
    );
    addTearDown(npt.close);
    return npt;
  }

  /// Sends `ping`, shuts down the write half, and returns all that follows.
  Future<String> request(InternetAddress address, int port) async {
    final socket = await Socket.connect(address, port);
    addTearDown(socket.destroy);
    socket.writeln('ping');
    await socket.close();
    return utf8.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 15));
  }

  for (final delayMs in [0, 300, 1500]) {
    test('a unix socket tunnel relays an answer sent ${delayMs}ms after the'
        ' client half-closes', () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      final entryPath = '${dir.path}/entry.sock';
      final harness = NoPortsHarness.create();
      await startReplyServer(unix(exitPath), Duration(milliseconds: delayMs));
      await harness.startRelay();
      await harness.startDaemon(
        permitOpen: [UnixSocket.hostFor(exitPath)],
        unixSockets: true,
      );
      final npt = await nptTo(
        harness,
        remoteHost: UnixSocket.hostFor(exitPath),
        remotePort: 0,
        localHost: UnixSocket.hostFor(entryPath),
      );
      await npt.run();

      expect(await request(unix(entryPath), 0), 'reply to ping');
      // A second connection on the same session works just as well.
      expect(await request(unix(entryPath), 0), 'reply to ping');
    });
  }

  test(
    'a TCP tunnel relays an answer sent after the client half-closes',
    () async {
      final harness = NoPortsHarness.create();
      final server = await startReplyServer(
        InternetAddress.loopbackIPv4,
        const Duration(milliseconds: 300),
      );
      await harness.startRelay();
      // NOTE: '127.0.0.1', not 'localhost': the test dials loopbackIPv4, and
      // 'localhost' may bind or connect ::1 first, depending on resolver
      // order (seen on GitHub's runners), refusing the connection.
      await harness.startDaemon(permitOpen: ['127.0.0.1:${server.port}']);
      final npt = await nptTo(
        harness,
        remoteHost: '127.0.0.1',
        remotePort: server.port,
        localHost: '127.0.0.1',
      );
      final localPort = await npt.run();

      expect(
        await request(InternetAddress.loopbackIPv4, localPort),
        'reply to ping',
      );
    },
  );
}
