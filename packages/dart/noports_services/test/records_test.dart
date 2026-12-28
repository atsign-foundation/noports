import 'package:noports_services/noports_services.dart';
import 'package:test/test.dart';

void main() {
  // NOTE the literals are a contract between endpoints and config Atsigns.
  test('an endpoint\'s device namespace sits under fleet.atsc', () {
    expect(fleetNamespace, 'fleet.atsc');
    expect(deviceNamespace('device_3'), 'device_3.fleet.atsc');
  });

  test('the configuration is the record the config Atsign shares with the '
      'endpoint', () {
    final key = configRecordKey(
      device: 'device_3',
      atsign: '@owner_7',
      configAtsign: '@vault',
    );

    expect(key.toString(), '@owner_7:config.device_3.fleet.atsc@vault');
    expect(key.key, 'config');
    expect(key.namespace, 'device_3.fleet.atsc');
  });

  test('the status is the record the endpoint shares with the config '
      'Atsign', () {
    final key = statusRecordKey(
      device: 'device_3',
      atsign: '@owner_7',
      configAtsign: '@vault',
    );

    expect(key.toString(), '@vault:status.device_3.fleet.atsc@owner_7');
    expect(key.key, 'status');
    expect(key.namespace, 'device_3.fleet.atsc');
    expect(key.metadata.ttr, -1);
    expect(key.metadata.ccd, isTrue);
  });

  test('an endpoint needs read and write on its device namespace only', () {
    expect(deviceRecordsGrant('device_3'), {'device_3.fleet.atsc': 'rw'});
  });

  test('the grant names the namespace the records are in, whatever the case '
      'of the device name', () {
    final key = configRecordKey(
      device: 'Pump',
      atsign: '@owner_7',
      configAtsign: '@vault',
    );

    expect(key.namespace, 'pump.fleet.atsc');
    expect(deviceRecordsGrant('Pump'), {'pump.fleet.atsc': 'rw'});
  });

  test('the record lines name both records with placeholders', () {
    expect(recordLines(), [
      'config @<atsign>:config.<device>.fleet.atsc@<config>',
      'status @<config>:status.<device>.fleet.atsc@<atsign>',
    ]);
  });

  test('a record line with real values in its placeholders is the record\'s '
      'key', () {
    expect(
      [
        for (final line in recordLines())
          line
              .replaceAll('<device>', 'device_3')
              .replaceAll('<atsign>', 'owner_7')
              .replaceAll('<config>', 'vault'),
      ],
      [
        'config @owner_7:config.device_3.fleet.atsc@vault',
        'status @vault:status.device_3.fleet.atsc@owner_7',
      ],
    );
  });

  test('a status record\'s name gives its device', () {
    expect(
      statusRecordDevice('@vault:status.sensor-7.fleet.atsc@endpoint_1'),
      'sensor-7',
    );
  });

  test('a cached status record\'s name gives the same device', () {
    expect(
      statusRecordDevice('cached:@vault:status.sensor-7.fleet.atsc@endpoint_1'),
      'sensor-7',
    );
  });

  test('a status record\'s name in capitals gives the device in lower case', () {
    expect(
      statusRecordDevice('@Vault:STATUS.Sensor-7.FLEET.ATSC@Endpoint_1'),
      'sensor-7',
    );
  });

  test('the name statusRecordKey builds gives its device in lower case', () {
    for (final device in ['p7', '_pump', 'Sensor-7', 'a' * 36]) {
      final key = statusRecordKey(
        device: device,
        atsign: '@endpoint_1',
        configAtsign: '@vault',
      );

      expect(statusRecordDevice(key.toString()), device.toLowerCase());
    }
  });

  for (final MapEntry(key: what, value: name) in {
    'a configuration record\'s name':
        '@endpoint_1:config.sensor-7.fleet.atsc@vault',
    'the name of the content key a status is sealed with':
        '@vault:k1.__ck.sensor-7.fleet.atsc@endpoint_1',
    'a dotted device': '@vault:status.a.b.fleet.atsc@endpoint_1',
    'a device of one character': '@vault:status.a.fleet.atsc@endpoint_1',
    'a device of 37 characters':
        '@vault:status.${'a' * 37}.fleet.atsc@endpoint_1',
    'a namespace that only ends like the fleet\'s':
        '@vault:status.x1.myfleet.atsc@endpoint_1',
    'a public name': 'public:status.sensor-7.fleet.atsc@endpoint_1',
    'an empty string': '',
    'a name with no Atsigns': 'status.sensor-7.fleet.atsc',
    'a name shared with nobody': 'status.sensor-7.fleet.atsc@endpoint_1',
    'a namespace with another character for its dot':
        '@vault:status.sensor-7.fleetxatsc@endpoint_1',
    'another character after status':
        '@vault:statusxsensor-7.fleet.atsc@endpoint_1',
    'another character before the namespace':
        '@vault:status.sensor-7xfleet.atsc@endpoint_1',
    'two Atsigns before the colon':
        '@a@b:status.sensor-7.fleet.atsc@endpoint_1',
    'two colons': '@a:b:status.sensor-7.fleet.atsc@endpoint_1',
    'an empty first Atsign': '@:status.sensor-7.fleet.atsc@endpoint_1',
    'an empty owner': '@vault:status.sensor-7.fleet.atsc@',
  }.entries) {
    test('$what gives no device', () {
      expect(statusRecordDevice(name), isNull);
    });
  }

  test('a status record\'s name with text around it gives no device', () {
    const name = '@vault:status.sensor-7.fleet.atsc@endpoint_1';

    for (final longer in ['local:$name', '$name:x', '$name@x']) {
      expect(statusRecordDevice(longer), isNull, reason: longer);
    }
  });

  test('the heartbeat is named under the endpoint\'s device namespace, in '
      'lower case', () {
    expect(heartbeatName('device_3'), 'heartbeat.device_3.fleet.atsc');
    expect(heartbeatName('Pump'), 'heartbeat.pump.fleet.atsc');
  });

  test('a heartbeat\'s name gives its device', () {
    expect(
      heartbeatDevice('@vault:heartbeat.sensor-7.fleet.atsc@endpoint_1'),
      'sensor-7',
    );
  });

  test('a heartbeat\'s name in capitals gives the device in lower case', () {
    expect(
      heartbeatDevice('@Vault:HEARTBEAT.Sensor-7.FLEET.ATSC@Endpoint_1'),
      'sensor-7',
    );
  });

  test('a notification named with heartbeatName gives its device in lower '
      'case', () {
    for (final device in ['p7', '_pump', 'Sensor-7', 'a' * 36]) {
      expect(
        heartbeatDevice('@vault:${heartbeatName(device)}@endpoint_1'),
        device.toLowerCase(),
      );
    }
  });

  for (final MapEntry(key: what, value: name) in {
    'a status record\'s name': '@vault:status.sensor-7.fleet.atsc@endpoint_1',
    'a cached heartbeat\'s name':
        'cached:@vault:heartbeat.sensor-7.fleet.atsc@endpoint_1',
    'a dotted device': '@vault:heartbeat.a.b.fleet.atsc@endpoint_1',
    'a device of one character': '@vault:heartbeat.a.fleet.atsc@endpoint_1',
    'a device of 37 characters':
        '@vault:heartbeat.${'a' * 37}.fleet.atsc@endpoint_1',
    'a namespace that only ends like the fleet\'s':
        '@vault:heartbeat.x1.myfleet.atsc@endpoint_1',
    'a public name': 'public:heartbeat.sensor-7.fleet.atsc@endpoint_1',
    'an empty string': '',
    'a name with no Atsigns': 'heartbeat.sensor-7.fleet.atsc',
    'a name shared with nobody': 'heartbeat.sensor-7.fleet.atsc@endpoint_1',
    'a namespace with another character for its dot':
        '@vault:heartbeat.sensor-7.fleetxatsc@endpoint_1',
    'another character after heartbeat':
        '@vault:heartbeatxsensor-7.fleet.atsc@endpoint_1',
    'another character before the namespace':
        '@vault:heartbeat.sensor-7xfleet.atsc@endpoint_1',
    'two Atsigns before the colon':
        '@a@b:heartbeat.sensor-7.fleet.atsc@endpoint_1',
    'two colons': '@a:b:heartbeat.sensor-7.fleet.atsc@endpoint_1',
    'an empty first Atsign': '@:heartbeat.sensor-7.fleet.atsc@endpoint_1',
    'an empty sender': '@vault:heartbeat.sensor-7.fleet.atsc@',
  }.entries) {
    test('$what gives no heartbeat device', () {
      expect(heartbeatDevice(name), isNull);
    });
  }

  test('a heartbeat\'s name with text around it gives no device', () {
    const name = '@vault:heartbeat.sensor-7.fleet.atsc@endpoint_1';

    for (final longer in ['local:$name', '$name:x', '$name@x']) {
      expect(heartbeatDevice(longer), isNull, reason: longer);
    }
  });

  // NOTE the literals are a contract between endpoints and config Atsigns.
  test('a status hash is the lower-case hex SHA-256 of the text\'s UTF-8 '
      'bytes', () {
    expect(
      statusHash(''),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      statusHash('abc'),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    expect(
      statusHash('\u00e9'),
      '4a99557e4033c3539de2eb65472017cad5f9557f7a0625a09f1c3f6e2ba69c4c',
    );
  });
}
