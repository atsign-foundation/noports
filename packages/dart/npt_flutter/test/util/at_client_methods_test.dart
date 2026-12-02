import 'package:flutter_test/flutter_test.dart';
import 'package:npt_flutter/util/at_client_methods.dart';
import 'package:npt_flutter/util/constants.dart';
import 'package:package_info_plus/package_info_plus.dart';

void main() {
  group('loadAtClientPreference', () {
    test('names atsc.desktop, at the app\'s version, as the app', () async {
      PackageInfo.setMockInitialValues(
        appName: 'NoPorts Desktop',
        packageName: 'npt_flutter',
        version: '9.8.7',
        buildNumber: '65',
        buildSignature: '',
      );

      final preference = await AtClientMethods.loadAtClientPreference(
        'root.example',
      );

      expect(preference.atClientParticulars.appName, 'atsc.desktop');
      expect(preference.atClientParticulars.appVersion, '9.8.7');
      expect(preference.rootDomain, 'root.example');
      expect(preference.namespace, Constants.namespace);
    });
  });
}
