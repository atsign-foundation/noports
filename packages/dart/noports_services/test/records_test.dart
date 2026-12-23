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
  });

  test('the config Atsign\'s atServer may keep its copy of the status until '
      'the status changes or is deleted', () {
    final key = statusRecordKey(
      device: 'device_3',
      atsign: '@owner_7',
      configAtsign: '@vault',
    );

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
}
