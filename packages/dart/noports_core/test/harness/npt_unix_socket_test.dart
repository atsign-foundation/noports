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

void main() {
  /// A short, symlink-free directory, deleted after the test.
  Directory tempDir() {
    final dir = Directory(
      Directory.systemTemp.createTempSync('npu').resolveSymbolicLinksSync(),
    );
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    return dir;
  }

  InternetAddress unix(String path) =>
      InternetAddress(path, type: InternetAddressType.unix);

  /// An echo server listening on the unix socket at [path].
  Future<ServerSocket> startUnixEchoServer(String path) async {
    final server = await ServerSocket.bind(unix(path), 0);
    server.listen((s) => s.listen(s.add, onDone: s.destroy));
    addTearDown(server.close);
    return server;
  }

  /// An inline npt from the client atSign, closed after the test.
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

  /// Sends [message] to [address]:[port] and returns what comes back.
  Future<String> roundTrip(
    InternetAddress address,
    int port,
    String message,
  ) async {
    final socket = await Socket.connect(address, port);
    addTearDown(socket.destroy);
    final received = StringBuffer();
    final gotAll = Completer<void>();
    socket.listen((bytes) {
      received.write(utf8.decode(bytes));
      if (received.length >= message.length && !gotAll.isCompleted) {
        gotAll.complete();
      }
    });
    socket.write(message);
    await gotAll.future.timeout(const Duration(seconds: 10));
    return received.toString();
  }

  String mode(String path) =>
      (FileStat.statSync(path).mode & 0x1ff).toRadixString(8);

  test(
    'a tunnel from a unix socket to a unix socket carries bytes both ways',
    () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      final entryPath = '${dir.path}/links/entry.sock';
      final harness = NoPortsHarness.create();
      await startUnixEchoServer(exitPath);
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

      expect(await npt.run(), 0, reason: 'a unix socket has no port');

      expect(
        await roundTrip(unix(entryPath), 0, 'hello through the sockets'),
        'hello through the sockets',
      );
      expect(mode(entryPath), '600');
      expect(mode('${dir.path}/links'), '700');

      await npt.close();
      expect(
        FileSystemEntity.typeSync(entryPath),
        FileSystemEntityType.notFound,
        reason: 'the entry socket is removed when the session ends',
      );
    },
  );

  test(
    'a tunnel from a TCP port to a unix socket carries bytes both ways',
    () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      final harness = NoPortsHarness.create();
      await startUnixEchoServer(exitPath);
      await harness.startRelay();
      await harness.startDaemon(
        permitOpen: [UnixSocket.hostFor(exitPath)],
        unixSockets: true,
      );
      final npt = await nptTo(
        harness,
        remoteHost: UnixSocket.hostFor(exitPath),
        remotePort: 0,
        localHost: '127.0.0.1',
      );

      final localPort = await npt.run();

      expect(
        await roundTrip(InternetAddress.loopbackIPv4, localPort, 'tcp to unix'),
        'tcp to unix',
      );
    },
  );

  test(
    'a tunnel from a unix socket to a TCP port carries bytes both ways',
    () async {
      final dir = tempDir();
      final entryPath = '${dir.path}/entry.sock';
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await harness.startDaemon(permitOpen: ['127.0.0.1:${echo.port}']);
      final npt = await nptTo(
        harness,
        remoteHost: '127.0.0.1',
        remotePort: echo.port,
        localHost: UnixSocket.hostFor(entryPath),
      );

      await npt.run();

      expect(await roundTrip(unix(entryPath), 0, 'unix to tcp'), 'unix to tcp');
    },
  );

  test('a stale entry socket is replaced', () async {
    final dir = tempDir();
    final entryPath = '${dir.path}/entry.sock';
    // Leaves its socket behind, as a process which was killed would
    final result = Process.runSync(Platform.resolvedExecutable, [
      'test/harness/leave_stale_socket.dart',
      entryPath,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      FileSystemEntity.typeSync(entryPath),
      FileSystemEntityType.unixDomainSock,
    );
    final harness = NoPortsHarness.create();
    final echo = await startEchoServer();
    await harness.startRelay();
    await harness.startDaemon(permitOpen: ['127.0.0.1:${echo.port}']);
    final npt = await nptTo(
      harness,
      remoteHost: '127.0.0.1',
      remotePort: echo.port,
      localHost: UnixSocket.hostFor(entryPath),
    );

    await npt.run();

    expect(await roundTrip(unix(entryPath), 0, 'fresh'), 'fresh');
  });

  test('an entry socket which is in use is left alone', () async {
    final dir = tempDir();
    final entryPath = '${dir.path}/entry.sock';
    await startUnixEchoServer(entryPath);

    await expectLater(
      UnixSocket.prepareEntry(entryPath),
      throwsA(isA<StateError>()),
    );
    expect(await roundTrip(unix(entryPath), 0, 'still mine'), 'still mine');
  });

  test(
    'a session whose entry socket is in use fails with a plain error',
    () async {
      final dir = tempDir();
      final entryPath = '${dir.path}/entry.sock';
      await startUnixEchoServer(entryPath);
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await harness.startDaemon(permitOpen: ['127.0.0.1:${echo.port}']);
      final npt = await nptTo(
        harness,
        remoteHost: '127.0.0.1',
        remotePort: echo.port,
        localHost: UnixSocket.hostFor(entryPath),
      );

      await expectLater(
        npt.run(),
        throwsA(
          isA<SshnpError>().having(
            (e) => e.toString(),
            'message',
            contains('in use by another process'),
          ),
        ),
      );
      expect(await roundTrip(unix(entryPath), 0, 'still mine'), 'still mine');
    },
  );

  test(
    'a file which is not a socket is never replaced by an entry socket',
    () async {
      final dir = tempDir();
      final file = File('${dir.path}/precious')..writeAsStringSync('keep me');

      await expectLater(
        UnixSocket.prepareEntry(file.path),
        throwsA(isA<StateError>()),
      );
      expect(file.readAsStringSync(), 'keep me');
    },
  );

  group('the daemon refuses a unix socket', () {
    Future<void> expectRefused({
      required String requestedPath,
      required List<String> permitOpen,
      bool unixSockets = true,
    }) async {
      final harness = NoPortsHarness.create();
      await harness.startRelay();
      await harness.startDaemon(
        permitOpen: permitOpen,
        unixSockets: unixSockets,
      );
      final npt = await nptTo(
        harness,
        remoteHost: UnixSocket.hostFor(requestedPath),
        remotePort: 0,
        localHost: '127.0.0.1',
      );

      await expectLater(
        npt.run(),
        throwsA(
          isA<SshnpError>().having(
            (e) => e.toString(),
            'message',
            contains('denied'),
          ),
        ),
      );
    }

    test(
      'which is listed, when it was not started with unix sockets on',
      () async {
        final dir = tempDir();
        final exitPath = '${dir.path}/exit.sock';
        await startUnixEchoServer(exitPath);

        await expectRefused(
          requestedPath: exitPath,
          permitOpen: [UnixSocket.hostFor(exitPath)],
          unixSockets: false,
        );
      },
    );

    test('which permit-open covers only by wildcard', () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      await startUnixEchoServer(exitPath);

      await expectRefused(
        requestedPath: exitPath,
        permitOpen: [
          '*:*',
          '*:0',
          'unix:*',
          '${UnixSocket.hostFor(exitPath)}:*',
        ],
      );
    });

    test('other than the one listed', () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      await startUnixEchoServer(exitPath);
      await startUnixEchoServer('${dir.path}/other.sock');

      await expectRefused(
        requestedPath: exitPath,
        permitOpen: [UnixSocket.hostFor('${dir.path}/other.sock')],
      );
    });

    test('reached through a listed path which is now a symlink', () async {
      final dir = tempDir();
      final valuable = '${dir.path}/valuable.sock';
      final listed = '${dir.path}/app.sock';
      await startUnixEchoServer(valuable);
      Link(listed).createSync(valuable);

      await expectRefused(
        requestedPath: listed,
        permitOpen: [UnixSocket.hostFor(listed)],
      );
    });

    test('reached by a path with .. in it', () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      await startUnixEchoServer(exitPath);
      final devious = '${dir.path}/../${dir.path.split('/').last}/exit.sock';

      await expectRefused(
        requestedPath: devious,
        permitOpen: [UnixSocket.hostFor(devious)],
      );
    });
  });

  group('a unix socket path is rejected when', () {
    test('it is in the abstract namespace', () {
      expect(() => UnixSocket.validatePath('@hidden'), throwsArgumentError);
      expect(
        () => UnixSocket.validatePath('\u0000hidden'),
        throwsArgumentError,
      );
    });

    test('it is too long to bind', () {
      final tooLong = '/${'a' * UnixSocket.maxPathBytes}';
      expect(() => UnixSocket.validatePath(tooLong), throwsArgumentError);
      expect(
        () => UnixSocket.validatePath(tooLong.substring(1)),
        returnsNormally,
      );
    });

    test('it is relative, at the exit', () {
      expect(
        () => UnixSocket.validatePath('a.sock', requireAbsolute: true),
        throwsArgumentError,
      );
    });
  });
}
