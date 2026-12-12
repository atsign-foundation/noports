@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide Atsign, StringBuffer;
import 'package:at_client_cli/at_client_cli.dart' show Atsign;
import 'package:noports_core/events.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/npt.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart';
import 'package:test/test.dart';

import 'noports_harness.dart';

/// A policy service's rules, granting every client [permitOpen].
class _Grants implements NPARequestHandler {
  _Grants(this.permitOpen);

  final List<String> permitOpen;

  @override
  bool hasRulesFor(Atsign daemonAtsign) => true;

  @override
  Future<NPAAuthCheckResponse> doAuthCheck(NPAAuthCheckRequest request) async =>
      NPAAuthCheckResponse(
        authorized: true,
        message: 'allowed',
        permitOpen: permitOpen,
      );
}

/// Whether this process runs as root, which no file mode keeps out.
final bool runningAsRoot =
    Process.runSync('id', ['-u']).stdout.toString().trim() == '0';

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

  group(
    'Given a unix socket with a live listener that this user may not connect'
    ' to',
    () {
      test(
        'when npt is started with `--local-socket` at that path, then npt'
        ' refuses to start and the socket is left in place',
        () async {
          final dir = tempDir();
          final entryPath = '${dir.path}/entry.sock';
          await startUnixEchoServer(entryPath);
          expect(Process.runSync('chmod', ['000', entryPath]).exitCode, 0);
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
                contains('may be in use'),
              ),
            ),
          );
          expect(
            FileSystemEntity.typeSync(entryPath, followLinks: false),
            FileSystemEntityType.unixDomainSock,
            reason: 'the socket is left in place',
          );
        },
        skip: runningAsRoot
            ? 'root may connect to a socket whatever its mode'
            : false,
      );
    },
  );

  group('Given a stale unix socket in a directory this user cannot write to',
      () {
    test(
      'when the entry is prepared, then it refuses with a plain error and'
      ' leaves the socket in place',
      () async {
        final dir = tempDir();
        final entryPath = '${dir.path}/entry.sock';
        final result = Process.runSync(Platform.resolvedExecutable, [
          'test/harness/leave_stale_socket.dart',
          entryPath,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(Process.runSync('chmod', ['500', dir.path]).exitCode, 0);
        addTearDown(() => Process.runSync('chmod', ['700', dir.path]));

        await expectLater(
          UnixSocket.prepareEntry(entryPath),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('could not be replaced'),
            ),
          ),
        );
        expect(
          FileSystemEntity.typeSync(entryPath, followLinks: false),
          FileSystemEntityType.unixDomainSock,
          reason: 'the socket is left in place',
        );
      },
      skip: runningAsRoot ? 'root may remove a file from any directory' : false,
    );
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
        permitOpen: ['*:*', '*:0', 'unix:*'],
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

    test('which permit-open lists by a path with .. in it', () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      await startUnixEchoServer(exitPath);
      final devious = '${dir.path}/../${dir.path.split('/').last}/exit.sock';

      // Such an entry could never match, as a request is compared once its
      // path has been resolved, so the daemon will not start with it
      await expectLater(
        NoPortsHarness.create().startDaemon(
          permitOpen: [UnixSocket.hostFor(devious)],
          unixSockets: true,
        ),
        throwsArgumentError,
      );
    });
  });

  group('Given a client which is no manager, and a policy service', () {
    const policy = '@policy';

    /// A relay, a policy service granting [granted], and a daemon which
    /// permits [exitPath] and [tcpPort] and asks that policy service about
    /// its clients. Returns an npt for [remoteHost]:[remotePort].
    Future<Npt> nptUnderPolicy({
      required List<String> granted,
      required String exitPath,
      required int tcpPort,
      required String remoteHost,
      required int remotePort,
    }) async {
      final harness = NoPortsHarness.create(
        atSigns: {
          NoPortsHarness.clientAtSign,
          NoPortsHarness.daemonAtSign,
          NoPortsHarness.relayAtSign,
          policy,
        },
      );
      await NPAImpl(
        atClient: await harness.openClient(
          policy,
          namespace: DefaultArgs.namespace,
        ),
        homeDirectory: harness.home.path,
        handler: _Grants(granted),
        eventLoggingAtsign: null,
      ).run();
      await harness.startRelay();
      await harness.startDaemon(
        permitOpen: [UnixSocket.hostFor(exitPath), '127.0.0.1:$tcpPort'],
        managerAtsigns: [],
        policyAtSign: policy,
        unixSockets: true,
      );
      return nptTo(
        harness,
        remoteHost: remoteHost,
        remotePort: remotePort,
        localHost: '127.0.0.1',
      );
    }

    test('a policy which names the socket permits it', () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      await startUnixEchoServer(exitPath);
      final echo = await startEchoServer();
      final npt = await nptUnderPolicy(
        granted: [UnixSocket.hostFor(exitPath)],
        exitPath: exitPath,
        tcpPort: echo.port,
        remoteHost: UnixSocket.hostFor(exitPath),
        remotePort: 0,
      );

      final localPort = await npt.run();

      expect(
        await roundTrip(InternetAddress.loopbackIPv4, localPort, 'by name'),
        'by name',
      );
    });

    test('a policy of *:* permits the TCP port but not the socket', () async {
      final dir = tempDir();
      final exitPath = '${dir.path}/exit.sock';
      await startUnixEchoServer(exitPath);
      final echo = await startEchoServer();

      final toSocket = await nptUnderPolicy(
        granted: ['*:*', '*:0', 'unix:*'],
        exitPath: exitPath,
        tcpPort: echo.port,
        remoteHost: UnixSocket.hostFor(exitPath),
        remotePort: 0,
      );
      await expectLater(
        toSocket.run(),
        throwsA(
          isA<SshnpError>().having(
            (e) => e.toString(),
            'message',
            contains('denied based on POLICY'),
          ),
        ),
      );

      final toPort = await nptUnderPolicy(
        granted: ['*:*'],
        exitPath: exitPath,
        tcpPort: echo.port,
        remoteHost: '127.0.0.1',
        remotePort: echo.port,
      );
      final localPort = await toPort.run();
      expect(
        await roundTrip(InternetAddress.loopbackIPv4, localPort, 'tcp'),
        'tcp',
      );
    });
  });

  group(
    'Given a daemon run with `--unix-sockets` whose permit-open names unix'
    ' sockets A and B, and a client whose policy grants only A',
    () {
      const policy = '@policy';
      const events = '@events';

      /// A unix socket server which says [tag] before whatever it echoes,
      /// and counts the connections it accepts.
      Future<int Function()> startTaggedServer(String path, String tag) async {
        int accepted = 0;
        final server = await ServerSocket.bind(unix(path), 0);
        server.listen((s) {
          accepted++;
          s.listen(
            (bytes) => s.add(utf8.encode('$tag:${utf8.decode(bytes)}')),
            onDone: s.destroy,
          );
        });
        addTearDown(server.close);
        return () => accepted;
      }

      /// A daemon, run with unix sockets, that permits [permits] and asks a
      /// policy service which grants [grants]. The function returned gives the
      /// states of the session events the daemon has logged; [onState] is
      /// called with each as it is logged.
      Future<(NoPortsHarness, List<String> Function())> startDaemonFor({
        required List<String> grants,
        required List<String> permits,
        void Function(String state)? onState,
      }) async {
        final harness = NoPortsHarness.create(
          atSigns: {
            NoPortsHarness.clientAtSign,
            NoPortsHarness.daemonAtSign,
            NoPortsHarness.relayAtSign,
            policy,
            events,
          },
        );
        await NPAImpl(
          atClient: await harness.openClient(
            policy,
            namespace: DefaultArgs.namespace,
          ),
          homeDirectory: harness.home.path,
          handler: _Grants(grants),
          eventLoggingAtsign: null,
        ).run();
        await harness.startRelay();
        final states = <String>[];
        await harness.startDaemon(
          permitOpen: permits,
          managerAtsigns: [],
          policyAtSign: policy,
          unixSockets: true,
          configure: (daemon) {
            daemon.elc = AtEventConfig(
              atSign: events.toAtsign(),
              topic: 'events.logging.harness.sshnp',
              ttln: 60000,
            );
            // NOTE: the events are read here and not sent
            daemon.eventLoggerRunning = true;
            daemon.eventStreamController.stream.listen((event) {
              final String state = event.$2.atEventPayload['state'];
              states.add(state);
              onState?.call(state);
            });
          },
        );
        return (harness, () => states);
      }

      /// Waits until the daemon has logged [state].
      Future<void> waitForState(
        List<String> Function() states,
        String state,
      ) async {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (!states().contains(state) && DateTime.now().isBefore(deadline)) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
        expect(states(), contains(state));
      }

      test(
        'when the client requests a symlink that resolves to A when the daemon'
        ' checks it and is re-pointed to B before the daemon connects, then'
        ' the daemon connects to A, and the client does not reach B',
        () async {
          final dir = tempDir();
          final a = '${dir.path}/a.sock';
          final b = '${dir.path}/b.sock';
          final link = '${dir.path}/link.sock';
          final connectionsToA = await startTaggedServer(a, 'A');
          final connectionsToB = await startTaggedServer(b, 'B');
          Link(link).createSync(a);
          final (harness, _) = await startDaemonFor(
            grants: [UnixSocket.hostFor(a)],
            permits: [UnixSocket.hostFor(a), UnixSocket.hostFor(b)],
            onState: (state) {
              if (state == 'approved') Link(link).updateSync(b);
            },
          );
          final npt = await nptTo(
            harness,
            remoteHost: UnixSocket.hostFor(link),
            remotePort: 0,
            localHost: '127.0.0.1',
          );

          final localPort = await npt.run();
          final reply = await roundTrip(
            InternetAddress.loopbackIPv4,
            localPort,
            'hi',
          );

          expect(
            Link(link).targetSync(),
            b,
            reason: 'the link was re-pointed once the daemon approved',
          );
          expect(reply, 'A:hi');
          expect([connectionsToA(), connectionsToB()], [1, 0]);
        },
      );

      test('a client granted only A which requests a symlink to B is refused'
          ' by the policy, and no approval is recorded for the session',
          () async {
        final dir = tempDir();
        final a = '${dir.path}/a.sock';
        final b = '${dir.path}/b.sock';
        final link = '${dir.path}/link.sock';
        final connectionsToA = await startTaggedServer(a, 'A');
        final connectionsToB = await startTaggedServer(b, 'B');
        Link(link).createSync(b);
        final (harness, states) = await startDaemonFor(
          grants: [UnixSocket.hostFor(a)],
          permits: [UnixSocket.hostFor(a), UnixSocket.hostFor(b)],
        );
        final npt = await nptTo(
          harness,
          remoteHost: UnixSocket.hostFor(link),
          remotePort: 0,
          localHost: '127.0.0.1',
        );

        await expectLater(
          npt.run(),
          throwsA(
            isA<SshnpError>().having(
              (e) => e.toString(),
              'message',
              contains('denied based on POLICY'),
            ),
          ),
        );

        await waitForState(states, 'denied');
        expect(states(), isNot(contains('approved')));
        expect([connectionsToA(), connectionsToB()], [0, 0]);
      });

      test('a client granted A and B which requests a symlink to B, which the'
          ' daemon does not list, is refused by the daemon, and no approval'
          ' is recorded for the session', () async {
        final dir = tempDir();
        final a = '${dir.path}/a.sock';
        final b = '${dir.path}/b.sock';
        final link = '${dir.path}/link.sock';
        final connectionsToA = await startTaggedServer(a, 'A');
        final connectionsToB = await startTaggedServer(b, 'B');
        Link(link).createSync(b);
        final (harness, states) = await startDaemonFor(
          grants: [UnixSocket.hostFor(a), UnixSocket.hostFor(b)],
          permits: [UnixSocket.hostFor(a)],
        );
        final npt = await nptTo(
          harness,
          remoteHost: UnixSocket.hostFor(link),
          remotePort: 0,
          localHost: '127.0.0.1',
        );

        await expectLater(
          npt.run(),
          throwsA(
            isA<SshnpError>().having(
              (e) => e.toString(),
              'message',
              contains('denied based on daemon --permit-open'),
            ),
          ),
        );

        await waitForState(states, 'denied');
        expect(states(), isNot(contains('approved')));
        expect([connectionsToA(), connectionsToB()], [0, 0]);
      });

      test('a client granted only A which requests A through a symlinked'
          ' directory is approved and reaches A', () async {
        final dir = tempDir();
        Directory('${dir.path}/real').createSync();
        Link('${dir.path}/alias').createSync('${dir.path}/real');
        final a = '${dir.path}/real/a.sock';
        final b = '${dir.path}/real/b.sock';
        await startTaggedServer(a, 'A');
        await startTaggedServer(b, 'B');
        final (harness, _) = await startDaemonFor(
          grants: [UnixSocket.hostFor(a)],
          permits: [UnixSocket.hostFor(a), UnixSocket.hostFor(b)],
        );
        final npt = await nptTo(
          harness,
          remoteHost: UnixSocket.hostFor('${dir.path}/alias/a.sock'),
          remotePort: 0,
          localHost: '127.0.0.1',
        );

        final localPort = await npt.run();

        expect(
          await roundTrip(InternetAddress.loopbackIPv4, localPort, 'hi'),
          'A:hi',
        );
      });

      test('a client which requests a listed path that is not a socket is'
          ' refused, and no approval is recorded for the session', () async {
        final dir = tempDir();
        final a = '${dir.path}/a.sock';
        final notSocket = File('${dir.path}/b.sock')..writeAsStringSync('x');
        await startTaggedServer(a, 'A');
        final (harness, states) = await startDaemonFor(
          grants: [UnixSocket.hostFor(a), UnixSocket.hostFor(notSocket.path)],
          permits: [UnixSocket.hostFor(a), UnixSocket.hostFor(notSocket.path)],
        );
        final npt = await nptTo(
          harness,
          remoteHost: UnixSocket.hostFor(notSocket.path),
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

        await waitForState(states, 'denied');
        expect(states(), isNot(contains('approved')));
      });
    },
  );

  group('a host which is called unix', () {
    test('is a network host, not a socket', () {
      expect(UnixSocket.isUnixHost('unix'), isFalse);
      expect(UnixSocket.hostProblem('unix'), isNull);
      for (final entry in ['unix:22', 'unix:*', 'unix:0']) {
        expect(UnixSocket.isUnixHost(entry), isFalse, reason: entry);
        expect(UnixSocket.ruleProblem(entry), isNull, reason: entry);
      }
    });

    test('is reached over TCP when permit-open lists it', () async {
      // Nothing here resolves a host called unix, so the session is granted
      // and then fails to connect; what matters is that the daemon read the
      // request, and its permit-open entry, as host and port
      final harness = NoPortsHarness.create();
      await harness.startRelay();
      final daemon = await harness.startDaemon(
        permitOpen: ['unix:22'],
        unixSockets: true,
      );
      expect(daemon.pingResponse['allowedServices'], ['unix:22']);
      final npt = await nptTo(
        harness,
        remoteHost: 'unix',
        remotePort: 22,
        localHost: '127.0.0.1',
      );

      expect(await npt.run(), greaterThan(0));
    });
  });

  group('a permit-open entry', () {
    test('for a socket carries every colon in its path', () {
      const entry = 'unix:/run/app:1/x.sock';
      expect(UnixSocket.isUnixHost(entry), isTrue);
      expect(UnixSocket.pathOf(entry), '/run/app:1/x.sock');
      expect(UnixSocket.ruleProblem(entry), isNull);
    });

    test('which is a host and port, of any kind, is no concern of ours', () {
      for (final entry in [
        'localhost:22',
        '*:*',
        '*:0',
        '[::1]:22',
        'fe80::1:22',
        'host.example.com:*',
      ]) {
        expect(UnixSocket.ruleProblem(entry), isNull, reason: entry);
      }
    });

    test('is refused when it could never match a socket', () {
      for (final entry in [
        'unix:/run/*.sock',
        'unix:/run/?.sock',
        'unix:/run/../run/docker.sock',
        'unix:/run/./docker.sock',
        'unix:/run//docker.sock',
        'unix:/run/docker.sock/',
        'unix:/',
        'unix:/${'a' * 107}',
        'unix:/run/a\u0000b.sock',
      ]) {
        expect(UnixSocket.ruleProblem(entry), isNotNull, reason: entry);
      }
    });

    test('of a kind this version does not know is refused', () {
      for (final entry in [
        r'npipe:\\.\pipe\docker_engine',
        'npipe:////./pipe/docker_engine',
        'UNIX:/run/docker.sock',
        r'C:\Users\me\x.sock',
        'tcp://localhost:22',
      ]) {
        expect(UnixSocket.ruleProblem(entry), isNotNull, reason: entry);
        expect(UnixSocket.hostProblem(entry), isNotNull, reason: entry);
      }
    });

    test('of a kind it does not know stops the daemon starting', () async {
      final harness = NoPortsHarness.create();
      await expectLater(
        harness.startDaemon(permitOpen: [r'npipe:\\.\pipe\docker_engine']),
        throwsArgumentError,
      );
    });
  });

  test(
    'a socket host which is not absolute is refused by the client',
    () async {
      final harness = NoPortsHarness.create();
      await harness.startRelay();
      await harness.startDaemon(permitOpen: ['*:*'], unixSockets: true);
      final npt = await nptTo(
        harness,
        remoteHost: 'unix:run/docker.sock',
        remotePort: 0,
        localHost: '127.0.0.1',
      );

      await expectLater(
        npt.run(),
        throwsA(
          isA<SshnpError>().having(
            (e) => e.toString(),
            'message',
            contains('must be absolute'),
          ),
        ),
      );
    },
  );

  test(
    'a daemon says in its device info whether unix sockets are on',
    () async {
      final harness = NoPortsHarness.create();
      expect(
        (await harness.startDaemon(permitOpen: [])).pingResponse['unixSockets'],
        isFalse,
      );
      expect(
        (await NoPortsHarness.create().startDaemon(
          permitOpen: [],
          unixSockets: true,
        )).pingResponse['unixSockets'],
        isTrue,
      );
    },
  );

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
