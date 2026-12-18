/// Catalogue: features/post_quantum/post_quantum.feature
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// Each Dart program atsc runs that opens a client, with the arguments it
/// needs to get as far as reading its post-quantum options.
const Map<String, List<String>> programs = {
  'sshnpd': ['-a', '@daemon', '-m', '@client'],
  'srvd': ['-a', '@relay', '-i', '127.0.0.1'],
  'npt': ['-f', '@client', '-t', '@daemon', '-d', 'pump', '-p', '22'],
  'sshnp': ['-f', '@client', '-t', '@daemon', '-d', 'pump'],
  'npp': ['-a', '@policy'],
  'npp_atserver': ['-a', '@policy'],
  'npp_file': ['-a', '@policy', '--yaml', 'policy.yaml'],
  'np_admin': ['-a', '@policy'],
  'npevents': ['-a', '@events', '-A', '@daemon'],
};

void main() {
  late Directory snapshots;
  late Directory home;

  /// Compiles [source] to a kernel snapshot called [name].dill.
  Future<void> compile(String source, String name) async {
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      source,
      '-o',
      path.join(snapshots.path, '$name.dill'),
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  }

  /// Runs [program] with [args], under a home of its own: through atsc, or
  /// npp_client's own snapshot.
  Future<ProcessResult> run(String program, List<String> args) => Process.run(
        Platform.resolvedExecutable,
        program == 'npp_client'
            ? [path.join(snapshots.path, 'npp_client.dill'), ...args]
            : [path.join(snapshots.path, 'atsc.dill'), program, ...args],
        environment: {'HOME': home.path},
        workingDirectory: home.path,
      ).timeout(const Duration(minutes: 1));

  setUpAll(() async {
    snapshots = Directory.systemTemp.createTempSync('post_quantum_programs');
    home = Directory(path.join(snapshots.path, 'home'))..createSync();
    File(path.join(home.path, 'policy.yaml')).writeAsStringSync(
      'userGroups: {}\n',
    );
    await Future.wait([
      compile(path.join('bin', 'atsc.dart'), 'atsc'),
      compile(path.join('bin', 'npp_client.dart'), 'npp_client'),
    ]);
  });

  tearDownAll(() => snapshots.deleteSync(recursive: true));

  test(
      'every Dart program names --allow-legacy-encryption and --kems in its'
      ' usage', () async {
    for (final String program in [...programs.keys, 'npp_client']) {
      final result = await run(program, ['--help']);
      final String usage = '${result.stdout}${result.stderr}';
      expect(usage, contains('allow-legacy-encryption'), reason: program);
      expect(usage, contains('--kems'), reason: program);
      expect(usage, contains('ml-kem-1024,x-wing'),
          reason: '$program shows the default list');
    }
  });

  test(
      '2a. Every program allows legacy unless started strict: every program'
      ' takes --no-allow-legacy-encryption, on by default', () async {
    for (final String program in [...programs.keys, 'npp_client']) {
      final result = await run(program, ['--help']);
      final String usage = '${result.stdout}${result.stderr}';
      final bool client = program == 'sshnp' || program == 'npt';
      expect(usage, contains('--[no-]allow-legacy-encryption'),
          reason: program);
      expect(usage, contains('On by default; --no-allow-legacy-encryption'),
          reason: program);
      expect(usage, isNot(contains('Off by default')), reason: program);
      expect(
        usage,
        client ? isNot(contains('always written that way')) : contains(
            'always written that way'),
        reason: program,
      );
    }
  });

  /// Checks that each program given `--kems [list]` exits saying [says]: with
  /// 1, or sshnpd with 78, the status of a daemon whose options do not resolve.
  Future<void> refuses(String list, List<String> says) async {
    final cases = {
      ...programs,
      'npp_client': ['-a', '@policy'],
    };
    for (final MapEntry(key: program, value: args) in cases.entries) {
      final result = await run(program, [...args, '--kems', list]);
      final String output = '${result.stdout}${result.stderr}';
      expect(result.exitCode, program == 'sshnpd' ? 78 : 1,
          reason: '$program: $output');
      for (final String said in says) {
        expect(output, contains(said), reason: program);
      }
    }
  }

  test(
      '5. "--kems" takes these lists: x-wing does not start, and says a list'
      ' must hold ml-kem-1024', () async {
    await refuses('x-wing', ['a list must hold ml-kem-1024']);
  });

  test(
      '5. "--kems" takes these lists: ml-kem-768 does not start, and names'
      ' "ml-kem-768" and the values it accepts', () async {
    await refuses('ml-kem-768', [
      '"ml-kem-768" is not a KEM this release knows',
      'it accepts ml-kem-1024, x-wing, xwing',
    ]);
  });

  test(
      'sshnpd given a --permit-open rule that can never permit exits 78 before'
      ' it authenticates', () async {
    final result = await run('sshnpd', [
      ...programs['sshnpd']!,
      ...['--permit-open', 'ftp://host:21'],
    ]);
    final String output = '${result.stdout}${result.stderr}';
    expect(result.exitCode, 78, reason: output);
    expect(output, contains('Invalid --permit-open entry'));
  });

  test(
      'sshnpd given an invalid device Atsign, manager Atsign, policy Atsign or'
      ' --root-server exits 78 before it looks for its keys', () async {
    final cases = {
      'device Atsign': ['-a', 'bad at sign', '-m', '@client'],
      'manager Atsign': ['-a', '@daemon', '-m', 'bad manager'],
      'policy Atsign': ['-a', '@daemon', '-p', 'bad policy'],
      '--root-server': [...programs['sshnpd']!, '--root-server', 'host:nope'],
    };
    for (final MapEntry(key: name, value: args) in cases.entries) {
      final result = await run('sshnpd', args);
      final String output = '${result.stdout}${result.stderr}';
      expect(result.exitCode, 78, reason: '$name: $output');
      expect(output, contains(name == '--root-server' ? 'root port' : 'invalid @sign'),
          reason: name);
      expect(output, isNot(contains('Unable to find .atKeys')), reason: name);
    }
  });

  test('sshnpd whose keys file does not exist exits 1', () async {
    final result = await run('sshnpd', programs['sshnpd']!);
    final String output = '${result.stdout}${result.stderr}';
    expect(result.exitCode, 1, reason: output);
    expect(output, contains('Unable to find .atKeys file'));
  });

  test(
      'a relay whose post-quantum start-up fails says why, then exits five'
      ' seconds later', () async {
    final File keys = File(path.join(home.path, '@relay_key.atKeys'))
      ..writeAsStringSync('{}');
    final result = await Process.run(
      Platform.resolvedExecutable,
      [
        path.join('test', 'srvd_failed_start.dart'),
        'postquantum',
        ...['-a', '@relay', '-k', keys.path, '-i', '127.0.0.1'],
      ],
      environment: {'HOME': home.path},
    ).timeout(const Duration(minutes: 2));
    final DateTime exited = DateTime.now();
    final String output = '${result.stdout}${result.stderr}';

    expect(result.exitCode, 1, reason: output);
    final Match? said = RegExp(
      r'SHOUT\|([^|]+)\| post-quantum \|(This relay did not start: [^\n]*)',
    ).firstMatch(output);
    expect(said, isNotNull, reason: output);
    expect(said!.group(2), contains('still authenticates with rsa2048'));
    expect(exited.difference(DateTime.parse(said.group(1)!)),
        greaterThanOrEqualTo(const Duration(seconds: 5)),
        reason: 'it exits five seconds after saying why');
    expect('This relay did not start'.allMatches(output), hasLength(1),
        reason: 'it says why once: $output');
    expect(output, isNot(contains('Stack Trace')));
  });

  test(
      'a client whose post-quantum start-up fails says why once, with no'
      ' stack trace, and exits', () async {
    final result = await Process.run(
      Platform.resolvedExecutable,
      [
        path.join('test', 'npt_refused_start.dart'),
        ...['-f', '@client', '-t', '@daemon', '-d', 'pump', '-p', '22'],
        ...['-r', '@relay', '--root-server', 'localhost:1'],
      ],
      environment: {'HOME': home.path},
    ).timeout(const Duration(minutes: 2));
    final String output = '${result.stdout}${result.stderr}';

    expect(result.exitCode, 1, reason: output);
    expect('This client did not start'.allMatches(output), hasLength(1),
        reason: 'it says why once: $output');
    expect(output, isNot(contains('Stack Trace')));
  });
}
