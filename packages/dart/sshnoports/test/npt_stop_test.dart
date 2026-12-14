/// Catalogue: features/sshnoports/npt_stop.feature
@TestOn('!windows')
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'npt_waiting_to_stop.dart';

/// How long a test waits for npt to say something, or to end.
const Duration bound = Duration(seconds: 60);

/// Arguments that take npt as far as opening its client. Its root names this
/// machine, refusing connections, though the client never asks it.
const List<String> nptArgs = [
  ...['-f', '@client', '-t', '@daemon', '-d', 'pump', '-p', '22'],
  ...['-r', '@relay', '--root-server', 'localhost:1'],
];

void main() {
  final String program = path.absolute('test', 'npt_waiting_to_stop.dart');
  late Directory home;

  setUp(() {
    home = Directory(
      Directory.systemTemp
          .createTempSync('npt_stop_home')
          .resolveSymbolicLinksSync(),
    );
    addTearDown(() => home.deleteSync(recursive: true));
  });

  /// Starts [executable] with [args] under the test's home, killing it, or
  /// its process group if it leads one, at the end of the test if it is
  /// still running.
  Future<_Running> start(
    String executable,
    List<String> args, {
    bool leadsGroup = false,
  }) async {
    final process = await Process.start(
      executable,
      args,
      environment: {'HOME': home.path},
      workingDirectory: home.path,
    );
    final running = _Running(process, leadsGroup);
    addTearDown(() => running.killIfRunning());
    return running;
  }

  /// Starts npt, waits until it has installed its signal handlers, and
  /// answers its per-session storage directory, which exists by then.
  Future<(_Running, Directory)> startNpt() async {
    final npt = await start(
      Platform.resolvedExecutable,
      [program, ...nptArgs],
    );
    final Directory storage = await npt.waitForHandlers();
    return (npt, storage);
  }

  test('npt sent SIGTERM tidies up and exits 0', () async {
    final (npt, storage) = await startNpt();

    expect(npt.process.kill(ProcessSignal.sigterm), isTrue);

    final int exitCode = await npt.ends();
    expect(storage.existsSync(), isFalse,
        reason: 'it removes its temporary files: ${npt.stderr}');
    expect(exitCode, 0, reason: 'it exits with code 0: ${npt.stderr}');
  });

  test('npt sent SIGINT tidies up and exits 130', () async {
    final (npt, storage) = await startNpt();

    expect(npt.process.kill(ProcessSignal.sigint), isTrue);

    final int exitCode = await npt.ends();
    expect(storage.existsSync(), isFalse,
        reason: 'it removes its temporary files: ${npt.stderr}');
    expect(exitCode, 130, reason: 'it exits with code 130: ${npt.stderr}');
  });

  test('A script\'s next command does not run after Ctrl-C stops npt',
      () async {
    final File ran = File(path.join(home.path, 'other command ran'));
    final File script = File(path.join(home.path, 'tunnel.sh'))
      ..writeAsStringSync(
        '${[
          Platform.resolvedExecutable,
          program,
          ...nptArgs
        ].map(_quoted).join(' ')}'
        ' && touch ${_quoted(ran.path)}\n',
      );
    final shell = await start(
        'perl',
        [
          '-e',
          r'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"',
          'bash',
          script.path,
        ],
        leadsGroup: true);
    await shell.waitForHandlers();

    expect(Process.killPid(-shell.pid, ProcessSignal.sigint), isTrue,
        reason: 'Ctrl-C reaches the script\'s process group');

    final int scriptExitCode = await shell.ends();
    expect(ran.existsSync(), isFalse,
        reason: 'the script does not run the other command');
    expect(scriptExitCode, 130,
        reason: 'the script ends with the status npt gave: ${shell.stderr}');
  });
}

/// [s] quoted for a POSIX shell.
String _quoted(String s) => "'${s.replaceAll("'", r"'\''")}'";

/// A started process, the lines it has printed on stdout, and its stderr.
class _Running {
  _Running(this.process, this.leadsGroup) {
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_line);
    process.stderr.transform(utf8.decoder).listen(_stderr.write);
    process.exitCode.then((_) => exited = true);
  }

  final Process process;
  final bool leadsGroup;
  final List<String> _lines = [];
  final StringBuffer _stderr = StringBuffer();
  final Map<String, Completer<int>> _awaited = {};

  /// Whether the process has been seen to end.
  bool exited = false;

  int get pid => process.pid;

  String get stderr => _stderr.toString();

  void _line(String line) {
    _lines.add(line);
    _awaited.remove(line)?.complete(_lines.length - 1);
  }

  /// Waits until the process prints [line], and answers its index.
  Future<int> says(String line) {
    final int index = _lines.indexOf(line);
    if (index >= 0) return Future.value(index);
    return _awaited
        .putIfAbsent(line, () => Completer<int>())
        .future
        .timeout(bound, onTimeout: () {
      throw TestFailure('it did not say "$line" within $bound;'
          ' stdout: $_lines; stderr: $stderr');
    });
  }

  /// Waits until npt says it has installed its signal handlers, and answers
  /// its storage directory, which it expects to exist.
  Future<Directory> waitForHandlers() async {
    final int index = await says(handlersInstalled);
    expect(index, greaterThan(0), reason: 'stdout: $_lines');
    final Directory storage = Directory(_lines[index - 1]);
    expect(storage.existsSync(), isTrue,
        reason: 'npt has made its storage directory');
    return storage;
  }

  /// Waits for the process to end, and answers its exit code.
  Future<int> ends() => process.exitCode.timeout(bound, onTimeout: () {
        killIfRunning();
        throw TestFailure('it was still running $bound after it was'
            ' signalled; stderr: $stderr');
      });

  void killIfRunning() {
    if (leadsGroup) {
      Process.killPid(-pid, ProcessSignal.sigkill);
    } else if (!exited) {
      process.kill(ProcessSignal.sigkill);
    }
  }
}
