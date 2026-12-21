/// Catalogue: features/atsc/services.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:at_utils/at_logger.dart';
import 'package:noports_core/utils.dart' show PostQuantumOptions;
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/create_at_client_cli.dart' show cliPreference;
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/reconciler.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:sshnoports/src/services/state_dir.dart';
import 'package:sshnoports/src/services/status_report.dart';
import 'package:sshnoports/src/services/tunnel_args.dart';
import 'package:sshnoports/src/version.dart' as binaries;
import 'package:test/test.dart';

import 'services_support.dart';

const String _configKey = '@endpoint_1:config.endpoint_1.fleet.atsc@vault';
const List<String> _earlierConfigKeys = [
  'services_config.endpoint_1.sshnp@endpoint_1',
  'config.endpoint_1.dev.fleet.atsc@endpoint_1',
];
const String _statusKey = '@vault:status.endpoint_1.fleet.atsc@endpoint_1';
const List<String> _earlierStatusKeys = [
  'status.endpoint_1.ctl.fleet.atsc@endpoint_1',
  'services_status.endpoint_1.sshnp@endpoint_1',
];

/// [endpoint1] with @vault2 as its config Atsign.
const DaemonSettings vault2 = DaemonSettings(
  atsign: '@endpoint_1',
  device: 'endpoint_1',
  configAtsign: '@vault2',
  keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
);

const String _namesNoConfigAtsign =
    'The settings file names no config Atsign at /services/config-atsign';

const DaemonSettings pump = DaemonSettings(
  atsign: '@endpoint_1',
  device: 'pump',
  configAtsign: '@vault',
  keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
);

const DaemonSettings valve = DaemonSettings(
  atsign: '@endpoint_2',
  device: 'valve',
  configAtsign: '@vault',
  keysFile: '/home/np/.atsign/keys/@endpoint_2_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
);

/// [pump]'s device name, enrolled on another Atsign.
const DaemonSettings pumpElsewhere = DaemonSettings(
  atsign: '@endpoint_2',
  device: 'pump',
  configAtsign: '@vault',
  keysFile: '/home/np/.atsign/keys/@endpoint_2_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
);

void main() {
  late Endpoint endpoint;
  late StoredRecordsClient atServer;

  setUp(() {
    endpoint = Endpoint();
    atServer = StoredRecordsClient();
  });

  /// Makes the endpoint read and write its records on [atServer], as it does
  /// on a real atServer, with the client it opens held by [atServer].
  void useAtServer() => endpoint.store = AtServerRecordStore(
        storagePath: '/unused',
        opener: (settings) async => atServer,
      );

  /// What the endpoint last wrote as its status record on [atServer].
  Map<String, Object?> remoteStatus() =>
      jsonDecode(atServer.stored[_statusKey]!) as Map<String, Object?>;

  /// A read that fails because the enrollment lacks the key the record is
  /// sealed with.
  Object lacksTheKey() => NskeyPrivateUnavailableException(
        '@endpoint_1',
        'endpoint_1.fleet.atsc',
        'kid-7',
        'not conveyed to this enrollment',
      );

  group('What a configuration does', () {
    test('A tunnel that is switched on is opened', () async {
      endpoint.records.fetch = ConfigText(configText(
        version: 1,
        tunnels: [
          tunnel('mqtt', localPort: 11883, relays: ['@relay'])
        ],
      ));

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, contains('start npt@mqtt.service'));
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      // NOTE the argument list npt@mqtt.service runs npt with is pinned raw.
      expect(
        tunnelNptArgs(
          appliedText: endpoint.state.files[appliedFile],
          settings: endpoint1,
          name: 'mqtt',
        ),
        [
          '--from=@endpoint_1',
          '--to=@hub',
          '--device=hub',
          '--remote-host=localhost',
          '--remote-port=1883',
          '--local-port=11883',
          '--local-host=127.0.0.1',
          '--srvd=@relay',
          '--timeout=0',
          '--key-file=/home/np/.atsign/keys/@endpoint_1_key.atKeys',
          '--root-server=root.atsign.org',
          '--kems=ml-kem-1024,x-wing',
          '--no-allow-legacy-encryption',
        ],
      );
    });

    test('A tunnel that is switched off is closed', () async {
      await endpoint.running(version4());
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );

      await endpoint.apply();

      expect(
          endpoint.events,
          containsAllInOrder([
            'stop npt@mqtt.service',
            'reset-failed npt@mqtt.service',
          ]));
      expect(endpoint.services.actions, ['stop npt@mqtt.service']);
      expect(endpoint.tunnelStatus('mqtt')['state'], 'off');
    });

    test('A tunnel taken out of the configuration is closed and forgotten',
        () async {
      await endpoint.running(version4());
      endpoint.records.fetch = ConfigText(configText(version: 5));

      await endpoint.apply();

      expect(endpoint.services.actions, ['stop npt@mqtt.service']);
      expect(endpoint.events, contains('reset-failed npt@mqtt.service'));
      expect(endpoint.services.units.keys, isNot(contains('npt@mqtt.service')));
      expect(endpoint.state.files[appliedFile], isNot(contains('mqtt')));
      expect(endpoint.state.files[restartsFile], isNot(contains('mqtt')));
      expect(endpoint.state.files[statusFile], isNot(contains('mqtt')));
      expect(endpoint.state.files.keys, isNot(contains('npt@mqtt.args')));
    });

    test('The daemon runs when the configuration says so', () async {
      final Directory dir = Directory.systemTemp.createTempSync('services');
      addTearDown(() => dir.deleteSync(recursive: true));
      final File settings = File(path.join(dir.path, 'sshnpd.yaml'))
        ..writeAsStringSync(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/endpoint_1.atKeys\n'
          'device:\n  name: endpoint_1\n'
          'access:\n  managers:\n    - "@manager"\n'
          'services:\n  config-atsign: "@vault"\n',
        );
      final List<int> before = settings.readAsBytesSync();
      endpoint.settings = () => readDaemonSettings(settings.path);
      endpoint.records.fetch = ConfigText(configText(version: 1));

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0, reason: result.error);
      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(settings.readAsBytesSync(), before);
    });

    test('The daemon is stopped when the configuration says so', () async {
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.records.fetch =
          ConfigText(configText(version: 1, sshnpd: false));

      await endpoint.apply();

      expect(endpoint.services.actions, ['stop sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      expect(endpoint.daemonStatus['state'], 'off');
    });

    test('Nothing is restarted when nothing has changed', () async {
      await endpoint.running(configText(
        version: 4,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      ));

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.events, isNot(contains(startsWith('reset-failed'))));
      expect(endpoint.events, isNot(contains('write applied.json')));
    });

    test('Changing one tunnel leaves the others alone', () async {
      await endpoint.running(configText(
        version: 4,
        tunnels: [
          tunnel('mqtt'),
          tunnel('database', localPort: 15432, remotePort: 5432),
        ],
      ));
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        tunnels: [
          tunnel('mqtt'),
          tunnel('database', localPort: 15432, remotePort: 5432, to: '@hub_2'),
        ],
      ));

      await endpoint.apply();

      expect(endpoint.services.actions, ['restart npt@database.service']);
      expect(endpoint.tunnelStatus('database')['state'], 'starting');
      expect(
        tunnelNptArgs(
          appliedText: endpoint.state.files[appliedFile],
          settings: endpoint1,
          name: 'database',
        ),
        contains('--to=@hub_2'),
      );
    });

    test('A tunnel changed by hand on the endpoint is put back', () async {
      await endpoint.running(version4());
      final String args = endpoint.state.files['npt@mqtt.args']!;
      endpoint.state.files[appliedFile] = endpoint.state.files[appliedFile]!
          .replaceFirst('"localPort":11883', '"localPort":12000');
      // NOTE a start by hand runs the edited file and records what it ran.
      endpoint.state.files['npt@mqtt.args'] =
          args.replaceFirst('--local-port=11883', '--local-port=12000');

      await endpoint.apply();

      expect(endpoint.services.actions, ['restart npt@mqtt.service']);
      expect(
        endpoint.state.files[appliedFile],
        '{"from":"atserver","atsign":"@endpoint_1","device":"endpoint_1",'
        '"configAtsign":"@vault",'
        '"config":${jsonEncode(jsonDecode(version4()))}}',
      );
      expect(endpoint.state.files['npt@mqtt.args'], args);

      endpoint.events.clear();
      endpoint.services.unit('npt@mqtt.service').activeState = 'inactive';

      await endpoint.apply();

      expect(endpoint.services.actions, ['start npt@mqtt.service']);
    });

    test(
        'Nothing the endpoint keeps about a tunnel holds the keys passphrase',
        () async {
      final DiskEndpoint disk = DiskEndpoint(passPhrase: testPassPhrase);
      final String config = disk.write('tunnels.json', version4());
      void expectNoneKept() {
        expect(disk.keptFiles, contains('npt@mqtt.args'));
        for (final MapEntry<String, String> kept in disk.keptFiles.entries) {
          expect(kept.value, isNot(contains(testPassPhrase)), reason: kept.key);
        }
      }

      expect(await runServices(['apply', '--file', config], disk.host()), 0,
          reason: '${disk.err}');
      expectNoneKept();

      expect(await runServices(['tunnel', 'mqtt'], disk.host()), 0,
          reason: '${disk.err}');

      expect(disk.nptRuns.single, contains('--passPhrase=$testPassPhrase'));
      expectNoneKept();
    }, testOn: '!windows');

    test('A new passphrase is used when a tunnel next starts', () async {
      final DiskEndpoint disk = DiskEndpoint(passPhrase: testPassPhrase);
      final String config = disk.write('tunnels.json', version4());
      expect(await runServices(['apply', '--file', config], disk.host()), 0);
      disk.active = true;
      expect(await runServices(['tunnel', 'mqtt'], disk.host()), 0);
      disk.systemctl.clear();
      disk.writeSettings('a new pass phrase');

      expect(await runServices(['apply', '--file', config], disk.host()), 0,
          reason: '${disk.err}');

      expect(disk.changes, isEmpty);
      expect(await runServices(['tunnel', 'mqtt'], disk.host()), 0);
      expect(disk.nptRuns.last, contains('--passPhrase=a new pass phrase'));
      expect(disk.nptRuns.last, isNot(contains('--passPhrase=$testPassPhrase')));

      // The same harness sees a restart when a non-passphrase argument moves.
      disk.systemctl.clear();
      disk.write(
        'tunnels.json',
        configText(version: 5, tunnels: [tunnel('mqtt', localPort: 12345)]),
      );
      expect(await runServices(['apply', '--file', config], disk.host()), 0,
          reason: '${disk.err}');
      expect(disk.changes, [
        ['restart', 'npt@mqtt.service'],
      ]);
    }, testOn: '!windows');
  });

  group('Where the configuration comes from', () {
    test('A new configuration is picked up at the next run', () async {
      await endpoint.running(version4());
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      ));

      await endpoint.apply();

      expect(endpoint.inForce, {'version': 5, 'from': 'atserver'});
      expect((endpoint.applied['config'] as Map)['version'], 5);
      expect(endpoint.services.actions, ['start npt@database.service']);
    });

    test(
        'The endpoint reads the configuration its config Atsign shares with '
        'it', () async {
      useAtServer();
      atServer.stored[_configKey] =
          configText(version: 3, tunnels: [tunnel('mqtt')]);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.inForce, {'version': 3, 'from': 'atserver'});
      expect(endpoint.applied['configAtsign'], '@vault');
      expect(endpoint.services.actions, contains('start npt@mqtt.service'));
    });

    test('A configuration stored under an earlier name is not read', () async {
      useAtServer();
      for (final String earlier in _earlierConfigKeys) {
        atServer.stored[earlier] =
            configText(version: 3, tunnels: [tunnel('mqtt')]);
      }

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.status['running'], isNull);
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(remoteStatus()['running'], isNull);
      expect(remoteStatus(), isNot(contains('configUnreadable')));
    });

    test(
        'The configuration comes from the config Atsign, whatever the policy '
        'Atsign is', () async {
      final Directory dir = Directory.systemTemp.createTempSync('services');
      addTearDown(() => dir.deleteSync(recursive: true));
      final File settings = File(path.join(dir.path, 'sshnpd.yaml'))
        ..writeAsStringSync(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/endpoint_1.atKeys\n'
          'device:\n  name: endpoint_1\n'
          'access:\n  policy: "@policy"\n'
          'services:\n  config-atsign: "@vault"\n',
        );
      endpoint.settings = () => readDaemonSettings(settings.path);
      useAtServer();
      atServer.stored['@endpoint_1:config.endpoint_1.fleet.atsc@policy'] =
          configText(version: 3, tunnels: [tunnel('printer')]);
      atServer.stored[_configKey] =
          configText(version: 5, tunnels: [tunnel('mqtt')]);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0, reason: result.error);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.inForce, {'version': 5, 'from': 'atserver'});
      expect(endpoint.services.actions, contains('start npt@mqtt.service'));
      expect(endpoint.services.actions,
          isNot(contains('start npt@printer.service')));
      expect(atServer.putOptions.keys, [_statusKey]);
    });

    test('A configuration another Atsign shares is not read', () async {
      useAtServer();
      atServer.stored['@endpoint_1:config.endpoint_1.fleet.atsc@hub'] =
          configText(version: 3, tunnels: [tunnel('mqtt')]);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.status['running'], isNull);
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(remoteStatus()['running'], isNull);
    });

    test(
        'An endpoint with no configuration yet runs the daemon and no '
        'tunnels', () async {
      endpoint.records.fetch = const NoConfigRecord();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(
        endpoint.services.units.entries.where((e) =>
            e.key != sshnpdUnit && e.value.activeState == 'active'),
        isEmpty,
      );
      expect(endpoint.status['running'], isNull);
      expect(jsonDecode(endpoint.records.written.single), {
        'schema': 1,
        'at': '2026-12-09T12:00:00.000Z',
        'readsSchemas': [1],
        'packageVersion': testPackageVersion,
        'packageInstalledAt': '2026-12-09T11:30:00.000Z',
        'running': null,
        'turnedDown': null,
      });
      expect(endpoint.status, isNot(contains('configUnreadable')));
      expect(jsonDecode(endpoint.records.written.single),
          isNot(contains('configUnreadable')));
    });

    test(
        "When @endpoint_1's atServer cannot be reached, the endpoint carries "
        'on as it was', () async {
      await endpoint.running(version4());
      final int written = endpoint.records.written.length;
      endpoint.records.fetch = const AtServerUnreachable('no route to host');

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      expect(endpoint.records.written, hasLength(written));
      expect(endpoint.status['problems'].toString(),
          contains("The endpoint's atServer could not be reached"));
    });

    test(
        "When only @vault's atServer cannot be reached, the endpoint carries "
        'on and shares no status', () async {
      await endpoint.running(version4());
      useAtServer();
      atServer.getFails = configAtsignUnreachable('@vault');
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      expect(atServer.putOptions, isEmpty,
          reason: 'no status is shared while @vault\'s atServer cannot be'
              ' reached');
      expect(endpoint.status['configUnreadable'], 'other');
      const String said = "@vault's atServer could not be reached, so the"
          ' configuration was not read and no status was shared';
      expect(
        describeServices(
          settings: endpoint1,
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
        ),
        contains('Problem: $said'),
      );
      expect(journal.messages, [startsWith(said)]);
      expect(journal.messages.single,
          isNot(contains("The endpoint's atServer")));
    });

    test(
        "When @endpoint_1's atServer gives no answer in time, the endpoint "
        'carries on and says only what it saw', () async {
      await endpoint.running(version4());
      useAtServer();
      atServer.getHangs = true;
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      final ApplyResult result =
          await withRecordTimeoutsElapsed(() => endpoint.apply());

      expect(result.exitCode, 0);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      expect(atServer.putAsked, isEmpty,
          reason: 'no status is shared after a read that got no answer');
      expect(endpoint.status['configUnreadable'], 'other');
      const String said = "@endpoint_1's atServer gave no answer within 30"
          ' seconds while the configuration @vault shares was read';
      expect(
        describeServices(
          settings: endpoint1,
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
        ),
        contains('Problem: $said'),
      );
      expect(journal.messages, [said]);
    });

    test(
        "When @vault's atServer cannot be reached but @endpoint_1's atServer "
        'holds a copy, the endpoint runs the copy and says its status was not '
        'shared', () async {
      final String version5 = configText(
        version: 5,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      );
      const String noAnswer = "@endpoint_1's atServer gave no answer within 30"
          ' seconds while the status was shared';
      for (final (String how, void Function() vaultDown, String says) in [
        (
          'refused',
          () => atServer.putFails = Exception('Internal server exception'),
          'The status was not written: Exception: Internal server exception',
        ),
        (
          'silent',
          () => atServer.putHangs = true,
          'The status was not written: $noAnswer',
        ),
      ]) {
        endpoint = Endpoint();
        atServer = StoredRecordsClient();
        await endpoint.running(version4());
        useAtServer();
        atServer.stored[_configKey] = version5;
        vaultDown();
        final JournalHandler journal = JournalHandler();
        journalTo(journal);

        final ApplyResult result =
            await withRecordTimeoutsElapsed(() => endpoint.apply());

        expect(result.exitCode, 0, reason: how);
        expect(atServer.asked, [_configKey], reason: how);
        expect(endpoint.inForce, {'version': 5, 'from': 'atserver'},
            reason: how);
        expect(endpoint.services.actions, ['start npt@database.service'],
            reason: how);
        expect(atServer.putAsked, [_statusKey],
            reason: '$how: the status is tried after the copy was read');
        expect(atServer.stored, isNot(contains(_statusKey)), reason: how);
        expect(endpoint.status, isNot(contains('configUnreadable')),
            reason: how);
        expect(journal.messages, [says], reason: how);
        expect(endpoint.status['problems'], [says], reason: how);
        expect(
          describeServices(
            settings: endpoint1,
            appliedText: endpoint.state.files[appliedFile],
            statusText: endpoint.state.files[statusFile],
          ),
          allOf(contains('Problem: $says'),
              isNot(contains('could not be reached'))),
          reason: how,
        );
      }
    });

    test(
        'After a restart with no network, the endpoint runs its last '
        'configuration', () async {
      await endpoint.running(version4());
      for (final FakeUnit unit in endpoint.services.units.values) {
        unit
          ..activeState = 'inactive'
          ..restarts = 0;
      }
      endpoint.records.fetch = const AtServerUnreachable('network is down');

      await endpoint.apply();

      expect(endpoint.services.actions, [
        'start sshnpd.service',
        'start npt@mqtt.service',
      ]);
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
    });

    test(
        "A machine enrolled as another device does not run the earlier device's "
        'configuration', () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(
        version: 2,
        tunnels: [tunnel('echo')],
      ));
      expect(endpoint.services.unit('npt@echo.service').activeState, 'active');
      expect(endpoint.state.files, contains('npt@echo.args'));
      endpoint.settings = () => valve;
      endpoint.records.fetch = const NoConfigRecord();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, ['stop npt@echo.service']);
      expect(endpoint.services.unit('npt@echo.service').activeState, 'inactive');
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(endpoint.state.files, isNot(contains('npt@echo.args')));
      expect(endpoint.status['running'], isNull);
      expect(jsonDecode(endpoint.records.written.last)['running'], isNull);
      expect(
        describeServices(
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
          settings: valve,
        ),
        contains('Configuration: none yet\n'),
      );
    });

    test('A machine enrolled as another device runs the daemon again',
        () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(version: 2, sshnpd: false));
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      endpoint.settings = () => valve;
      endpoint.records.fetch = const NoConfigRecord();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(endpoint.status['running'], isNull);
      expect(
        describeServices(
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
          settings: valve,
        ),
        contains('Configuration: none yet\n'),
      );

      endpoint.events.clear();
      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
    });

    test(
        "A machine enrolled as another device does not start the daemon its "
        'own configuration switches off', () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(version: 2, sshnpd: false));
      endpoint.settings = () => valve;
      endpoint.records.fetch = ConfigText(configText(version: 3, sshnpd: false));

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      expect(endpoint.inForce, {'version': 3, 'from': 'atserver'});
    });

    test(
        'With no configuration saved or stored, the daemon runs whatever an '
        "earlier device's configuration said", () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(version: 2));
      endpoint.services.unit(sshnpdUnit).activeState = 'inactive';
      endpoint.settings = () => valve;
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
    });

    test(
        'The run says why it starts the daemon when no configuration is in '
        'force', () async {
      final JournalHandler journal = JournalHandler();
      journalTo(journal);
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(
        journal.messages,
        contains('No configuration is in force for '
            '${endpoint.settings().device}, so apply starts sshnpd'),
      );
    });

    test(
        'The daemon is not started when the atServer cannot be reached and '
        'nothing is saved', () async {
      endpoint.records.fetch = const AtServerUnreachable('no route to host');

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
    });

    test(
        'The daemon is not started when the configuration record cannot be '
        'read and nothing is saved', () async {
      endpoint.records.fetch = const RecordReadFailed('cannot decrypt');

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
    });

    test(
        'With the configuration record deleted on the atServer, the daemon a '
        "saved configuration switches off is not started", () async {
      await endpoint.running(configText(version: 2, sshnpd: false));
      endpoint.services.unit(sshnpdUnit).activeState = 'inactive';
      endpoint.events.clear();
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      expect(endpoint.inForce, {'version': 2, 'from': 'atserver'});
    });

    test(
        'A first configuration that is turned down leaves the daemon as it '
        'is', () async {
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        extra: {'priority': 'high'},
      ));

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      expect(endpoint.inForce, isNull);
      expect((endpoint.status['turnedDown'] as Map)['version'], 5);
    });

    test(
        'A saved file from NoPorts 6.0.1 is removed with its warning, and '
        'the daemon starts when the atServer holds no configuration',
        () async {
      await endpoint.running(configText(version: 2, sshnpd: false));
      endpoint.state.files[appliedFile] = '{"from":"atserver","config":'
          '${jsonEncode(jsonDecode(configText(version: 2, sshnpd: false)))}}';
      endpoint.events.clear();
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(
        endpoint.status['problems'].toString(),
        allOf(contains('so NoPorts 6.0.1 or earlier wrote it; it is removed'),
            isNot(contains('another'))),
      );
    });

    test(
        'A machine enrolled as another device does not start a daemon that '
        'is already running', () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(version: 2, sshnpd: false));
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.settings = () => valve;
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
    });

    test(
        'A daemon that cannot be started after a device change is reported '
        'and the run goes on', () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(version: 2, sshnpd: false));
      endpoint.settings = () => valve;
      endpoint.records.fetch = const NoConfigRecord();
      endpoint.services.failing.add(sshnpdUnit);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.status['problems'].toString(), contains(sshnpdUnit));
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      expect(endpoint.status['running'], isNull);
    });

    test(
        "A tunnel does not start from another device's saved configuration",
        () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(
        version: 2,
        tunnels: [tunnel('echo')],
      ));
      final String applied = endpoint.state.files[appliedFile]!;

      expect(
        () => tunnelNptArgs(appliedText: applied, settings: valve, name: 'echo'),
        throwsA(isA<TunnelException>().having(
            (e) => e.message, 'message', contains("another device's"))),
      );

      final DiskEndpoint disk = DiskEndpoint();
      File(path.join(disk.state, appliedFile)).writeAsStringSync(applied);

      expect(await runServices(['tunnel', 'echo'], disk.host()),
          tunnelRefusedExitCode);

      expect('${disk.err}', contains("another device's"));
      expect(disk.nptRuns, isEmpty);
      expect(disk.keptFiles, isNot(contains('npt@echo.args')));
    });

    test(
        "A machine enrolled on another Atsign under the same device name does "
        "not run the earlier Atsign's configuration", () async {
      endpoint.settings = () => pump;
      await endpoint.running(configText(
        version: 2,
        tunnels: [tunnel('echo')],
      ));
      final String applied = endpoint.state.files[appliedFile]!;
      endpoint.settings = () => pumpElsewhere;
      endpoint.records.fetch = const NoConfigRecord();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, ['stop npt@echo.service']);
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(endpoint.status['running'], isNull);

      expect(
        () => tunnelNptArgs(
            appliedText: applied, settings: pumpElsewhere, name: 'echo'),
        throwsA(isA<TunnelException>().having(
            (e) => e.message, 'message', contains("another device's"))),
      );
      expect(
        describeServices(appliedText: applied, settings: pumpElsewhere),
        contains('Configuration: none yet\n'),
      );
      expect(
        describeServices(appliedText: applied, settings: pump),
        contains('Configuration: version 2'),
        reason: 'the control: the same text under its own Atsign is shown',
      );
    });

    test(
        'atsc services tunnel and status, run on another Atsign under the '
        "same device name, do not use the earlier Atsign's configuration",
        () async {
      endpoint.settings = () => endpoint1;
      await endpoint.running(configText(
        version: 2,
        tunnels: [tunnel('echo')],
      ));
      final String applied = endpoint.state.files[appliedFile]!;
      expect(applied, contains('"atsign":"@endpoint_1"'));
      final DiskEndpoint disk = DiskEndpoint();
      final String settings = File(path.join(disk.dir.path, 'sshnpd.yaml'))
          .readAsStringSync()
          .replaceFirst('@endpoint_1', '@endpoint_2');
      File(path.join(disk.dir.path, 'sshnpd.yaml'))
          .writeAsStringSync(settings);
      expect(settings, contains('name: endpoint_1'));
      File(path.join(disk.state, appliedFile)).writeAsStringSync(applied);

      expect(await runServices(['tunnel', 'echo'], disk.host()),
          tunnelRefusedExitCode);
      expect('${disk.err}', contains("another device's"));
      expect(disk.nptRuns, isEmpty);

      expect(await runServices(['status'], disk.host()), 0);
      expect('${disk.out}', contains('Configuration: none yet\n'));

      disk.out.clear();
      File(path.join(disk.dir.path, 'sshnpd.yaml'))
          .writeAsStringSync(settings.replaceFirst('@endpoint_2', '@endpoint_1'));
      expect(await runServices(['status'], disk.host()), 0);
      expect('${disk.out}', contains('Configuration: version 2'),
          reason: 'the control: its own Atsign shows it');
    });

    test('A tunnel atsc services refuses to run waits for the next apply',
        () async {
      final Endpoint other = Endpoint()..settings = () => pump;
      await other.running(configText(version: 2, tunnels: [tunnel('ssh')]));
      final String anothers = other.state.files[appliedFile]!;
      final String unit = File(path.join(
        packageScripts,
        'npt@.service',
      )).readAsStringSync();

      expect(unit, contains('\nRestartPreventExitStatus=78\n'));
      expect(unit, contains('\nRestart=always\n'));

      for (final (String refusal, String? saved, String text) in [
        ('no saved configuration', null, 'no saved configuration'),
        ("another device's", anothers, "another device's"),
        (
          'lists no tunnel "ssh"',
          configText(version: 3, tunnels: [tunnel('mqtt')]),
          'lists no tunnel "ssh"',
        ),
        (
          'has "ssh" switched off',
          configText(version: 3, tunnels: [tunnel('ssh', on: false)]),
          'switched off',
        ),
      ]) {
        final DiskEndpoint disk = DiskEndpoint();
        if (saved != null && saved != anothers) {
          expect(
              await runServices(
                  ['apply', '--file', disk.write('tunnels.json', saved)],
                  disk.host()),
              0,
              reason: '$refusal: ${disk.err}');
          disk.err.clear();
        } else if (saved != null) {
          File(path.join(disk.state, appliedFile)).writeAsStringSync(saved);
        }

        expect(await runServices(['tunnel', 'ssh'], disk.host()), 78,
            reason: refusal);

        expect(tunnelRefusedExitCode, 78);
        expect('${disk.err}', contains(text), reason: refusal);
        expect(disk.nptRuns, isEmpty, reason: refusal);
      }

      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.services.unit('npt@ssh.service').activeState = 'failed';
      endpoint.records.fetch = ConfigText(configText(
        version: 4,
        tunnels: [tunnel('ssh')],
      ));

      await endpoint.apply();

      expect(endpoint.services.actions, ['start npt@ssh.service']);
      expect(endpoint.services.unit('npt@ssh.service').activeState, 'active');
    });

    test(
        'For demos, a configuration can be applied once from a file on the '
        'endpoint', () async {
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply(
        file: (
          path: 'tunnels.json',
          text: configText(version: 3, tunnels: [tunnel('mqtt')]),
        ),
      );

      expect(endpoint.services.actions, contains('start npt@mqtt.service'));
      expect(endpoint.inForce, {'version': 3, 'from': 'file'});

      endpoint.events.clear();
      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.inForce, {'version': 3, 'from': 'file'});

      endpoint.records.fetch = ConfigText(configText(version: 6));
      await endpoint.apply();

      expect(endpoint.inForce, {'version': 6, 'from': 'atserver'});
      expect(endpoint.services.actions, ['stop npt@mqtt.service']);
    });
  });

  group('The config Atsign setting', () {
    test(
        'With no config Atsign, the endpoint keeps its last configuration and '
        'says what is missing', () async {
      await endpoint.running(version4());
      final int written = endpoint.records.written.length;
      final int reads = endpoint.records.reads;
      endpoint.settings = () => noConfigAtsign;
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 1);
      expect(result.error, _namesNoConfigAtsign);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      expect(endpoint.state.files, contains(appliedFile));
      expect(endpoint.records.reads, reads, reason: 'no configuration read');
      expect(endpoint.records.written, hasLength(written),
          reason: 'no status shared');
      expect(journal.messages, [startsWith(_namesNoConfigAtsign)]);
      final String shown = describeServices(
        settings: noConfigAtsign,
        appliedText: endpoint.state.files[appliedFile],
        statusText: endpoint.state.files[statusFile],
      );
      expect(shown, contains('Problem: $_namesNoConfigAtsign'));
      expect(
          shown,
          contains('Config Atsign: none; the settings file names none at '
              '/services/config-atsign\n'));
      expect(shown, contains('Configuration: version 4'));
    });

    test(
        'After a restart with no config Atsign, the endpoint runs its last '
        'configuration', () async {
      await endpoint.running(version4());
      for (final FakeUnit unit in endpoint.services.units.values) {
        unit
          ..activeState = 'inactive'
          ..restarts = 0;
      }
      final int reads = endpoint.records.reads;
      endpoint.settings = () => noConfigAtsign;

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 1);
      expect(endpoint.services.actions, [
        'start sshnpd.service',
        'start npt@mqtt.service',
      ]);
      expect(endpoint.records.reads, reads);
      expect(
        tunnelNptArgs(
          appliedText: endpoint.state.files[appliedFile],
          settings: noConfigAtsign,
          name: 'mqtt',
        ),
        contains('--local-port=11883'),
        reason: 'npt@mqtt runs the saved configuration when it restarts',
      );
    });

    test('A new endpoint with no config Atsign starts and stops nothing',
        () async {
      endpoint.services.unit('npt@echo.service').activeState = 'active';
      endpoint.settings = () => noConfigAtsign;
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 1);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      expect(endpoint.services.unit('npt@echo.service').activeState, 'active');
      expect(endpoint.records.reads, 0);
      expect(endpoint.records.written, isEmpty);
      expect(endpoint.status['running'], isNull);
      expect(endpoint.status['problems'], [startsWith(_namesNoConfigAtsign)]);
      expect(journal.messages, [startsWith(_namesNoConfigAtsign)]);
    });

    for (final (String title, String value, String says) in [
      (
        'A config Atsign that is not a valid Atsign is refused',
        '"not an atsign"',
        '/services/config-atsign is not a valid Atsign',
      ),
      (
        "The endpoint's own Atsign is refused as its config Atsign",
        '"@endpoint_1"',
        'the config Atsign at /services/config-atsign must be another Atsign '
            "than the endpoint's own",
      ),
    ]) {
      test(title, () async {
        final DiskEndpoint disk = DiskEndpoint(configAtsign: null);
        File(path.join(disk.dir.path, 'sshnpd.yaml')).writeAsStringSync(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: endpoint_1\n'
          'services:\n  config-atsign: $value\n',
        );
        final Endpoint before = Endpoint();
        await before.running(version4());
        final String applied = before.state.files[appliedFile]!;
        File(path.join(disk.state, appliedFile)).writeAsStringSync(applied);

        expect(await runServices(['apply'], disk.host()), 1);

        expect('${disk.err}', contains(says));
        expect(disk.changes, isEmpty);
        expect(disk.records.reads, 0);
        expect(disk.records.written, isEmpty);
        expect(disk.keptFiles[appliedFile], applied);
        expect(disk.keptFiles, isNot(contains(statusFile)));
      }, testOn: '!windows');
    }

    test('A configuration saved from another config Atsign is not run',
        () async {
      await endpoint.running(configText(version: 2, tunnels: [tunnel('echo')]));
      expect(endpoint.services.unit('npt@echo.service').activeState, 'active');
      expect(
        () => tunnelNptArgs(
          appliedText: endpoint.state.files[appliedFile],
          settings: vault2,
          name: 'echo',
        ),
        throwsA(isA<TunnelException>().having((e) => e.message, 'message',
            contains('from another config Atsign'))),
        reason: 'npt@echo does not restart from it before apply runs',
      );
      endpoint.settings = () => vault2;
      endpoint.records.fetch = const NoConfigRecord();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.records.readFrom.last, '@vault2');
      expect(endpoint.services.actions, ['stop npt@echo.service']);
      expect(
          endpoint.services.unit('npt@echo.service').activeState, 'inactive');
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(endpoint.status['problems'], [
        'applied.json is from config Atsign @vault, not @vault2; it is removed',
      ]);
      expect(endpoint.records.sharedWith.last, '@vault2');
      expect(jsonDecode(endpoint.records.written.last)['running'], isNull);
    });
  });

  group('Configurations that cannot be read', () {
    test(
        "An endpoint that does not hold its configuration's key says so, and "
        'keeps running the last one', () async {
      await endpoint.running(version4());
      useAtServer();
      atServer.getFails = lacksTheKey();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      expect((remoteStatus()['running'] as Map)['version'], 4);
      expect(remoteStatus()['configUnreadable'], 'missingKey');
      expect(endpoint.status['configUnreadable'], 'missingKey');
    });

    test(
        "A new endpoint that does not hold its configuration's key starts "
        'nothing, and says why', () async {
      useAtServer();
      atServer.getFails = lacksTheKey();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.units, isEmpty);
      expect(remoteStatus()['running'], isNull);
      expect(remoteStatus()['configUnreadable'], 'missingKey');
    });

    test(
        'A configuration that cannot be read for another reason is reported '
        'without the reason', () async {
      await endpoint.running(version4());
      useAtServer();
      const String reason = 'the atServer said AT0009 for this endpoint';
      atServer.getFails = UnAuthorizedException(reason);
      final JournalHandler journal = JournalHandler();
      final LoggingHandler before = AtSignLogger.defaultLoggingHandler;
      AtSignLogger.defaultLoggingHandler = journal;
      addTearDown(() => AtSignLogger.defaultLoggingHandler = before);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      expect(remoteStatus()['configUnreadable'], 'other');
      expect(atServer.stored[_statusKey], isNot(contains('AT0009')));
      expect(atServer.stored[_statusKey], isNot(contains('problems')));
      expect(endpoint.status['problems'].toString(), contains(reason));
      expect(
        describeServices(
          settings: endpoint1,
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
        ),
        contains('Problem: The configuration record could not be read:'),
      );
      expect(
        describeServices(
          settings: endpoint1,
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
        ),
        contains(reason),
      );
      expect(journal.messages, [contains(reason)]);
    });

    test(
        'Once the configuration can be read again, the status stops saying '
        'it could not', () async {
      await endpoint.running(version4());
      useAtServer();
      atServer.getFails = lacksTheKey();
      await endpoint.apply();
      expect(remoteStatus()['configUnreadable'], 'missingKey');
      atServer
        ..getFails = null
        ..stored[_configKey] = configText(
          version: 5,
          tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
        );

      await endpoint.apply();

      expect(endpoint.inForce, {'version': 5, 'from': 'atserver'});
      expect(endpoint.services.actions, ['start npt@database.service']);
      expect(remoteStatus(), isNot(contains('configUnreadable')));
      expect(endpoint.status, isNot(contains('configUnreadable')));
    });

    test('A configuration given by hand says nothing about a configuration '
        'that could not be read', () async {
      useAtServer();
      atServer.getFails = lacksTheKey();

      await endpoint.apply(
        file: (path: 'tunnels.json', text: version4()),
      );

      expect(endpoint.inForce, {'version': 4, 'from': 'file'});
      expect(remoteStatus(), isNot(contains('configUnreadable')));
    });

    test('An atServer that cannot be reached writes no status and so says '
        'nothing about a configuration that could not be read', () async {
      await endpoint.running(version4());
      useAtServer();
      atServer.getFails = const SocketException('network is down');

      await endpoint.apply();

      expect(atServer.stored, isNot(contains(_statusKey)));
      expect(endpoint.status, isNot(contains('configUnreadable')));
    });
  });

  group('Configurations that cannot be read, as at_client throws them', () {
    test(
        "When @endpoint_1's atServer cannot be reached, the endpoint carries "
        'on as it was', () async {
      await endpoint.running(version4());
      useAtServer();
      final int actions = endpoint.services.actions.length;

      for (final AtClientException error in [
        droppedConnection(),
        ...timedOutReads(),
      ]) {
        atServer.getFails = error;

        final ApplyResult result = await endpoint.apply();

        expect(result.exitCode, 0, reason: '${error.originalError}');
        expect(endpoint.services.actions, hasLength(actions));
        expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
        expect(atServer.stored, isNot(contains(_statusKey)));
        expect(endpoint.status, isNot(contains('configUnreadable')));
      }
    });

    test(
        'A configuration that cannot be read for another reason is reported '
        'without the reason', () async {
      await endpoint.running(version4());
      useAtServer();
      atServer.getFails = refusedByAtServer();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      expect(remoteStatus()['configUnreadable'], 'other');
      expect(atServer.stored[_statusKey],
          isNot(contains('not authorised for this key')));
    });
  });

  group('Configurations that are turned down', () {
    test(
        'A configuration with something the endpoint does not understand is '
        'turned down', () async {
      await endpoint.running(version4());
      final String applied = endpoint.state.files[appliedFile]!;
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        tunnels: [tunnel('mqtt', localPort: 12000)],
        extra: {'priority': 'high'},
      ));

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.state.files[appliedFile], applied);
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      final Map turnedDown = endpoint.status['turnedDown'] as Map;
      expect(turnedDown['version'], 5);
      expect(turnedDown['reason'], contains('priority'));
    });

    test('A configuration with a badly formed tunnel is turned down', () async {
      final Map<String, (Map<String, Object?>, String)> examples = {
        'name': (tunnel('my tunnel'), 'tunnels[0].name'),
        'Atsign to reach': (tunnel('mqtt', to: 'hub'), 'tunnels[0].to'),
        'device to reach': (
          tunnel('mqtt', device: 'a name with spaces'),
          'tunnels[0].device'
        ),
        'host to reach': (
          tunnel('mqtt', remoteHost: 'localhost --srvd @x'),
          'tunnels[0].remoteHost'
        ),
        'port to reach': (
          tunnel('mqtt', remotePort: 70000),
          'tunnels[0].remotePort'
        ),
        'local port': (
          tunnel('mqtt', localPort: 70000),
          'tunnels[0].localPort'
        ),
        'relay': (tunnel('mqtt', relays: ['relay1']), 'tunnels[0].relays[0]'),
      };
      for (final MapEntry(key: part, value: (bad, field)) in examples.entries) {
        final Endpoint e = Endpoint();
        await e.running(version4());
        final String applied = e.state.files[appliedFile]!;
        e.records.fetch = ConfigText(configText(version: 5, tunnels: [bad]));

        await e.apply();

        expect(e.services.actions, isEmpty, reason: part);
        expect(e.state.files[appliedFile], applied, reason: part);
        final Map turnedDown = e.status['turnedDown'] as Map;
        expect(turnedDown['version'], 5, reason: part);
        expect(turnedDown['reason'], contains(field), reason: part);
      }
    });

    test('Two tunnels cannot share a name or a local port', () async {
      for (final (List<Map<String, Object?>> tunnels, String field) in [
        (
          [tunnel('mqtt'), tunnel('database', localPort: 11883)],
          'tunnels[1].localPort'
        ),
        ([tunnel('mqtt'), tunnel('mqtt', localPort: 15432)], 'tunnels[1].name'),
      ]) {
        final Endpoint e = Endpoint();
        await e.running(version4());
        final String applied = e.state.files[appliedFile]!;
        e.records.fetch = ConfigText(configText(version: 5, tunnels: tunnels));

        await e.apply();

        expect(e.services.actions, isEmpty, reason: field);
        expect(e.state.files[appliedFile], applied, reason: field);
        expect(
          (e.status['turnedDown'] as Map)['reason'],
          contains(field),
          reason: field,
        );
      }
    });
  });

  group('Runs', () {
    test('Two runs at the same time take turns', () async {
      endpoint.records.fetch = ConfigText(version4());
      final Completer<void> firstMayFinish = Completer();
      endpoint.services.beforeAction = () => firstMayFinish.future;

      final Future<ApplyResult> first = endpoint.apply();
      await pumpEventQueue();
      final Future<ApplyResult> second = endpoint.apply();
      await pumpEventQueue();

      expect(endpoint.state.lockAttempts, greaterThan(2),
          reason: 'the second run is waiting for the lock');
      expect(endpoint.services.actions, isEmpty);

      endpoint.services.beforeAction = null;
      firstMayFinish.complete();
      final List<ApplyResult> results = await Future.wait([first, second]);

      expect([for (final r in results) r.exitCode], [0, 0]);
      expect(
          endpoint.events.where((e) => e == 'write status.json'), hasLength(2));
      expect(
        endpoint.events.indexOf('start npt@mqtt.service'),
        lessThan(endpoint.events.indexOf('write status.json')),
      );
      expect(
          endpoint.services.actions,
          [
            'start sshnpd.service',
            'start npt@mqtt.service',
          ],
          reason: 'the second run found everything as asked');
    });

    test('A run that has to wait more than a minute gives up', () async {
      endpoint.records.fetch = ConfigText(version4());
      endpoint.state.held = true;
      final DateTime started = endpoint.clock.now();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 1);
      expect(result.error, contains('lock'));
      expect(endpoint.events, isEmpty);
      expect(endpoint.records.reads, 0);
      expect(
        endpoint.clock.now().difference(started),
        greaterThanOrEqualTo(const Duration(seconds: 60)),
      );
      expect(
        endpoint.clock.now().difference(started),
        lessThan(const Duration(seconds: 61)),
      );
    });

    test(
        'systemd does not stop a run while it waits for the lock or the '
        'atServer', () {
      final String unit = File(
        path.join('bundles', 'shell', 'systemd.nfpm', 'atsc-apply.service'),
      ).readAsStringSync();
      final Duration timeout = Duration(
        seconds: int.parse(
          RegExp(r'^TimeoutStartSec=(\d+)$', multiLine: true)
              .firstMatch(unit)!
              .group(1)!,
        ),
      );

      // NOTE the atServer is asked three times: open, read and write.
      final Duration lockAndAtServerWaits =
          defaultLockWait + defaultRecordTimeout * 3 + defaultStartUpWait;

      expect(timeout, greaterThan(lockAndAtServerWaits));
    });

    test(
        "A run lets its Atsign's key housekeeping finish before it stops",
        () async {
      final DiskEndpoint disk = DiskEndpoint();
      final StoredRecordsClient server = StoredRecordsClient()
        ..stored[_configKey] = configText(version: 1, sshnpd: false);
      final JournalHandler journal = JournalHandler();
      journalTo(journal);
      final Completer<void> housekeeping = Completer<void>();
      final AtServerRecordStore store = AtServerRecordStore(
        storagePath: '/unused',
        opener: (settings) async => server,
        startUpOf: (client) {
          Timer(const Duration(milliseconds: 100), () {
            server.events.add('housekeeping done');
            housekeeping.complete();
          });
          return housekeeping.future;
        },
      );

      final int exitCode =
          await runServices(['apply'], disk.host(records: (_) => store));

      expect(exitCode, 0);
      expect(server.events, ['housekeeping done', 'stop']);
      expect(server.stored.keys, contains(_statusKey));
      expect(journal.messages, isEmpty);
      expect(defaultStartUpWait, const Duration(seconds: 30));
    });

    test('A run does not wait more than 30 seconds for the key housekeeping',
        () async {
      final DiskEndpoint disk = DiskEndpoint();
      final StoredRecordsClient server = StoredRecordsClient()
        ..stored[_configKey] = configText(version: 1, sshnpd: false);
      final JournalHandler journal = JournalHandler();
      journalTo(journal);
      final AtServerRecordStore store = AtServerRecordStore(
        storagePath: '/unused',
        startUpWait: const Duration(milliseconds: 100),
        opener: (settings) async => server,
        startUpOf: (client) => Completer<void>().future,
      );

      final int exitCode =
          await runServices(['apply'], disk.host(records: (_) => store));

      expect(exitCode, 0);
      expect(server.events, ['stop']);
      expect(journal.messages, [contains('had not completed within')]);
      expect(defaultStartUpWait, const Duration(seconds: 30));
    });

    test('One tunnel that will not start does not stop the others', () async {
      endpoint.services.failing.add('npt@mqtt.service');
      endpoint.records.fetch = ConfigText(configText(
        version: 1,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      ));

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(
          endpoint.services.unit('npt@database.service').activeState, 'active');
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
      expect(endpoint.tunnelStatus('database')['state'], 'starting');
    });

    test('atsc services apply does not run as root', () async {
      final List<(String, List<String>)> calls = [];
      final Reconciler reconciler = Reconciler(
        services: SystemctlServiceManager(run: (exe, args) async {
          calls.add((exe, args));
          return ProcessResult(
            0,
            0,
            args.first == 'show'
                ? 'ActiveState=inactive\nNRestarts=0\n'
                : args.first == 'list-units'
                    ? 'npt@mqtt.service loaded inactive dead NoPorts tunnel'
                        ' mqtt\n'
                    : '',
            '',
          );
        }),
        records: endpoint.records..fetch = ConfigText(version4()),
        state: endpoint.state,
        clock: endpoint.clock,
        settings: () => endpoint1,
        packageVersion: testPackageVersion,
        installedAt: () => testInstalledAt,
      );

      final ApplyResult result = await reconciler.apply();

      expect(result.exitCode, 0);
      expect(calls.map((c) => c.$1).toSet(), {'systemctl'});
      expect(
        {
          for (final c in calls)
            if (c.$2.first != 'list-units') c.$2.last
        },
        {'sshnpd.service', 'npt@mqtt.service'},
      );
      expect(
        [
          for (final c in calls)
            if (c.$2.first != 'show' && c.$2.first != 'list-units') c.$2
        ],
        [
          ['start', 'sshnpd.service'],
          ['start', 'npt@mqtt.service'],
        ],
      );
      expect(calls.first.$2, [
        'show',
        '--property=ActiveState,NRestarts',
        'sshnpd.service',
      ]);

      for (final String dir in ['systemd.nfpm']) {
        String bundle(String name) =>
            File(path.join('bundles', 'shell', dir, name)).readAsStringSync();
        String user(String override) => RegExp(r'^User=(.*)$', multiLine: true)
            .firstMatch(bundle(override))!
            .group(1)!;
        expect(bundle('atsc-apply.service'), isNot(contains('User=')),
            reason: dir);
        expect(user('atsc-apply.service.d/override.conf'),
            user('sshnpd.service.d/override.conf'),
            reason: dir);
        expect(user('npt@.service.d/override.conf'),
            user('sshnpd.service.d/override.conf'),
            reason: dir);
        for (final String unit in ['npt@.service', 'atsc-apply.service']) {
          final String service = bundle(unit).split('[Service]').last;
          for (final String line in ['NoNewPrivileges=yes', 'PrivateTmp=yes']) {
            expect(service, contains('\n$line\n'), reason: '$dir $unit');
          }
        }
        final String rules = bundle('50-noports-services.rules');
        expect(rules, contains('unit === "sshnpd.service"'), reason: dir);
        expect(rules, contains(r'/^npt@[a-z0-9_][a-z0-9_-]{1,35}\.service$/'),
            reason: dir);
        expect(
            rules,
            contains('verb === "start" || verb === "stop" || '
                'verb === "restart" || verb === "reset-failed"'),
            reason: dir);
      }
    });

    test('atsc services stops when it cannot tell which user it runs as',
        () async {
      final DiskEndpoint disk = DiskEndpoint();
      final String config = disk.write('tunnels.json', version4());
      disk.records.fetch = ConfigText(version4());
      bool? idFails() =>
          runningAsRoot(userId: () => throw ProcessException('id', ['-u']));

      for (final List<String> args in [
        ['apply'],
        ['apply', '--file', config],
        ['tunnel', 'mqtt'],
      ]) {
        disk.err.clear();

        expect(await runServices(args, disk.host(root: idFails)), 1,
            reason: '$args');

        expect('${disk.err}', contains('could not read a numeric user id'),
            reason: '$args');
      }
      expect(disk.systemctl, isEmpty);
      expect(disk.nptRuns, isEmpty);
      expect(disk.records.reads, 0);
      expect(disk.records.written, isEmpty);
      expect(Directory(disk.state).listSync(), isEmpty);

      expect(await runServices(['apply'], disk.host()), 0,
          reason: 'the same endpoint runs once it can tell');
    }, testOn: '!windows');
  });

  group('Status', () {
    test('Every run reports what the endpoint is running', () async {
      endpoint.records.fetch = ConfigText(version4());
      await endpoint.apply();
      endpoint.services.unit('npt@mqtt.service')
        ..activeState = 'activating'
        ..restarts = 2;
      endpoint.clock.time = DateTime.utc(2026, 12, 9, 12, 5);

      await endpoint.apply();

      expect(jsonDecode(endpoint.records.written.last), {
        'schema': 1,
        'at': '2026-12-09T12:05:00.000Z',
        'readsSchemas': [1],
        'packageVersion': testPackageVersion,
        'packageInstalledAt': '2026-12-09T11:30:00.000Z',
        'running': {
          'version': 4,
          'from': 'atserver',
          'sshnpd': {'state': 'running', 'restarts': 0},
          'tunnels': [
            {'name': 'mqtt', 'state': 'failing', 'restarts': 2},
          ],
        },
        'turnedDown': null,
      });
    });

    test('The status is shared with the config Atsign', () async {
      useAtServer();
      atServer.stored[_configKey] = version4();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(atServer.stored.keys, unorderedEquals([_configKey, _statusKey]));
      for (final String earlier in _earlierStatusKeys) {
        expect(atServer.stored, isNot(contains(earlier)));
      }
      expect(atServer.putOptions.keys, [_statusKey]);
      final PutRequestOptions options = atServer.putOptions[_statusKey]!;
      expect(options.sealToNamespace, isNull,
          reason: "sealed to the most specific key @vault publishes for it");
      expect(options.shouldEncrypt, isTrue);
      expect(options.useRemoteAtServer, isTrue);
      expect(remoteStatus()['running'], isNotNull);
    });

    test('The endpoint never writes its status under legacy encryption',
        () async {
      final DaemonSettings allowsLegacy = DaemonSettings(
        atsign: endpoint1.atsign,
        device: endpoint1.device,
        configAtsign: '@vault',
        keysFile: endpoint1.keysFile,
        passPhrase: null,
        rootServer: endpoint1.rootServer,
        allowLegacyEncryption: true,
        kems: endpoint1.kems,
      );
      final List<PostQuantumOptions> opened = [];
      atServer
        ..stored[_configKey] = version4()
        ..putFails =
            NamespaceKeyUnavailableException('@vault', 'endpoint_1.fleet.atsc');
      endpoint.settings = () => allowsLegacy;
      endpoint.store = AtServerRecordStore(
        storagePath: '/unused',
        opener: clientOpener(
          '/unused',
          create: ({
            required String atsign,
            required String atKeysFilePath,
            String? passPhrase,
            required AtServiceFactory atServiceFactory,
            required String storagePath,
            required String namespace,
            required String appName,
            required PostQuantumOptions postQuantum,
            String rootDomain = 'unset',
            Duration onlineBudget = Duration.zero,
          }) async {
            opened.add(postQuantum);
            return atServer;
          },
        ),
      );
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      final ApplyResult result = await endpoint.apply();

      expect(opened, hasLength(1));
      expect(
        CryptoRuntime.mayFallBackToLegacy(cliPreference(
          namespace: 'sshnp',
          rootDomain: 'root.atsign.org',
          appName: 'atsc.services',
          postQuantum: opened.single,
        )),
        isFalse,
        reason: 'the client opens unable to fall back to legacy encryption',
      );
      expect(atServer.stored.keys, [_configKey], reason: 'no status written');
      expect(atServer.putOptions, isEmpty);
      const String says =
          'The status was not written: @vault has published no key for its '
          'status';
      expect(endpoint.status['problems'], [says]);
      expect(journal.messages, [says]);
      expect(result.exitCode, 0);
    });

    test(
        'An endpoint whose enrollment lacks its namespace keeps its last '
        'configuration and says so', () async {
      await endpoint.running(version4());
      useAtServer();
      atServer
        ..getFails = thrownByClient(AtLookUpException.errorReply(
            'AT0009',
            'UnAuthorized client in request : Connection with enrollment ID '
                'e-1 is not authorized to lookup key: $_configKey'))
        ..putFails = thrownByClient(AtLookUpException.errorReply(
            'AT0009',
            'UnAuthorized client in request : Connection with enrollment ID '
                'e-1 is not authorized to update key: $_statusKey'));
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      expect(endpoint.inForce, {'version': 4, 'from': 'atserver'});
      expect(atServer.stored, isNot(contains(_statusKey)));
      final List<Matcher> problems = [
        startsWith('The configuration record could not be read: '),
        allOf(startsWith('The status was not written: '),
            isNot(contains('could not be reached'))),
      ];
      expect(endpoint.status['problems'], problems);
      expect(journal.messages, problems);
      final String shown = describeServices(
        settings: endpoint1,
        appliedText: endpoint.state.files[appliedFile],
        statusText: endpoint.state.files[statusFile],
      );
      expect(shown,
          contains('Problem: The configuration record could not be read: '));
      expect(shown, contains('Problem: The status was not written: '));
    });

    test("atsc services and sshnpd make the endpoint's keys alike", () async {
      final List<PostQuantumOptions> opened = [];
      endpoint.store = AtServerRecordStore(
        storagePath: '/unused',
        opener: clientOpener(
          '/unused',
          create: ({
            required String atsign,
            required String atKeysFilePath,
            String? passPhrase,
            required AtServiceFactory atServiceFactory,
            required String storagePath,
            required String namespace,
            required String appName,
            required PostQuantumOptions postQuantum,
            String rootDomain = 'unset',
            Duration onlineBudget = Duration.zero,
          }) async {
            opened.add(postQuantum);
            return atServer;
          },
        ),
      );
      atServer.stored[_configKey] = version4();

      await endpoint.apply();

      final PostQuantumOptions daemon = endpoint1.postQuantum;
      expect(opened.single.seedNamespaceKeys, isTrue,
          reason: 'atsc services keeps the namespace keys, as sshnpd does');
      expect(opened.single.seedNamespaceKeys, daemon.seedNamespaceKeys);
      expect(opened.single.kems, endpoint1.kems,
          reason: 'with the key algorithms the settings file names');
      expect(opened.single.kems, daemon.kems);
    });

    test('Each service is in one of four states', () async {
      final Endpoint running = Endpoint();
      await running.running(version4());
      await running.apply();
      expect(running.tunnelStatus('mqtt')['state'], 'running',
          reason: 'up and has not restarted since the last run');

      final Endpoint starting = Endpoint();
      starting.records.fetch = ConfigText(version4());
      await starting.apply();
      expect(starting.tunnelStatus('mqtt')['state'], 'starting',
          reason: 'this run has just started it');

      final Endpoint failing = Endpoint();
      await failing.running(version4());
      failing.services.unit('npt@mqtt.service').restarts++;
      await failing.apply();
      expect(failing.tunnelStatus('mqtt')['state'], 'failing',
          reason: 'restarted since the last run');

      final Endpoint retried = Endpoint();
      await retried.running(version4());
      retried.services.unit('npt@mqtt.service').activeState = 'failed';
      await retried.apply();
      expect(retried.services.actions, ['start npt@mqtt.service']);
      expect(retried.tunnelStatus('mqtt')['state'], 'failing',
          reason: 'had failed when this run started it');

      final Endpoint off = Endpoint();
      off.records.fetch = ConfigText(
        configText(version: 4, tunnels: [tunnel('mqtt', on: false)]),
      );
      await off.apply();
      expect(off.tunnelStatus('mqtt')['state'], 'off', reason: 'switched off');
    });

    test('A tunnel that keeps stopping and restarting is reported as failing',
        () async {
      endpoint.records.fetch = ConfigText(version4());
      await endpoint.apply();
      endpoint.services.unit('npt@mqtt.service')
        ..activeState = 'activating'
        ..restarts = 97;
      endpoint.clock.time = endpoint.clock.time.add(const Duration(minutes: 5));
      endpoint.events.clear();

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.tunnelStatus('mqtt'), {
        'name': 'mqtt',
        'state': 'failing',
        'restarts': 97,
      });
    });

    test('Every run reports which NoPorts version is installed', () async {
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.status['packageVersion'], testPackageVersion);
      expect(jsonDecode(endpoint.records.written.last)['packageVersion'],
          testPackageVersion);

      final DiskEndpoint disk = DiskEndpoint();
      final String config = disk.write('tunnels.json', version4());
      expect(await runServices(['apply', '--file', config], disk.host()), 0,
          reason: '${disk.err}');
      expect(jsonDecode(disk.records.written.last)['packageVersion'],
          binaries.packageVersion,
          reason: 'the version atsc is built with');
    });

    test('The status says when NoPorts was last installed or upgraded',
        () async {
      for (final PackageFormat format in PackageFormat.values) {
        final PackageRoot root = PackageRoot();
        final DiskEndpoint disk = DiskEndpoint()..installNote = root.note;
        root.change(format, PackageChange.install, at: '2026-12-09T11:30:00Z');
        final String config = disk.write('tunnels.json', version4());

        expect(await runServices(['apply', '--file', config], disk.host()), 0,
            reason: '$format ${disk.err}');

        expect(jsonDecode(disk.records.written.last)['packageInstalledAt'],
            '2026-12-09T11:30:00.000Z',
            reason: '$format');
      }

      final PackageRoot real = PackageRoot(realDate: true);
      final DiskEndpoint disk = DiskEndpoint()..installNote = real.note;
      final DateTime before = DateTime.now().toUtc();
      real.change(PackageFormat.deb, PackageChange.install);
      final DateTime after = DateTime.now().toUtc();
      final String config = disk.write('tunnels.json', version4());
      expect(await runServices(['apply', '--file', config], disk.host()), 0,
          reason: '${disk.err}');
      final DateTime installed = DateTime.parse(
          jsonDecode(disk.records.written.last)['packageInstalledAt']);
      expect(
          installed.isBefore(before.subtract(const Duration(seconds: 1))) ||
              installed.isAfter(after),
          isFalse,
          reason: '$installed is not between $before and $after');
    });

    test('An upgrade or a reinstall moves the install time', () async {
      for (final PackageFormat format in PackageFormat.values) {
        for (final PackageChange change in [
          PackageChange.upgrade,
          PackageChange.reinstall,
        ]) {
          final PackageRoot root = PackageRoot();
          final DiskEndpoint disk = DiskEndpoint()..installNote = root.note;
          final String config = disk.write('tunnels.json', version4());
          Future<Object?> installedAt() async {
            expect(
                await runServices(['apply', '--file', config], disk.host()), 0,
                reason: '${disk.err}');
            return jsonDecode(disk.records.written.last)['packageInstalledAt'];
          }

          root.change(format, PackageChange.install, at: '2026-12-09T11:30:00Z');
          expect(await installedAt(), '2026-12-09T11:30:00.000Z',
              reason: '$format $change before');

          root.change(format, change, at: '2026-12-10T08:15:30Z');

          expect(await installedAt(), '2026-12-10T08:15:30.000Z',
              reason: '$format $change');
        }
      }
    });

    test(
        'An endpoint with no note of its install reports the version and no '
        'install time', () async {
      for (final String? note in [
        null,
        '',
        '\n',
        'yesterday\n',
        '2026-12-09T11:30:00+00:00\n',
        '2026-02-30T00:00:00Z\n',
        '2026-12-09T11:30:00Z extra\n',
        '\n2026-12-09T11:30:00Z\n',
        '${'2026-12-09T11:30:00Z'.padRight(200)}\n',
      ]) {
        final DiskEndpoint disk = DiskEndpoint();
        if (note != null) File(disk.installNote).writeAsStringSync(note);
        final String config = disk.write('tunnels.json', version4());

        expect(await runServices(['apply', '--file', config], disk.host()), 0,
            reason: '${jsonEncode(note)} ${disk.err}');

        final Map status = jsonDecode(disk.records.written.last);
        expect(status['packageVersion'], binaries.packageVersion,
            reason: jsonEncode(note));
        expect(status, contains('packageInstalledAt'), reason: jsonEncode(note));
        expect(status['packageInstalledAt'], isNull, reason: jsonEncode(note));
      }
    });

    test(
        'The version and install time are reported when no configuration is '
        'running', () async {
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.status['running'], isNull);
      for (final Map status in [
        endpoint.status,
        jsonDecode(endpoint.records.written.single),
      ]) {
        expect(status['packageVersion'], testPackageVersion);
        expect(status['packageInstalledAt'], '2026-12-09T11:30:00.000Z');
      }
    });

    test('Removing NoPorts removes the note of its install', () {
      for (final PackageFormat format in PackageFormat.values) {
        final PackageRoot root = PackageRoot();
        root.change(format, PackageChange.install, at: '2026-12-09T11:30:00Z');
        expect(root.noteText, '2026-12-09T11:30:00Z\n', reason: '$format');

        root.change(format, PackageChange.remove);

        expect(File(root.note).existsSync(), isFalse, reason: '$format');
      }
    });

    test('Anyone on the endpoint can see what should run and what does',
        () async {
      await endpoint.running(configText(
        version: 5,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      ));
      endpoint.services.unit('npt@mqtt.service')
        ..activeState = 'activating'
        ..restarts = 3;
      await endpoint.apply();

      final String shown = describeServices(
        settings: endpoint1,
        appliedText: endpoint.state.files[appliedFile],
        statusText: endpoint.state.files[statusFile],
      );

      expect(shown.split('\n'), [
        'Configuration: version 5, from config Atsign @vault',
        'Config Atsign: @vault',
        'Last run: 2026-12-09T12:00:00.000Z',
        'Reads configuration schemas: 1',
        'NoPorts: version $testPackageVersion, '
            'installed 2026-12-09T11:30:00.000Z',
        'sshnpd           asked on   state running  restarts 0',
        'tunnel mqtt      asked on   state failing  restarts 3',
        'tunnel database  asked on   state running  restarts 0',
        '',
      ]);
    });
  });

  group('Record names', () {
    test(
        "atsc services records names the two records without the endpoint's "
        'settings', () async {
      final Directory dir = Directory.systemTemp.createTempSync('records');
      addTearDown(() => dir.deleteSync(recursive: true));
      final StringBuffer out = StringBuffer();
      final StringBuffer err = StringBuffer();
      final String settings = path.join(dir.path, 'sshnpd.yaml');
      final String state = path.join(dir.path, 'state');
      Never untouched() => throw StateError('records must not use this');
      final ServicesHost host = ServicesHost(
        settingsPath: settings,
        stateDir: state,
        services: SystemctlServiceManager(run: (exe, args) => untouched()),
        records: (_) => untouched(),
        npt: (args) => untouched(),
        root: () => null,
        installedAt: untouched,
        out: out,
        err: err,
      );

      final int code = await runServices(['records'], host);

      expect(code, 0, reason: '$err');
      expect('$out', [
        'config @<atsign>:config.<device>.fleet.atsc@<config>',
        'status @<config>:status.<device>.fleet.atsc@<atsign>',
        '',
      ].join('\n'));
      expect('$err', isEmpty);
      expect(dir.listSync(), isEmpty);
    });
  });
}
