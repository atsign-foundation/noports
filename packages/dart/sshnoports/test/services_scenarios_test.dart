/// Catalogue: features/atsc/services.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:noports_core/utils.dart' show PostQuantumOptions;
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/create_at_client_cli.dart' show cliPreference;
import 'package:sshnoports/src/services/accepted_status.dart';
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
const String _statusKey = '@vault:status.endpoint_1.fleet.atsc@endpoint_1';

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
  stay: false,
);

const DaemonSettings pump = DaemonSettings(
  atsign: '@endpoint_1',
  device: 'pump',
  configAtsign: '@vault',
  keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
  stay: false,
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
  stay: false,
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
  stay: false,
);

/// The text of the package's file [name].
String _bundled(String name) =>
    File(path.join(packageScripts, name)).readAsStringSync();

/// The limit the package's unit sets on a run.
Duration _runLimit() => Duration(
      seconds: int.parse(
        RegExp(r'^TimeoutStartSec=(\d+)$', multiLine: true)
            .firstMatch(_bundled('atsc-apply.service'))!
            .group(1)!,
      ),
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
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
      expect(endpoint.tunnelStatus('database')['state'], 'running');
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
        '{"atsign":"@endpoint_1","device":"endpoint_1","configAtsign":"@vault",'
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
      disk.records.fetch = ConfigText(version4());
      void expectNoneKept() {
        expect(disk.keptFiles, contains('npt@mqtt.args'));
        for (final MapEntry<String, String> kept in disk.keptFiles.entries) {
          expect(kept.value, isNot(contains(testPassPhrase)), reason: kept.key);
        }
      }

      expect(await runServices(['apply'], disk.host()), 0,
          reason: '${disk.err}');
      expectNoneKept();

      expect(await runServices(['tunnel', 'mqtt'], disk.host()), 0,
          reason: '${disk.err}');

      expect(disk.nptRuns.single, contains('--passPhrase=$testPassPhrase'));
      expectNoneKept();
    }, testOn: '!windows');

    test('A new passphrase is used when a tunnel next starts', () async {
      final DiskEndpoint disk = DiskEndpoint(passPhrase: testPassPhrase);
      disk.records.fetch = ConfigText(version4());
      expect(await runServices(['apply'], disk.host()), 0);
      disk.active = true;
      expect(await runServices(['tunnel', 'mqtt'], disk.host()), 0);
      disk.systemctl.clear();
      disk.writeSettings('a new pass phrase');

      expect(await runServices(['apply'], disk.host()), 0,
          reason: '${disk.err}');

      expect(disk.changes, isEmpty);
      expect(await runServices(['tunnel', 'mqtt'], disk.host()), 0);
      expect(disk.nptRuns.last, contains('--passPhrase=a new pass phrase'));
      expect(disk.nptRuns.last, isNot(contains('--passPhrase=$testPassPhrase')));

      // The same harness sees a restart when a non-passphrase argument moves.
      disk.systemctl.clear();
      disk.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', localPort: 12345)]),
      );
      expect(await runServices(['apply'], disk.host()), 0,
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

      expect(endpoint.inForce, 5);
      expect((endpoint.applied['config'] as Map)['version'], 5);
      expect(endpoint.services.actions, ['start npt@database.service']);
    });

    test(
        'The endpoint reads the configuration its config Atsign shares with '
        'it', () async {
      useAtServer();
      atServer.stored[_configKey] =
          configText(version: 3, tunnels: [tunnel('mqtt')]);

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.inForce, 3);
      expect(endpoint.applied['configAtsign'], '@vault');
      expect(endpoint.services.actions, contains('start npt@mqtt.service'));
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
          'services:\n  config-atsign: "@vault"\n  stay: false\n',
        );
      endpoint.settings = () => readDaemonSettings(settings.path);
      useAtServer();
      atServer.stored['@endpoint_1:config.endpoint_1.fleet.atsc@policy'] =
          configText(version: 3, tunnels: [tunnel('printer')]);
      atServer.stored[_configKey] =
          configText(version: 5, tunnels: [tunnel('mqtt')]);

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(atServer.asked, [_configKey]);
      expect(endpoint.inForce, 5);
      expect(endpoint.services.actions, contains('start npt@mqtt.service'));
      expect(endpoint.services.actions,
          isNot(contains('start npt@printer.service')));
      expect(atServer.putOptions.keys, [_statusKey]);
    });

    test('A configuration another Atsign shares is not read', () async {
      useAtServer();
      atServer.stored['@endpoint_1:config.endpoint_1.fleet.atsc@hub'] =
          configText(version: 3, tunnels: [tunnel('mqtt')]);

      final String? error = await endpoint.apply();

      expect(error, isNull);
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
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
        'id': aStatusId,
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
        'After a restart with no network, the endpoint runs its last '
        'configuration', () async {
      await endpoint.running(version4());
      for (final FakeUnit unit in endpoint.services.units.values) {
        unit
          ..activeState = 'inactive'
          ..restarts = 0;
      }
      endpoint.records.fetch = const RecordReadFailed('network is down');

      await endpoint.apply();

      expect(endpoint.services.actions, [
        'start sshnpd.service',
        'start npt@mqtt.service',
      ]);
      expect(endpoint.inForce, 4);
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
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
      expect(endpoint.inForce, 3);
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
      expect(endpoint.inForce, 2);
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
        'A saved file that names no Atsign or device is removed, and the '
        'daemon starts when the config Atsign has shared no configuration', () async {
      await endpoint.running(configText(version: 2, sshnpd: false));
      endpoint.state.files[appliedFile] = '{"config":'
          '${jsonEncode(jsonDecode(configText(version: 2, sshnpd: false)))}}';
      endpoint.events.clear();
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.services.actions, ['start sshnpd.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(endpoint.status['problems'], [
        'applied.json is not a saved configuration for this Atsign, device and '
            'config Atsign; it is removed, and its tunnels stop unless this '
            'run reads a configuration that lists them',
      ]);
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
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
        throwsA(isA<SettingsException>().having(
            (e) => e.message, 'message', contains("another device's"))),
      );

      final DiskEndpoint disk = DiskEndpoint();
      File(path.join(disk.state, appliedFile)).writeAsStringSync(applied);

      expect(await runServices(['tunnel', 'echo'], disk.host()), 78);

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

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(endpoint.services.actions, ['stop npt@echo.service']);
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(endpoint.status['running'], isNull);

      expect(
        () => tunnelNptArgs(
            appliedText: applied, settings: pumpElsewhere, name: 'echo'),
        throwsA(isA<SettingsException>().having(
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

      expect(await runServices(['tunnel', 'echo'], disk.host()), 78);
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
        ('no saved configuration', null, 'saved configuration is missing'),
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
          disk.records.fetch = ConfigText(saved);
          expect(await runServices(['apply'], disk.host()), 0,
              reason: '$refusal: ${disk.err}');
          disk.err.clear();
        } else if (saved != null) {
          File(path.join(disk.state, appliedFile)).writeAsStringSync(saved);
        }

        expect(await runServices(['tunnel', 'ssh'], disk.host()), 78,
            reason: refusal);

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
  });

  group('The config Atsign setting', () {
    for (final (String how, String? value, String says) in [
      (
        'is missing',
        null,
        'the settings file names no config Atsign at /services/config-atsign',
      ),
      (
        'is not a valid Atsign',
        'not an atsign',
        '/services/config-atsign is not a valid Atsign',
      ),
      (
        'is @endpoint_1',
        '@endpoint_1',
        "the config Atsign must be another Atsign than the endpoint's own "
            '(at /services/config-atsign)',
      ),
    ]) {
      group('when /services/config-atsign $how', () {
        late DiskEndpoint disk;
        late Map<String, String> kept;

        setUp(() async {
          disk = DiskEndpoint();
          disk.records.fetch = ConfigText(version4());
          expect(await runServices(['apply'], disk.host()), 0,
              reason: '${disk.err}');
          expect(disk.changes, [
            ['start', 'sshnpd.service'],
            ['start', 'npt@mqtt.service'],
          ]);
          kept = disk.keptFiles;
          disk
            ..writeSettings(null, configAtsign: value)
            ..systemctl.clear()
            ..out.clear()
            ..records.reads = 0
            ..records.written.clear();
        });

        test(
            'Without a usable config Atsign, atsc services apply does nothing '
            'and says why', () async {
          expect(await runServices(['apply'], disk.host()), 1);

          expect('${disk.err}',
              '${disk.settings}: $says; nothing was started or stopped\n');
          expect('${disk.out}', isEmpty);
          expect(disk.systemctl, isEmpty);
          expect(disk.records.reads, 0);
          expect(disk.records.written, isEmpty);
          expect(disk.keptFiles, kept);
        });

        test('Without a usable config Atsign, a tunnel does not start',
            () async {
          expect(await runServices(['tunnel', 'mqtt'], disk.host()), 78);

          expect('${disk.err}', '${disk.settings}: $says\n');
          expect(disk.nptRuns, isEmpty);
          expect(
            File(path.join(packageScripts, 'npt@.service')).readAsStringSync(),
            contains('\nRestartPreventExitStatus=78\n'),
          );

          disk.writeSettings(null);
          expect(await runServices(['apply'], disk.host()), 0);
          expect(disk.changes, contains(equals(['start', 'npt@mqtt.service'])));
          expect(await runServices(['tunnel', 'mqtt'], disk.host()), 0);
          expect(disk.nptRuns.single, contains('--local-port=11883'));
        });

        test(
            'Without a usable config Atsign, atsc services status says what is '
            'wrong', () async {
          expect(await runServices(['status'], disk.host()), 0);

          expect('${disk.err}', '${disk.settings}: $says\n');
          expect('${disk.out}',
              startsWith('Configuration: version 4\nLast run: '));
          expect(disk.systemctl, isEmpty);
        });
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
        throwsA(isA<SettingsException>().having(
            (e) => e.message,
            'message',
            "The saved configuration is missing, not valid, another device's or "
                'from another config Atsign: atsc services apply starts this '
                'tunnel only once the config Atsign has shared a configuration '
                'that lists it')),
        reason: 'npt@echo does not restart from it before apply runs',
      );
      endpoint.settings = () => vault2;
      endpoint.records.fetch = const NoConfigRecord();

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(endpoint.records.readFrom.last, '@vault2');
      expect(endpoint.services.actions, ['stop npt@echo.service']);
      expect(
          endpoint.services.unit('npt@echo.service').activeState, 'inactive');
      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(endpoint.status['problems'], [
        'applied.json is not a saved configuration for this Atsign, device and '
            'config Atsign; it is removed, and its tunnels stop unless this '
            'run reads a configuration that lists them',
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.units, isEmpty);
      expect(remoteStatus()['running'], isNull);
      expect(remoteStatus()['configUnreadable'], 'missingKey');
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

      expect(endpoint.inForce, 5);
      expect(endpoint.services.actions, ['start npt@database.service']);
      expect(remoteStatus(), isNot(contains('configUnreadable')));
      expect(endpoint.status, isNot(contains('configUnreadable')));
    });

  });

  group('Runs that cannot read or share', () {
    late JournalHandler journal;

    setUp(() async {
      await endpoint.running(version4());
      useAtServer();
      journal = JournalHandler();
      journalTo(journal);
    });

    /// What `atsc services status` prints after the last run.
    String shown() => describeServices(
          settings: endpoint1,
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
        );

    /// Expects everything version 4 lists to be running, untouched, and the
    /// status and the journal to say [problems] and nothing else.
    void expectCarriedOn(String? notRun, List<String> problems) {
      expect(notRun, isNull);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
      expect(endpoint.services.unit('npt@mqtt.service').activeState, 'active');
      expect(endpoint.inForce, 4);
      expect(endpoint.status['problems'], problems);
      expect(journal.messages, problems);
      for (final String problem in problems) {
        expect(shown(), contains('Problem: $problem\n'));
      }
    }

    for (final (String how, void Function() arrange, String error) in [
      (
        'gets an error reply',
        () => atServer.getFails = thrownByClient(AtLookUpException.errorReply(
            'AT0011', 'Internal server exception : no route')),
        'Exception: Internal server exception : no route',
      ),
      (
        'is refused',
        () => atServer.getFails = refusedByAtServer(),
        'Exception: not authorised for this key',
      ),
      (
        'loses the network',
        () => atServer.getFails = const SocketException('network is down'),
        'SocketException: network is down',
      ),
      (
        'gets no answer',
        () => atServer.getHangs = true,
        'TimeoutException: no answer came within 30 seconds',
      ),
    ]) {
      test(
          'When the configuration cannot be read, the endpoint carries on and '
          'the next run tries again: the read $how', () async {
        arrange();

        final String? notRun =
            await withRecordTimeoutsElapsed(() => endpoint.apply());

        expectCarriedOn(notRun,
            ['The configuration could not be read in this run: $error']);
        expect(atServer.asked, [_configKey]);
        expect(atServer.putAsked, [_statusKey]);
        expect(remoteStatus(), {
          'schema': 1,
          'at': '2026-12-09T12:00:05.000Z',
          'id': aStatusId,
          'readsSchemas': [1],
          'packageVersion': testPackageVersion,
          'packageInstalledAt': '2026-12-09T11:30:00.000Z',
          'running': {
            'version': 4,
            'sshnpd': {'state': 'running', 'restarts': 0},
            'tunnels': [
              {'name': 'mqtt', 'state': 'running', 'restarts': 0},
            ],
          },
          'turnedDown': null,
          'configUnreadable': 'other',
        });

        atServer
          ..getFails = null
          ..getHangs = false
          ..stored[_configKey] = configText(version: 5);
        await endpoint.apply();

        expect(endpoint.inForce, 5);
        expect(remoteStatus(), isNot(contains('configUnreadable')));
      });
    }

    for (final (String how, void Function() arrange, String error) in [
      (
        'is refused',
        () => atServer.putFails = refusedByAtServer(),
        'Exception: not authorised for this key',
      ),
      (
        'gets no answer',
        () => atServer.putHangs = true,
        'TimeoutException: no answer came within 30 seconds',
      ),
    ]) {
      test(
          'When the status cannot be shared, the run says so and the next run '
          'tries again: the share $how', () async {
        atServer.stored[_configKey] = version4();
        endpoint.installedAt = DateTime.utc(2026, 12, 10);
        arrange();

        final String? notRun =
            await withRecordTimeoutsElapsed(() => endpoint.apply());

        expectCarriedOn(
            notRun, ['The status was not shared in this run: $error']);
        expect(endpoint.status, isNot(contains('configUnreadable')));
        expect(atServer.putAsked, [_statusKey]);
        expect(atServer.stored, isNot(contains(_statusKey)));
        expect(endpoint.state.files, isNot(contains(acceptedFile)));

        atServer
          ..putFails = null
          ..putHangs = false;
        await endpoint.apply();

        expect((remoteStatus()['running'] as Map)['version'], 4);
        expect(remoteStatus()['packageInstalledAt'], '2026-12-10T00:00:00.000Z');
        expect(endpoint.status['problems'], isEmpty);
      });
    }

    test(
        'A client that does not open fails the read, the status and the '
        'heartbeat with one error, and the next run opens another', () async {
      int opens = 0;
      void newRun({required bool fails}) =>
          endpoint.store = AtServerRecordStore(
            storagePath: '/unused',
            opener: (settings) async {
              opens++;
              if (!fails) return atServer;
              throw SecondaryServerConnectivityException(
                  '@endpoint_1 is offline');
            },
          );

      newRun(fails: true);
      expectCarriedOn(await endpoint.apply(), [
        'The configuration could not be read in this run: Exception: '
            '@endpoint_1 is offline',
        'The status was not shared in this run: Exception: '
            '@endpoint_1 is offline',
        'The heartbeat was not sent to @vault in this run: Exception: '
            '@endpoint_1 is offline',
      ]);
      expect(opens, 1);
      expect(atServer.putAsked, isEmpty);
      expect(endpoint.status['configUnreadable'], 'other');

      newRun(fails: false);
      atServer.stored[_configKey] = version4();
      await endpoint.apply();

      expect(opens, 2);
      expect((remoteStatus()['running'] as Map)['version'], 4);
      expect(endpoint.status['problems'], isEmpty);
    });

    test(
        'With nothing in force, a run that cannot read stops every tunnel and '
        'does not start the daemon', () async {
      endpoint.state.files.remove(appliedFile);
      endpoint.services.unit(sshnpdUnit).activeState = 'inactive';
      atServer.getFails = const SocketException('network is down');

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(endpoint.services.actions, ['stop npt@mqtt.service']);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'inactive');
      expect(remoteStatus()['running'], isNull);
      expect(remoteStatus()['configUnreadable'], 'other');
    });
  });

  group('Runs that stay', () {
    const Duration second = Duration(seconds: 1);
    const Duration minute = Duration(minutes: 1);

    /// How many times this run wrote the local file [name].
    int writesOf(String name) =>
        endpoint.events.where((e) => e == 'write $name').length;

    setUp(() => endpoint.settings = () => staying1);

    /// Has [endpoint] read a settings file whose `services: stay` is [stay],
    /// which it leaves out when null.
    void settingsFileSays(Object? stay) {
      final DiskEndpoint disk = DiskEndpoint()
        ..writeSettings(null, stay: stay);
      endpoint.settings = () => readDaemonSettings(disk.settings);
    }

    test('By default a run stays', () async {
      useAtServer();
      atServer.stored[_configKey] = version4();
      settingsFileSays(null);

      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions,
          ['start sshnpd.service', 'start npt@mqtt.service']);
      expect(atServer.putAsked, [_statusKey]);
      expect(atServer.notificationService.sent, hasLength(2),
          reason: 'after the first pass, and 5 minutes on');
      expect(atServer.notificationService.subscribed, hasLength(1));
      expect(endpoint.elapsed, stayTime);
      expect(atServer.events, ['stop']);
      expect(endpoint.state.held, isFalse);
    });

    test('stay: false makes a run one-shot', () async {
      useAtServer();
      atServer.stored[_configKey] = version4();
      settingsFileSays(false);

      expect(await endpoint.apply(), isNull);

      expect(endpoint.clock.sleeps, [settleTime]);
      expect(atServer.asked, [_configKey]);
      expect(atServer.putAsked, [_statusKey]);
      expect(atServer.notificationService.sent, hasLength(1));
      expect(atServer.notificationService.subscribed, isEmpty);
      expect(atServer.events, ['stop']);
      expect(endpoint.state.held, isFalse);
    });

    test(
        'stay: true is the same as saying nothing, and any other value but '
        'false is refused', () async {
      for (final bool? stay in [null, true]) {
        final DiskEndpoint disk = DiskEndpoint()
          ..writeSettings(null, stay: stay)
          ..active = true;
        disk.records.fetch = ConfigText(version4());
        final FakeClock clock = FakeClock();

        expect(await runServices(['apply'], disk.host(clock: clock)), 0,
            reason: 'stay: $stay, ${disk.err}');

        expect(clock.elapsed, stayTime, reason: 'stay: $stay');
        expect(disk.records.watches, 1, reason: 'stay: $stay');
      }

      final DiskEndpoint disk = DiskEndpoint()
        ..writeSettings(null, stay: 'yes');
      disk.records.fetch = ConfigText(version4());

      expect(await runServices(['apply'], disk.host()), 1);

      expect(
          '${disk.err}',
          '${disk.settings}: /services/stay must be true or false; nothing was '
              'started or stopped\n');
      expect(disk.systemctl, isEmpty);
      expect(disk.records.reads, 0);
      expect(disk.records.written, isEmpty);
    });

    test('A run that stays ends by itself after ten minutes', () async {
      final DiskEndpoint disk = DiskEndpoint()
        ..writeSettings(null, stay: null)
        ..active = true;
      disk.records.fetch = ConfigText(version4());
      final FakeClock clock = FakeClock();
      final DateTime started = clock.now();
      late DateTime closed;
      disk.records.onClose = () => closed = clock.now();

      final int exitCode =
          await runServices(['apply'], disk.host(clock: clock));

      expect(exitCode, 0, reason: '${disk.err}');
      expect(closed.difference(started), const Duration(minutes: 10));
      expect(clock.now(), closed);
      expect(disk.records.closes, 1);
      expect(disk.records.watches, 1);
      expect(await FileStateDir(disk.state).tryLock(), isTrue);
      expect('${disk.out}', contains('Configuration: version 4'));
    });

    test('A configuration change applies in seconds while a run stays',
        () async {
      useAtServer();
      atServer.stored[_configKey] = version4();
      Duration? stoppedAt;
      endpoint.services.beforeAction = () async {
        if (atServer.asked.length > 1) stoppedAt ??= endpoint.elapsed;
      };
      endpoint.during({
        minute * 3: () {
          atServer.stored[_configKey] =
              configText(version: 5, tunnels: [tunnel('mqtt', on: false)]);
          atServer.notificationService.arrives(_configKey);
        },
      });

      expect(await endpoint.apply(), isNull);

      expect(atServer.bypassed, [false, true, false],
          reason: "a notification can come before the atServer's own copy of"
              ' the record is replaced; the last read is the heartbeat\'s');
      expect(endpoint.services.actions.last, 'stop npt@mqtt.service');
      expect(stoppedAt! - minute * 3, lessThanOrEqualTo(second * 5));
      expect(endpoint.applied['config'], containsPair('version', 5));
      expect((remoteStatus()['running'] as Map)['version'], 5);
    });

    test(
        "Only the configuration record's own notification makes a staying run "
        'read it', () async {
      useAtServer();
      atServer.stored[_configKey] = version4();
      final FakeNotifications arriving = atServer.notificationService;
      endpoint.during({
        minute: () => arriving.arrives(_configKey, from: '@hub'),
        minute * 2: () => arriving
            .arrives('@endpoint_1:config.endpoint_1.fleet.atsc@hub', from: '@hub'),
        minute * 3: () =>
            arriving.arrives('@endpoint_1:config.endpoint_2.fleet.atsc@vault'),
        minute * 4: () => arriving.arrives('@endpoint_1:other.sshnp@vault'),
        minute * 4 + second * 55: () => expect(atServer.asked, [_configKey]),
      });

      expect(await endpoint.apply(), isNull);

      expect(atServer.asked, [_configKey, _configKey],
          reason: "the second read is the heartbeat's");
      expect(atServer.putAsked, [_statusKey]);
    });

    test('Notifications cannot make a staying run busy', () async {
      endpoint.records.fetch = ConfigText(version4());
      final List<Duration> reads = [];
      endpoint.records.onRead = () => reads.add(endpoint.elapsed);
      endpoint.during({
        minute: () {
          for (int i = 0; i < 20; i++) {
            endpoint.records.configWritten();
          }
          // NOTE one more while the read these prompt is being made.
          endpoint.records.onRead = () {
            reads.add(endpoint.elapsed);
            if (reads.length == 2) endpoint.records.configWritten();
          };
        },
      });

      expect(await endpoint.apply(), isNull);

      expect(reads, hasLength(4),
          reason: "the first, one, one trailing, and the heartbeat's");
      expect(reads[1], minute + second);
      expect(reads[2] - reads[1], configReadGap);
    });

    test(
        'A record written over and over is read at most every 5 seconds, and '
        'the heartbeat keeps its time', () async {
      endpoint.records.fetch = ConfigText(version4());
      final List<Duration> reads = [];
      final List<Duration> beats = [];
      endpoint.records
        ..onRead = (() => reads.add(endpoint.elapsed))
        ..onHeartbeat = () => beats.add(endpoint.elapsed);
      // NOTE a unit that is down at each pass makes each take settleTime, so
      // that the next read is due as soon as a pass ends.
      endpoint.clock.onSleep = () {
        endpoint.records.configWritten();
        endpoint.services.unit('npt@mqtt.service').activeState = 'inactive';
      };

      expect(await endpoint.apply(), isNull);

      expect(reads.length, greaterThan(50));
      for (int i = 1; i < reads.length; i++) {
        expect(reads[i] - reads[i - 1], greaterThanOrEqualTo(configReadGap));
      }
      expect(beats, hasLength(2));
      expect(beats[1] - beats[0], lessThan(heartbeatPeriod + second * 10));
    });

    test('A staying run sees a service change in seconds', () async {
      await endpoint.stayingOn(configText(version: 4, tunnels: [
        tunnel('mqtt'),
        tunnel('database', on: false, localPort: 15432),
      ]));
      final List<Duration> acted = [];
      endpoint.services.beforeAction =
          () async => acted.add(endpoint.elapsed);
      endpoint.during({
        minute * 2: () =>
            endpoint.services.unit('npt@mqtt.service').activeState = 'inactive',
        minute * 3: () =>
            endpoint.services.unit('npt@database.service').activeState =
                'active',
        minute * 4: () =>
            endpoint.services.unit('npt@mqtt.service').restarts = 1,
      });

      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions,
          ['start npt@mqtt.service', 'stop npt@database.service']);
      expect(acted[0] - minute * 2, lessThanOrEqualTo(watchTick));
      expect(acted[1] - minute * 3, lessThanOrEqualTo(watchTick));
      expect(endpoint.records.reads, 2, reason: 'a look reads nothing');
      expect(endpoint.records.written, hasLength(1),
          reason: 'only the restart changed the status');
      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'failing', 'restarts': 1});
      expect(writesOf(restartsFile), 1);
      expect(writesOf(statusFile), 3, reason: 'with the heartbeat');
    });

    /// When a run that stays on version 4 starts "mqtt", which goes down
    /// again a second after each start.
    Future<List<Duration>> startsOfDyingTunnel(
        [Map<Duration, void Function()> happenings = const {}]) async {
      final List<Duration> starts = [];
      endpoint.records.fetch = ConfigText(version4());
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.services.beforeAction =
          () async => starts.add(endpoint.elapsed);
      endpoint.during(happenings);
      final void Function() happen = endpoint.clock.onSleep!;
      endpoint.clock.onSleep = () {
        happen();
        endpoint.services.unit('npt@mqtt.service').activeState = 'failed';
      };
      expect(await endpoint.apply(), isNull);
      return starts;
    }

    test(
        'A service that goes down again is started once for each heartbeat',
        () async {
      final List<Duration> starts = await startsOfDyingTunnel();

      expect(starts, hasLength(2));
      expect(starts.first, Duration.zero);
      expect(starts.last - heartbeatPeriod, lessThanOrEqualTo(settleTime));
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
      expect(endpoint.records.written, hasLength(1));
    });

    test('A service that goes down again is started when a configuration is read',
        () async {
      final List<Duration> starts = await startsOfDyingTunnel({
        minute * 2: endpoint.records.configWritten,
      });

      expect(starts, hasLength(3));
      expect(starts[1] - minute * 2, lessThanOrEqualTo(watchTick));
    });

    test('A start that is refused is not tried again until the heartbeat',
        () async {
      endpoint.records.fetch = ConfigText(version4());
      endpoint.services.failing.add('npt@mqtt.service');
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions, [
        'start sshnpd.service',
        'start npt@mqtt.service',
        'start npt@mqtt.service',
      ]);
      const String says =
          'npt@mqtt.service: npt@mqtt.service failed to start';
      expect(endpoint.status['problems'], [says]);
      expect(journal.messages, [says]);
      expect(writesOf(statusFile), 2);
    });

    test('A stop that is refused is not tried again until the heartbeat',
        () async {
      await endpoint.stayingOn(version4());
      endpoint.records.fetch = ConfigText(
        configText(version: 5, sshnpd: false, tunnels: [
          tunnel('mqtt', on: false),
        ]),
      );
      endpoint.services.failingStop.add(sshnpdUnit);
      endpoint.services.unit('npt@mqtt.service').activeState = 'failed';
      endpoint.services.refusedReset.add('npt@mqtt.service');
      endpoint.services.stopLeavesFailed = true;
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions, [
        'stop sshnpd.service',
        'stop npt@mqtt.service',
        'stop sshnpd.service',
        'stop npt@mqtt.service',
      ]);
      expect(endpoint.daemonStatus['state'], 'failing');
      expect(endpoint.tunnelStatus('mqtt')['state'], 'off');
      expect(endpoint.status['problems'], hasLength(2));
      expect(journal.messages, hasLength(2));
    });

    test(
        'A tunnel whose failed state could not be cleared is stopped again when '
        'it is started', () async {
      await endpoint.stayingOn(version4());
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );
      endpoint.services.refusedReset.add('npt@mqtt.service');
      final List<Duration> stops = [];
      endpoint.services.beforeAction =
          () async => stops.add(endpoint.elapsed);
      endpoint.during({
        minute: () =>
            endpoint.services.unit('npt@mqtt.service').activeState = 'active',
      });

      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions,
          ['stop npt@mqtt.service', 'stop npt@mqtt.service']);
      expect(stops.last - minute, lessThanOrEqualTo(watchTick));
    });

    test(
        'A tunnel that fails after its failed state was cleared at a second '
        'try has it cleared again', () async {
      await endpoint.stayingOn(version4());
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );
      endpoint.services.refusedReset.add('npt@mqtt.service');
      final List<Duration> stops = [];
      endpoint.services.beforeAction =
          () async => stops.add(endpoint.elapsed);
      endpoint.during({
        minute: () {
          endpoint.services.refusedReset.clear();
          endpoint.services.unit('npt@mqtt.service').activeState = 'active';
        },
        minute * 2: () =>
            endpoint.services.unit('npt@mqtt.service').activeState = 'failed',
      });

      expect(await endpoint.apply(), isNull);

      expect(
        stops.where((at) => at >= minute * 2 && at <= minute * 2 + watchTick),
        isNotEmpty,
      );
    });

    test('A restart that is refused leaves the service failing', () async {
      await endpoint.stayingOn(version4());
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', localPort: 12000)]),
      );
      endpoint.services.failing.add('npt@mqtt.service');

      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions,
          ['restart npt@mqtt.service', 'restart npt@mqtt.service']);
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
      expect(endpoint.records.written, hasLength(1));
    });

    test('With no configuration, a daemon that goes down again is started once'
        ' for each heartbeat', () async {
      endpoint.clock.onSleep = () =>
          endpoint.services.unit(sshnpdUnit).activeState = 'failed';
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions,
          ['start sshnpd.service', 'start sshnpd.service']);
      expect(journal.messages, hasLength(2));
    });

    test(
        'A service that keeps restarting has a staying run write its status '
        'only with the heartbeat', () async {
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.records.fetch = ConfigText(configText(version: 1));
      final List<Duration> writes = [];
      endpoint.records.onWrite = () => writes.add(endpoint.elapsed);
      endpoint.clock.onSleep = () {
        if (endpoint.elapsed >= minute) {
          endpoint.services.unit(sshnpdUnit).restarts++;
        }
      };

      expect(await endpoint.apply(), isNull);

      expect(writes, hasLength(3));
      expect(writes.first, Duration.zero);
      expect(writes[1] - minute, lessThanOrEqualTo(watchTick),
          reason: 'it turns failing');
      expect(writes.last, heartbeatPeriod);
      final int shared = ((jsonDecode(endpoint.records.written.last)
          as Map)['running'] as Map)['sshnpd']['restarts'] as int;
      expect(shared, greaterThan(200));
      expect(endpoint.daemonStatus['restarts'], greaterThan(shared),
          reason: 'the endpoint itself shows the latest total');
    });

    test('A run that does not stay shares a status with new restarts at once',
        () async {
      endpoint.settings = () => endpoint1;
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 1;
      await endpoint.apply();
      endpoint.services.unit('npt@mqtt.service').restarts = 2;

      await endpoint.apply();

      expect(endpoint.records.written, hasLength(3));
    });

    test('A look at the services starts two processes, however many there are',
        () async {
      endpoint.records.fetch = ConfigText(configText(version: 1, tunnels: [
        for (int i = 0; i < 64; i++) tunnel('t$i', localPort: 20000 + i),
      ]));
      final List<String> calls = [];
      final Reconciler reconciler = Reconciler(
        services: SystemctlServiceManager(run: (exe, args) async {
          calls.add(args.first);
          final String out = args.first == 'show'
              ? shownUnits(args, activeState: 'active')
              : '';
          return ProcessResult(0, 0, out, '');
        }),
        records: endpoint.records,
        state: endpoint.state,
        clock: endpoint.clock,
        settings: () => staying1,
        settingsBytes: () => '',
        packageVersion: testPackageVersion,
        installedAt: () => testInstalledAt,
        stopAsked: neverAsked,
      );
      late List<String> inAMinute;
      endpoint.during({
        minute: calls.clear,
        minute * 2: () => inAMinute = [...calls],
      });

      expect(await reconciler.apply(), isNull);

      expect(inAMinute, [
        for (int look = 0; look < 12; look++) ...['list-units', 'show'],
      ]);
    });

    test('A staying run that finds nothing changed writes nothing', () async {
      endpoint.records.fetch = ConfigText(version4());

      expect(await endpoint.apply(), isNull);

      expect(endpoint.records.calls, ['write', 'heartbeat', 'heartbeat']);
      expect(endpoint.events, [
        'write applied.json',
        'start sshnpd.service',
        'start npt@mqtt.service',
        'write npt@mqtt.args',
        'write restarts.json',
        'write accepted.json',
        'write status.json',
        'write status.json',
      ]);
      expect(DateTime.parse('${endpoint.status['at']}').minute, 5,
          reason: 'the heartbeat moves the time the endpoint shows');
    });

    test('A prompted read that changes nothing leaves the local status alone',
        () async {
      await endpoint.stayingOn(version4());
      endpoint.during({minute * 2: endpoint.records.configWritten});

      expect(await endpoint.apply(), isNull);

      expect(endpoint.records.reads, 3);
      expect(endpoint.events.where((e) => e == 'write $statusFile'),
          hasLength(2),
          reason: 'the first pass and the heartbeat');
    });

    test('A staying run sends a heartbeat every five minutes', () async {
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.records.fetch = ConfigText(configText(version: 1));
      final List<Duration> beats = [];
      endpoint.records.onHeartbeat = () => beats.add(endpoint.elapsed);

      expect(await endpoint.apply(), isNull);

      expect(beats, [Duration.zero, heartbeatPeriod]);
      expect(endpoint.elapsed, stayTime);
    });

    test(
        'A status write that fails in a staying run is tried again at the '
        'next heartbeat', () async {
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.records
        ..fetch = ConfigText(configText(version: 1))
        ..failWrite = true;
      final List<Duration> writes = [];
      endpoint.records.onWrite = () => writes.add(endpoint.elapsed);
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      expect(await endpoint.apply(), isNull);

      expect(writes, [Duration.zero, heartbeatPeriod]);
      expect(endpoint.records.heartbeats, [isNull, isNull]);
      expect(
          journal.messages, ['The status was not shared in this run: refused']);
      expect(endpoint.status['problems'],
          ['The status was not shared in this run: refused']);
    });

    test('A status that differs from the one not accepted is tried at once',
        () async {
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.records
        ..fetch = ConfigText(configText(version: 1))
        ..failWrite = true;
      final List<Duration> writes = [];
      endpoint.records.onWrite = () => writes.add(endpoint.elapsed);
      endpoint.during({
        minute: () => endpoint.services.unit(sshnpdUnit).restarts = 1,
        minute * 2: () {
          endpoint.services.unit(sshnpdUnit).restarts = 2;
          endpoint.records.failWrite = false;
        },
      });

      expect(await endpoint.apply(), isNull);

      expect(writes, hasLength(3));
      expect(writes[1] - minute, lessThanOrEqualTo(watchTick));
      expect(writes[2], heartbeatPeriod,
          reason: 'more restarts alone wait for the heartbeat');
      expect(endpoint.status['problems'], isEmpty,
          reason: 'a status that was shared leaves no problem');
      expect(endpoint.records.heartbeats.last,
          idOf(endpoint.records.written.single));
    });

    test(
        'A staying run that loses its atServer goes on watching its services',
        () async {
      await endpoint.stayingOn(version4());
      endpoint.during({
        minute: () {
          endpoint.records
            ..fetch = const RecordReadFailed('connection closed')
            ..failWrite = true
            ..heartbeatFails = 'connection closed'
            ..configWritten();
        },
        minute * 2: () =>
            endpoint.services.unit('npt@mqtt.service').activeState = 'inactive',
        minute * 7: () {
          expect(endpoint.services.actions.last, 'start npt@mqtt.service');
          expect(endpoint.services.actions, hasLength(1));
          expect(endpoint.records.reads, 3, reason: 'one with the heartbeat');
          endpoint.records
            ..fetch = ConfigText(configText(version: 5))
            ..failWrite = false
            ..heartbeatFails = null
            ..configWritten();
        },
      });

      expect(await endpoint.apply(), isNull);

      expect(endpoint.elapsed, stayTime);
      expect(endpoint.records.reads, 4);
      expect(endpoint.inForce, 5);
      expect(endpoint.status['configUnreadable'], isNull);
    });

    test('A read that failed is tried again with the next heartbeat', () async {
      await endpoint.stayingOn(version4());
      useAtServer();
      atServer.stored[_configKey] = version4();
      endpoint.during({
        minute: () {
          atServer.getFails = Exception('connection closed');
          atServer.notificationService.arrives(_configKey);
        },
        minute * 2: () {
          expect(atServer.asked, hasLength(2));
          expect(remoteStatus()['configUnreadable'], 'other');
          atServer
            ..getFails = null
            ..stored[_configKey] = configText(version: 5);
        },
      });

      expect(await endpoint.apply(), isNull);

      expect(atServer.asked, hasLength(3));
      expect(atServer.bypassed, [false, true, false]);
      expect(atServer.notificationService.sent, hasLength(2),
          reason: 'the read shares the heartbeat\'s turn');
      expect(endpoint.inForce, 5);
      expect(remoteStatus()['configUnreadable'], isNull);
      expect((remoteStatus()['running'] as Map)['version'], 5);
      expect(atServer.notificationService.sent.last.body,
          idOf(atServer.stored[_statusKey]!));
    });

    test('A staying run reads the configuration with every heartbeat',
        () async {
      for (final (String how, ConfigFetch fetch) in [
        ('it was read', ConfigText(version4())),
        ('there is none', const NoConfigRecord()),
        (
          'it was turned down',
          ConfigText(configText(version: 1, extra: {'priority': 'high'})),
        ),
        ('it could not be read', const RecordReadFailed('offline')),
      ]) {
        final Endpoint e = Endpoint()
          ..settings = (() => staying1)
          ..records.fetch = fetch;
        final List<Duration> reads = [];
        e.records.onRead = () => reads.add(e.elapsed);
        // NOTE no notification tells of it.
        e.during({
          minute * 3: () => e.records.fetch = ConfigText(configText(version: 7)),
        });

        expect(await e.apply(), isNull);

        expect(reads, hasLength(2), reason: how);
        expect(reads.last - heartbeatPeriod, lessThanOrEqualTo(settleTime),
            reason: how);
        expect(e.records.freshReads, 0, reason: how);
        expect(e.inForce, 7, reason: how);
      }
    });

    test('A heartbeat that comes due just after a read waits for the gap',
        () async {
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.records.fetch = ConfigText(configText(version: 1));
      final List<Duration> reads = [];
      final List<Duration> beats = [];
      endpoint.records
        ..onRead = (() => reads.add(endpoint.elapsed))
        ..onHeartbeat = () => beats.add(endpoint.elapsed);
      endpoint.during({
        heartbeatPeriod - second * 3: endpoint.records.configWritten,
      });

      expect(await endpoint.apply(), isNull);

      expect(reads, hasLength(3));
      expect(reads[1], heartbeatPeriod - second * 2);
      expect(reads[2] - reads[1], configReadGap);
      expect(beats, [Duration.zero, reads[2]]);
    });

    test('A configuration written while a staying run first applies is applied'
        ' in seconds', () async {
      endpoint.records.fetch = ConfigText(version4());
      endpoint.services.beforeAction = () async {
        endpoint.services.beforeAction = null;
        endpoint.records
          ..fetch = ConfigText(configText(version: 5))
          ..configWritten();
      };
      final List<Duration> reads = [];
      endpoint.records.onRead = () => reads.add(endpoint.elapsed);

      expect(await endpoint.apply(), isNull);

      expect(reads[1], lessThanOrEqualTo(configReadGap + settleTime));
      expect(endpoint.records.freshReads, 1);
      expect(endpoint.inForce, 5);
    });

    test('A configuration written over and over while a service restarts does '
        'not have each new total shared', () async {
      await endpoint.stayingOn(version4());
      final List<Duration> writes = [];
      endpoint.records.onWrite = () => writes.add(endpoint.elapsed);
      endpoint.clock.onSleep = () {
        endpoint.records.configWritten();
        endpoint.services.unit('npt@mqtt.service').restarts++;
      };

      expect(await endpoint.apply(), isNull);

      expect(endpoint.records.reads, greaterThan(50));
      expect(writes, hasLength(2),
          reason: 'as it turns failing, and with the heartbeat');
      expect(writes.last, greaterThanOrEqualTo(heartbeatPeriod));
    });

    test('A run that cannot watch its configuration does not stay', () async {
      endpoint.records
        ..fetch = ConfigText(version4())
        ..watchFails = 'it has stopped';
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      expect(await endpoint.apply(), isNull);

      expect(endpoint.clock.sleeps, [settleTime]);
      expect(endpoint.records.calls, ['write', 'heartbeat']);
      expect(endpoint.records.closes, 1);
      expect(endpoint.state.held, isFalse);
      expect(journal.messages, [
        'The run does not stay, because the configuration cannot be watched:'
            ' it has stopped',
      ]);
    });

    test('A run whose connection never opened does not stay', () async {
      for (final (String how, Future<AtClient> Function() open, String why)
          in [
        (
          'fails',
          () async => throw Exception('offline'),
          'Exception: offline',
        ),
        (
          'gets no answer',
          () => Completer<AtClient>().future,
          'TimeoutException: no answer came within 30 seconds',
        ),
      ]) {
        final DiskEndpoint disk = DiskEndpoint()
          ..writeSettings(null, stay: true);
        final JournalHandler journal = JournalHandler();
        journalTo(journal);
        final FakeClock clock = FakeClock();

        final int exitCode = await withRecordTimeoutsElapsed(
          () => runServices(
            ['apply'],
            disk.host(
              clock: clock,
              records: (_) => AtServerRecordStore(
                storagePath: '/unused',
                opener: (settings) => open(),
              ),
            ),
          ),
        );

        expect(exitCode, 0, reason: how);
        expect(clock.sleeps, isEmpty, reason: how);
        expect(
            journal.messages,
            [
              'The run does not stay, because the configuration cannot be'
                  ' watched: $why',
              'The configuration could not be read in this run: $why',
              'The status was not shared in this run: $why',
              'The heartbeat was not sent to @vault in this run: $why',
            ],
            reason: how);
        expect(await FileStateDir(disk.state).tryLock(), isTrue, reason: how);
      }
    });

    test('Stopping a staying run is clean', () async {
      endpoint.records.fetch = ConfigText(version4());
      late Duration askedAt;
      late int actions;
      endpoint.during({
        minute * 3: () {
          askedAt = endpoint.elapsed;
          actions = endpoint.services.actions.length;
          // NOTE due at once, were the run not asked to stop.
          endpoint.records.configWritten();
          endpoint.services.unit('npt@mqtt.service').activeState = 'inactive';
          endpoint.askToStop();
        },
      });

      expect(await endpoint.apply(), isNull);

      expect(endpoint.elapsed - askedAt, lessThanOrEqualTo(second));
      expect(endpoint.records.closes, 1);
      expect(endpoint.state.held, isFalse);
      expect(endpoint.records.reads, 1);
      expect(endpoint.services.actions, hasLength(actions));
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
    });

    test('A pass during which a stop is asked reports nothing', () async {
      for (final DaemonSettings settings in [endpoint1, staying1]) {
        final String how = 'stay: ${settings.stay}';
        final Endpoint e = Endpoint()..settings = () => settings;
        e.records.fetch = ConfigText(version4());
        e.services.beforeAction = () async {
          e.services.beforeAction = null;
          e.askToStop();
          await pumpEventQueue();
        };

        expect(await e.apply(), isNull, reason: how);

        expect(e.services.actions,
            ['start sshnpd.service', 'start npt@mqtt.service'],
            reason: 'it finishes what it is doing to the services, $how');
        expect(e.records.calls, isEmpty, reason: how);
        expect(e.state.files.keys, [appliedFile], reason: how);
        expect(e.clock.sleeps, isEmpty, reason: how);
        expect(e.records.closes, 1, reason: how);
        expect(e.state.held, isFalse, reason: how);
      }
    });

    test(
        'A stop that also ends the systemctl calls in hand reports no service '
        'failing, and the next run finds all as it was', () async {
      for (final (String how, void Function(Endpoint) due) in [
        ('a look', (e) {}),
        ('a read', (e) => e.records.configWritten()),
      ]) {
        final Endpoint e = Endpoint();
        await e.stayingOn(version4());
        final Map<String, String> before = {};
        int looks = 0;
        e.during({
          minute * 2: () {
            before.addAll(e.state.files);
            due(e);
            e.services.onShow = () {
              looks++;
              e.services.unreadable.addAll([sshnpdUnit, 'npt@mqtt.service']);
              e.services.failing.addAll([sshnpdUnit, 'npt@mqtt.service']);
              e.askToStop();
            };
          },
        });

        expect(await e.apply(), isNull, reason: how);

        expect(looks, 1, reason: how);
        expect(e.elapsed, lessThan(minute * 2 + second * 6), reason: how);
        expect(e.records.calls, ['heartbeat'], reason: how);
        expect(e.state.files, before, reason: how);
        expect(e.state.held, isFalse, reason: how);

        e.services
          ..onShow = null
          ..unreadable.clear()
          ..failing.clear();
        e.settings = () => endpoint1;
        e.events.clear();
        expect(await e.apply(), isNull, reason: how);

        expect(e.services.actions, isEmpty, reason: how);
        expect(e.records.calls, ['heartbeat', 'heartbeat'], reason: how);
        expect(e.tunnelStatus('mqtt')['state'], 'running', reason: how);
      }
    });

    test(
        'A tunnel that a stop kept from being restarted is restarted by the '
        'next run', () async {
      await endpoint.stayingOn(version4());
      endpoint.during({
        minute: () {
          endpoint.records
            ..fetch = ConfigText(configText(
              version: 5,
              tunnels: [tunnel('mqtt', localPort: 12000)],
            ))
            ..onRead = () {
              // NOTE systemctl show is ended by the stop, and the start after
              // it finds the tunnel up.
              endpoint.services.unreadable.add('npt@mqtt.service');
              endpoint.askToStop();
            }
            ..configWritten();
        },
      });
      expect(await endpoint.apply(), isNull);
      expect(endpoint.services.actions, ['start npt@mqtt.service']);

      endpoint.services.unreadable.clear();
      endpoint.records.onRead = null;
      endpoint.settings = () => endpoint1;
      expect(await endpoint.apply(), isNull);

      expect(endpoint.services.actions.last, 'restart npt@mqtt.service');
      expect(endpoint.inForce, 5);
    });

    test('A stop that ends the write of a file is no failure of the run',
        () async {
      for (final String name in [appliedFile, restartsFile, statusFile]) {
        final Endpoint e = Endpoint()..settings = () => staying1;
        e.records.fetch = ConfigText(version4());
        e.state.onWrite = (written) {
          if (written != name) return;
          e.askToStop();
          throw FileSystemException('chmod 600:', name);
        };

        expect(await e.apply(), isNull, reason: name);

        expect(e.state.held, isFalse, reason: name);
        expect(e.records.closes, 1, reason: name);
      }
    });

    test('A stop asked while the status is written sends no heartbeat',
        () async {
      endpoint.records
        ..fetch = ConfigText(version4())
        ..beforeWriteAnswers = () {
          endpoint.askToStop();
          return pumpEventQueue();
        };

      expect(await endpoint.apply(), isNull);

      expect(endpoint.records.calls, ['write']);
      expect(endpoint.state.files, isNot(contains(acceptedFile)));
      expect(endpoint.state.files, isNot(contains(statusFile)));

      endpoint.records.beforeWriteAnswers = null;
      endpoint.settings = () => endpoint1;
      await endpoint.apply();

      expect(endpoint.records.calls, ['write', 'write', 'heartbeat'],
          reason: 'the next run shares it again');
    });

    test('A stop asked while the heartbeat is sent keeps the last local status',
        () async {
      endpoint.records
        ..fetch = ConfigText(version4())
        ..beforeHeartbeatAnswers = () {
          endpoint.askToStop();
          return pumpEventQueue();
        };

      expect(await endpoint.apply(), isNull);

      expect(endpoint.records.calls, ['write', 'heartbeat']);
      expect(endpoint.state.files, contains(acceptedFile));
      expect(endpoint.state.files, isNot(contains(statusFile)));
    });

    test('A staying run that is asked to stop exits 0', () async {
      final DiskEndpoint disk = DiskEndpoint()
        ..writeSettings(null, stay: true)
        ..active = true;
      disk.records.fetch = ConfigText(version4());
      final Completer<void> stop = Completer<void>();
      final FakeClock clock = FakeClock();
      clock.onSleep = () {
        if (clock.sleeps.length == 30) stop.complete();
      };

      final int exitCode = await runServices(
        ['apply'],
        disk.host(clock: clock, stopAsked: () => stop.future),
      );

      expect(exitCode, 0, reason: '${disk.err}');
      expect(clock.sleeps, hasLength(30));
      expect('${disk.err}', isEmpty);
      expect(disk.changes.where((call) => call.first == 'stop'), isEmpty);
    });

    test('Setting the clock changes neither how long a run stays nor when it '
        'acts', () async {
      for (final (String how, Duration at, Duration step) in [
        ('back 8 minutes', minute * 9, minute * -8),
        ('forward 10 hours', minute, const Duration(hours: 10)),
        ('back a day', minute * 2, const Duration(days: -1)),
      ]) {
        final Endpoint e = Endpoint();
        await e.stayingOn(version4());
        final List<Duration> beats = [];
        final List<Duration> looks = [];
        e.records.onHeartbeat = () => beats.add(e.elapsed);
        e.services.onShow = () => looks.add(e.elapsed);
        e.during({at: () => e.clock.time = e.clock.time.add(step)});

        expect(await e.apply(), isNull, reason: how);

        expect(e.elapsed, stayTime, reason: how);
        expect(beats, [Duration.zero, heartbeatPeriod], reason: how);
        expect(looks.toSet(), hasLength(120), reason: how);
      }
    });

    test('systemd ends a run that has not ended after fifteen minutes', () {
      expect(_runLimit(), const Duration(minutes: 15));
      // NOTE a last pass that begins as the stay ends waits for three answers
      // of the atServer at most, and the close then waits for the client.
      expect(
        _runLimit(),
        greaterThan(stayTime +
            settleTime +
            defaultRecordTimeout * 3 +
            defaultStartUpWait),
      );
    });

    test('The next run follows a staying run at once', () {
      final int minutes = int.parse(
        RegExp(r'^OnUnitActiveSec=(\d+)min$', multiLine: true)
            .firstMatch(_bundled('atsc-apply.timer'))!
            .group(1)!,
      );

      expect(Duration(minutes: minutes), lessThan(stayTime),
          reason: 'the timer is due again before a staying run ends');
    });

    test('A run started while another stays gives up after a minute', () async {
      endpoint.state.held = true;

      expect(
        await endpoint.apply(),
        'another atsc services apply run has held the lock for 60 seconds, and'
        ' a run that stays holds it until it ends; nothing was changed',
      );
      expect(endpoint.elapsed, minute);
      expect(endpoint.records.reads, 0);
    });

    test('A status accepted before the clock is set back is shared again once',
        () async {
      await endpoint.stayingOn(version4());
      final List<Duration> writes = [];
      endpoint.records.onWrite = () => writes.add(endpoint.elapsed);
      endpoint.during({
        // NOTE a restart would not do: the clock also says whether it is recent.
        minute: () => endpoint.records
          ..fetch = ConfigText(configText(version: 5))
          ..configWritten(),
        minute * 2: () => endpoint.clock.time =
            endpoint.clock.time.subtract(const Duration(days: 1)),
      });

      expect(await endpoint.apply(), isNull);

      expect(writes, hasLength(2));
      expect(writes[1] - minute * 2, lessThanOrEqualTo(watchTick),
          reason: 'its time is later than now, whatever was shared before it');
    });

    test('A staying run ends when the settings file changes', () async {
      final DiskEndpoint disk = DiskEndpoint()
        ..writeSettings(null, stay: true)
        ..active = true;
      disk.records.fetch = ConfigText(version4());
      final JournalHandler journal = JournalHandler();
      journalTo(journal);
      for (final (String how, void Function() change) in [
        ('is edited', () => disk.writeSettings('p', stay: true)),
        ('is removed', () => File(disk.settings).deleteSync()),
      ]) {
        journal.messages.clear();
        final FakeClock clock = FakeClock();
        clock.onSleep = () {
          if (clock.elapsed == minute) change();
        };

        expect(await runServices(['apply'], disk.host(clock: clock)), 0,
            reason: how);

        expect(clock.elapsed - minute, lessThanOrEqualTo(watchTick),
            reason: how);
        expect(
            journal.messages,
            [
              'The settings file has changed, so this run ends and the next'
                  ' one uses it',
            ],
            reason: how);
      }
    });

    test('A settings file written again with the same text ends no run',
        () async {
      final DiskEndpoint disk = DiskEndpoint()
        ..writeSettings(null, stay: true)
        ..active = true;
      disk.records.fetch = ConfigText(version4());
      final FakeClock clock = FakeClock();
      clock.onSleep = () => disk.writeSettings(null, stay: true);

      expect(await runServices(['apply'], disk.host(clock: clock)), 0);

      expect(clock.elapsed, stayTime);
    });

    test('A settings file changed while it is being read ends the run',
        () async {
      await endpoint.stayingOn(version4());
      endpoint.settings = () {
        endpoint.settingsBytes = 'changed';
        return staying1;
      };

      expect(await endpoint.apply(), isNull);

      expect(endpoint.elapsed, lessThanOrEqualTo(watchTick));
    });

    test('A tunnel started again with new settings is left as it is', () async {
      await endpoint.stayingOn(version4());
      const DaemonSettings changed = DaemonSettings(
        atsign: '@endpoint_1',
        device: 'endpoint_1',
        configAtsign: '@vault',
        keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
        passPhrase: null,
        rootServer: 'root.atsign.org',
        allowLegacyEncryption: true,
        kems: ['x-wing'],
        stay: true,
      );
      endpoint.during({
        minute: () {
          endpoint
            ..settings = (() => changed)
            ..settingsBytes = 'changed';
          endpoint.state.files[startedFile('mqtt')] = jsonEncode(tunnelNptArgs(
            appliedText: endpoint.state.files[appliedFile],
            settings: changed,
            name: 'mqtt',
          ));
        },
      });

      expect(await endpoint.apply(), isNull);
      expect(endpoint.elapsed - minute, lessThanOrEqualTo(watchTick));
      expect(await endpoint.apply(), isNull);

      expect(endpoint.elapsed, greaterThan(stayTime));
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.records.written, isEmpty);
      expect(endpoint.tunnelStatus('mqtt')['state'], 'running');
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
      expect(endpoint.inForce, 4);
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

      final Future<String?> first = endpoint.apply();
      await pumpEventQueue();
      final Future<String?> second = endpoint.apply();
      await pumpEventQueue();

      expect(endpoint.state.lockAttempts, greaterThan(2),
          reason: 'the second run is waiting for the lock');
      expect(endpoint.services.actions, isEmpty);

      endpoint.services.beforeAction = null;
      firstMayFinish.complete();
      final List<String?> results = await Future.wait([first, second]);

      expect(results, [null, null]);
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

      final String? error = await endpoint.apply();

      expect(error, contains('lock'));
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
      // NOTE the atServer is asked four times: open, read, write and
      // heartbeat.
      final Duration lockAndAtServerWaits =
          defaultLockWait + defaultRecordTimeout * 4 + defaultStartUpWait;

      expect(_runLimit(), greaterThan(lockAndAtServerWaits));
    });

    test(
        'A run whose every wait runs out ends in three and a half minutes, '
        'whenever its client opens', () async {
      const Duration bound = Duration(seconds: 30);
      for (final (int? opensDuringWait, int waits, List<String> stops) in [
        (1, 5, ['stop']),
        (2, 5, ['stop']),
        (null, 3, <String>[]),
      ]) {
        atServer.events.clear();
        final Completer<AtClient> open = Completer<AtClient>();
        atServer
          ..getHangs = true
          ..putHangs = true
          ..pqBootstrap = FakeStartUp.never()
          ..notificationService.sendHangs = true;
        int opened = 0;
        endpoint.store = AtServerRecordStore(
          storagePath: '/unused',
          opener: (settings) {
            opened++;
            return open.future;
          },
        );
        final List<Duration> waited = [];

        final String? error = await runZoned(
          () => endpoint.apply(),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              waited.add(duration);
              if (waited.length == opensDuringWait) open.complete(atServer);
              return parent.createTimer(zone, Duration.zero, callback);
            },
          ),
        );

        expect(error, isNull);
        expect(opened, 1);
        expect(atServer.events, stops);
        expect(waited, List.filled(waits, bound));
        expect(waited.fold(defaultLockWait, (a, b) => a + b),
            lessThanOrEqualTo(const Duration(minutes: 3, seconds: 30)));
      }
    });

    test(
        "A run lets its Atsign's key housekeeping finish before it stops",
        () async {
      final DiskEndpoint disk = DiskEndpoint();
      final StoredRecordsClient server = StoredRecordsClient()
        ..stored[_configKey] = configText(version: 1, sshnpd: false);
      final JournalHandler journal = JournalHandler();
      journalTo(journal);
      server.pqBootstrap = FakeStartUp(() => Future<void>.delayed(
            const Duration(milliseconds: 100),
            () => server.events.add('housekeeping done'),
          ));
      final AtServerRecordStore store = AtServerRecordStore(
        storagePath: '/unused',
        opener: (settings) async => server,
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
        ..stored[_configKey] = configText(version: 1, sshnpd: false)
        ..pqBootstrap = FakeStartUp.never();
      final JournalHandler journal = JournalHandler();
      journalTo(journal);
      final AtServerRecordStore store = AtServerRecordStore(
        storagePath: '/unused',
        opener: (settings) async => server,
      );

      final int exitCode = await withRecordTimeoutsElapsed(
          () => runServices(['apply'], disk.host(records: (_) => store)));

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

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(
          endpoint.services.unit('npt@database.service').activeState, 'active');
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
      expect(endpoint.tunnelStatus('database')['state'], 'running');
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
                ? shownUnits(args)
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
        settingsBytes: () => '',
        packageVersion: testPackageVersion,
        installedAt: () => testInstalledAt,
        stopAsked: neverAsked,
      );

      final String? error = await reconciler.apply();

      expect(error, isNull);
      expect(calls.map((c) => c.$1).toSet(), {'systemctl'});
      const List<String> look = [
        'show',
        '--property=Names,ActiveState,NRestarts',
        'sshnpd.service',
        'npt@mqtt.service',
      ];
      expect(calls.map((c) => c.$2), [
        ['list-units', '--all', '--plain', '--no-legend', 'npt@*.service'],
        look,
        ['start', 'sshnpd.service'],
        ['start', 'npt@mqtt.service'],
        look,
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
      disk.records.fetch = ConfigText(version4());
      bool? idFails() =>
          runningAsRoot(userId: () => throw ProcessException('id', ['-u']));

      for (final List<String> args in [
        ['apply'],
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
    test('A run that finds nothing changed shares no status', () async {
      await endpoint.running(version4());
      final String accepted = endpoint.state.files[acceptedFile]!;
      endpoint.clock.time = DateTime.utc(2026, 12, 9, 12, 5);

      await endpoint.apply();

      expect(endpoint.records.written, hasLength(1));
      expect(endpoint.state.files[acceptedFile], accepted);
      expect(endpoint.events, isNot(contains('write accepted.json')));
      expect(endpoint.status['at'], '2026-12-09T12:05:00.000Z');
    });

    test('An unchanged status is shared again after four hours', () async {
      await endpoint.running(version4());
      endpoint.clock.time = DateTime.utc(2026, 12, 9, 16, 0, 5);

      await endpoint.apply();
      await endpoint.apply();

      expect(endpoint.records.written, hasLength(2));
      expect(jsonDecode(endpoint.records.written.last)['at'],
          '2026-12-09T16:00:05.000Z');
      expect(
        decodeAcceptedStatus(endpoint.state.files[acceptedFile], endpoint1),
        (
          status: endpoint.records.written.last,
          id: idOf(endpoint.records.written.last),
          acceptedAt: DateTime.utc(2026, 12, 9, 16, 0, 5),
        ),
      );
    });

    test('A status that has changed is shared once', () async {
      await endpoint.running(version4());
      endpoint.clock.time = DateTime.utc(2026, 12, 9, 13);
      endpoint.services.unit('npt@mqtt.service').restarts = 2;

      await endpoint.apply();
      await endpoint.apply();

      expect(endpoint.records.written, hasLength(2));
      expect(
        (jsonDecode(endpoint.records.written.last)['running']['tunnels'] as List)
            .single,
        {'name': 'mqtt', 'state': 'failing', 'restarts': 2},
      );
      expect(
        decodeAcceptedStatus(endpoint.state.files[acceptedFile], endpoint1)
            ?.status,
        endpoint.records.written.last,
      );
    });

    test(
        'The first run after an install or an upgrade shares the status',
        () async {
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.records.written, hasLength(1));

      // NOTE an endpoint upgraded from a NoPorts that kept no accepted status
      // has every other state file and not that one.
      endpoint.state.files.remove(acceptedFile);
      await endpoint.apply();

      expect(endpoint.records.written, hasLength(2));
    });

    test('The status reports what the endpoint is running', () async {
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
        'id': aStatusId,
        'readsSchemas': [1],
        'packageVersion': testPackageVersion,
        'packageInstalledAt': '2026-12-09T11:30:00.000Z',
        'running': {
          'version': 4,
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

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(atServer.stored.keys, unorderedEquals([_configKey, _statusKey]));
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
        stay: false,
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

      final String? error = await endpoint.apply();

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
      const String says = 'The status was not shared in this run: Exception: '
          '@vault has no published nskey for "endpoint_1.fleet.atsc" — that '
          'namespace has not been used or authorised there, so there is no '
          'post-quantum key to seal a content key to.';
      expect(endpoint.status['problems'], [says.substring(0, 200)]);
      expect(journal.messages, [says]);
      expect(error, isNull);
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

      expect(opened.single.seedNamespaceKeys, isTrue,
          reason: 'atsc services keeps the namespace keys, as sshnpd does');
      expect(opened.single.kems, endpoint1.kems,
          reason: 'with the key algorithms the settings file names');
    });

    test('A service the run started is looked at again', () async {
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.clock.sleeps, [const Duration(seconds: 5)]);
      expect(endpoint.daemonStatus['state'], 'running');
      expect(endpoint.tunnelStatus('mqtt')['state'], 'running');
      expect(endpoint.records.written.single, isNot(contains('starting')));

      for (final (String how, void Function(FakeUnit) happens) in [
        ('is down', (unit) => unit.activeState = 'failed'),
        ('is waiting to restart', (unit) => unit.activeState = 'activating'),
        ('has restarted', (unit) => unit.restarts = 1),
      ]) {
        final Endpoint other = Endpoint();
        other.records.fetch = ConfigText(version4());
        other.state.files[restartsFile] = '{}';
        other.clock.onSleep =
            () => happens(other.services.unit('npt@mqtt.service'));

        await other.apply();

        expect(other.tunnelStatus('mqtt')['state'], 'failing', reason: how);
        expect(other.daemonStatus['state'], 'running', reason: how);
      }
    });

    test('A restart shows for ten minutes', () async {
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 2;

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'failing', 'restarts': 2});
      final DateTime seen = endpoint.clock.now();

      endpoint.clock.time =
          seen.add(const Duration(minutes: 9, seconds: 59));
      await endpoint.apply();
      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'failing', 'restarts': 2});

      endpoint.clock.time = seen.add(const Duration(minutes: 10));
      await endpoint.apply();
      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'running', 'restarts': 2});

      endpoint.services.unit('npt@mqtt.service').restarts = 5;
      await endpoint.apply();
      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'failing', 'restarts': 5});
    });

    test('With no restarts file every total starts at 0', () async {
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 2;
      await endpoint.apply();
      endpoint.state.files.remove(restartsFile);

      await endpoint.apply();

      expect(endpoint.daemonStatus, {'state': 'running', 'restarts': 0});
      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'running', 'restarts': 0});
    });

    test('Each service is in one of three states', () async {
      final Endpoint running = Endpoint();
      await running.running(version4());
      await running.apply();
      expect(running.tunnelStatus('mqtt')['state'], 'running',
          reason: 'up and has not restarted lately');

      final Endpoint down = Endpoint();
      await down.running(configText(
        version: 4,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      ));
      down.services.unit('npt@database.service').activeState = 'inactive';
      down.clock.onSleep = () =>
          down.services.unit('npt@mqtt.service').activeState = 'inactive';
      await down.apply();
      expect(down.services.actions, ['start npt@database.service']);
      expect(down.tunnelStatus('mqtt')['state'], 'failing',
          reason: 'switched on and not up at the end of the run');

      final Endpoint refused = Endpoint();
      refused.services.failing.add('npt@mqtt.service');
      refused.records.fetch = ConfigText(version4());
      await refused.apply();
      expect(refused.tunnelStatus('mqtt')['state'], 'failing',
          reason: 'its start was refused');

      final Endpoint restarted = Endpoint();
      await restarted.running(version4());
      restarted.services.unit('npt@mqtt.service').restarts++;
      await restarted.apply();
      expect(restarted.tunnelStatus('mqtt')['state'], 'failing',
          reason: 'restarted lately');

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

    test('The status reports which NoPorts version is installed', () async {
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.status['packageVersion'], testPackageVersion);
      expect(jsonDecode(endpoint.records.written.last)['packageVersion'],
          testPackageVersion);

      final DiskEndpoint disk = DiskEndpoint();
      disk.records.fetch = ConfigText(version4());
      expect(await runServices(['apply'], disk.host()), 0,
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
        disk.records.fetch = ConfigText(version4());

        expect(await runServices(['apply'], disk.host()), 0,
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
      disk.records.fetch = ConfigText(version4());
      expect(await runServices(['apply'], disk.host()), 0,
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
          disk.records.fetch = ConfigText(version4());
          Future<Object?> installedAt() async {
            expect(
                await runServices(['apply'], disk.host()), 0,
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
        disk.records.fetch = ConfigText(version4());

        expect(await runServices(['apply'], disk.host()), 0,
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
        'Configuration: version 5',
        'Last run: 2026-12-09T12:00:05.000Z',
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

  group('The heartbeat', () {
    /// The id of the accepted status [e] keeps.
    String keptId(Endpoint e) =>
        decodeAcceptedStatus(e.state.files[acceptedFile], endpoint1)!.id;

    test('Each status written has an id of its own, and the heartbeat the id of'
        ' the one kept', () async {
      await endpoint.running(version4());
      endpoint.clock.time = DateTime.utc(2026, 12, 9, 12, 5);
      await endpoint.apply();
      endpoint.clock.time = DateTime.utc(2026, 12, 9, 16, 5);
      await endpoint.apply();
      endpoint.records.failWrite = true;
      endpoint.services.unit(sshnpdUnit).restarts = 1;
      await endpoint.apply();
      await endpoint.apply();

      final List<String> ids = endpoint.records.written.map(idOf).toList();
      expect(ids, hasLength(greaterThanOrEqualTo(2)));
      expect(ids, everyElement(aStatusId));
      expect(ids.toSet(), hasLength(ids.length));
      expect(endpoint.records.heartbeats,
          [ids[0], ids[0], ids[1], null, null]);
      expect(endpoint.status, isNot(contains('id')),
          reason: 'the local status is that of the last look, not of a write');
    });

    test('Each run sends one heartbeat', () async {
      for (final (String how, ConfigFetch fetch) in [
        ('with a configuration in force', ConfigText(version4())),
        ('with none', const NoConfigRecord()),
        (
          'with one turned down',
          ConfigText(configText(version: 1, extra: {'priority': 'high'})),
        ),
        ('with one that cannot be read', const RecordReadFailed('offline')),
      ]) {
        final Endpoint e = Endpoint()..records.fetch = fetch;

        await e.apply();
        e.clock.time = DateTime.utc(2026, 12, 9, 12, 5);
        await e.apply();

        expect(e.records.calls, ['write', 'heartbeat', 'heartbeat'],
            reason: how);
        final String id = idOf(e.records.written.single);
        expect(e.records.heartbeats, [id, id], reason: how);
        expect(keptId(e), id, reason: how);
        expect(e.records.heartbeatsTo, ['@vault', '@vault'], reason: how);

        e.services.unit(sshnpdUnit).restarts = 1;
        e.clock.time = DateTime.utc(2026, 12, 9, 16, 30);
        await e.apply();

        expect(e.records.calls.skip(3), ['write', 'heartbeat'], reason: how);
        expect(e.records.heartbeats.last, idOf(e.records.written.last),
            reason: how);
        expect(e.records.heartbeats, hasLength(3), reason: how);
      }
    });

    test(
        'The heartbeat is an unencrypted notification to the config Atsign '
        'that says which status the endpoint keeps', () async {
      useAtServer();
      atServer.stored[_configKey] = version4();

      await endpoint.apply();

      expect(atServer.notificationService.sent, [
        (
          to: '@vault'.toAtsign(),
          idAndNamespace: 'heartbeat.endpoint_1.fleet.atsc',
          body: idOf(atServer.stored[_statusKey]!),
          shouldEncrypt: false,
          ephemeral: true,
          expiration: const Duration(minutes: 2),
          cacheAtRecipient: false,
          recipientCacheExpiration: null,
          cryptoProviderId: null,
          sealToNamespace: null,
        ),
      ]);
      expect(atServer.putAsked, [_statusKey],
          reason: 'the heartbeat is stored as no record');
    });

    test(
        'After a status write that was not accepted, the heartbeat has no '
        'value', () async {
      for (final (String how, void Function(FakeRecordStore) arrange) in [
        ('is refused', (records) => records.failWrite = true),
        ('gets no answer', (records) => records.loseAnswer = true),
      ]) {
        final Endpoint e = Endpoint();
        await e.running(version4());
        e.services.unit('npt@mqtt.service').restarts = 1;
        arrange(e.records);

        await e.apply();

        expect(e.records.heartbeats, [isNotNull, isNull], reason: how);
        expect(e.state.files, isNot(contains(acceptedFile)), reason: how);
      }
    });

    test('A heartbeat that cannot be sent does not fail the run', () async {
      for (final (
            String how,
            void Function(FakeNotifications) arrange,
            String error
          ) in [
        (
          'is refused',
          (notifications) => notifications.sendFails = refusedByAtServer(),
          'Exception: not authorised for this key',
        ),
        (
          'gets no answer',
          (notifications) => notifications.sendHangs = true,
          'TimeoutException: no answer came within 30 seconds',
        ),
      ]) {
        final DiskEndpoint disk = DiskEndpoint();
        final StoredRecordsClient server = StoredRecordsClient()
          ..stored[_configKey] = configText(version: 1, sshnpd: false);
        arrange(server.notificationService);
        final JournalHandler journal = JournalHandler();
        journalTo(journal);

        final int exitCode = await withRecordTimeoutsElapsed(
          () => runServices(
            ['apply'],
            disk.host(
              records: (_) => AtServerRecordStore(
                storagePath: '/unused',
                opener: (settings) async => server,
              ),
            ),
          ),
        );

        expect(exitCode, 0, reason: how);
        final String says =
            'The heartbeat was not sent to @vault in this run: $error';
        expect(journal.messages, [says], reason: how);
        expect(jsonDecode(disk.keptFiles[statusFile]!)['problems'], [says],
            reason: how);
        expect(server.notificationService.sent, hasLength(1),
            reason: 'nothing sends it again: $how');
        expect(server.stored.keys, contains(_statusKey), reason: how);
        expect(disk.keptFiles, contains(acceptedFile), reason: how);
      }
    });

    test('An endpoint that cannot read its configuration is still alive',
        () async {
      await endpoint.running(version4());
      endpoint.records.fetch = const RecordReadFailed('offline');

      await endpoint.apply();

      expect(endpoint.records.heartbeats, hasLength(2));
      expect(endpoint.records.heartbeats.last,
          idOf(endpoint.records.written.last));
    });

    test(
        'An endpoint whose config Atsign has published no key for its status '
        'still sends a heartbeat', () async {
      useAtServer();
      atServer
        ..stored[_configKey] = version4()
        ..putFails =
            NamespaceKeyUnavailableException('@vault', 'endpoint_1.fleet.atsc');

      await endpoint.apply();

      expect(atServer.stored.keys, [_configKey]);
      expect(atServer.notificationService.sent.map((s) => s.body), ['']);
    });

    test(
        'A first run that cannot write its files fails, and shares no status '
        'and sends no heartbeat', () async {
      for (final DaemonSettings settings in [endpoint1, staying1]) {
        final Endpoint e = Endpoint()..settings = () => settings;
        e.records.fetch = ConfigText(version4());
        e.state.onWrite = (name) => throw FileSystemException('full', name);

        await expectLater(e.apply(), throwsA(isA<FileSystemException>()));

        expect(e.records.calls, isEmpty);
        expect(e.state.held, isFalse);
      }
    });

    test(
        'A run that finds nothing changed sends its heartbeat before it fails '
        'to write its files', () async {
      await endpoint.running(version4());
      final String accepted = endpoint.records.written.last;
      endpoint.records.forget();
      endpoint.state.onWrite =
          (name) => throw FileSystemException('full', name);

      await expectLater(endpoint.apply(), throwsA(isA<FileSystemException>()));

      expect(endpoint.records.calls, ['heartbeat']);
      expect(endpoint.records.heartbeats, [idOf(accepted)]);
      expect(endpoint.state.held, isFalse);
    });

    test('Each heartbeat a staying run cannot send is logged', () async {
      endpoint.settings = () => staying1;
      endpoint.records
        ..fetch = ConfigText(version4())
        ..heartbeatFails = 'offline';
      final JournalHandler journal = JournalHandler();
      journalTo(journal);

      expect(await endpoint.apply(), isNull);

      const String says =
          'The heartbeat was not sent to @vault in this run: offline';
      expect(journal.messages, [says, says]);
      expect(endpoint.status['problems'], [says]);
    });

    test('A run that does not run sends no heartbeat', () async {
      endpoint.settings =
          () => throw const SettingsException('no config Atsign');
      expect(await endpoint.apply(), isNotNull);

      endpoint.settings = () => endpoint1;
      endpoint.state.held = true;
      expect(await endpoint.apply(), contains('lock'));

      expect(endpoint.records.calls, isEmpty);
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
