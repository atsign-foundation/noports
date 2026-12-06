import 'dart:io';

import 'package:noports_core/sshnp_foundation.dart';
import 'package:sshnoports/src/print_devices.dart';
import 'package:test/test.dart';

class _Written implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

void main() {
  test(
      'a listed device whose device info could not be read is printed with'
      ' why', () {
    final err = _Written();
    IOOverrides.runZoned(
      () => printDeviceList(
        ['gate', 'valve'],
        {
          'gate': {
            'devicename': 'gate',
            SshnpDeviceList.unreadableField: 'FormatException: not JSON',
          },
          'valve': {
            'devicename': 'valve',
            'version': '6.0.0',
            'corePackageVersion': '7.0.0',
          },
        },
      ),
      stderr: () => err,
    );

    expect(err.text.toString().split('\n'), [
      '  gate - device info not readable: FormatException: not JSON',
      '  valve - v6.0.0 (core v7.0.0)',
      '',
    ]);
  });
}
