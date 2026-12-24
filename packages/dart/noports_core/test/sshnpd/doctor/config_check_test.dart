/// Catalogue: features/sshnpd/settings_file_errors.feature
library;

import 'dart:async';
import 'dart:io';

import 'package:noports_core/src/sshnpd/doctor/checks/config_check.dart';
import 'package:noports_core/src/sshnpd/doctor/diagnostic_check.dart';
import 'package:noports_core/src/sshnpd/doctor/utils/platform_utils.dart';
import 'package:test/test.dart';

void main() {
  group('Scenario: The doctor names the file it found and prints none of its'
      ' lines', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('config_check'));
    tearDown(() => dir.deleteSync(recursive: true));

    final String looked = PlatformUtils.instance
        .getPotentialConfigPaths()
        .first;

    /// Runs the check with [standIn] in place of the file it looks for.
    Future<CheckResult> checkWith(
      String standIn,
      Map<String, dynamic> context,
    ) => IOOverrides.runZoned(
      () => ConfigCheck().run(context),
      createFile: (String path) =>
          Zone.root.run(() => File(path == looked ? standIn : path)),
    );

    test('a file which is there', () async {
      const String marker = 'DUMMY-MARKER';
      final File file = File('${dir.path}/service')
        ..writeAsStringSync('-m "@$marker" -d $marker\nmanager device\n');
      final Map<String, dynamic> context = {};

      final CheckResult result = await checkWith(file.path, context);

      expect(
        '${context['atKeys']}',
        contains(marker),
        reason: 'the control: the check read the file',
      );
      expect(result.status, CheckStatus.pass);
      expect(result.message, 'File found at: $looked');
    });

    test('a file which is not there', () async {
      final CheckResult result = await checkWith('${dir.path}/absent', {});

      expect(result.status, CheckStatus.fail);
      expect(
        result.message,
        'No file at $looked (Running CLI arguments is not recommended).',
      );
    });
  });
}
