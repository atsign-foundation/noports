import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the template is the packaged sshnpd.yaml, byte for byte', () {
    // README promises assets/sshnpd.template.yaml is a copy of the file
    // the packages install; this is the test that promise points at. A
    // first run of the app and a package install must start from the
    // same text, or the two drift apart silently.
    final packaged = File('../sshnoports/bundles/core/config/sshnpd.yaml');
    expect(
      packaged.existsSync(),
      isTrue,
      reason: 'the monorepo layout moved; update this path and the README',
    );
    expect(
      File('assets/sshnpd.template.yaml').readAsStringSync(),
      packaged.readAsStringSync(),
    );
  });
}
