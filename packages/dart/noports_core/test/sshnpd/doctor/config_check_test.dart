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

    final List<String> potentialPaths = PlatformUtils.instance
        .getPotentialConfigPaths();
    final String looked = potentialPaths.first;

    /// Runs the check with [standIn] in place of the first file it looks
    /// for, and nothing in place of the platform's other potential files,
    /// so the machine the test runs on cannot satisfy the check itself.
    Future<CheckResult> checkWith(
      String standIn,
      Map<String, dynamic> context,
    ) => IOOverrides.runZoned(
      () => ConfigCheck().run(context),
      createFile: (String path) => Zone.root.run(
        () => File(
          path == looked
              ? standIn
              : potentialPaths.contains(path)
              ? '${dir.path}/absent-${potentialPaths.indexOf(path)}'
              : path,
        ),
      ),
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
        'No file at ${potentialPaths.join(', ')}'
        ' (Running CLI arguments is not recommended).',
      );
    });
  });
}
