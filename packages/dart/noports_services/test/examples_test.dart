import 'dart:convert';
import 'dart:io';

import 'package:noports_services/noports_services.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  final dir = Directory('test/examples');
  final manifest =
      jsonDecode(File('${dir.path}/manifest.json').readAsStringSync())
          as Map<String, Object?>;
  final configurations = (manifest['configurations']! as List)
      .cast<Map<String, Object?>>();
  final statuses = (manifest['statuses']! as List).cast<Map<String, Object?>>();

  test('Given the example files, then the manifest lists every one', () {
    final listed = {
      'manifest.json',
      for (final e in [...configurations, ...statuses]) e['file']! as String,
    };
    final onDisk = {
      for (final f in dir.listSync().whereType<File>()) f.uri.pathSegments.last,
    };
    expect(configurations, isNotEmpty);
    expect(statuses, isNotEmpty);
    expect(listed, onDisk);
  });

  group('Given the example configurations', () {
    for (final e in configurations) {
      final file = e['file']! as String;
      final text = File('${dir.path}/$file').readAsStringSync();
      if (e['valid'] == true) {
        test('when $file is parsed, then it is accepted', () {
          expectAccepted(ServicesConfig.parse(text));
        });
      } else {
        final path = e['path']! as String;
        test('when $file is parsed, then it is refused on $path', () {
          final r = ServicesConfig.parse(text);
          expect(r.isValid, isFalse);
          expect(r.problems.map((p) => p.path), contains(path));
        });
      }
    }
  });

  group('Given the example statuses', () {
    for (final e in statuses) {
      final file = e['file']! as String;
      test('when $file is parsed, then it is accepted', () {
        final text = File('${dir.path}/$file').readAsStringSync();
        expectAccepted(ServicesStatus.parse(text));
      });
    }
  });
}
