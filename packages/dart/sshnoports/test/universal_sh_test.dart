@TestOn('!windows')
library;

import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  final bool isRoot =
      Process.runSync('id', ['-u']).stdout.toString().trim() == '0';
  final String script = path.join('bundles', 'universal.sh');

  /// Whether the shell function [function] in universal.sh succeeds here.
  bool universalSays(String function) {
    final result = Process.runSync('/bin/sh', [
      '-c',
      r'f=$(sed -n "/^$1() {/,/^}/p" "$2"); eval "$f"; '
          r'command -v "$1" > /dev/null || exit 99; "$1"',
      'sh',
      function,
      script,
    ]);
    if (result.exitCode == 99) {
      throw StateError('universal.sh has no function $function');
    }
    return result.exitCode == 0;
  }

  /// Whether the shell function [function] in universal.sh succeeds here
  /// when given [argument].
  bool universalSaysFor(String function, String argument) {
    final result = Process.runSync('/bin/sh', [
      '-c',
      r'f=$(sed -n "/^$1() {/,/^}/p" "$3"); eval "$f"; '
          r'command -v "$1" > /dev/null || exit 99; "$1" "$2"',
      'sh',
      function,
      argument,
      script,
    ]);
    if (result.exitCode == 99) {
      throw StateError('universal.sh has no function $function');
    }
    return result.exitCode == 0;
  }

  final bool inContainer = universalSays('is_container');
  final bool hasSystemd = universalSays('is_systemd_available');
  final bool isDebianLike = universalSays('is_debian_like');

  late Directory root;
  late Directory home;
  late Directory alice;
  late Directory shims;
  late Directory tools;
  late File calls;
  late File removals;
  late String archive;

  /// Makes [file] executable.
  void executable(String file) {
    final result = Process.runSync('chmod', ['+x', file]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }

  /// Writes an `sh` script called [name], with [body], into the directory
  /// that universal.sh finds first on its PATH.
  void shim(String name, String body) {
    final String file = path.join(shims.path, name);
    File(file).writeAsStringSync('#!/bin/sh\n$body');
    executable(file);
  }

  /// A line of `sh` which appends [name] and the arguments of the script it
  /// is in to [calls].
  String record(String name) => 'echo "$name \$*" >> \'${calls.path}\'\n';

  /// The commands the shims were run with, in order.
  List<String> callsMade() => calls.existsSync() ? calls.readAsLinesSync() : [];

  /// Where [command] is on the PATH of this process.
  String which(String command) =>
      Process.runSync('/bin/sh', ['-c', 'command -v "\$1"', 'sh', command])
          .stdout
          .toString()
          .trim();

  /// Runs universal.sh with [args] and no input, as a user whose home is
  /// [home], with the shims and then [tools] as its whole PATH. A [sudoUser]
  /// is the account sudo was run from.
  Future<ProcessResult> universal(List<String> args, {String? sudoUser}) =>
      Process.run(
        '/bin/sh',
        ['-c', 'exec /bin/sh "\$@" < /dev/null', 'sh', script, ...args],
        environment: {
          'HOME': home.path,
          'USER': 'tester',
          'PATH': '${shims.path}:${tools.path}',
          if (sudoUser != null) 'SUDO_USER': sudoUser,
        },
        includeParentEnvironment: false,
      );

  /// Writes an archive called [name] whose sshnp/install.sh records its
  /// arguments and the directory above its own, with that directory's
  /// `ls -ldn` line, and then runs [then]. Returns the archive's path.
  String stubArchive(String name, {String then = ''}) {
    final String installer = path.join(root.path, name, 'sshnp');
    Directory(installer).createSync(recursive: true);
    File(path.join(installer, 'install.sh')).writeAsStringSync(
      '#!/bin/sh\n'
      '${record('install.sh')}'
      'work=\$(CDPATH= cd -- "\$(dirname -- "\$0")/.." && pwd -P)\n'
      "echo \"work \$work \$(ls -ldn \"\$work\")\" >> '${calls.path}'\n"
      '$then',
    );
    executable(path.join(installer, 'install.sh'));
    final String file = path.join(root.path, '$name.tgz');
    final tar = Process.runSync('tar', [
      '-czf',
      file,
      '-C',
      path.join(root.path, name),
      'sshnp',
    ]);
    expect(tar.exitCode, 0, reason: '${tar.stderr}');
    return file;
  }

  /// The work directories that install.sh in a [stubArchive] recorded, each
  /// with its `ls -ldn` line.
  List<(String, String)> workDirs() => [
        for (final String call in callsMade())
          if (call.startsWith('work '))
            (
              call.substring(5).split(' ').first,
              call.substring(5).split(' ').skip(1).join(' '),
            ),
      ];

  /// Each path under [dir], relative to it, with its type, permissions,
  /// modification time and, for a file, its contents.
  Map<String, String> snapshot(Directory dir) => {
        for (final FileSystemEntity entity in [
          dir,
          ...dir.listSync(recursive: true, followLinks: false),
        ])
          path.relative(entity.path, from: dir.path): [
            entity.statSync().type,
            entity.statSync().modeString(),
            entity.statSync().modified.microsecondsSinceEpoch,
            if (entity is File) entity.readAsStringSync(),
          ].join(' '),
      };

  setUp(() {
    root = Directory(
      Directory.systemTemp
          .createTempSync('universal_sh_test')
          .resolveSymbolicLinksSync(),
    );
    addTearDown(() => root.deleteSync(recursive: true));
    home = Directory(path.join(root.path, 'home'))..createSync();
    alice = Directory(path.join(root.path, 'alice'))..createSync();
    shims = Directory(path.join(root.path, 'shims'))..createSync();
    tools = Directory(path.join(root.path, 'tools'))..createSync();
    calls = File(path.join(root.path, 'calls'));
    removals = File(path.join(root.path, 'removals'));

    final String installer = path.join(root.path, 'archive', 'sshnp');
    Directory(installer).createSync(recursive: true);
    File(path.join(installer, 'install.sh'))
        .writeAsStringSync('#!/bin/sh\n${record('install.sh')}');
    executable(path.join(installer, 'install.sh'));
    archive = path.join(root.path, 'sshnp.tgz');
    final tar = Process.runSync('tar', [
      '-czf',
      archive,
      '-C',
      path.join(root.path, 'archive'),
      'sshnp',
    ]);
    expect(tar.exitCode, 0, reason: '${tar.stderr}');

    for (final String name in [
      'basename', 'cat', 'chmod', 'chown', 'cp', 'cut', 'date', 'dirname', //
      'find', 'grep', 'gzip', 'head', 'id', 'ls', 'mkdir', 'mktemp', 'mv',
      'readlink', 'sed', 'seq', 'sleep', 'sort', 'tail', 'touch', 'tr', 'wc',
    ]) {
      final String found = which(name);
      if (found.isNotEmpty) {
        Link(path.join(tools.path, name)).createSync(found);
      }
    }
    shim(
      'rm',
      "echo \"rm \$*\" >> '${removals.path}'\n"
          'for a in "\$@"; do\n'
          '  case "\$a" in\n'
          "  -* | '${root.path}'/* | /tmp/sshnp-*) ;;\n"
          '  *) ${record('rm refused')}exit 1 ;;\n'
          '  esac\n'
          'done\n'
          "exec /bin/rm \"\$@\"\n",
    );
    shim('tar', "${record('tar')}exec '${which('tar')}' \"\$@\"\n");
    shim('uname', 'if [ "\$1" = -m ]; then echo x86_64; else echo Linux; fi\n');
    shim(
      'sudo',
      '${record('sudo')}'
          'if [ "\$1 \$2 \$3 \$4 \$5" = "-u alice sh -c echo \\\$HOME" ]; then\n'
          "  echo '${alice.path}'\n"
          '  exit 0\n'
          'fi\n'
          'exit 1\n',
    );
    for (final String name in ['crontab', 'tmux', 'systemctl']) {
      shim(name, '${record(name)}exit 1\n');
    }
  });

  group('universal.sh', () {
    group('Given universal.sh runs as root', () {
      test(
          'when a device install would use headless or tmux, then it refuses '
          'before installing anything and says to run it without sudo',
          () async {
        final List<String> device = [
          ...['--local', archive, '-t', 'device'],
          ...['-c', '@a', '-d', '@b', '-n', 'dev1'],
        ];
        final control = await universal([...device, '--dt', 'headless']);
        expect(control.exitCode, isNot(0));
        expect(
          callsMade(),
          containsAllInOrder([
            startsWith('tar -zxf /tmp/sshnp-'),
            'install.sh -b ${path.join(home.path, '.local', 'bin')} -u tester '
                'at_activate',
          ]),
          reason: 'as a regular user it installs: ${control.stderr}',
        );
        calls.deleteSync();
        shim(
          'id',
          'if [ "\$1" = -u ]; then echo 0; else exec \'${which('id')}\' "\$@"; '
              'fi\n',
        );
        final aliceBefore = snapshot(alice);
        final homeBefore = snapshot(home);

        for (final String? sudoUser in ['alice', null]) {
          for (final (List<String> chosen, String type) in [
            (['--dt', 'headless'], 'headless'),
            (['--dt', 'tmux'], 'tmux'),
            // NOTE as root universal.sh picks systemd where systemd is running.
            if (!hasSystemd) (<String>[], 'tmux'),
          ]) {
            final String reason = '$chosen, sudo user $sudoUser';
            final result =
                await universal([...device, ...chosen], sudoUser: sudoUser);

            expect(result.exitCode, 1, reason: reason);
            expect(
              result.stderr,
              contains('Error: a $type device installation runs as the user '
                  'who will run the daemon.\n'
                  'Run this script again as that user, not as root and '
                  'without sudo.\n'),
              reason: reason,
            );
            expect(
              result.stdout,
              isNot(contains('Using local archive')),
              reason: reason,
            );
            expect(
              callsMade(),
              [if (sudoUser != null) 'sudo -u alice sh -c echo \$HOME'],
              reason: reason,
            );
            if (calls.existsSync()) calls.deleteSync();
          }
        }

        expect(snapshot(alice), aliceBefore);
        expect(snapshot(home), homeBefore);
      });
    }, skip: inContainer ? 'universal.sh refuses device installs here' : false);

    group('Given install.sh fails when universal.sh installs sshnpd', () {
      test(
          'when universal.sh makes a device install, with or without -q, then '
          'it prints what install.sh printed to stderr and exits non-zero',
          () async {
        final String installer = path.join(root.path, 'failing', 'sshnp');
        Directory(installer).createSync(recursive: true);
        File(path.join(installer, 'install.sh')).writeAsStringSync(
          '#!/bin/sh\n'
          '${record('install.sh')}'
          'case "\$*" in\n'
          "*sshnpd) echo 'install.sh stand-in: sshnpd not installed'; "
          'exit 1 ;;\n'
          'esac\n',
        );
        executable(path.join(installer, 'install.sh'));
        final String failing = path.join(root.path, 'failing.tgz');
        final tar = Process.runSync('tar', [
          '-czf',
          failing,
          '-C',
          path.join(root.path, 'failing'),
          'sshnp',
        ]);
        expect(tar.exitCode, 0, reason: '${tar.stderr}');
        final List<String> device = [
          ...['--local', failing, '-t', 'device'],
          ...['-c', '@a', '-d', '@b', '-n', 'dev1'],
        ];

        for (final (String type, bool asRoot, String call) in [
          (
            'tmux',
            false,
            'install.sh -b ${path.join(home.path, '.local', 'bin')} -u tester '
                'tmux sshnpd',
          ),
          ('systemd', true, 'install.sh -b /usr/bin -u alice sshnpd'),
        ]) {
          if (asRoot) {
            shim(
              'id',
              'if [ "\$1" = -u ]; then echo 0; else exec \'${which('id')}\' '
                  '"\$@"; fi\n',
            );
          }
          for (final List<String> quiet in [
            <String>[],
            ['-q'],
          ]) {
            final String reason = '$type $quiet';
            if (calls.existsSync()) calls.deleteSync();

            final result = await universal(
              [...device, ...quiet, '--dt', type],
              sudoUser: asRoot ? 'alice' : null,
            );

            expect(result.exitCode, isNot(0), reason: reason);
            expect(
              result.stderr,
              contains('install.sh stand-in: sshnpd not installed\n'),
              reason: '$reason: ${result.stdout}${result.stderr}',
            );
            expect(callsMade().last, call, reason: reason);
          }
        }
      });
    }, skip: inContainer ? 'universal.sh refuses device installs here' : false);

    group('Given universal.sh installs sshnpd as root on a systemd host', () {
      test(
          'when the archive has the retry timer, then it copies the timer to '
          '/lib/systemd/system before the unit; when it has none, then it '
          'copies the unit and then removes the timer', () async {
        shim(
          'id',
          'if [ "\$1" = -u ]; then echo 0; else exec \'${which('id')}\' "\$@"; '
              'fi\n',
        );
        for (final String name in ['cp', 'mkdir', 'rm']) {
          shim(
            name,
            '${record(name)}'
            'for a in "\$@"; do\n'
            '  case "\$a" in\n'
            "  -* | '${root.path}'/* | /tmp/sshnp-*) ;;\n"
            '  *) exit 0 ;;\n'
            '  esac\n'
            'done\n'
            "exec '${name == 'rm' ? '/bin/rm' : which(name)}' \"\$@\"\n",
          );
        }
        final RegExp work = RegExp(r'^/tmp/sshnp-[^/ ]+$');
        final Matcher timerCopy = predicate<String>(
          (String call) =>
              call.startsWith('cp ') &&
              call.endsWith('/sshnp/systemd.nfpm/sshnpd-retry.timer '
                  '/lib/systemd/system/sshnpd-retry.timer') &&
              work.hasMatch(call.split(' ')[1].split('/sshnp/').first),
          'copies the archive\'s retry timer to /lib/systemd/system',
        );
        final Matcher unitCopy = predicate<String>(
          (String call) =>
              call.startsWith('cp ') &&
              call.endsWith('/sshnp/systemd.nfpm/sshnpd.service '
                  '/lib/systemd/system/sshnpd.service') &&
              work.hasMatch(call.split(' ')[1].split('/sshnp/').first),
          'copies the archive\'s unit to /lib/systemd/system',
        );
        const String timerRemoval =
            'rm -f /lib/systemd/system/sshnpd-retry.timer';

        for (final bool hasTimer in [true, false]) {
          final String name = hasTimer ? 'with-timer' : 'without-timer';
          final String units =
              path.join(root.path, name, 'sshnp', 'systemd.nfpm');
          Directory(path.join(units, 'sshnpd.service.d'))
              .createSync(recursive: true);
          File(path.join(units, 'sshnpd.service')).writeAsStringSync('unit\n');
          File(path.join(units, 'sshnpd.service.d', 'override.conf'))
              .writeAsStringSync('[Service]\nUser=1000\n');
          if (hasTimer) {
            File(path.join(units, 'sshnpd-retry.timer'))
                .writeAsStringSync('timer\n');
          }
          final String installer =
              path.join(root.path, name, 'sshnp', 'install.sh');
          File(installer).writeAsStringSync('#!/bin/sh\n');
          executable(installer);
          final String local = path.join(root.path, '$name.tgz');
          final tar = Process.runSync('tar', [
            '-czf',
            local,
            '-C',
            path.join(root.path, name),
            'sshnp',
          ]);
          expect(tar.exitCode, 0, reason: '${tar.stderr}');
          if (calls.existsSync()) calls.deleteSync();

          final result = await universal(
            [
              ...['--local', local, '-t', 'device', '--dt', 'systemd'],
              ...['-c', '@a', '-d', '@b', '-n', 'dev1'],
            ],
            sudoUser: 'alice',
          );

          final String reason = '$name: ${result.stdout}${result.stderr}';
          final List<String> made = callsMade();
          if (hasTimer) {
            expect(made, containsAllInOrder([timerCopy, unitCopy]),
                reason: reason);
            expect(made, isNot(contains(timerRemoval)), reason: reason);
          } else {
            expect(made, containsAllInOrder([unitCopy, timerRemoval]),
                reason: reason);
            expect(made, isNot(contains(timerCopy)), reason: reason);
          }
        }
      });
    }, skip: inContainer ? 'universal.sh refuses device installs here' : false);

    group('Given an unsupported platform, or an invalid -t or --dt', () {
      test('when universal.sh runs, then it says why and exits non-zero',
          () async {
        for (final (
              List<String> args,
              String? platform,
              String line,
              Matcher exits,
            ) in [
          (
            <String>[],
            'SunOS',
            'and provide the following information: SunOS\n',
            equals(1),
          ),
          (
            ['-t', 'tablet'],
            null,
            'Valid options are: (device, client)\n',
            equals(1),
          ),
          (
            ['-t', 'device', '--dt', 'cron'],
            null,
            'Valid options are: (launchd, systemd, tmux, headless)\n',
            equals(1),
          ),
        ]) {
          if (platform != null) {
            shim(
              'uname',
              'if [ "\$1" = -m ]; then echo x86_64; else echo $platform; fi\n',
            );
          }

          final result = await universal(args);

          expect(result.exitCode, exits, reason: '$args: ${result.stderr}');
          expect(result.stderr, contains(line), reason: '$args');
          expect(result.stderr, isNot(contains(' exit 1')), reason: '$args');
          expect(
            result.stderr,
            allOf(
              isNot(contains('parameter not set')),
              isNot(contains('unbound variable')),
            ),
            reason: '$args',
          );
          shim(
            'uname',
            'if [ "\$1" = -m ]; then echo x86_64; else echo Linux; fi\n',
          );
        }
      });
    });

    group(
        "Given universal.sh runs as root through sudo and cannot find the sudo "
        "user's home", () {
      test('when universal.sh runs, then it exits with the error of sudo',
          () async {
        shim(
          'id',
          'if [ "\$1" = -u ]; then echo 0; else exec \'${which('id')}\' "\$@"; '
              'fi\n',
        );

        final result = await universal(
          ['-t', 'device', '-c', '@a', '-d', '@b', '-n', 'dev1'],
          sudoUser: 'bob',
        );

        expect(result.exitCode, 1, reason: '${result.stderr}');
        expect(callsMade(), ['sudo -u bob sh -c echo \$HOME']);
        expect(
          result.stderr,
          allOf(
            isNot(contains('parameter not set')),
            isNot(contains('unbound variable')),
          ),
        );
      });
    });

    group('Given universal.sh runs as root on macOS', () {
      test(
          'when it is asked to install, then it refuses before downloading '
          'anything', () async {
        shim(
          'uname',
          'if [ "\$1" = -m ]; then echo arm64; else echo Darwin; fi\n',
        );
        shim(
          'id',
          'if [ "\$1" = -u ]; then echo 0; else exec \'${which('id')}\' "\$@"; '
              'fi\n',
        );
        for (final String name in ['curl', 'wget']) {
          shim(name, '${record(name)}exit 1\n');
        }
        final aliceBefore = snapshot(alice);
        final homeBefore = snapshot(home);

        for (final String? sudoUser in ['alice', null]) {
          for (final List<String> args in [
            ['-t', 'device', '-c', '@a', '-d', '@b', '-n', 'dev1'],
            ['-t', 'client', '-c', '@a', '-d', '@b', '-r', '@rv'],
          ]) {
            final String reason = '$args, sudo user $sudoUser';
            final result = await universal(args, sudoUser: sudoUser);

            expect(result.exitCode, 1, reason: reason);
            expect(
              result.stderr,
              contains('Error: installing as root is not available on macOS.\n'
                  'Run this script again as the user who will run NoPorts, '
                  'not as root and without sudo.\n'),
              reason: reason,
            );
            expect(
              callsMade(),
              [if (sudoUser != null) 'sudo -u alice sh -c echo \$HOME'],
              reason: reason,
            );
            if (calls.existsSync()) calls.deleteSync();
          }
        }

        expect(snapshot(alice), aliceBefore);
        expect(snapshot(home), homeBefore);
      });
    });

    group('Given universal.sh runs as a regular user on a host with apt', () {
      test('when a device install uses tmux, then it is not told to use sudo',
          () async {
        for (final String name in ['apt', 'apt-get', 'curl', 'wget']) {
          shim(name, '${record(name)}exit 1\n');
        }

        for (final List<String> chosen in [
          ['--dt', 'tmux'],
          // NOTE without --dt universal.sh picks tmux where systemd is not running.
          if (!hasSystemd) <String>[],
        ]) {
          final result = await universal([
            ...['-t', 'device', '-c', '@a', '-d', '@b', '-n', 'dev1'],
            ...chosen,
          ]);

          expect(result.exitCode, isNot(0), reason: '$chosen');
          expect(
            '${result.stdout}${result.stderr}',
            isNot(contains('re-run this script with sudo')),
            reason: '$chosen',
          );
          expect(
            callsMade(),
            [startsWith('curl -sSfL https://api.github.com/')],
            reason: '$chosen: it downloads the release instead of using apt',
          );
          if (calls.existsSync()) calls.deleteSync();
        }
      });
    },
        skip: inContainer
            ? 'universal.sh refuses device installs here'
            : isDebianLike
                ? false
                : 'universal.sh uses apt only on a Debian-like host');

    group(
        'Given universal.sh runs as a regular user on a host without systemd '
        'or tmux', () {
      test(
          'when crontab is on the PATH, then a device install uses a headless '
          'job', () async {
        File(path.join(shims.path, 'tmux')).deleteSync();
        shim('nohup', 'exec "\$@"\n');
        final probe = await Process.run(
          '/bin/sh',
          ['-c', 'command -v cron; command -v crontab'],
          environment: {'PATH': '${shims.path}:${tools.path}'},
          includeParentEnvironment: false,
        );
        expect(probe.stdout, '${path.join(shims.path, 'crontab')}\n');

        final result = await universal([
          ...['--local', archive, '-t', 'device'],
          ...['-c', '@a', '-d', '@b', '-n', 'dev1'],
        ]);

        expect(result.stderr, isNot(contains('crontab not available')));
        expect(
          callsMade(),
          contains(
            'install.sh -b ${path.join(home.path, '.local', 'bin')} -u tester '
            'headless sshnpd',
          ),
          reason: '${result.stdout}${result.stderr}',
        );
      });
    },
        skip: inContainer
            ? 'universal.sh refuses device installs here'
            : hasSystemd
                ? 'universal.sh suggests systemd here'
                : false);

    group('Given universal.sh installs a client from a local archive', () {
      final int uid =
          int.parse(Process.runSync('id', ['-u']).stdout.toString().trim());

      List<String> client(String archive, String temp) => [
            ...['--local', archive, '-t', 'client', '-c', '@a', '-d', '@b'],
            ...['--temp-path', temp],
          ];

      setUp(() {
        shim('at_activate', "echo 'returning 0'\n");
      });

      test(
          'when names in the parent directory were made first by another '
          'account, then universal.sh neither uses nor changes them, and works '
          'in a new directory that only its own account can use', () async {
        final String stub = stubArchive('stub');
        final Directory temp = Directory(path.join(root.path, 'temp'))
          ..createSync();
        shim('date', 'echo 4000000000\n');
        final String taken = path.join(temp.path, 'sshnp-4000000000');
        final String planted = path.join(taken, 'sshnp', 'install.sh');
        File(planted)
          ..createSync(recursive: true)
          ..writeAsStringSync('#!/bin/sh\n${record('planted install.sh')}');
        executable(planted);
        final File victim = File(path.join(root.path, 'victim'))
          ..writeAsStringSync('victim\n');
        Link('$taken.tgz').createSync(victim.path);
        final Set<String> before = temp
            .listSync()
            .map((FileSystemEntity entity) => entity.path)
            .toSet();
        final Map<String, String> takenBefore = snapshot(Directory(taken));

        final result = await universal(client(stub, temp.path));

        expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
        expect(
          callsMade(),
          isNot(contains(startsWith('planted'))),
          reason: 'the planted install.sh runs',
        );
        expect(victim.readAsStringSync(), 'victim\n');
        expect(snapshot(Directory(taken)), takenBefore);
        expect(Link('$taken.tgz').targetSync(), victim.path);
        final List<(String, String)> works = workDirs();
        expect(works, hasLength(4));
        for (final (String work, String listing) in works) {
          expect(work, works.first.$1);
          expect(path.dirname(work), temp.path);
          expect(path.basename(work), startsWith('sshnp-'));
          expect(before, isNot(contains(work)));
          final List<String> fields = listing.split(RegExp(r'\s+'));
          expect(fields[0].substring(0, 10), 'drwx------', reason: listing);
          expect(fields[2], '$uid', reason: listing);
        }
      });

      test(
          'when --temp-path names a directory that does not exist, then '
          'universal.sh creates it and works in a new directory inside it, '
          'which it removes, and only it, when it succeeds and when it fails',
          () async {
        for (final bool fails in [false, true]) {
          final String stub = stubArchive(
            fails ? 'failing' : 'stub',
            then: fails ? 'exit 3\n' : '',
          );
          final String temp = path.join(root.path, 'new$fails', 'temp');
          for (final File file in [calls, removals]) {
            if (file.existsSync()) file.deleteSync();
          }

          final result = await universal(client(stub, temp));

          final String reason = fails ? 'install.sh fails' : 'it succeeds';
          expect(
            result.exitCode,
            fails ? isNot(0) : 0,
            reason: '$reason: ${result.stdout}${result.stderr}',
          );
          final List<(String, String)> works = workDirs();
          expect(works, isNotEmpty, reason: reason);
          final String work = works.first.$1;
          expect(path.dirname(work), temp, reason: reason);
          expect(Directory(work).existsSync(), isFalse, reason: reason);
          expect(Directory(temp).listSync(), isEmpty, reason: reason);
          expect(
            removals.readAsLinesSync(),
            ['rm -rf $work'],
            reason: reason,
          );
        }
      });

      test(
          'when it cannot create its work directory, then it stops with an '
          'error naming the parent, having removed nothing', () async {
        final String stub = stubArchive('stub');
        final Directory temp = Directory(path.join(root.path, 'locked'))
          ..createSync();
        File(path.join(temp.path, 'kept')).writeAsStringSync('kept\n');
        expect(Process.runSync('chmod', ['555', temp.path]).exitCode, 0);
        addTearDown(() => Process.runSync('chmod', ['755', temp.path]));
        final Map<String, String> tempBefore = snapshot(temp);

        final result = await universal(client(stub, temp.path));

        expect(result.exitCode, 1, reason: '${result.stdout}');
        expect(
          result.stderr,
          contains('Error: could not create a work directory in '
              '${temp.path}\n'),
        );
        expect(
          result.stderr,
          allOf(
            isNot(contains('parameter not set')),
            isNot(contains('unbound variable')),
          ),
        );
        expect(removals.existsSync(), isFalse, reason: 'nothing is removed');
        expect(callsMade(), isEmpty);
        expect(snapshot(temp), tempBefore);
      });
    });
  }, skip: isRoot ? 'universal.sh installs as root' : false);

  group('Given a device name typed at the universal.sh prompt', () {
    bool accepts(String name) => universalSaysFor('is_valid_device_name', name);

    test(
        'when it is one character, then universal.sh refuses it and says a '
        'device name is 2 to 36 characters', () {
      expect(accepts('a'), isFalse);
      expect(
        File(script).readAsStringSync(),
        contains('Device name must be 2 to 36 characters'),
      );
    });

    test('when it is 37 characters, then universal.sh refuses it', () {
      expect(accepts('a' * 37), isFalse);
    });

    test('when it starts with "-", then universal.sh refuses it', () {
      expect(accepts('-ab'), isFalse);
    });

    test(
        'when it is 2 or 36 characters of letters, digits, "_" and "-", '
        'capitals included, then universal.sh accepts it', () {
      expect(accepts('aB'), isTrue);
      expect(accepts('_9'), isTrue);
      expect(accepts('Ab_0-' * 7 + 'x'), isTrue);
      expect(accepts('a' * 36), isTrue);
    });
  });
}
