/// Catalogue: features/atsc/services.feature
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/services/install_note.dart';
import 'package:sshnoports/src/version.dart' as binaries;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import 'services_support.dart';

final bool _root = '${Process.runSync('id', ['-u']).stdout}'.trim() == '0';

void main() {
  late Directory scratch;

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('install_note');
    addTearDown(() => scratch.deleteSync(recursive: true));
  });

  group('readInstallTime', () {
    DateTime? read(List<int> bytes) {
      final File file = File(path.join(scratch.path, 'installed'))
        ..writeAsBytesSync(bytes);
      return readInstallTime(file.path);
    }

    DateTime? readText(String text) => read(utf8.encode(text));

    test('when the first line is a UTC time, then it is that time', () {
      final DateTime time = DateTime.utc(2026, 12, 9, 11, 30);
      expect(readText('2026-12-09T11:30:00Z'), time);
      expect(readText('2026-12-09T11:30:00Z\n'), time);
      expect(readText('2026-12-09T11:30:00Z\nsecond line\n'), time);
      expect(
        readText('2026-12-09T11:30:00.25Z\n'),
        DateTime.utc(2026, 12, 9, 11, 30, 0, 250),
      );
    });

    test('when the file is missing, then there is no time', () {
      expect(readInstallTime(path.join(scratch.path, 'absent')), isNull);
    });

    test('when the path is a directory, then there is no time', () {
      expect(readInstallTime(scratch.path), isNull);
    });

    test('when the file cannot be read, then there is no time', () {
      final File file = File(path.join(scratch.path, 'installed'))
        ..writeAsStringSync('2026-12-09T11:30:00Z\n');
      Process.runSync('chmod', ['000', file.path]);
      addTearDown(() => Process.runSync('chmod', ['600', file.path]));

      expect(readInstallTime(file.path), isNull);
    }, skip: _root ? 'root can read any file' : null);

    test('when the first line is not a UTC time, then there is no time', () {
      for (final String bad in [
        '',
        '\n',
        '\n2026-12-09T11:30:00Z\n',
        ' 2026-12-09T11:30:00Z\n',
        '2026-12-09T11:30:00Z \n',
        '2026-12-09T11:30:00Z\r\n',
        '2026-12-09T11:30:00\n',
        '2026-12-09T11:30:00+00:00\n',
        '2026-12-09 11:30:00Z\n',
        '2026-02-30T00:00:00Z\n',
        '2026-13-01T00:00:00Z\n',
        'yesterday\n',
        '1797194348\n',
        '2026-12-09T11:30:00Zx\n',
        '2026-12-09T11:30:00Z\u0000\n',
      ]) {
        expect(readText(bad), isNull, reason: jsonEncode(bad));
      }
    });

    test('when the bytes are not UTF-8, then there is no time', () {
      expect(read([0xff, 0xfe, 0x0a]), isNull);
    });

    test(
        'when the first line is longer than the most read, then there is '
        'no time', () {
      final String line = '2026-12-09T11:30:00Z'.padRight(maxInstallNoteBytes);
      expect(line, hasLength(maxInstallNoteBytes));
      expect(readText('$line\n'), isNull);
      expect(readText(line), isNull);
    });

    test('when the file is very large, then only its first bytes are read', () {
      final File file = File(path.join(scratch.path, 'installed'))
        ..writeAsStringSync('2026-12-09T11:30:00Z\n');
      final RandomAccessFile open = file.openSync(mode: FileMode.append)
        ..truncateSync(512 * 1024 * 1024);
      open.closeSync();
      final int before = ProcessInfo.maxRss;

      final DateTime? time = readInstallTime(file.path);

      expect(time, DateTime.utc(2026, 12, 9, 11, 30));
      expect(ProcessInfo.maxRss - before, lessThan(64 * 1024 * 1024),
          reason: 'reading the whole 512 MiB file would use that much memory');
    }, testOn: '!windows');
  });

  group('install-note.sh, as the package runs it', () {
    test(
        'when the package is installed, then the note is one UTC time that '
        'anyone can read and only its owner can change', () {
      final PackageRoot root = PackageRoot();
      root.now = '2026-12-09T11:30:00Z';

      final ProcessResult result =
          root.run('postinstall.sh', ['configure'], umask: '077');

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(root.noteText, '2026-12-09T11:30:00Z\n');
      expect(FileStat.statSync(root.note).mode & 0xfff, 420, reason: '0644');
      expect(
          Directory(path.dirname(root.note))
              .listSync()
              .map((e) => path.basename(e.path)),
          ['installed'],
          reason: 'no temporary file is left');
    }, testOn: '!windows');

    test('when the package is installed, then the note is the one file at the '
        'path atsc reads', () {
      final PackageRoot root = PackageRoot();

      root.change(PackageFormat.deb, PackageChange.install,
          at: '2026-12-09T11:30:00Z');

      final List<String> files = [
        for (final FileSystemEntity e in root.dir.listSync(recursive: true))
          if (e is File &&
              !e.path.startsWith(path.join(root.dir.path, 'bin')) &&
              path.basename(e.path) != 'now')
            e.path,
      ];
      expect(files, ['${root.dir.path}$defaultInstallNotePath']);
      expect(readInstallTime(files.single), DateTime.utc(2026, 12, 9, 11, 30));
    }, testOn: '!windows');

    test('when the package is built, then its version is the one atsc reports',
        () {
      final String version =
          (loadYaml(File('pubspec.yaml').readAsStringSync()) as Map)['version'];

      expect(binaries.packageVersion, version,
          reason: 'the deb and rpm take their version from pubspec.yaml');
    });

    test('when the production host is made, then its install time comes from '
        'the reader of the path the package writes', () {
      expect(ServicesHost().installedAt, same(readInstallTime));
    });

    test('when it runs with the real date, then the note is a time atsc reads',
        () {
      final PackageRoot root = PackageRoot(realDate: true);
      final DateTime before = DateTime.now().toUtc();

      root.change(PackageFormat.deb, PackageChange.install);

      final DateTime? time = readInstallTime(root.note);
      expect(time, isNotNull, reason: '${root.noteText}');
      expect(time!.difference(before).inSeconds.abs(), lessThan(60));
    }, testOn: '!windows');

    test('when rpm counts three or more installed versions, then the note is '
        'written', () {
      for (final String count in ['3', '9', '10', '123']) {
        final PackageRoot root = PackageRoot();
        root.now = '2026-12-09T11:30:00Z';

        final ProcessResult result = root.run('postinstall.sh', [count]);

        expect(result.exitCode, 0, reason: '$count ${result.stderr}');
        expect(root.noteText, '2026-12-09T11:30:00Z\n', reason: count);
      }
    }, testOn: '!windows');

    test(
        'when the package manager rolls back or does something else, then '
        'the note is left as it was', () {
      final PackageRoot root = PackageRoot();
      root.now = '2026-12-09T11:30:00Z';
      root.change(PackageFormat.deb, PackageChange.install);
      root.now = '2026-12-10T08:15:30Z';

      for (final (String script, List<String> args) in [
        ('postinstall.sh', ['abort-upgrade', '6.0.1']),
        ('postinstall.sh', ['abort-remove']),
        ('postinstall.sh', ['abort-deconfigure']),
        ('postinstall.sh', ['0']),
        ('postinstall.sh', ['']),
        ('postinstall.sh', <String>[]),
        ('preremove.sh', ['upgrade', '6.0.1']),
        ('preremove.sh', ['failed-upgrade']),
        ('preremove.sh', ['deconfigure']),
        ('preremove.sh', ['1']),
        ('preremove.sh', ['2']),
        ('preremove.sh', ['']),
        ('preremove.sh', <String>[]),
      ]) {
        final ProcessResult result = root.run(script, args);

        expect(result.exitCode, 0, reason: '$script $args ${result.stderr}');
        expect(root.noteText, '2026-12-09T11:30:00Z\n',
            reason: '$script $args');
      }
    }, testOn: '!windows');

    test(
        'when the time cannot be written, then the earlier note is kept '
        'whole and the install goes on', () {
      final PackageRoot root = PackageRoot();
      root.change(PackageFormat.rpm, PackageChange.install,
          at: '2026-12-09T11:30:00Z');
      root.now = null;

      final ProcessResult result = root.run('postinstall.sh', ['2']);

      expect(result.exitCode, 0, reason: 'the shipped line tolerates it');
      expect(result.stdout, contains('could not be written'));
      expect(root.noteText, '2026-12-09T11:30:00Z\n');
      expect(
          Directory(path.dirname(root.note))
              .listSync()
              .map((e) => path.basename(e.path)),
          ['installed'],
          reason: 'no temporary file is left');
    }, testOn: '!windows');

    test('when the note cannot be removed, then the removal goes on', () {
      final PackageRoot root = PackageRoot();
      root.change(PackageFormat.deb, PackageChange.install,
          at: '2026-12-09T11:30:00Z');
      final String dir = path.dirname(root.note);
      Process.runSync('chmod', ['555', dir]);
      addTearDown(() => Process.runSync('chmod', ['755', dir]));

      final ProcessResult result = root.run('preremove.sh', ['remove']);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(root.noteText, '2026-12-09T11:30:00Z\n',
          reason: 'the note could not be removed, so it is still there');
    }, testOn: '!windows', skip: _root ? 'root can write any directory' : null);

    test('when the directory is missing, then the install goes on', () {
      final PackageRoot root = PackageRoot();
      root.now = '2026-12-09T11:30:00Z';
      Directory(path.dirname(root.note)).deleteSync();

      final ProcessResult result = root.run('postinstall.sh', ['configure']);

      expect(result.exitCode, 0);
      expect(result.stdout, contains('could not be written'));
      expect(File(root.note).existsSync(), isFalse);
    }, testOn: '!windows');

    test('when the package is removed with no note, then it goes on', () {
      final PackageRoot root = PackageRoot();

      for (final PackageFormat format in PackageFormat.values) {
        root.change(format, PackageChange.remove);
      }

      expect(File(root.note).existsSync(), isFalse);
    }, testOn: '!windows');

    test(
        'when the scripts call it, then each calls it once, with its own '
        'phase and the package manager argument', () {
      final PackageRoot root = PackageRoot();

      expect(root.shippedLine('postinstall.sh'),
          contains('install-note.sh postinstall "\$1"'));
      expect(root.shippedLine('preremove.sh'),
          contains('install-note.sh preremove "\$1"'));
    });

    test(
        'when the package is built, then nfpm ships the script as an '
        'executable under /usr/lib/noports', () {
      final Map nfpm = loadYaml(File('nfpm.yaml').readAsStringSync());
      Map shipped(String name) => (nfpm['contents'] as List)
          .cast<Map>()
          .singleWhere((Map c) => c['dst'] == '/usr/lib/noports/$name');

      expect(shipped('install-note.sh')['src'],
          './bundles/shell/systemd.nfpm/install-note.sh');
      expect(shipped('install-note.sh')['file_info']['mode'],
          shipped('set-services-user.sh')['file_info']['mode'],
          reason: 'the mode set-services-user.sh is shipped with');
      expect(
          FileStat.statSync(path.join(packageScripts, 'install-note.sh')).mode &
              0x49,
          0x49,
          reason: 'executable in the tree, which is the mode git keeps');
    }, testOn: '!windows');
  });
}
