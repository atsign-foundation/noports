import 'package:noports_services/noports_services.dart';
import 'package:test/test.dart';

void main() {
  // NOTE the literal is a contract with whoever writes the settings file.
  test('configAtsignSetting is /services/config-atsign', () {
    expect(configAtsignSetting, '/services/config-atsign');
  });

  // NOTE the literal is a contract with whoever writes the settings file.
  test('staySetting is /services/stay', () {
    expect(staySetting, '/services/stay');
  });
}
