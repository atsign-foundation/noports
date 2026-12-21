import 'package:flutter_test/flutter_test.dart';
import 'package:noports_config/features/config/model/config_schema.dart';
import 'package:noports_core/sshnpd.dart';

/// The daemon options the form deliberately does not show. Every entry
/// says why, so removing an option from the form means writing the
/// reason down here, and a new daemon option fails this test until
/// someone decides where it belongs.
const Map<SshnpdOption, String> notInTheForm = {
  SshnpdOption.sshClient:
      'sshnpd accepts ssh-client so existing config files still load, and '
      'only logs it; the form stopped offering it when the daemon stopped '
      'using it.',
};

void main() {
  test('every visible daemon option is in the form or exempted here', () {
    final covered = ConfigSchema.fields.map((f) => f.option).toSet();
    final missing = SshnpdOption.values.where(
      (o) =>
          o.option.configKey != null &&
          !o.option.hide &&
          !covered.contains(o) &&
          !notInTheForm.containsKey(o),
    );
    expect(
      missing,
      isEmpty,
      reason:
          'New sshnpd option(s) the form does not offer: '
          '${missing.map((o) => o.name).join(', ')}. Add a ConfigField in '
          'config_schema.dart, or exempt it in notInTheForm with the reason.',
    );
  });

  test('exemptions name only options that exist and are visible', () {
    for (final o in notInTheForm.keys) {
      expect(
        o.option.configKey,
        isNotNull,
        reason: '${o.name} has no config key; it needs no exemption.',
      );
      expect(
        o.option.hide,
        isFalse,
        reason: '${o.name} is hidden; it needs no exemption.',
      );
      expect(
        ConfigSchema.fields.map((f) => f.option),
        isNot(contains(o)),
        reason: '${o.name} is exempted but also in the form.',
      );
    }
  });
}
