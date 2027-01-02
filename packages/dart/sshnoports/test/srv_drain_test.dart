@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:noports_core/srv.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// More than a loopback socket takes from a peer which isn't reading, and
/// less than the connector holds before it stops reading the sender.
const int queued = 4 * 1024 * 1024 - 64 * 1024;

/// The line srv writes to the relay ahead of what it relays.
const String auth = 'let me in';

void main() {
  /// Starts the srv program with one connection from a relay to a local
  /// service, both stood in for by the test.
  Future<_Tunnel> startTunnel() async {
    final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(relay.close);
    final service = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(service.close);
    final fromRelay = StreamIterator(relay);
    final fromService = StreamIterator(service);

    Future<Socket> next(StreamIterator<Socket> accepted) async {
      expect(await accepted.moveNext(), isTrue);
      addTearDown(accepted.current.destroy);
      return accepted.current;
    }

    final srv = await Process.start(Platform.resolvedExecutable, [
      path.join('bin', 'srv.dart'),
      ...['--host', '127.0.0.1', '--port', '${relay.port}'],
      ...['--local-host', '127.0.0.1', '--local-port', '${service.port}'],
      // NOTE: the connector closes once this has passed and no connection is
      // left, so the test's connection must be made within it
      ...['--multi', '--timeout', '3', '--rv-auth'],
    ], environment: {
      'RV_AUTH': auth
    });
    addTearDown(() async {
      srv.kill(ProcessSignal.sigkill);
      await srv.exitCode;
      final log = File('/tmp/srv.${srv.pid}.log');
      if (log.existsSync()) log.deleteSync();
    });
    unawaited(srv.stdout.drain<void>());
    final started = Completer<void>();
    final stderrLines = <String>[];
    srv.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      stderrLines.add(line);
      if (line.contains(Srv.startedString) && !started.isCompleted) {
        started.complete();
      }
    });
    unawaited(srv.exitCode.then((code) {
      if (!started.isCompleted) {
        started.completeError(
            'srv exited with $code before it started: $stderrLines');
      }
    }));

    final control = await next(fromRelay);
    await started.future.timeout(const Duration(seconds: 60));

    final ended = Completer<void>();
    void tunnelEnded([Object? _]) {
      if (!ended.isCompleted) ended.complete();
    }

    control.listen((_) {}, onDone: tunnelEnded, onError: tunnelEnded);
    control.write('connect:no:encrypt\n');

    final relaySide = await next(fromRelay);
    final serviceSide = await next(fromService);
    return _Tunnel(srv, ended.future, relaySide, serviceSide);
  }

  test(
      'Given a tunnel whose last connection has ended with data still queued'
      ' for a slow reader, when srv ends, then the reader gets every byte'
      ' before srv exits', () async {
    final tunnel = await startTunnel();

    await tunnel.sendReply(Uint8List(queued));
    await tunnel.ended.timeout(const Duration(seconds: 20));
    tunnel.reader.resume();

    await tunnel.replyEnded.timeout(const Duration(seconds: 20));
    expect(tunnel.received, queued);
    expect(await tunnel.srv.exitCode.timeout(const Duration(seconds: 10)), 0);
  });

  test(
      'Given a tunnel with nothing queued, when its last connection ends,'
      ' then srv exits at once', () async {
    final tunnel = await startTunnel();
    tunnel.reader.resume();

    await tunnel.sendReply(utf8.encode('reply'));
    await tunnel.ended.timeout(const Duration(seconds: 20));

    // NOTE: well inside the 30 seconds a close waits for a stalled reader
    expect(await tunnel.srv.exitCode.timeout(const Duration(seconds: 10)), 0);
    await tunnel.replyEnded.timeout(const Duration(seconds: 20));
    expect(tunnel.received, 'reply'.length);
  });
}

/// The test's ends of a running srv with one connection.
class _Tunnel {
  _Tunnel(this.srv, this.ended, this._relaySide, this._serviceSide) {
    // NOTE: a small receive buffer, so what the relay hasn't read stays in srv
    _relaySide.setRawOption(RawSocketOption.fromInt(
        RawSocketOption.levelSocket, Platform.isMacOS ? 0x1002 : 8, 64 * 1024));
    final replied = Completer<void>();
    replyEnded = replied.future;
    void end() {
      if (!replied.isCompleted) replied.complete();
    }

    reader = _relaySide.listen((data) => received += data.length,
        onDone: end, onError: (Object _) => end());
    reader.pause();
  }

  final Process srv;

  /// Completes when srv closes its control channel, as its tunnel ends.
  final Future<void> ended;

  final Socket _relaySide;
  final Socket _serviceSide;

  /// Reads what srv relays to the relay; paused until the test resumes it.
  late final StreamSubscription<Uint8List> reader;

  late final Future<void> replyEnded;

  /// How many bytes the relay has read after srv's [auth] line.
  int received = -(auth.length + 1);

  /// The relay stops sending, then the service sends [reply] and closes.
  Future<void> sendReply(List<int> reply) async {
    final asked = _serviceSide.drain<void>();
    unawaited(_relaySide.close().catchError((_) {}));
    await asked.timeout(const Duration(seconds: 20));
    _serviceSide.add(reply);
    await _serviceSide.close();
  }
}
