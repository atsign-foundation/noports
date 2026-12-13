import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:noports_core/npp.dart';
import 'package:sshnoports/src/commands/npp.dart' show loadRulesOrExit;
import 'package:test/test.dart';

class _Exited implements Exception {
  final int code;

  _Exited(this.code);
}

Never _exitWith(int code) => throw _Exited(code);

/// A policy directory that lists [_real]'s files, [_unreadable] among them as
/// a file the user may not open.
class _DirectoryWithUnreadableFile implements Directory {
  _DirectoryWithUnreadableFile(this._real, this._unreadable);

  final Directory _real;
  final String _unreadable;

  @override
  Future<bool> exists() => _real.exists();

  @override
  String get path => _real.path;

  @override
  List<FileSystemEntity> listSync({
    bool recursive = false,
    bool followLinks = true,
  }) => [
    for (final entity in _real.listSync())
      if (entity is File && entity.path == _unreadable)
        _UnreadableFile(entity)
      else
        entity,
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('$invocation');
}

class _UnreadableFile implements File {
  _UnreadableFile(this._real);

  final File _real;

  @override
  String get path => _real.path;

  @override
  Uri get uri => _real.uri;

  @override
  Future<Uint8List> readAsBytes() async => throw FileSystemException(
    'Cannot open file',
    _real.path,
    const OSError('Permission denied', 13),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('$invocation');
}

/// An [IOSink] and, once it is closed, the text written to it.
class _Printed {
  final StreamController<List<int>> _written = StreamController();
  late final Future<String> text = _written.stream
      .transform(utf8.decoder)
      .join();
  late final IOSink sink = IOSink(_written.sink);

  _Printed() {
    text;
    sink;
  }

  Future<String> closed() async {
    await sink.close();
    return text;
  }
}

void main() {
  late Directory policyDirectory;

  setUp(() async {
    policyDirectory = await Directory.systemTemp.createTemp('npp_load_rules');
  });

  tearDown(() => policyDirectory.delete(recursive: true));

  test('5. The policy service does not start on a load that fails', () async {
    final File locked = File('${policyDirectory.path}/locked_client_group.json')
      ..writeAsStringSync(jsonEncode({'id': 'locked', 'name': 'L'}));
    final printed = _Printed();

    await expectLater(
      loadRulesOrExit(
        () => nppCacheFromFiles(
          policyDirectory: _DirectoryWithUnreadableFile(
            policyDirectory,
            locked.path,
          ),
        ),
        err: printed.sink,
        exitWith: _exitWith,
      ),
      throwsA(isA<_Exited>().having((e) => e.code, 'code', 1)),
    );

    final String text = await printed.closed();
    expect(
      text,
      matches(RegExp('${RegExp.escape(locked.path)}: (?!no value).+')),
      reason: 'it prints the rule and why it could not be read',
    );
    expect(
      text,
      startsWith(
        'npp did not start: it could not read these stored rules. If the'
        ' reason is a key not yet conveyed to this keyfile, run'
        ' "at_activate conveyor" on a keyfile of this Atsign that holds it,'
        ' or start npp on such a keyfile; then start npp again.\n',
      ),
    );
  });

  test('A load with every rule readable gives its cache and does not exit',
      () async {
    File('${policyDirectory.path}/g1_client_group.json')
        .writeAsStringSync(jsonEncode({'id': 'g1', 'name': 'G'}));
    final printed = _Printed();

    final NppCache cache = await loadRulesOrExit(
      () => nppCacheFromFiles(policyDirectory: policyDirectory),
      err: printed.sink,
      exitWith: _exitWith,
    );

    expect(cache.clientGroups.map((g) => g.id), ['g1']);
    expect(await printed.closed(), isEmpty);
  });

  test(
      '6. A rule that will never load is listed with why, and the rest load'
      ' (the policy service prints the list at start)', () async {
    File('${policyDirectory.path}/g1_client_group.json')
        .writeAsStringSync(jsonEncode({'id': 'g1', 'name': 'G'}));
    final File bad = File('${policyDirectory.path}/bad_client_group.json')
      ..writeAsStringSync('not json');
    final File member = File(
      '${policyDirectory.path}/m1_client_group_member.json',
    )..writeAsStringSync(
        jsonEncode({'id': 'm1', 'clientId': 'nobody', 'clientGroupId': 'g1'}),
      );
    final printed = _Printed();

    final NppCache cache = await loadRulesOrExit(
      () => nppCacheFromFiles(policyDirectory: policyDirectory),
      err: printed.sink,
      exitWith: _exitWith,
    );

    expect(cache.clientGroups.map((g) => g.id), ['g1']);
    final List<String> lines = (await printed.closed()).trimRight().split('\n');
    expect(
      lines.first,
      'npp started without these stored rules, which will not load as they'
      ' are:',
    );
    expect(lines.skip(1), hasLength(2));
    expect(
      lines.skip(1),
      unorderedEquals([
        matches(RegExp('^${RegExp.escape(bad.path)}: it is not JSON: ')),
        matches(
          RegExp(
            '^${RegExp.escape(member.path)}: it names Client with id nobody, '
            'which is not loaded\$',
          ),
        ),
      ]),
    );
  });
}
