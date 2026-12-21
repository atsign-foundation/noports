import '../diagnostic_check.dart';
import '../utils/platform_utils.dart';

class PrerequisitesCheck extends DiagnosticCheck {
  final PlatformUtils _platform;

  /// Checks for the tools through [platform], by default the current
  /// platform's.
  PrerequisitesCheck({PlatformUtils? platform})
    : _platform = platform ?? PlatformUtils.instance;

  @override
  String get name => 'Prerequisites Check';

  @override
  String get description => 'Checks for the presence of curl and ssh-keygen';

  @override
  Future<CheckResult> run(Map<String, dynamic> context) async {
    final start = DateTime.now();
    List<String> missingTools = [];

    var tools = ['curl', 'ssh-keygen'];

    for (var tool in tools) {
      bool available = await _platform.isCommandAvailable(tool);
      if (!available) {
        missingTools.add(tool);
      }
    }

    if (missingTools.isEmpty) {
      return CheckResult(
        checkName: name,
        status: CheckStatus.pass,
        message: 'Every required tool is present (curl, ssh-keygen).',
        duration: DateTime.now().difference(start),
      );
    } else {
      return CheckResult(
        checkName: name,
        status: CheckStatus.fail, // This is a blocking issue!
        message: 'Missing required tools: ${missingTools.join(', ')}',
        duration: DateTime.now().difference(start),
      );
    }
  }
}
