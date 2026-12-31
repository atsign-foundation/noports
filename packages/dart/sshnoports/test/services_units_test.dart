import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/src/manager/monitor.dart' show Monitor;
import 'package:at_client/src/service/notification_service_impl.dart'
    show NotificationServiceImpl;
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/sshnpd.dart'
    show SshnpdConfigurationError, SshnpdOption, SshnpdParams;
import 'package:noports_core/utils.dart'
    show PostQuantumOptions, invalidDeviceNameMsg, invalidSshKeyPermissionsMsg;
import 'package:noports_services/noports_services.dart';
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/create_at_client_cli.dart' show cliPreference;
import 'package:sshnoports/src/services/accepted_status.dart';
import 'package:sshnoports/src/services/clock.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/npt_args.dart';
import 'package:sshnoports/src/services/reconciler.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/saved_config.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:sshnoports/src/services/state_dir.dart';
import 'package:sshnoports/src/services/status_id.dart';
import 'package:sshnoports/src/services/status_report.dart';
import 'package:sshnoports/src/services/tunnel_args.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart' show loadYaml;

import 'services_support.dart';

final bool _root = '${Process.runSync('id', ['-u']).stdout}'.trim() == '0';

TunnelConfig _tunnel({List<String> relays = const ['@relay']}) => TunnelConfig(
      name: 'mqtt',
      on: true,
      to: '@hub',
      device: 'hub',
      remoteHost: '10.0.0.5',
      remotePort: 1883,
      localPort: 11883,
      relays: relays,
    );

/// [endpoint1] with @vault2 as its config Atsign.
const DaemonSettings _vault2 = DaemonSettings(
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

void main() {
  late Directory scratch;

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('services_units');
    addTearDown(() => scratch.deleteSync(recursive: true));
  });

  group('nptArgs', () {
    test('builds one --name=value argument per setting', () {
      expect(nptArgs(_tunnel(), endpoint1), [
        '--from=@endpoint_1',
        '--to=@hub',
        '--device=hub',
        '--remote-host=10.0.0.5',
        '--remote-port=1883',
        '--local-port=11883',
        '--local-host=127.0.0.1',
        '--srvd=@relay',
        '--timeout=0',
        '--key-file=/home/np/.atsign/keys/@endpoint_1_key.atKeys',
        '--root-server=root.atsign.org',
        '--kems=ml-kem-1024,x-wing',
        '--no-allow-legacy-encryption',
      ]);
    });

    test('joins several relays with commas', () {
      expect(
        nptArgs(_tunnel(relays: ['@relay', '@relay_2']), endpoint1),
        contains('--srvd=@relay,@relay_2'),
      );
    });

    test('follows the endpoint settings and never carries a passphrase', () {
      const DaemonSettings withPassPhrase = DaemonSettings(
        atsign: '@endpoint_1',
        device: 'endpoint_1',
        configAtsign: '@vault',
        keysFile: '/k.atKeys',
        passPhrase: 'a pass phrase',
        rootServer: 'vip.ve.atsign.zone',
        allowLegacyEncryption: true,
        kems: ['ml-kem-1024'],
        stay: false,
      );

      expect(nptArgs(_tunnel(), withPassPhrase).sublist(9), [
        '--key-file=/k.atKeys',
        '--root-server=vip.ve.atsign.zone',
        '--kems=ml-kem-1024',
        '--allow-legacy-encryption',
      ]);
    });
  });

  test('a random status id is well formed, and another each time', () {
    final List<String> ids = [for (int i = 0; i < 1000; i++) randomStatusId()];

    expect(ids, everyElement(aStatusId));
    expect(ids.toSet(), hasLength(ids.length));
  });

  group('the accepted status', () {
    const String id = '0123456789abcdef0123456789abcdef';
    const String text =
        '{"at":"2026-12-09T12:00:00.000Z","id":"$id","name":"é\\n"}';

    final DateTime acceptedAt = DateTime.utc(2026, 12, 9, 12, 0, 5);

    test('is kept byte for byte, with its id and time, for its endpoint', () {
      expect(
        decodeAcceptedStatus(
          encodeAcceptedStatus(text, endpoint1, acceptedAt: acceptedAt),
          endpoint1,
        ),
        (status: text, id: id, acceptedAt: acceptedAt),
      );
    });

    for (final (String what, String? Function(Map<String, Object?>) saved) in [
      ('there is no file', (kept) => null),
      ('the file is not JSON', (kept) => 'not json'),
      ('the file is not an object', (kept) => '[]'),
      ('the file holds no status', (kept) => jsonEncode(kept..remove('status'))),
      (
        'the file holds a status that is not text',
        (kept) => jsonEncode(kept..['status'] = {'at': 'now'}),
      ),
      (
        'the file holds a status that is not JSON',
        (kept) => jsonEncode(kept..['status'] = 'not json'),
      ),
      (
        'the file holds a status with no id',
        (kept) => jsonEncode(kept..['status'] = '{"at":"now"}'),
      ),
      (
        'the file holds a status whose id is badly formed',
        (kept) => jsonEncode(kept..['status'] = '{"id":"${id}0"}'),
      ),
      (
        'the file holds no time',
        (kept) => jsonEncode(kept..remove('acceptedAt')),
      ),
      (
        'the file holds a time that cannot be read',
        (kept) => jsonEncode(kept..['acceptedAt'] = 'yesterday'),
      ),
      (
        'the file holds a time that is not text',
        (kept) => jsonEncode(kept..['acceptedAt'] = 1),
      ),
      for (final (String field, String other) in [
        ('atsign', '@endpoint_2'),
        ('device', 'endpoint_2'),
        ('configAtsign', '@vault2'),
      ]) ...[
        (
          'the file is for another $field',
          (kept) => jsonEncode(kept..[field] = other),
        ),
        ('the file gives no $field', (kept) => jsonEncode(kept..remove(field))),
      ],
    ]) {
      test('is none when $what', () {
        final Map<String, Object?> kept =
            jsonDecode(encodeAcceptedStatus(text, endpoint1,
                acceptedAt: acceptedAt)) as Map<String, Object?>;

        expect(decodeAcceptedStatus(saved(kept), endpoint1), isNull);
      });
    }

    ServicesStatus status({
      DateTime? at,
      List<int> readsSchemas = const [1],
      String packageVersion = testPackageVersion,
      DateTime? installedAt,
      int? version = 4,
      ServiceState daemon = ServiceState.running,
      int daemonRestarts = 0,
      List<TunnelStatus> tunnels = const [
        TunnelStatus(name: 'mqtt', state: ServiceState.running, restarts: 0),
      ],
      TurnedDown? turnedDown,
      ConfigUnreadable? configUnreadable,
    }) =>
        ServicesStatus(
          at: at ?? DateTime.utc(2026, 12, 9, 12),
          readsSchemas: readsSchemas,
          packageVersion: packageVersion,
          packageInstalledAt: installedAt,
          running: version == null
              ? null
              : RunningConfig(
                  version: version,
                  sshnpd:
                      ServiceStatus(state: daemon, restarts: daemonRestarts),
                  tunnels: tunnels,
                ),
          turnedDown: turnedDown,
          configUnreadable: configUnreadable,
        );

    TunnelStatus mqtt({
      ServiceState state = ServiceState.running,
      int restarts = 0,
    }) =>
        TunnelStatus(name: 'mqtt', state: state, restarts: restarts);

    test('says the same as a status that differs only in its time and id', () {
      for (final same in [sameStatusButForTime, sameStatusButForRestarts]) {
        for (final ServicesStatus other in [
          status(at: DateTime.utc(2027)),
          status().withId(id),
          status(at: DateTime.utc(2027)).withId(id.split('').reversed.join()),
        ]) {
          expect(same(status().encode(), other.encode()), isTrue);
          expect(same(other.encode(), status().withId(id).encode()), isTrue);
        }
      }
    });

    test('says the same whatever order the keys are in', () {
      expect(
        sameStatusButForTime(
          '{"at":1,"a":{"b":[1,{"c":2,"d":3}],"e":null}}',
          '{"a":{"e":null,"b":[1,{"d":3,"c":2}]},"at":2}',
        ),
        isTrue,
      );
    });

    for (final (String what, ServicesStatus other) in [
      ('the schemas read', status(readsSchemas: [1, 2])),
      ('the package version', status(packageVersion: '9.8.8')),
      ('the install time', status(installedAt: testInstalledAt)),
      ('the configuration version', status(version: 5)),
      ('the configuration in force', status(version: null)),
      ('the daemon state', status(daemon: ServiceState.failing)),
      ('the daemon restarts', status(daemonRestarts: 1)),
      ('a tunnel state', status(tunnels: [mqtt(state: ServiceState.off)])),
      ('a tunnel restarts', status(tunnels: [mqtt(restarts: 1)])),
      ('a tunnel removed', status(tunnels: [])),
      (
        'a tunnel added',
        status(tunnels: [
          mqtt(),
          const TunnelStatus(
              name: 'database', state: ServiceState.running, restarts: 0),
        ]),
      ),
      (
        'a configuration turned down',
        status(turnedDown: TurnedDown(version: 5, reason: 'no')),
      ),
      (
        'the configuration unreadable',
        status(configUnreadable: ConfigUnreadable.other),
      ),
    ]) {
      test('differs from a status that changes $what', () {
        expect(
          sameStatusButForTime(status().encode(), other.encode()),
          isFalse,
        );
        expect(
          sameStatusButForTime(other.encode(), status().encode()),
          isFalse,
        );
        expect(
          sameStatusButForRestarts(status().encode(), other.encode()),
          what.endsWith(' restarts'),
        );
        expect(
          sameStatusButForRestarts(other.encode(), status().encode()),
          what.endsWith(' restarts'),
        );
      });
    }

    test('differs when an `at` below the top level does', () {
      expect(
        sameStatusButForTime('{"a":{"id":1}}', '{"a":{"id":2}}'),
        isFalse,
      );
      expect(
        sameStatusButForTime('{"a":{"at":1}}', '{"a":{"at":2}}'),
        isFalse,
      );
    });

    test('differs from text that is not a JSON object', () {
      for (final String other in ['not json', '[]', 'null', '"a"']) {
        expect(sameStatusButForTime(other, other), isFalse, reason: other);
        expect(sameStatusButForTime('{}', other), isFalse, reason: other);
        expect(sameStatusButForRestarts(other, other), isFalse, reason: other);
        expect(sameStatusButForRestarts('{}', other), isFalse, reason: other);
      }
    });
  });

  group('tunnel <name>', () {
    final String saved =
        '{"atsign":"@endpoint_1","device":"endpoint_1","configAtsign":"@vault",'
        '"config":${configText(version: 4, tunnels: [
          tunnel('mqtt'),
          tunnel('database', on: false, localPort: 15432),
        ])}}';

    test('refuses when there is no saved configuration', () {
      expect(
        () =>
            tunnelNptArgs(appliedText: null, settings: endpoint1, name: 'mqtt'),
        throwsA(isA<SettingsException>().having(
            (e) => e.message,
            'message',
            "The saved configuration is missing, not valid, another device's or "
                'from another config Atsign: atsc services apply starts this '
                'tunnel only once the config Atsign has shared a configuration '
                'that lists it')),
      );
    });

    test('refuses a tunnel the configuration does not list', () {
      expect(
        () => tunnelNptArgs(
            appliedText: saved, settings: endpoint1, name: 'printer'),
        throwsA(isA<SettingsException>().having(
            (e) => e.message, 'message', contains('no tunnel "printer"'))),
      );
    });

    test('refuses a tunnel that is switched off', () {
      expect(
        () => tunnelNptArgs(
            appliedText: saved, settings: endpoint1, name: 'database'),
        throwsA(isA<SettingsException>()
            .having((e) => e.message, 'message', contains('switched off'))),
      );
    });
  });

  group('Reconciler', () {
    test('closes the record store while it still holds the run lock',
        () async {
      final Endpoint endpoint = Endpoint();
      final List<bool> heldAtClose = [];
      endpoint.records.onClose = () => heldAtClose.add(endpoint.state.held);

      await endpoint.apply();

      expect(heldAtClose, [true]);
      expect(endpoint.state.held, isFalse);
    });

    test('releases the run lock when closing the record store fails',
        () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records.onClose = () => throw StateError('close failed');

      await expectLater(endpoint.reconciler().apply(), throwsStateError);

      expect(endpoint.state.held, isFalse);
    });

    test('saves a new configuration before it touches any unit', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        tunnels: [tunnel('mqtt', localPort: 12000)],
      ));

      await endpoint.apply();

      expect(
          endpoint.events,
          containsAllInOrder([
            'write applied.json',
            'restart npt@mqtt.service',
          ]));
      expect(endpoint.events.first, 'write applied.json');
    });

    test('reads the install time once in a run, whatever status it writes',
        () async {
      for (final bool configured in [false, true]) {
        final Endpoint endpoint = Endpoint();
        endpoint.records.fetch =
            configured ? ConfigText(version4()) : const NoConfigRecord();
        int reads = 0;
        final Reconciler reconciler = Reconciler(
          services: endpoint.services,
          records: endpoint.records,
          state: endpoint.state,
          clock: endpoint.clock,
          settings: () => endpoint1,
          settingsBytes: () => '',
          packageVersion: testPackageVersion,
          installedAt: () {
            reads++;
            return testInstalledAt;
          },
          stopAsked: neverAsked,
        );

        await reconciler.apply();

        expect(reads, 1, reason: 'configured: $configured');
      }
    });

    test('takes the restart count after a restart it issued as the baseline',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 2;
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        tunnels: [tunnel('mqtt', localPort: 12000)],
      ));
      await endpoint.apply();
      expect(endpoint.services.actions, ['restart npt@mqtt.service']);

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt')['restarts'], 2);
    });

    test('counts restarts from zero when systemd has reset its count',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 9;
      await endpoint.apply();
      endpoint.services.unit('npt@mqtt.service').restarts = 1;

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt')['restarts'], 10);
      // NOTE restarts.json is pinned raw: a later run reads it back.
      expect(
          endpoint.state.files[restartsFile],
          '{"sshnpd.service":{"restarts":0,"total":0},'
          '"npt@mqtt.service":{"restarts":1,"total":10,'
          '"lastRestartAt":"2026-12-09T12:00:05.000Z"}}');
    });

    test(
        'when restarts.json holds only counts, then totals start at 0 and no '
        'restart is recent', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.state.files[restartsFile] =
          '{"sshnpd.service":{"restarts":0},"npt@mqtt.service":{"restarts":9}}';
      endpoint.services.unit('npt@mqtt.service').restarts = 9;

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'running', 'restarts': 0});
    });

    for (final (String how, String? file) in [
      ('there is no restarts.json', null),
      ('restarts.json is not JSON', 'not json'),
      ('restarts.json is not a map', '[]'),
    ]) {
      test(
          'when $how, then each unit counts from what systemd shows and no '
          'restart is recent', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint.running(version4());
        if (file == null) {
          endpoint.state.files.remove(restartsFile);
        } else {
          endpoint.state.files[restartsFile] = file;
        }
        endpoint.services.unit('npt@mqtt.service').restarts = 3;

        await endpoint.apply();

        expect(endpoint.tunnelStatus('mqtt'),
            {'name': 'mqtt', 'state': 'running', 'restarts': 0});

        endpoint.services.unit('npt@mqtt.service').restarts = 4;
        await endpoint.apply();

        expect(endpoint.tunnelStatus('mqtt'),
            {'name': 'mqtt', 'state': 'failing', 'restarts': 1});
      });
    }

    test(
        'when restarts.json has no entry for a new tunnel, then a restart '
        'while the run waits is counted', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      ));
      endpoint.clock.onSleep =
          () => endpoint.services.unit('npt@database.service').restarts = 1;

      await endpoint.apply();

      expect(endpoint.tunnelStatus('database'),
          {'name': 'database', 'state': 'failing', 'restarts': 1});
    });

    test('a unit found activating is not started again, and is failing',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('sshnpd.service').activeState = 'activating';
      endpoint.services.unit('npt@mqtt.service').activeState = 'activating';

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.daemonStatus['state'], 'failing');
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
    });

    test('a unit first seen after a look that could not read it counts from '
        'there', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records.fetch = ConfigText(version4());
      endpoint.services.unit(sshnpdUnit)
        ..activeState = 'active'
        ..restarts = 7;
      endpoint.services.unreadable.add(sshnpdUnit);
      await endpoint.apply();
      expect(endpoint.daemonStatus['restarts'], 0);
      expect(jsonDecode(endpoint.state.files[restartsFile]!)[sshnpdUnit],
          {'restarts': null, 'total': 0});
      endpoint.services.unreadable.clear();

      await endpoint.apply();

      expect(endpoint.daemonStatus, {'state': 'running', 'restarts': 0});

      endpoint.services.unit(sshnpdUnit).restarts = 8;
      await endpoint.apply();

      expect(endpoint.daemonStatus, {'state': 'failing', 'restarts': 1});
    });

    test('a status is kept with the UTC time its write was accepted', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records.fetch = ConfigText(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 1;
      endpoint.clock.time = DateTime(2026, 12, 9, 12);
      late DateTime answered;
      endpoint.records.beforeWriteAnswers = () async {
        endpoint.clock.time =
            endpoint.clock.time.add(const Duration(seconds: 20));
        answered = endpoint.clock.time;
      };

      await endpoint.apply();

      final Object? kept = (jsonDecode(endpoint.state.files[acceptedFile]!)
          as Map)['acceptedAt'];
      expect(kept, answered.toUtc().toIso8601String());
      expect(kept, endsWith('Z'));
    });

    test('a restart is kept with the UTC time it was seen', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 1;
      endpoint.clock.time = DateTime(2026, 12, 9, 13);

      await endpoint.apply();

      final Object? kept = ((jsonDecode(endpoint.state.files[restartsFile]!)
          as Map)['npt@mqtt.service'] as Map)['lastRestartAt'];
      expect(kept, DateTime(2026, 12, 9, 13).toUtc().toIso8601String());
      expect(kept, endsWith('Z'));
    });

    test('a unit new to the restarts file that cannot be read has no count yet',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(configText(version: 3));
      endpoint.records.fetch = ConfigText(version4());
      endpoint.services.unit('npt@mqtt.service')
        ..activeState = 'active'
        ..restarts = 7;
      endpoint.services.unreadable.add('npt@mqtt.service');
      await endpoint.apply();
      endpoint.services.unreadable.clear();

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt')['restarts'], 0);
      expect(endpoint.tunnelStatus('mqtt')['state'], 'running');
    });

    test('a unit systemd cannot report on adds nothing to its total', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 4;
      await endpoint.apply();
      endpoint.services.unreadable.add('npt@mqtt.service');
      await endpoint.apply();
      expect(endpoint.tunnelStatus('mqtt')['restarts'], 4);
      endpoint.services.unreadable.clear();

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt')['restarts'], 4);
    });

    test('a total stops at $maxRestarts', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.state.files[restartsFile] =
          '{"npt@mqtt.service":{"restarts":0,"total":${maxRestarts - 1}}}';
      endpoint.services.unit('npt@mqtt.service').restarts = 5;

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt')['restarts'], maxRestarts);
    });

    test(
        'a restart seen more than ten minutes after the clock\'s time is not '
        'recent', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 1;
      await endpoint.apply();
      endpoint.clock.time =
          endpoint.clock.time.subtract(const Duration(days: 1));

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt')['state'], 'running');
    });

    test('a unit switched off within ten minutes of a restart is off at once',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 1;
      await endpoint.apply();
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt'),
          {'name': 'mqtt', 'state': 'off', 'restarts': 1});
    });

    test('a run that starts or restarts several units waits 5 seconds once',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(configText(
        version: 4,
        tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
      ));
      expect(endpoint.clock.sleeps, [settleTime]);
      endpoint.clock.sleeps.clear();
      endpoint.services.unit('npt@database.service').activeState = 'inactive';
      endpoint.records.fetch = ConfigText(configText(
        version: 9,
        tunnels: [
          tunnel('mqtt', localPort: 12000),
          tunnel('database', localPort: 15432),
        ],
      ));

      await endpoint.apply();

      expect(endpoint.services.actions, contains('restart npt@mqtt.service'));
      expect(endpoint.clock.sleeps, [settleTime]);
    });

    test('a run that starts nothing does not wait', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.clock.sleeps.clear();

      await endpoint.apply();
      expect(endpoint.clock.sleeps, isEmpty, reason: 'nothing changed');

      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );
      await endpoint.apply();
      expect(endpoint.clock.sleeps, isEmpty, reason: 'a stop');

      endpoint.services.failing.add('npt@mqtt.service');
      endpoint.records.fetch = ConfigText(version4());
      await endpoint.apply();
      expect(endpoint.clock.sleeps, isEmpty, reason: 'a refused start');
    });

    test('when a restarts.json entry carries keys besides restarts, then its'
        ' count is still read',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.state.files[restartsFile] =
          '{"sshnpd.service":{"restarts":0,"lastExit":null},'
          '"npt@mqtt.service":{"restarts":9,'
          '"lastExit":{"how":"killed","status":9}}}';
      endpoint.services.unit('npt@mqtt.service').restarts = 9;

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt'), {
        'name': 'mqtt',
        'state': 'running',
        'restarts': 0,
      });
    });

    test('a status the atServer does not take leaves the run working',
        () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records
        ..fetch = ConfigText(version4())
        ..failWrite = true;

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(endpoint.state.files[statusFile], isNotNull);
    });

    test(
        'keeps the exact text of a status as accepted, only once the atServer '
        'has accepted it', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records.fetch = ConfigText(version4());
      final List<bool> keptAtWrite = [];
      endpoint.records.onWrite =
          () => keptAtWrite.add(endpoint.state.files.containsKey(acceptedFile));

      await endpoint.apply();

      expect(keptAtWrite, [false]);
      expect(
        decodeAcceptedStatus(endpoint.state.files[acceptedFile], endpoint1)
            ?.status,
        endpoint.records.written.single,
      );
    });

    test(
        'a status the atServer does not take leaves none accepted, and the '
        'next run shares it', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 1;
      endpoint.records.failWrite = true;

      await endpoint.apply();

      expect(endpoint.state.files, isNot(contains(acceptedFile)));

      endpoint.records.failWrite = false;
      await endpoint.apply();

      expect(endpoint.records.written, hasLength(2));
      expect(
        decodeAcceptedStatus(endpoint.state.files[acceptedFile], endpoint1)
            ?.status,
        endpoint.records.written.last,
      );
    });

    test(
        'a status stored with no answer leaves none accepted, so a return to '
        'the earlier status is shared', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.records
        ..fetch = const RecordReadFailed('network is down')
        ..loseAnswer = true;

      await endpoint.apply();

      expect(endpoint.records.written, hasLength(2));
      expect(endpoint.state.files, isNot(contains(acceptedFile)));

      endpoint.records
        ..fetch = ConfigText(version4())
        ..loseAnswer = false;
      await endpoint.apply();

      expect(endpoint.records.written, hasLength(3));
      expect(
        sameStatusButForTime(
            endpoint.records.written.last, endpoint.records.written.first),
        isTrue,
      );
      expect(
        decodeAcceptedStatus(endpoint.state.files[acceptedFile], endpoint1)
            ?.status,
        endpoint.records.written.last,
      );
    });

    test(
        'a run cut as it writes a changed status leaves none accepted, so the '
        'next run shares its status', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      final List<bool> keptAtWrite = [];
      endpoint.records
        ..fetch = const RecordReadFailed('network is down')
        ..onWrite = () {
          keptAtWrite.add(endpoint.state.files.containsKey(acceptedFile));
          throw StateError('the run is cut');
        };

      await expectLater(endpoint.reconciler().apply(), throwsStateError);

      expect(keptAtWrite, [false]);
      expect(endpoint.state.files, isNot(contains(acceptedFile)));

      endpoint.records
        ..fetch = ConfigText(version4())
        ..onWrite = null;
      await endpoint.apply();

      expect(endpoint.records.written, hasLength(2));
    });

    for (final (String moment, Duration age, bool shared) in [
      ('just under four hours ago', const Duration(seconds: 14399), false),
      ('four hours ago', const Duration(hours: 4), true),
      ('after the time the clock gives', const Duration(seconds: -1), true),
    ]) {
      test(
          'given a status accepted $moment, then an unchanged run '
          '${shared ? 'shares it again' : 'shares nothing'}', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint.running(version4());
        final String accepted = endpoint.state.files[acceptedFile]!;
        endpoint.clock.time =
            decodeAcceptedStatus(accepted, endpoint1)!.acceptedAt.add(age);
        final DateTime now = endpoint.clock.now();

        await endpoint.apply();

        expect(endpoint.records.written, hasLength(shared ? 2 : 1));
        expect(
          decodeAcceptedStatus(endpoint.state.files[acceptedFile], endpoint1),
          (
            status: endpoint.records.written.last,
            id: idOf(endpoint.records.written.last),
            acceptedAt: shared ? now : now.subtract(age),
          ),
        );
      });
    }

    test(
        'a refresh the atServer does not take leaves none accepted, and the '
        'next run shares it', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.clock.time = endpoint.clock.time.add(statusRefresh);
      endpoint.records.failWrite = true;

      await endpoint.apply();

      expect(endpoint.state.files, isNot(contains(acceptedFile)));

      endpoint.records.failWrite = false;
      await endpoint.apply();

      expect(endpoint.records.written, hasLength(2));
      expect(endpoint.state.files, contains(acceptedFile));
    });

    for (final (String what, String Function(Map<String, Object?>) text) in [
      ('is not JSON', (kept) => 'not json'),
      ('is not an object', (kept) => '[]'),
      ('holds no status', (kept) => jsonEncode(kept..remove('status'))),
      ('holds no time', (kept) => jsonEncode(kept..remove('acceptedAt'))),
      (
        'holds a time that cannot be read',
        (kept) => jsonEncode(kept..['acceptedAt'] = 'yesterday'),
      ),
      (
        'holds a status that is not JSON',
        (kept) => jsonEncode(kept..['status'] = 'not json'),
      ),
      ('is for another Atsign', (kept) => jsonEncode(kept..['atsign'] = '@e2')),
      ('is for another device', (kept) => jsonEncode(kept..['device'] = 'e2')),
      (
        'is for another config Atsign',
        (kept) => jsonEncode(kept..['configAtsign'] = '@vault2'),
      ),
    ]) {
      test(
          'given an accepted file that $what, then an unchanged run shares its '
          'status and replaces the file', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint.running(version4());
        final String accepted = endpoint.state.files[acceptedFile]!;
        endpoint.state.files[acceptedFile] =
            text(jsonDecode(accepted) as Map<String, Object?>);

        await endpoint.apply();

        expect(endpoint.records.written, hasLength(2));
        expect(
          decodeAcceptedStatus(endpoint.state.files[acceptedFile], endpoint1)
              ?.status,
          endpoint.records.written.last,
        );
      });
    }

    test(
        'an accepted file that is not text counts as none, and the run '
        'replaces it', () async {
      final DiskEndpoint disk = DiskEndpoint();
      disk.records.fetch = ConfigText(version4());
      final File accepted = File(path.join(disk.state, acceptedFile))
        ..writeAsBytesSync([0xff]);

      expect(await runServices(['apply'], disk.host()), 0,
          reason: '${disk.err}');

      expect(disk.records.written, hasLength(1));
      expect(
        decodeAcceptedStatus(accepted.readAsStringSync(), endpoint1)?.status,
        disk.records.written.single,
      );
      expect(accepted.statSync().mode & 0x1ff, 0x180);
    }, testOn: '!windows');

    test('a settings file it cannot read stops the run, changing nothing',
        () async {
      final Endpoint endpoint = Endpoint()
        ..settings = () => throw const SettingsException('no device');
      endpoint.records.fetch = ConfigText(version4());

      final String? error = await endpoint.apply();

      expect(error, 'no device; nothing was started or stopped');
      expect(endpoint.events, isEmpty);
      expect(endpoint.state.held, isFalse);
    });
  });

  group('readDaemonSettings', () {
    const String vault = 'services:\n  config-atsign: "@vault"\n';

    String write(String yaml, {String services = vault}) {
      final File file = File(path.join(scratch.path, 'sshnpd.yaml'))
        ..writeAsStringSync('$yaml$services');
      return file.path;
    }

    test('reads the Atsign, device, keys, passphrase and atDirectory', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: endpoint_1\n  keys: /k/e.atKeys\n'
        '  passphrase: "p w"\n  root: vip.ve.atsign.zone:64\n'
        'device:\n  name: Endpoint_1\n',
      ));

      expect(s.atsign, '@endpoint_1');
      expect(s.device, 'endpoint_1');
      expect(s.keysFile, '/k/e.atKeys');
      expect(s.passPhrase, 'p w');
      expect(s.rootServer, 'vip.ve.atsign.zone:64');
    });

    test('reads the config Atsign under services, in canonical form', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n'
        'access:\n  policy: "@policy"\n',
        services: 'services:\n  config-atsign: Vault\n',
      ));

      expect(s.configAtsign, '@vault');
    });

    test('reads the config Atsign from where configAtsignSetting points', () {
      final List<String> parts = configAtsignSetting.split('/');
      expect(parts, hasLength(3));
      expect(parts.first, isEmpty);
      final String file = write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n',
        services: '${parts[1]}:\n  ${parts[2]}: "@vault"\n',
      );

      expect(readDaemonSettings(file).configAtsign, '@vault');
    });

    test('refuses a file that names no config Atsign', () {
      for (final String services in [
        '',
        'services:\n  config-atsign:\n',
        'services: foo\n',
        'services: [a]\n',
      ]) {
        final String file = write(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: endpoint_1\n'
          'access:\n  policy: "@vault"\n',
          services: services,
        );
        expect(
          () => readDaemonSettings(file),
          throwsA(isA<SettingsException>().having(
              (e) => e.message,
              'message',
              '$file: the settings file names no config Atsign at '
                  '/services/config-atsign')),
          reason: 'the policy Atsign is not the config Atsign: "$services"',
        );
      }
    });

    test('refuses a config Atsign that is not a valid Atsign', () {
      for (final String value in ['"@"', '[vault, hub]', '12']) {
        expect(
          () => readDaemonSettings(write(
            'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
            'device:\n  name: endpoint_1\n',
            services: 'services:\n  config-atsign: $value\n',
          )),
          throwsA(isA<SettingsException>().having((e) => e.message, 'message',
              contains('/services/config-atsign is not a valid Atsign'))),
          reason: value,
        );
      }
    });

    test('says to quote a config Atsign that is a number or a bool', () {
      for (final (String value, String hint) in [
        ('007', ' (quote it)'),
        ('true', ' (quote it)'),
        ('[vault, hub]', ''),
      ]) {
        final String file = write(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: endpoint_1\n',
          services: 'services:\n  config-atsign: $value\n',
        );
        expect(
          () => readDaemonSettings(file),
          throwsA(isA<SettingsException>().having(
              (e) => e.message,
              'message',
              '$file: /services/config-atsign is not a valid Atsign$hint')),
          reason: value,
        );
      }
    });

    test('reads whether a run stays, which it does by default', () {
      for (final (String line, bool stay) in [
        ('', true),
        ('  stay:\n', true),
        ('  stay: false\n', false),
        ('  stay: true\n', true),
      ]) {
        final String file = write(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: endpoint_1\n',
          services: '$vault$line',
        );
        expect(readDaemonSettings(file).stay, stay, reason: '"$line"');
      }
    });

    test('reads whether a run stays from where staySetting points', () {
      final [String root, String section, String name] =
          staySetting.split('/');
      expect(root, isEmpty);
      final String file = write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n',
        services: '$section:\n  config-atsign: "@vault"\n  $name: false\n',
      );

      expect(readDaemonSettings(file).stay, isFalse);
    });

    test('refuses a stay that is neither true nor false', () {
      for (final String value in ['"true"', 'yes', '1', '[true]', '10m']) {
        final String file = write(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: endpoint_1\n',
          services: '$vault  stay: $value\n',
        );
        expect(
          () => readDaemonSettings(file),
          throwsA(isA<SettingsException>().having((e) => e.message, 'message',
              '$file: /services/stay must be true or false')),
          reason: value,
        );
      }
    });

    test('names the line and column where the file is not valid YAML', () {
      for (final (String lines, String says) in [
        ('  root: @example\n', 'line 4, column 9'),
        ('  root: %example\n', 'line 4, column 9'),
        (' root: example\n', 'line 4, column 2'),
        ('  root: example\n  root: example\n', 'line 5, column 3'),
        ('  root: !!example text\n', 'line 4, column 9'),
      ]) {
        final String file = write(
          'atsign:\n  atsign: endpoint_1\n  keys: /k/e.atKeys\n$lines'
          'device:\n  name: endpoint_1\n',
        );
        expect(
          () => readDaemonSettings(file),
          throwsA(isA<SettingsException>().having((e) => e.message, 'message',
              '$file is not valid YAML at $says')),
          reason: lines,
        );
      }
    });

    test('prints nothing for a line the YAML parser warns about', () {
      final String file = write(
        '%example text\n---\n'
        'atsign:\n  atsign: endpoint_1\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n',
      );
      List<String> printedBy(void Function() body) {
        final List<String> printed = [];
        runZoned(body,
            zoneSpecification: ZoneSpecification(
                print: (self, parent, zone, line) => printed.add(line)));
        return printed;
      }

      expect(
        printedBy(() => loadYaml(File(file).readAsStringSync())),
        [contains('%example text')],
        reason: 'the control: the parser prints the line',
      );

      expect(
        printedBy(() => expect(readDaemonSettings(file).device, 'endpoint_1')),
        isEmpty,
      );
    });

    test('names the key of each setting whose value is not of its kind', () {
      const String badRoot =
          '/atsign/root must be a host, host:port or proxy:host:port';
      for (final (String settings, List<String> says) in [
        ('  root: 12\n', [badRoot]),
        ('  root: [example]\n', [badRoot]),
        (
          'ssh:\n  sshd-port: 70000\n',
          ['/ssh/sshd-port must be a whole number from 1 to 65535'],
        ),
        (
          'ssh:\n  sshd-port: example\n  algorithm: example\n',
          [
            '/ssh/sshd-port must be a whole number from 1 to 65535',
            '/ssh/algorithm must be one of ed25519|rsa',
          ],
        ),
        (
          'runtime:\n  kems: example\n',
          [
            '/runtime/kems must be one comma-separated text holding '
                'ml-kem-1024 and, optionally, x-wing (or xwing)'
          ],
        ),
      ]) {
        final String file = write(
          'device:\n  name: endpoint_1\n'
          'atsign:\n  atsign: endpoint_1\n  keys: /k/e.atKeys\n$settings',
        );
        expect(
          () => readDaemonSettings(file),
          throwsA(isA<SettingsException>().having((e) => e.message, 'message',
              '$file: ${says.join('; ')}')),
          reason: settings,
        );
      }
    });

    Future<String> sshnpdSays(String file) async {
      try {
        await SshnpdParams.fromArgs(['--config', file]);
      } on SshnpdConfigurationError catch (e) {
        return '${e.message}';
      }
      fail('sshnpd takes $file');
    }

    test('Scenario: sshnpd and atsc services say the same', () async {
      const String rootAllows =
          ': /atsign/root must be a host, host:port or proxy:host:port';
      const String kemsAllows =
          ': /runtime/kems must be one comma-separated text holding'
          ' ml-kem-1024 and, optionally, x-wing (or xwing)';
      const String daemon = 'atsign:\n  atsign: endpoint_1\n';
      const String managed = "access:\n  managers: ['@manager']\n";
      const String named = 'device:\n  name: endpoint_1\n';

      for (final (String settings, String says) in [
        (
          '$daemon  passphrase: @DUMMY-MARKER\n',
          ' is not valid YAML at line 3, column 15',
        ),
        (
          '$daemon  passphrase: 1234567890\n$managed$named',
          ': /atsign/passphrase must be text in quotes',
        ),
        (
          '$daemon  passphrase: true\n$managed$named',
          ': /atsign/passphrase must be text in quotes',
        ),
        (
          '$daemon  passphrase: [DUMMY-MARKER]\n${managed}device:\n'
              '  name: [DUMMY-MARKER]\n',
          ': /atsign/passphrase must be text in quotes; '
              '/device/name must be text in quotes',
        ),
        (
          '${daemon}ssh:\n  sshd-port: DUMMY-MARKER\n$managed$named',
          ': /ssh/sshd-port must be a whole number from 1 to 65535',
        ),
        (
          "${daemon}access:\n  managers: ['DUMMY-MARKER', 12]\n$named",
          ': /access/managers must be a list of text, or comma-separated text',
        ),
        (
          "${daemon}access:\n  managers:\n    DUMMY-MARKER: '@manager'\n$named",
          ': /access/managers must be a list of text, or comma-separated text',
        ),
        (
          'atsign:\n  atsign:\n$managed$named',
          ': /atsign/atsign must be set',
        ),
        (
          "atsign:\n  atsign: 'an example'\n$managed$named",
          ': /atsign/atsign: invalid @sign: Cannot Contain whitespace'
              ' characters',
        ),
        (
          '$daemon${managed}device:\n  name: not/valid\n',
          ': /device/name: $invalidDeviceNameMsg',
        ),
        (
          '$daemon$managed${named}runtime:\n  kems: example\n',
          kemsAllows,
        ),
        (
          '$daemon$managed${named}runtime:\n  kems: x-wing\n',
          kemsAllows,
        ),
        (
          "${daemon}access:\n  managers: ['an example']\n$named",
          ': /access/managers: entry 1: invalid @sign: Cannot Contain'
              ' whitespace characters',
        ),
        (
          "${daemon}access:\n  policy: 'an example'\n$named",
          ': /access/policy: invalid @sign: Cannot Contain whitespace'
              ' characters',
        ),
        (
          "$daemon$managed  permitopen: ['http://example:80']\n$named",
          ': /access/permitopen must be host:port or unix:<path> entries,'
              ' <path> being the exact absolute path of a socket',
        ),
        (
          '$daemon$managed${named}ssh:\n  publickey-permissions: ["a\\nb"]\n',
          ': /ssh/publickey-permissions: $invalidSshKeyPermissionsMsg',
        ),
        (
          '$daemon  root: localhost:notaport\n$managed$named'
              'runtime:\n  kems: example\n',
          rootAllows,
        ),
        (
          '${daemon}device:\n  name: not/valid\n',
          ': /device/name: $invalidDeviceNameMsg',
        ),
      ]) {
        final String file = write(settings);

        expect(await sshnpdSays(file), '$file$says');
        expect(
          () => readDaemonSettings(file),
          throwsA(isA<SettingsException>()
              .having((e) => e.message, 'message', '$file$says')),
          reason: settings,
        );
      }
    });

    test(
        'Scenario Outline: Text in quotes runs past the end of its line: '
        '/atsign/keys, read by atsc services', () {
      const String marker = 'DUMMY-MARKER';
      final String file = write(
        "atsign:\n  atsign: '@endpoint_1'\n  keys: \"/k/e.atKeys\n"
        "  passphrase: $marker\"\n"
        'device:\n  name: endpoint_1\n',
      );
      expect(
        (loadYaml(File(file).readAsStringSync()) as Map)['atsign']['keys'],
        contains(marker),
        reason: 'the control: the keys path holds the next line',
      );

      expect(
        () => readDaemonSettings(file),
        throwsA(isA<SettingsException>().having(
            (e) => e.message,
            'message',
            '$file: text in quotes must end on the line it starts on'
                ' (line 3)')),
      );
    });

    test(
        'says what sshnpd says of each setting whose value is of no kind it '
        'takes', () async {
      for (final SshnpdOption o in SshnpdOption.values) {
        final String? key = o.option.configKey;
        if (key == null) continue;
        final [_, String section, String name] = key.split('/');
        final Map<String, Map<String, Object>> settings = {
          'atsign': {'atsign': '@endpoint_1'},
          'access': {
            'managers': ['@manager']
          },
          'device': {'name': 'endpoint_1'},
        };
        (settings[section] ??= {})[name] = {'DUMMY-MARKER': 1};
        final String file = write(jsonEncode(settings), services: '');

        final String says = await sshnpdSays(file);

        expect(says, startsWith('$file: $key must be '));
        expect(says, isNot(contains('DUMMY-MARKER')));
        expect(
          () => readDaemonSettings(file),
          throwsA(isA<SettingsException>()
              .having((e) => e.message, 'message', says)),
          reason: key,
        );
      }
    });

    test('refuses the endpoint\'s own Atsign as its config Atsign', () {
      for (final String value in ['"@endpoint_1"', 'Endpoint_1']) {
        expect(
          () => readDaemonSettings(write(
            'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
            'device:\n  name: endpoint_1\n',
            services: 'services:\n  config-atsign: $value\n',
          )),
          throwsA(isA<SettingsException>().having((e) => e.message, 'message',
              contains('the config Atsign must be another Atsign than the '
                  'endpoint\'s own'))),
          reason: value,
        );
      }
    });

    test(
        'Scenario: atsc services takes a file that names nobody to serve', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n',
      ));

      expect(s.atsign, '@endpoint_1');
    });

    test('takes the root server without the spaces around it', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        '  root: " my.root.example "\n'
        'device:\n  name: endpoint_1\n',
      ));

      expect(s.rootServer, 'my.root.example');
    });

    test('defaults the atDirectory and leaves out an empty passphrase', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        '  passphrase:\ndevice:\n  name: endpoint_1\n',
      ));

      expect(s.rootServer, 'root.atsign.org');
      expect(s.passPhrase, isNull);
    });

    test('takes the KEMs and legacy encryption the daemon runs with', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n'
        'runtime:\n  kems: x-wing,ml-kem-1024\n'
        '  allow-legacy-encryption: true\n',
      ));

      expect(s.kems, ['x-wing', 'ml-kem-1024']);
      expect(s.allowLegacyEncryption, isTrue);
    });

    test('defaults to the daemon\'s KEMs and legacy encryption allowed', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n',
      ));

      expect(s.kems, ['ml-kem-1024', 'x-wing']);
      expect(s.allowLegacyEncryption, isTrue);
      expect(
        nptArgs(_tunnel(), s).last,
        '--allow-legacy-encryption',
        reason: 'every tunnel of a file that says nothing allows legacy',
      );
    });

    test('takes allow-legacy-encryption: false as strict', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n'
        'runtime:\n  allow-legacy-encryption: false\n',
      ));

      expect(s.allowLegacyEncryption, isFalse);
      expect(nptArgs(_tunnel(), s).last, '--no-allow-legacy-encryption');
    });

    test('refuses KEMs the daemon would refuse', () {
      expect(
        () => readDaemonSettings(write(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: endpoint_1\nruntime:\n  kems: x-wing\n',
        )),
        throwsA(isA<SettingsException>()
            .having((e) => e.message, 'message', contains('ml-kem-1024'))),
      );
    });

    test('refuses a root server sshnpd would refuse, in sshnpd\'s words', () {
      final String path = write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        '  root: localhost:notaport\ndevice:\n  name: endpoint_1\n',
      );
      expect(
        () => readDaemonSettings(path),
        throwsA(isA<SettingsException>().having(
            (e) => e.message,
            'message',
            '$path: /atsign/root must be a host, host:port or'
                ' proxy:host:port')),
      );
    });

    test('refuses a file that names no device', () {
      expect(
        () => readDaemonSettings(write(
          'atsign:\n  atsign: "@endpoint_1"\ndevice:\n  name:\n',
        )),
        throwsA(isA<SettingsException>()
            .having((e) => e.message, 'message', contains('/device/name'))),
      );
    });

    test('refuses a device name sshnpd would refuse', () {
      expect(
        () => readDaemonSettings(write(
          'atsign:\n  atsign: "@endpoint_1"\ndevice:\n  name: "-endpoint"\n',
        )),
        throwsA(isA<SettingsException>()),
      );
    });

    test(
        'refuses a one-character device name as invalid, and reads a '
        'two-character one', () {
      for (final String name in ['a', 'ab']) {
        final String file = write(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: $name\n',
        );
        if (name == 'ab') {
          expect(readDaemonSettings(file).device, 'ab');
        } else {
          expect(
            () => readDaemonSettings(file),
            throwsA(isA<SettingsException>()
                .having((e) => e.message, 'message', contains('Device name'))),
            reason: name,
          );
        }
      }
    });

    test('names the keys file sshnpd would use when the file names none', () {
      final String home = Platform.environment['HOME']!;

      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\ndevice:\n  name: endpoint_1\n',
      ));

      expect(s.keysFile, startsWith(home));
      expect(s.keysFile, contains('endpoint_1'));
    });

    test(
        'with no home directory, refuses a file that names no keys file and '
        'reads one that names it', () async {
      Future<String> readWithoutHome(String yaml) async {
        final ProcessResult r = await Process.run(
          Platform.resolvedExecutable,
          [path.join('test', 'services_settings_without_home.dart'), write(yaml)],
          environment: {
            'PUB_CACHE': Platform.environment['PUB_CACHE'] ??
                path.join(Platform.environment['HOME']!, '.pub-cache'),
          },
          includeParentEnvironment: false,
        );
        return '${r.stdout}'.trim();
      }

      expect(
        await readWithoutHome(
          'atsign:\n  atsign: "@endpoint_1"\ndevice:\n  name: endpoint_1\n',
        ),
        allOf(startsWith('SettingsException: '),
            contains('names no keys file at /atsign/keys')),
      );
      expect(
        await readWithoutHome(
          'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
          'device:\n  name: endpoint_1\n',
        ),
        'read',
      );
    });

    test('refuses a file that names no Atsign', () {
      expect(
        () => readDaemonSettings(write('device:\n  name: endpoint_1\n')),
        throwsA(isA<SettingsException>()),
      );
    });

    test('refuses a path at which there is no file, or a directory', () {
      for (final String at in [
        path.join(scratch.path, 'absent.yaml'),
        scratch.path,
      ]) {
        expect(
          () => readDaemonSettings(at),
          throwsA(isA<SettingsException>().having((e) => e.message, 'message',
              '$at does not exist or is not a file')),
        );
      }
    });

    test('refuses a file that is not UTF-8, without its content', () {
      final File file = File(path.join(scratch.path, 'sshnpd.yaml'))
        ..writeAsBytesSync([...utf8.encode('example: '), 0xff]);

      expect(
        () => readDaemonSettings(file.path),
        throwsA(isA<SettingsException>().having(
            (e) => e.message,
            'message',
            '${file.path} could not be read: '
                "Failed to decode data using encoding 'utf-8'")),
      );
    });

    test(
        'refuses a file the settings reader does not take, saying why and '
        'without its content', () {
      const String content = '{"example": text}';
      expect(() => jsonDecode(content),
          throwsA(predicate((e) => '$e'.contains(content))),
          reason: 'the control: the error quotes the file');
      for (final (String name, String says) in [
        ('sshnpd.conf', 'must end in .yaml, .yml or .json'),
        ('sshnpd.json', 'is not valid at character 13'),
      ]) {
        final File file = File(path.join(scratch.path, name))
          ..writeAsStringSync(content);

        expect(
          () => readDaemonSettings(file.path),
          throwsA(isA<SettingsException>().having((e) => e.message, 'message',
              '${file.path} $says')),
        );
      }
    });

    test('refuses a file that is gone by the time it is read', () {
      final String at = path.join(scratch.path, 'sshnpd.yaml');
      final _VanishingFile file = _VanishingFile(at, 2);

      expect(
        () => IOOverrides.runZoned(() => readDaemonSettings(at),
            createFile: (_) => file),
        throwsA(isA<SettingsException>()
            .having((e) => e.message, 'message',
                '$at could not be read (ArgumentError)')),
      );
    });
  });

  test(
      'the store asks for each record by the device, Atsign and config Atsign '
      'the settings name', () async {
    const DaemonSettings owner = DaemonSettings(
      atsign: '@owner_7',
      device: 'device_3',
      configAtsign: '@vault2',
      keysFile: '/k/owner_7.atKeys',
      passPhrase: null,
      rootServer: 'root.atsign.org',
      allowLegacyEncryption: false,
      kems: [],
      stay: false,
    );

    final StoredRecordsClient client = StoredRecordsClient();
    final AtServerRecordStore store = AtServerRecordStore(
      storagePath: '/unused',
      opener: (settings) async => client,
    );

    await store.readConfig(owner);
    expect(await store.writeStatus(owner, '{}'), isNull);

    expect(client.asked, ['@owner_7:config.device_3.fleet.atsc@vault2']);
    expect(client.putAsked, ['@vault2:status.device_3.fleet.atsc@owner_7']);
  });

  group('FileStateDir', () {
    test('replaces a file whole: a reader of the old file still reads it',
        () async {
      final FileStateDir state = FileStateDir(scratch.path);
      await state.write(appliedFile, 'old');
      final RandomAccessFile old =
          File(path.join(scratch.path, appliedFile)).openSync();
      addTearDown(old.closeSync);

      await state.write(appliedFile, 'new text');

      expect(utf8.decode(old.readSync(100)), 'old');
      expect(await state.read(appliedFile), 'new text');
      expect(
        scratch.listSync().map((f) => path.basename(f.path)),
        unorderedEquals([appliedFile, pendingDir]),
      );
      expect(
        Directory(path.join(scratch.path, pendingDir)).listSync(),
        isEmpty,
      );
    });

    int mode(FileSystemEntity entity) => entity.statSync().mode & 0x1ff;

    test('writes a file through a directory only its owner can enter',
        () async {
      final Directory pending = Directory(path.join(scratch.path, pendingDir))
        ..createSync();
      Process.runSync('chmod', ['755', pending.path]);

      final FileStateDir state = FileStateDir(scratch.path);
      expect(
        state.pendingFile(startedFile('echo')).parent.path,
        pending.path,
      );

      await state.write(startedFile('echo'), '["a"]');

      expect(mode(pending), 0x1c0);
      expect(pending.listSync(), isEmpty);
      final File written = File(path.join(scratch.path, startedFile('echo')));
      expect(written.readAsStringSync(), '["a"]');
      expect(mode(written), 0x180);
      expect(
        scratch.listSync().map((e) => path.basename(e.path)).toSet(),
        {pendingDir, startedFile('echo')},
      );
    });

    test('leaves the status file readable by anyone', () async {
      await FileStateDir(scratch.path).write(statusFile, '{}');

      expect(mode(File(path.join(scratch.path, statusFile))), 0x1a4);
    });

    test('does not list the directory it writes through as a file', () async {
      final FileStateDir state = FileStateDir(scratch.path);
      await state.write(appliedFile, '{}');

      expect(await state.names(), [appliedFile]);
    });

    test('reads null for a file it does not hold', () async {
      expect(await FileStateDir(scratch.path).read(statusFile), isNull);
    });

    test('is locked while another process holds the lock', () async {
      final FileStateDir state = FileStateDir(scratch.path);
      final Process holder = await Process.start(Platform.resolvedExecutable, [
        path.join('test', 'services_lock_holder.dart'),
        'hold',
        path.join(scratch.path, lockFile),
      ]);
      addTearDown(holder.kill);
      final Stream<String> lines =
          holder.stdout.transform(utf8.decoder).transform(const LineSplitter());
      final StreamIterator<String> said = StreamIterator(lines);
      expect(await said.moveNext(), isTrue);
      expect(said.current, 'locked');

      expect(await state.tryLock(), isFalse);

      await holder.stdin.close();
      expect(await holder.exitCode, 0);
      expect(await state.tryLock(), isTrue);
      await state.unlock();
    });
  });

  group('FileStateDir, private to its owner', () {
    test('takes the lock exclusively: no other process can share it', () async {
      final FileStateDir state = FileStateDir(scratch.path);
      Future<String> probe() async {
        final ProcessResult r = await Process.run(Platform.resolvedExecutable, [
          path.join('test', 'services_lock_holder.dart'),
          'probe',
          path.join(scratch.path, lockFile),
        ]);
        return '${r.stdout}'.trim();
      }

      expect(await state.tryLock(), isTrue);
      expect(await probe(), 'held');

      await state.unlock();
      expect(await probe(), 'free');
    });

    test(
        'makes the status readable by anyone and the other files by the '
        'owner only', () async {
      final FileStateDir state = FileStateDir(scratch.path);
      await state.tryLock();
      addTearDown(state.unlock);
      await state.write(statusFile, '{}');
      await state.write(appliedFile, '{}');
      await state.write(acceptedFile, '{}');
      await state.write(startedFile('mqtt'), '[]');

      for (final (String name, int mode) in [
        (statusFile, 0x1a4),
        (lockFile, 0x180),
        (appliedFile, 0x180),
        (acceptedFile, 0x180),
        (startedFile('mqtt'), 0x180),
      ]) {
        expect(
          File(path.join(scratch.path, name)).statSync().mode & 0x1ff,
          mode,
          reason: name,
        );
      }
    });

    test('makes the storage private to the state directory\'s owner', () async {
      expect(await prepareStateDir(scratch.path, root: false), isNull);
      expect(
        FileStat.statSync(path.join(scratch.path, storageDir)).mode & 0x1ff,
        0x1c0,
      );
      expect(
          scratch.listSync().map((e) => path.basename(e.path)), [storageDir]);
    });

    test('a missing state directory stops the run and is not created',
        () async {
      final String dir = path.join(scratch.path, 'state');

      expect(
        await prepareStateDir(dir, root: false),
        '$dir does not exist: install the noports package, or run'
        ' /usr/lib/noports/set-services-user.sh <user> as root',
      );
      expect(Directory(dir).existsSync(), isFalse);
    });

    test('root is what id -u says, and unknown when it cannot say', () {
      expect(runningAsRoot(userId: () => '0\n'), isTrue);
      expect(runningAsRoot(userId: () => '1000\n'), isFalse);
      expect(runningAsRoot(userId: () => throw ProcessException('id', [])),
          isNull);
      expect(runningAsRoot(userId: () => ''), isNull);
      expect(runningAsRoot(userId: () => 'uid=0(root)\n'), isNull);
      expect(runningAsRoot(), _root);
    });

    test('a state directory is refused when the user is unknown', () async {
      final String dir = path.join(scratch.path, 'state');
      Directory(dir).createSync();

      expect(
        await prepareStateDir(dir, root: null),
        'atsc services could not read a numeric user id from id -u, so it has'
        ' changed nothing',
      );
      expect(Directory(dir).listSync(), isEmpty);
    });

    test('root is refused before anything is touched', () async {
      final String dir = path.join(scratch.path, 'state');

      expect(
        await prepareStateDir(dir, root: true),
        'atsc services does not run as root: run it as the user sshnpd runs'
        " as (see User= in the sshnpd unit's override)",
      );
      expect(Directory(dir).existsSync(), isFalse);
    });

    test('a state directory this user cannot write stops the run', () async {
      final String dir = path.join(scratch.path, 'state');
      Directory(dir).createSync();
      Process.runSync('chmod', ['500', dir]);
      addTearDown(() => Process.runSync('chmod', ['700', dir]));

      expect(
        await prepareStateDir(dir, root: false),
        '$dir is not writable by this user: run it as the user sshnpd runs as'
        " (see User= in the sshnpd unit's override)",
      );
    }, skip: _root ? 'root can write any directory' : null);
  }, testOn: '!windows');

  group('SystemctlServiceManager', () {
    List<List<String>> calls = [];
    SystemctlServiceManager manager(
            {int exitCode = 0, String stdout = '', String stderr = ''}) =>
        SystemctlServiceManager(run: (exe, args) async {
          calls.add([exe, ...args]);
          return ProcessResult(0, exitCode, stdout, stderr);
        });

    setUp(() => calls = []);

    test('runs systemctl with an argument list for each action', () async {
      final SystemctlServiceManager m = manager();

      await m.start('npt@mqtt.service');
      await m.stop('npt@mqtt.service');
      await m.restart('npt@mqtt.service');
      await m.resetFailed('npt@mqtt.service');

      expect(calls, [
        ['systemctl', 'start', 'npt@mqtt.service'],
        ['systemctl', 'stop', 'npt@mqtt.service'],
        ['systemctl', 'restart', 'npt@mqtt.service'],
        ['systemctl', 'reset-failed', 'npt@mqtt.service'],
      ]);
    });

    test('a systemctl that exits non-zero is a failed action', () async {
      await expectLater(
        manager(exitCode: 5, stderr: 'Unit npt@x.service not found.')
            .start('npt@x.service'),
        throwsA(isA<UnitActionException>().having((e) => e.message, 'message',
            contains('exited 5: Unit npt@x.service not found.'))),
      );
    });

    test('a refused action says the user is not permitted to manage units',
        () async {
      await expectLater(
        manager(
          exitCode: 1,
          stderr: 'Failed to start sshnpd.service: Access denied as the'
              ' requested operation requires interactive authentication.',
        ).start('sshnpd.service'),
        throwsA(isA<UnitActionException>().having((e) => e.message, 'message',
            contains('not permitted to manage units'))),
      );
    });

    test(
        'an action refused for want of a polkit rule says the user is not '
        'permitted to manage units', () async {
      await expectLater(
        manager(
          exitCode: 1,
          stderr: 'Failed to start npt@mqtt.service: Interactive'
              ' authentication required.',
        ).start('npt@mqtt.service'),
        throwsA(isA<UnitActionException>().having((e) => e.message, 'message',
            contains('not permitted to manage units'))),
      );
    });

    test('a systemctl that cannot be run is a failed action', () async {
      final SystemctlServiceManager m = SystemctlServiceManager(
        run: (exe, args) async => throw const ProcessException(
            'systemctl', [], 'No such file or directory'),
      );

      await expectLater(
          m.stop('sshnpd.service'), throwsA(isA<UnitActionException>()));
    });

    test('reads the state and restart count of several units at once',
        () async {
      final Map<String, UnitState> states = await manager(
        stdout: 'NRestarts=7\nNames=npt@mqtt.service\nActiveState=activating\n'
            '\n'
            'NRestarts=0\nNames=np.service sshnpd.service\nActiveState=active\n'
            '\n'
            'Names=npt@odd.service\n',
      ).show({
        'npt@mqtt.service',
        'sshnpd.service',
        'npt@odd.service',
        'npt@missing.service',
      });

      expect(calls.single, [
        'systemctl',
        'show',
        '--property=Names,ActiveState,NRestarts',
        'npt@mqtt.service',
        'sshnpd.service',
        'npt@odd.service',
        'npt@missing.service',
      ]);
      expect(
        {
          for (final MapEntry(:key, :value) in states.entries)
            key: (value.activeState, value.restarts),
        },
        {
          'npt@mqtt.service': ('activating', 7),
          'sshnpd.service': ('active', 0),
          'npt@odd.service': ('unknown', 0),
        },
      );
    });

    test('a look that fails names no unit, however many it was for', () async {
      await expectLater(
        manager(exitCode: 1, stderr: 'Failed to connect to bus')
            .show({'npt@mqtt.service', 'sshnpd.service'}),
        throwsA(isA<UnitActionException>().having((e) => e.message, 'message',
            'systemctl show exited 1: Failed to connect to bus')),
      );
    });

    test('clearing the failed state of a unit no longer loaded is done',
        () async {
      await manager(
        exitCode: 1,
        stderr: 'Failed to reset failed state of unit npt@bad.service: Unit'
            ' npt@bad.service not loaded.',
      ).resetFailed('npt@bad.service');

      await expectLater(
        manager(exitCode: 1, stderr: 'Access denied').resetFailed('x.service'),
        throwsA(isA<UnitActionException>()),
      );
    });

    test('lists the loaded tunnel units, failed ones included', () async {
      final List<String> names = await manager(
        stdout: 'npt@mqtt.service loaded active running NoPorts tunnel mqtt\n'
            '● npt@database.service loaded failed failed NoPorts tunnel'
            ' database\n',
      ).tunnelsLoaded();

      expect(calls.single, [
        'systemctl',
        'list-units',
        '--all',
        '--plain',
        '--no-legend',
        'npt@*.service',
      ]);
      expect(names, ['mqtt', 'database']);
    });
  });

  group('AtServerRecordStore', () {
    late _MockAtClientImpl client;
    late Object? openError;

    setUpAll(() {
      registerFallbackValue(AtKey());
      registerFallbackValue(GetRequestOptions());
      registerFallbackValue(PutRequestOptions());
    });

    setUp(() {
      client = _MockAtClientImpl();
      openError = null;
    });

    AtServerRecordStore store() => AtServerRecordStore(
          storagePath: scratch.path,
          opener: (settings) async {
            if (openError != null) throw openError!;
            return client;
          },
        );

    Future<List<Duration>> timersStartedBy(
      Future<Object?> Function() body,
    ) async {
      final List<Duration> waits = [];
      await runZoned(
        () => body().then<void>((_) {}, onError: (_) {}),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            waits.add(duration);
            return parent.createTimer(zone, Duration.zero, callback);
          },
        ),
      );
      return waits;
    }

    /// Makes `client.stop()` log `stop` to [events].
    void logStops(List<String> events) =>
        when(() => client.stop()).thenAnswer((_) async {
          events.add('stop');
        });

    void get(Future<AtValue> Function() answer) => when(() => client.get(
          any(),
          getRequestOptions: any(named: 'getRequestOptions'),
        )).thenAnswer((_) => answer());

    test(
        "opens its client with the daemon's Atsign, keys, atDirectory and "
        'KEMs, and with legacy encryption off', () async {
      final Map<String, Object?> opened = {};
      final ClientOpener open = clientOpener(
        '/state/storage',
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
          opened.addAll({
            'atsign': atsign,
            'atKeysFilePath': atKeysFilePath,
            'passPhrase': passPhrase,
            'storagePath': storagePath,
            'namespace': namespace,
            'appName': appName,
            'rootDomain': rootDomain,
            'kems': postQuantum.kems,
            'allowLegacyEncryption': postQuantum.allowLegacyEncryption,
          });
          return client;
        },
      );

      expect(
        await open(const DaemonSettings(
          atsign: '@endpoint_1',
          device: 'endpoint_1',
          configAtsign: '@vault',
          keysFile: '/k/e.atKeys',
          passPhrase: 'p w',
          rootServer: 'vip.ve.atsign.zone',
          allowLegacyEncryption: true,
          kems: ['x-wing', 'ml-kem-1024'],
          stay: false,
        )),
        same(client),
      );
      expect(opened, {
        'atsign': '@endpoint_1',
        'atKeysFilePath': '/k/e.atKeys',
        'passPhrase': 'p w',
        'storagePath': '/state/storage',
        'namespace': 'sshnp',
        'appName': 'atsc.services',
        'rootDomain': 'vip.ve.atsign.zone',
        'kems': ['x-wing', 'ml-kem-1024'],
        'allowLegacyEncryption': false,
      });
    });

    test(
        'Given the daemon allows legacy encryption, when the client opens, '
        'then it cannot fall back to legacy encryption', () async {
      final List<PostQuantumOptions> opened = [];
      final ClientOpener open = clientOpener(
        '/state/storage',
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
          return client;
        },
      );

      for (final bool allowed in [true, false]) {
        await open(DaemonSettings(
          atsign: '@endpoint_1',
          device: 'endpoint_1',
          configAtsign: '@vault',
          keysFile: '/k/e.atKeys',
          passPhrase: null,
          rootServer: 'vip.ve.atsign.zone',
          allowLegacyEncryption: allowed,
          kems: const ['ml-kem-1024', 'x-wing'],
          stay: false,
        ));
      }

      expect(opened, hasLength(2));
      for (final PostQuantumOptions options in opened) {
        final AtClientPreference preference = cliPreference(
          namespace: 'sshnp',
          rootDomain: 'vip.ve.atsign.zone',
          appName: 'atsc.services',
          postQuantum: options,
        );
        expect(CryptoRuntime.mayFallBackToLegacy(preference), isFalse);
        expect(preference.posture.writesPqByDefault, isTrue);
        expect(preference.keyEstablishmentAlgorithms,
            ['ml-kem-1024', 'x-wing']);
      }
    });

    test(
        'Given any daemon settings, when the client opens, then it seeds '
        "namespace keys with the daemon's KEMs, as the daemon does, and "
        'differs from the daemon only in refusing legacy encryption',
        () async {
      final List<PostQuantumOptions> opened = [];
      final ClientOpener open = clientOpener(
        '/state/storage',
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
          return client;
        },
      );

      for (final (bool legacy, List<String> kems) in [
        (true, const ['ml-kem-1024', 'x-wing']),
        (false, const ['x-wing', 'ml-kem-1024']),
        (true, const ['ml-kem-1024']),
      ]) {
        final DaemonSettings settings = DaemonSettings(
          atsign: '@endpoint_1',
          device: 'endpoint_1',
          configAtsign: '@vault',
          keysFile: '/k/e.atKeys',
          passPhrase: null,
          rootServer: 'vip.ve.atsign.zone',
          allowLegacyEncryption: legacy,
          kems: kems,
          stay: false,
        );
        opened.clear();

        await open(settings);

        final AtClientPreference services = cliPreference(
          namespace: 'sshnp',
          rootDomain: 'vip.ve.atsign.zone',
          appName: 'atsc.services',
          postQuantum: opened.single,
        );
        final AtClientPreference daemon = cliPreference(
          namespace: 'sshnp',
          rootDomain: 'vip.ve.atsign.zone',
          appName: 'sshnpd',
          postQuantum:
              PostQuantumOptions(allowLegacyEncryption: legacy, kems: kems),
        );
        expect(services.seedNamespaceKeys, isTrue,
            reason: 'the status content key is filed under the device\'s '
                'own namespace only by a client that seeds');
        expect(services.seedNamespaceKeys, daemon.seedNamespaceKeys,
            reason: '$kems');
        expect(services.keyEstablishmentAlgorithms,
            daemon.keyEstablishmentAlgorithms,
            reason: '$kems');
        expect(services.sealsToKeyAlgorithms, daemon.sealsToKeyAlgorithms,
            reason: '$kems');
        expect(services.posture.writesPqByDefault,
            daemon.posture.writesPqByDefault);
        expect(CryptoRuntime.mayFallBackToLegacy(services), isFalse,
            reason: 'legacy: $legacy');
      }
    });

    test('reads the configuration record remotely', () async {
      get(() async => AtValue()..value = '{"x":1}');

      final ConfigFetch fetch = await store().readConfig(endpoint1);

      expect(fetch, isA<ConfigText>().having((f) => f.text, 'text', '{"x":1}'));
      final List<Object?> captured = verify(() => client.get(
            captureAny(),
            getRequestOptions: captureAny(named: 'getRequestOptions'),
          )).captured;
      expect(captured[0].toString(),
          '@endpoint_1:config.endpoint_1.fleet.atsc@vault');
      final GetRequestOptions options = captured[1] as GetRequestOptions;
      expect(options.useRemoteAtServer, isTrue);
      expect(options.bypassCache, isFalse,
          reason: "the atServer's copy is used, for the config Atsign's ttr");
    });

    test("a fresh read asks for no copy of the endpoint's atServer", () async {
      get(() async => AtValue()..value = '{"x":1}');

      await store().readConfig(endpoint1, fresh: true);

      final GetRequestOptions options = verify(() => client.get(
            any(),
            getRequestOptions: captureAny(named: 'getRequestOptions'),
          )).captured.single as GetRequestOptions;
      expect(options.bypassCache, isTrue);
      expect(options.useRemoteAtServer, isTrue);
    });

    test('a record with no value is no configuration', () async {
      get(() async => AtValue());

      expect(await store().readConfig(endpoint1),
          isA<NoConfigRecord>());
    });

    test('a record whose value is not text is a read that failed', () async {
      get(() async => AtValue()..value = [0x7b, 0x7d]);

      expect(
        await store().readConfig(endpoint1),
        isA<RecordReadFailed>()
            .having((f) => f.missingKey, 'missingKey', isFalse)
            .having((f) => f.reason, 'reason', "the record's value is not text"),
      );
    });

    test('a record that does not exist is no configuration', () async {
      get(() async => throw AtKeyNotFoundException('no such key'));

      expect(await store().readConfig(endpoint1),
          isA<NoConfigRecord>());
    });

    test('a client that does not open, or a read that fails, is a read that '
        'failed, with the error as given', () async {
      for (final Object error in [
        SecondaryServerConnectivityException('offline'),
        SecondaryNotFoundException('not in the atDirectory'),
        UnAuthenticatedException('the atServer refused it'),
      ]) {
        openError = error;

        expect(
          await store().readConfig(endpoint1),
          isA<RecordReadFailed>()
              .having((f) => f.missingKey, 'missingKey', isFalse)
              .having((f) => f.reason, 'reason', '$error'),
        );
      }

      openError = null;
      for (final Object error in [
        ...failuresAsThrown(),
        AtDecryptionException('cannot decrypt'),
        TimeoutException('inside the client', const Duration(seconds: 1)),
      ]) {
        get(() async => throw error);

        expect(
          await store().readConfig(endpoint1),
          isA<RecordReadFailed>()
              .having((f) => f.missingKey, 'missingKey', isFalse)
              .having((f) => f.reason, 'reason', '$error'),
        );
      }
    });

    test('waits defaultRecordTimeout to open, to read and to write', () async {
      final AtServerRecordStore neverOpens = AtServerRecordStore(
        storagePath: scratch.path,
        opener: (settings) => Completer<AtClient>().future,
      );
      expect(
        await timersStartedBy(() => neverOpens.readConfig(endpoint1)),
        [defaultRecordTimeout],
        reason: 'open',
      );

      get(() => Completer<AtValue>().future);
      expect(
        await timersStartedBy(() => store().readConfig(endpoint1)),
        [defaultRecordTimeout],
        reason: 'read',
      );

      when(() => client.put(
            any(),
            any(),
            putRequestOptions: any(named: 'putRequestOptions'),
          )).thenAnswer((_) => Completer<bool>().future);
      expect(
        await timersStartedBy(
            () => store().writeStatus(endpoint1, '{}')),
        [defaultRecordTimeout],
        reason: 'write',
      );
    });

    test(
        'an open, a read or a status that gets no answer within the bound '
        'fails, saying the bound', () async {
      const String said =
          'TimeoutException: no answer came within 30 seconds';
      final Matcher readFailed = isA<RecordReadFailed>()
          .having((f) => f.missingKey, 'missingKey', isFalse)
          .having((f) => f.reason, 'reason', said);
      AtServerRecordStore neverOpens() => AtServerRecordStore(
            storagePath: scratch.path,
            opener: (settings) => Completer<AtClient>().future,
          );
      get(() => Completer<AtValue>().future);
      when(() => client.put(
            any(),
            any(),
            putRequestOptions: any(named: 'putRequestOptions'),
          )).thenAnswer((_) => Completer<bool>().future);

      for (final AtServerRecordStore Function() make in [neverOpens, store]) {
        expect(
          await withRecordTimeoutsElapsed(
              () => make().readConfig(endpoint1)),
          readFailed,
        );
        expect(
          await withRecordTimeoutsElapsed(
              () => make().writeStatus(endpoint1, '{}')),
          said,
        );
      }
    });

    test('close waits for the start-up of its client to complete, and only '
        'then stops it', () async {
      final List<String> events = [];
      logStops(events);
      get(() async => AtValue()..value = '{"x":1}');
      final Completer<void> startUp = Completer<void>();
      when(() => client.pqBootstrap)
          .thenReturn(FakeStartUp(() => startUp.future));
      final AtServerRecordStore opened = store();
      await opened.readConfig(endpoint1);

      final Future<void> closing = opened.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(events, isEmpty, reason: 'the start-up has not completed');
      events.add('start-up complete');
      startUp.complete();
      await closing;

      expect(events, ['start-up complete', 'stop']);
    });

    test('close waits the bound for a start-up that does not complete, then '
        'stops its client and says so', () async {
      final List<String> events = [];
      logStops(events);
      get(() async => AtValue()..value = '{"x":1}');
      final JournalHandler journal = JournalHandler();
      journalTo(journal);
      when(() => client.pqBootstrap).thenReturn(FakeStartUp.never());
      final AtServerRecordStore opened = store();
      await opened.readConfig(endpoint1);

      expect(await timersStartedBy(opened.close), [defaultStartUpWait]);

      expect(defaultStartUpWait, const Duration(seconds: 30));
      expect(events, ['stop']);
      expect(journal.messages, [contains('had not completed within 30 seconds')]);
    });

    test('close stops at once a client that has no post-quantum start-up, '
        'whether the client is not an AtClientImpl or has no bootstrap',
        () async {
      final _MockAtClient notImpl = _MockAtClient();
      when(() => notImpl.get(
            any(),
            getRequestOptions: any(named: 'getRequestOptions'),
          )).thenAnswer((_) async => AtValue()..value = '{"x":1}');
      when(() => notImpl.stop()).thenAnswer((_) async {});
      final AtServerRecordStore plain = AtServerRecordStore(
        storagePath: scratch.path,
        opener: (settings) async => notImpl,
      );
      await plain.readConfig(endpoint1);

      expect(await timersStartedBy(plain.close), isEmpty,
          reason: 'a client that is not an AtClientImpl');
      verify(() => notImpl.stop()).called(1);

      final _MockAtClientImpl impl = _MockAtClientImpl();
      when(() => impl.pqBootstrap).thenReturn(null);
      when(() => impl.get(
            any(),
            getRequestOptions: any(named: 'getRequestOptions'),
          )).thenAnswer((_) async => AtValue()..value = '{"x":1}');
      when(() => impl.stop()).thenAnswer((_) async {});
      final AtServerRecordStore bare = AtServerRecordStore(
        storagePath: scratch.path,
        opener: (settings) async => impl,
      );
      await bare.readConfig(endpoint1);

      expect(await timersStartedBy(bare.close), isEmpty,
          reason: 'an AtClientImpl with no bootstrap');
      verify(() => impl.pqBootstrap).called(1);
      verify(() => impl.stop()).called(1);
    });

    test('close after an open that failed has nothing to wait for or stop',
        () async {
      openError = UnAuthenticatedException('the atServer refused it');
      final AtServerRecordStore failed = store();
      expect(await failed.readConfig(endpoint1),
          isA<RecordReadFailed>());

      expect(await timersStartedBy(failed.close), isEmpty);

      verifyNever(() => client.pqBootstrap);
      verifyNever(() => client.stop());
    });

    test(
        'opens its client once: a client that opens after the read gave up '
        'takes the status, and is stopped', () async {
      final Completer<AtClient> open = Completer<AtClient>();
      final StoredRecordsClient late = StoredRecordsClient();
      int opens = 0;
      final AtServerRecordStore slow = AtServerRecordStore(
        storagePath: scratch.path,
        opener: (settings) {
          opens++;
          return open.future;
        },
      );
      expect(
        await withRecordTimeoutsElapsed(() => slow.readConfig(endpoint1)),
        isA<RecordReadFailed>(),
      );

      open.complete(late);
      expect(await slow.writeStatus(endpoint1, '{}'), isNull);
      await slow.close();

      expect(opens, 1);
      expect(late.putAsked, ['@vault:status.endpoint_1.fleet.atsc@endpoint_1']);
      expect(late.events, ['stop']);
    });

    test(
        'close does not wait for a client that is still opening, and an open '
        'that fails after that is no uncaught error', () async {
      final Completer<AtClient> open = Completer<AtClient>();
      final AtServerRecordStore slow = AtServerRecordStore(
        storagePath: scratch.path,
        opener: (settings) => open.future,
      );
      await withRecordTimeoutsElapsed(() async {
        await slow.readConfig(endpoint1);
        expect(await slow.writeStatus(endpoint1, '{}'),
            'TimeoutException: no answer came within 30 seconds');
      });

      expect(await timersStartedBy(slow.close), isEmpty);

      open.completeError(StateError('opened too late'));
      await pumpEventQueue();
    });

    test('close with no client opened does nothing', () async {
      await store().close();

      verifyNever(() => client.stop());
    });

    test('a record sealed with a key the enrollment does not hold is a read '
        'that failed for want of the key', () async {
      get(() async => throw NskeyPrivateUnavailableException(
            '@endpoint_1',
            'endpoint_1.fleet.atsc',
            'kid-1',
            'not conveyed',
          ));

      expect(
        await store().readConfig(endpoint1),
        isA<RecordReadFailed>()
            .having((f) => f.missingKey, 'missingKey', isTrue)
            .having((f) => f.reason, 'reason', contains('not conveyed')),
      );
    });

    group('sends the heartbeat', () {
      late FakeNotifications notifications;

      setUp(() {
        notifications = FakeNotifications();
        when(() => client.notificationService).thenReturn(notifications);
      });

      Sent heartbeat(String body) => (
            to: '@vault'.toAtsign(),
            idAndNamespace: 'heartbeat.endpoint_1.fleet.atsc',
            body: body,
            shouldEncrypt: false,
            ephemeral: true,
            expiration: const Duration(minutes: 2),
            cacheAtRecipient: false,
            recipientCacheExpiration: null,
            cryptoProviderId: null,
            sealToNamespace: null,
          );

      test(
          'to the config Atsign, unencrypted, ephemeral, expiring in two '
          'minutes, with the status id as its value', () async {
        final String id = randomStatusId();

        expect(await store().sendHeartbeat(endpoint1, id), isNull);

        expect(notifications.sent, [heartbeat(id)]);
        verifyNever(() => client.put(
              any(),
              any(),
              putRequestOptions: any(named: 'putRequestOptions'),
            ));
      });

      test('with no value when there is no status id', () async {
        expect(await store().sendHeartbeat(endpoint1, null), isNull);

        expect(notifications.sent, [heartbeat('')]);
      });

      test('never with a value that is no status id', () async {
        for (final String bad in [
          '',
          '{"schema":1}',
          randomStatusId().substring(1),
          '${randomStatusId()}0',
          '${randomStatusId()}\n',
          'A' * 32,
        ]) {
          expect(await store().sendHeartbeat(endpoint1, bad),
              'the status has no well-formed id',
              reason: bad);
        }
        expect(notifications.sent, isEmpty);
      });

      test('and answers why when the send fails', () async {
        for (final Object error in [
          ...failuresAsThrown(),
          StateError('notificationService has not yet been set'),
        ]) {
          notifications.sendFails = error;

          expect(await store().sendHeartbeat(endpoint1, null), '$error');
        }
      });

      test('and waits defaultRecordTimeout for it, saying the bound', () async {
        notifications.sendHangs = true;

        expect(
          await timersStartedBy(() => store().sendHeartbeat(endpoint1, null)),
          [defaultRecordTimeout],
          reason: 'send',
        );
        expect(
          await withRecordTimeoutsElapsed(
              () => store().sendHeartbeat(endpoint1, null)),
          'TimeoutException: no answer came within 30 seconds',
        );
      });

      test(
          'and answers why when the client did not open, without opening '
          'another', () async {
        final SecondaryServerConnectivityException offline =
            SecondaryServerConnectivityException('offline');
        int opens = 0;
        final AtServerRecordStore failed = AtServerRecordStore(
          storagePath: scratch.path,
          opener: (settings) async {
            opens++;
            throw offline;
          },
        );
        await failed.readConfig(endpoint1);

        expect(await failed.sendHeartbeat(endpoint1, null), '$offline');

        expect(opens, 1);
        expect(notifications.sent, isEmpty);
      });
    });

    group('watches the configuration record', () {
      const String key = '@endpoint_1:config.endpoint_1.fleet.atsc@vault';
      late FakeNotifications notifications;
      late int changes;

      setUp(() {
        notifications = FakeNotifications();
        changes = 0;
        when(() => client.notificationService).thenReturn(notifications);
        when(() => client.pqBootstrap).thenReturn(null);
        when(() => client.stop()).thenAnswer((_) async {});
      });

      Future<AtServerRecordStore> watching([
        DaemonSettings settings = endpoint1,
      ]) async {
        final AtServerRecordStore watched = store();
        expect(await watched.watchConfig(settings, () => changes++), isNull);
        return watched;
      }

      test('with one subscription that decrypts nothing', () async {
        await watching();

        expect(notifications.subscribed.single.shouldDecrypt, isFalse);
      });

      test('by its whole key: the regex takes no other', () async {
        await watching();
        final RegExp regex =
            RegExp(notifications.subscribed.single.regex!);

        expect(regex.hasMatch(key), isTrue);
        for (final String other in [
          'x$key',
          'cached:$key',
          '${key}2',
          '$key.other',
          '@endpoint_1:config.endpoint_12.fleet.atsc@vault',
          '@endpoint_1:config.endpoint_1.fleet.atsc@vault2',
          '@endpoint_1:config.endpoint_1xfleetxatsc@vault',
          '@endpoint_1:status.endpoint_1.fleet.atsc@vault',
          'config.endpoint_1.fleet.atsc@vault',
        ]) {
          expect(regex.hasMatch(other), isFalse, reason: other);
        }
      });

      test('with a regex in which each character of a name is itself',
          () async {
        await watching(const DaemonSettings(
          atsign: '@a+b',
          device: 'dev_ice',
          configAtsign: r'@c|v$',
          keysFile: '/k/a.atKeys',
          passPhrase: null,
          rootServer: 'root.atsign.org',
          allowLegacyEncryption: false,
          kems: [],
          stay: false,
        ));
        final RegExp regex =
            RegExp(notifications.subscribed.single.regex!);

        expect(regex.hasMatch(r'@a+b:config.dev_ice.fleet.atsc@c|v$'), isTrue);
        expect(regex.hasMatch(r'@aab:config.dev_ice.fleet.atsc@c|v$'), isFalse);
        expect(regex.hasMatch(r'v$'), isFalse);
      });

      test('and tells each write of it, in any case', () async {
        await watching();

        notifications.arrives(key);
        notifications.arrives(key.toUpperCase(), from: 'Vault');

        expect(changes, 2);
      });

      test('and tells nothing of a notification from another Atsign',
          () async {
        await watching();

        for (final String from in ['@hub', '@endpoint_1', '@vault2', '', '@']) {
          notifications.arrives(key, from: from);
        }

        expect(changes, 0);
      });

      test('and tells nothing of another record of the config Atsign',
          () async {
        await watching();

        for (final String other in [
          '@endpoint_1:config.endpoint_2.fleet.atsc@vault',
          '@endpoint_1:config2.endpoint_1.fleet.atsc@vault',
          '@endpoint_1:sub.config.endpoint_1.fleet.atsc@vault',
          'config.endpoint_1.fleet.atsc@vault',
          '$key.other',
          'x$key',
          '',
        ]) {
          notifications.arrives(other);
        }

        expect(changes, 0);
      });

      test('and logs nothing about a notification it drops', () async {
        final JournalHandler journal = JournalHandler();
        journalTo(journal);
        await watching();

        notifications
          ..arrives(key, from: '@hub')
          ..arrives('@endpoint_1:anything.at.all@hub', from: '@hub');

        expect(journal.messages, isEmpty);
      });

      test('until it is closed, which it is before the client stops',
          () async {
        final List<String> order = [];
        notifications.onCancel = () => order.add('cancel');
        when(() => client.stop()).thenAnswer((_) async {
          notifications.arrives(key);
          order.add('stop');
        });
        final AtServerRecordStore watched = await watching();

        await watched.close();
        notifications.arrives(key);
        await pumpEventQueue();

        expect(order, ['cancel', 'stop']);
        expect(changes, 0);
      });

      test('and answers why when it cannot', () async {
        notifications.subscribeFails = StoppedException('it has stopped');
        expect(await store().watchConfig(endpoint1, () => changes++),
            contains('it has stopped'));

        openError = Exception('No keys for @endpoint_1');
        expect(await store().watchConfig(endpoint1, () => changes++),
            'Exception: No keys for @endpoint_1');
      });

      test('through at_client, from the line an atServer writes', () async {
        when(() => client.getCurrentAtSign()).thenReturn('@endpoint_1');
        when(() => client.atSign).thenReturn(Atsign('@endpoint_1'));
        when(() => client.getPreferences())
            .thenReturn(AtClientPreference()..namespace = 'sshnp');
        when(() => client.put(
              any(),
              any(),
              putRequestOptions: any(named: 'putRequestOptions'),
            )).thenAnswer((_) async => true);
        final NotificationServiceImpl service =
            await NotificationServiceImpl.create(
          client,
          monitor: _FakeMonitor(),
          secondaryAddressFinder: _FakeAddressFinder(),
        ) as NotificationServiceImpl;
        when(() => client.notificationService).thenReturn(service);
        await watching();
        int sent = 0;
        Future<void> arrives(String key, String from) async {
          await service.handleNotificationReceipt('notification: ${jsonEncode({
                'id': 'id-${sent++}',
                'from': from,
                'to': '@endpoint_1',
                'key': key,
                'value': 'sealed under a key this client lacks',
                'operation': 'update',
                'epochMillis': 1000 + sent,
                'messageType': 'MessageType.key',
                'isEncrypted': true,
                'metadata': <String, Object?>{},
              })}');
          await pumpEventQueue();
        }

        await arrives('@endpoint_1:config.endpoint_1.fleet.atsc@hub', '@hub');
        await arrives('@endpoint_1:config.other.fleet.atsc@vault', '@vault');
        expect(changes, 0);

        await arrives(key, '@vault');
        expect(changes, 1);
      });
    });

    group('writes the status record', () {
      void put(Future<bool> Function() answer) => when(() => client.put(
            any(),
            any(),
            putRequestOptions: any(named: 'putRequestOptions'),
          )).thenAnswer((_) => answer());

      test(
          'remotely, shared with the config Atsign, sealed to the key the '
          'client resolves for it', () async {
        put(() async => true);

        expect(await store().writeStatus(endpoint1, '{}'), isNull);

        final List<Object?> captured = verify(() => client.put(
              captureAny(),
              '{}',
              putRequestOptions: captureAny(named: 'putRequestOptions'),
            )).captured;
        expect(captured[0].toString(),
            '@vault:status.endpoint_1.fleet.atsc@endpoint_1');
        final PutRequestOptions options = captured[1] as PutRequestOptions;
        expect(options.useRemoteAtServer, isTrue);
        expect(options.shouldEncrypt, isTrue);
        expect(options.sealToNamespace, isNull,
            reason: 'pinning a namespace refuses the config Atsign\'s key at '
                'fleet.atsc');
      });

      test('with a ttr of -1 and ccd true', () async {
        put(() async => true);

        expect(await store().writeStatus(endpoint1, '{}'), isNull);

        final AtKey key = verify(() => client.put(
              captureAny(),
              '{}',
              putRequestOptions: any(named: 'putRequestOptions'),
            )).captured.single as AtKey;
        expect(key.metadata.ttr, -1);
        expect(key.metadata.ccd, isTrue);
      });

      test('and says what failed, with the error as given', () async {
        for (final Object error in [
          ...failuresAsThrown(),
          NamespaceKeyUnavailableException('@vault', 'endpoint_1.fleet.atsc'),
          const SocketException('connection reset'),
        ]) {
          put(() async => throw error);

          expect(await store().writeStatus(endpoint1, '{}'), '$error');
        }
      });

      test('and says what else failed', () async {
        put(() async => false);
        expect(await store().writeStatus(endpoint1, '{}'),
            'the atServer did not store it');

        openError = Exception('No keys for @endpoint_1');
        expect(await store().writeStatus(endpoint1, '{}'),
            'Exception: No keys for @endpoint_1');
      });
    });
  });

  group('Reconciler, from what systemd runs', () {
    final String twoTunnels = configText(
      version: 4,
      tunnels: [tunnel('mqtt'), tunnel('database', localPort: 15432)],
    );

    test(
        'a run that died after saving still stops a removed tunnel and '
        'restarts a changed one', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(twoTunnels);
      final String v5 = configText(
        version: 5,
        tunnels: [tunnel('database', localPort: 15432, to: '@hub_2')],
      );
      endpoint.state.files[appliedFile] =
          '{"atsign":"@endpoint_1","device":"endpoint_1","configAtsign":"@vault",'
          '"config":$v5}';
      endpoint.records.fetch = ConfigText(v5);

      await endpoint.apply();

      expect(
          endpoint.services.actions,
          unorderedEquals([
            'stop npt@mqtt.service',
            'restart npt@database.service',
          ]));
    });

    test('an unreadable saved configuration does not orphan a tunnel',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(twoTunnels);
      endpoint.state.files[appliedFile] = 'not json';
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.services.actions, ['stop npt@database.service']);
      expect(endpoint.status['problems'],
          contains('applied.json is not a saved configuration for this Atsign, '
              'device and config Atsign; it is removed, and its tunnels stop '
              'unless this run reads a configuration that lists them'));
    });

    for (final (String what, String Function(Map<String, Object?>) text) in [
      ('is not JSON', (saved) => 'not json'),
      ('is JSON and not an object', (saved) => '[]'),
      ('holds no configuration', (saved) => jsonEncode(saved..remove('config'))),
      (
        'holds a configuration with problems',
        (saved) => jsonEncode(saved..['config'] = {'schema': 1}),
      ),
      (
        'names the place it was read from and no identity',
        (saved) =>
            jsonEncode({'from': 'atserver', 'config': saved['config']}),
      ),
      (
        'names an Atsign and a device and no config Atsign',
        (saved) => jsonEncode({
              'from': 'atserver',
              'atsign': '@endpoint_1',
              'device': 'endpoint_1',
              'config': saved['config'],
            }),
      ),
      (
        'names the record in place of the Atsign, device and config Atsign',
        (saved) => jsonEncode({
              'record': '@endpoint_1:config.endpoint_1.fleet.atsc@vault',
              'config': saved['config'],
            }),
      ),
      for (final (String field, String other) in [
        ('atsign', '@endpoint_2'),
        ('device', 'endpoint_2'),
        ('configAtsign', '@vault2'),
      ]) ...[
        ('gives another $field', (saved) => jsonEncode(saved..[field] = other)),
        ('gives no $field', (saved) => jsonEncode(saved..remove(field))),
        (
          'gives $field as a list',
          (saved) => jsonEncode(saved..[field] = [saved[field]]),
        ),
      ],
    ]) {
      test(
          'given a saved file that $what, when apply runs twice with no '
          'configuration to read, then the first run removes the file and says '
          'so, and the tunnels stop', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint.running(version4());
        endpoint.state.files[appliedFile] = text(endpoint.applied);
        endpoint.records.fetch = const RecordReadFailed('network is down');

        await endpoint.apply();

        expect(endpoint.state.files, isNot(contains(appliedFile)));
        expect(endpoint.services.actions, ['stop npt@mqtt.service']);
        expect(endpoint.state.files, isNot(contains('npt@mqtt.args')));
        expect(endpoint.status['running'], isNull);
        expect(endpoint.status['problems'], [
          'applied.json is not a saved configuration for this Atsign, device '
              'and config Atsign; it is removed, and its tunnels stop unless '
              'this run reads a configuration that lists them',
          'The configuration could not be read in this run: network is down',
        ]);

        await endpoint.apply();

        expect(endpoint.status['problems'],
            ['The configuration could not be read in this run: network is down']);
      });

      test(
          'given a saved file that $what, when apply reads a configuration '
          'that lists its tunnel, then the file is replaced and the tunnel is '
          'left running', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint.running(version4());
        final String applied = endpoint.state.files[appliedFile]!;
        endpoint.state.files[appliedFile] = text(endpoint.applied);
        endpoint.records.fetch = ConfigText(version4());

        await endpoint.apply();

        expect(endpoint.services.actions, isEmpty);
        expect(endpoint.state.files[appliedFile], applied);
        expect(endpoint.status['problems'], [
          'applied.json is not a saved configuration for this Atsign, device '
              'and config Atsign; it is removed, and its tunnels stop unless '
              'this run reads a configuration that lists them',
        ]);
      });

      test('given a saved file that $what, then tunnel exits 78', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint.running(version4());
        final DiskEndpoint disk = DiskEndpoint();
        File(path.join(disk.state, appliedFile))
            .writeAsStringSync(text(endpoint.applied));

        expect(await runServices(['tunnel', 'mqtt'], disk.host()), 78);

        expect('${disk.err}',
            startsWith('The saved configuration is missing, not valid, '));
        expect(disk.nptRuns, isEmpty);
      }, testOn: '!windows');
    }

    test('a saved configuration names its Atsign, device and config Atsign',
        () async {
      final Endpoint endpoint = Endpoint();

      await endpoint.running(version4());

      final String applied = endpoint.state.files[appliedFile]!;
      expect(
          applied,
          startsWith('{"atsign":"@endpoint_1","device":"endpoint_1",'
              '"configAtsign":"@vault","config":{'));
      expect(decodeSavedConfig(applied, endpoint1)?.version, 4);
      expect(decodeSavedConfig(applied, _vault2), isNull);
    });

    test('reads from, and shares the status with, the config Atsign the '
        'settings file names', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.records.readFrom, ['@vault']);
      expect(endpoint.records.sharedWith, ['@vault']);
    });

    test(
        'given a saved file for another Atsign or device, when apply runs, '
        'then the warning says it is not for this one, is removed and may stop '
        'its tunnels', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.settings = () => const DaemonSettings(
            atsign: '@endpoint_1',
            device: 'other_device',
            configAtsign: '@vault',
            keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
            passPhrase: null,
            rootServer: 'root.atsign.org',
            allowLegacyEncryption: false,
            kems: ['ml-kem-1024', 'x-wing'],
            stay: false,
          );
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.state.files, isNot(contains(appliedFile)));
      expect(
        endpoint.status['problems'],
        [
          'applied.json is not a saved configuration for this Atsign, device '
              'and config Atsign; it is removed, and its tunnels stop unless '
              'this run reads a configuration that lists them',
        ],
      );
    });

    test(
        'given a saved file with no identity, when status is printed or a '
        'tunnel restarts, then the file counts as absent', () {
      final String old =
          '{"config":${jsonEncode(jsonDecode(version4()))}}';

      expect(
        describeServices(appliedText: old, settings: endpoint1),
        contains('Configuration: none yet\n'),
      );
      expect(
        () => tunnelNptArgs(appliedText: old, settings: endpoint1, name: 'mqtt'),
        throwsA(isA<SettingsException>().having(
            (e) => e.message, 'message', contains('missing, not valid'))),
      );
    });

    test(
        'given a saved file for this device, when the network is down at a '
        'restart, then it runs the last configuration and keeps the file',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      final String applied = endpoint.state.files[appliedFile]!;
      endpoint.services.unit('npt@mqtt.service').activeState = 'inactive';
      endpoint.records.fetch = const RecordReadFailed('network is down');

      await endpoint.apply();

      expect(endpoint.services.actions, ['start npt@mqtt.service']);
      expect(endpoint.state.files[appliedFile], applied);
      expect(endpoint.events, isNot(contains('write applied.json')));
      expect(endpoint.inForce, 4);
    });

    test(
        'given a saved file whose Atsign, device and config Atsign match and '
        'which names another record, when the network is down, then it stays '
        'in force', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      final String saved =
          '{"atsign":"@endpoint_1","device":"endpoint_1","configAtsign":"@vault",'
          '"record":"@endpoint_1:earlier.endpoint_1.fleet.atsc@vault",'
          '"config":${version4()}}';
      endpoint.state.files[appliedFile] = saved;
      endpoint.records.fetch = const RecordReadFailed('network is down');

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.state.files[appliedFile], saved);
      expect(endpoint.inForce, 4);
      expect(tunnelNptArgs(appliedText: saved, settings: endpoint1, name: 'mqtt'),
          contains('--local-port=11883'));
    });

    test(
        'given a changed device name, when its own record arrives, then the '
        'file is saved under the new device and unchanged tunnels are not '
        'restarted', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      final String args = endpoint.state.files['npt@mqtt.args']!;
      endpoint.settings = () => DaemonSettings(
            atsign: endpoint1.atsign,
            device: 'renamed',
            configAtsign: '@vault',
            keysFile: endpoint1.keysFile,
            passPhrase: null,
            rootServer: endpoint1.rootServer,
            allowLegacyEncryption: endpoint1.allowLegacyEncryption,
            kems: endpoint1.kems,
            stay: false,
          );
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.events, contains('write applied.json'));
      expect(endpoint.applied['atsign'], '@endpoint_1');
      expect(endpoint.applied['device'], 'renamed');
      expect(endpoint.state.files['npt@mqtt.args'], args);
      expect(endpoint.inForce, 4);
    });

    test(
        'given no configuration in force, when a tunnel has an args file and '
        'no unit loaded, then its args file is removed and the daemon is '
        'left alone', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.state.files['npt@orphan.args'] = '[]';
      endpoint.services.unit(sshnpdUnit).activeState = 'active';

      await endpoint.apply();

      expect(endpoint.state.files, isNot(contains('npt@orphan.args')));
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.services.unit(sshnpdUnit).activeState, 'active');
    });

    for (final (String how, ConfigFetch fetch) in [
      ('finds no configuration', const NoConfigRecord()),
      ('cannot read the record', const RecordReadFailed('cannot decrypt')),
    ]) {
      test(
          'given no configuration in force and a tunnel an earlier run could '
          'not stop, when a run $how, then it stops the tunnel', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint
            .running(configText(version: 2, tunnels: [tunnel('echo')]));
        endpoint.settings = () => _vault2;
        endpoint.records.fetch = fetch;
        endpoint.services.failingStop.add('npt@echo.service');
        await endpoint.apply();
        expect(endpoint.services.actions, ['stop npt@echo.service']);
        expect(
            endpoint.services.unit('npt@echo.service').activeState, 'active');
        expect(endpoint.state.files, isNot(contains(appliedFile)));
        endpoint.services.failingStop.clear();
        endpoint.events.clear();

        await endpoint.apply();

        expect(endpoint.services.actions, ['stop npt@echo.service']);
        expect(
            endpoint.services.unit('npt@echo.service').activeState, 'inactive');
      });

      test(
          'given no configuration in force and a tunnel systemd could not '
          'report on in an earlier run, when a run $how, then it stops the '
          'tunnel', () async {
        final Endpoint endpoint = Endpoint();
        await endpoint
            .running(configText(version: 2, tunnels: [tunnel('echo')]));
        endpoint.settings = () => _vault2;
        endpoint.records.fetch = fetch;
        endpoint.services.unreadable.add('npt@echo.service');
        await endpoint.apply();
        expect(endpoint.services.actions, isEmpty);
        expect(endpoint.status['problems'].toString(), contains('said nothing of it'));
        endpoint.services.unreadable.clear();

        await endpoint.apply();

        expect(endpoint.services.actions, ['stop npt@echo.service']);
        expect(
            endpoint.services.unit('npt@echo.service').activeState, 'inactive');
      });
    }

    test(
        'given no configuration in force, when a tunnel unit is failed, then '
        'it is stopped and then cleared', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.services.unit('npt@x.service').activeState = 'failed';
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(
        endpoint.events.where((e) => e.endsWith(' npt@x.service')),
        ['stop npt@x.service', 'reset-failed npt@x.service'],
      );
    });

    test(
        'given no configuration in force, when a failed tunnel unit cannot be '
        'stopped, then the run says it is still failed and does not clear it',
        () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.unit(sshnpdUnit).activeState = 'active';
      endpoint.services.unit('npt@x.service').activeState = 'failed';
      endpoint.services.failingStop.add('npt@x.service');
      endpoint.records.fetch = const NoConfigRecord();

      await endpoint.apply();

      expect(endpoint.status['problems'], [
        'npt@x.service is asked off but is still failed, because it could'
            ' not be stopped: npt@x.service failed to stop',
      ]);
      expect(endpoint.events, isNot(contains('reset-failed npt@x.service')));
    });

    test('a start that failed is tried again at the next run', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.failing.add('npt@mqtt.service');
      endpoint.records.fetch = ConfigText(version4());
      await endpoint.apply();
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
      endpoint.services.failing.clear();
      endpoint.events.clear();

      await endpoint.apply();

      expect(endpoint.services.actions, ['start npt@mqtt.service']);
      expect(endpoint.tunnelStatus('mqtt')['state'], 'running');
    });

    test('a restart that failed is tried again at the next run', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.failing.add('npt@mqtt.service');
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        tunnels: [tunnel('mqtt', localPort: 12000)],
      ));
      await endpoint.apply();
      endpoint.services.failing.clear();
      endpoint.events.clear();

      await endpoint.apply();

      expect(endpoint.services.actions, ['restart npt@mqtt.service']);
    });

    test('a change to the settings file restarts every tunnel once', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(twoTunnels);
      endpoint.settings = () => const DaemonSettings(
            atsign: '@endpoint_1',
            device: 'endpoint_1',
            configAtsign: '@vault',
            keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
            passPhrase: null,
            rootServer: 'vip.ve.atsign.zone',
            allowLegacyEncryption: false,
            kems: ['ml-kem-1024', 'x-wing'],
            stay: false,
          );

      await endpoint.apply();
      expect(
          endpoint.services.actions,
          unorderedEquals([
            'restart npt@mqtt.service',
            'restart npt@database.service',
          ]));

      endpoint.events.clear();
      await endpoint.apply();
      expect(endpoint.services.actions, isEmpty);
    });

    test('a tunnel switched off and already stopped is not stopped again',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );
      await endpoint.apply();
      endpoint.events.clear();

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
    });

    test('a unit systemd cannot report on is started, and the run says why',
        () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.unreadable.add('npt@mqtt.service');
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.services.actions, contains('start npt@mqtt.service'));
      expect(endpoint.status['problems'].toString(), contains('said nothing of it'));
    });

    test('the daemon switched off and already stopped is left stopped',
        () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records.fetch =
          ConfigText(configText(version: 1, sshnpd: false));

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.daemonStatus['state'], 'off');
    });

    test('a stop that fails is reported failing, never off', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.failingStop
          .addAll({'sshnpd.service', 'npt@mqtt.service'});
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        sshnpd: false,
        tunnels: [tunnel('mqtt', on: false)],
      ));

      await endpoint.apply();

      expect(endpoint.daemonStatus['state'], 'failing');
      expect(endpoint.tunnelStatus('mqtt')['state'], 'failing');
    });

    test(
        'a stop that fails says, in the local status, that the unit is still '
        'running', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.failingStop.add('sshnpd.service');
      endpoint.records.fetch = ConfigText(
        configText(version: 5, sshnpd: false, tunnels: [tunnel('mqtt')]),
      );

      await endpoint.apply();

      expect(endpoint.status['problems'], [
        'sshnpd.service is asked off but is still running, because it could'
            ' not be stopped: sshnpd.service failed to stop',
      ]);
    });

    test(
        'a wanted daemon found failed or stopped is started and reported '
        'running once it is up', () async {
      for (final String found in ['failed', 'inactive']) {
        final Endpoint endpoint = Endpoint();
        endpoint.services.unit('sshnpd.service').activeState = found;
        endpoint.records.fetch = ConfigText(version4());

        await endpoint.apply();

        expect(endpoint.services.actions, contains('start sshnpd.service'),
            reason: found);
        expect(endpoint.daemonStatus, {'state': 'running', 'restarts': 0},
            reason: found);
      }
    });

    test('an unwanted unit left failed is cleared', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.unit('npt@old.service').activeState = 'failed';
      endpoint.services.unit('npt@mqtt.service').activeState = 'failed';
      endpoint.services.unit('sshnpd.service').activeState = 'failed';
      endpoint.records.fetch = ConfigText(configText(
        version: 5,
        sshnpd: false,
        tunnels: [tunnel('mqtt', on: false)],
      ));

      await endpoint.apply();

      expect(
        endpoint.events.where((e) => e.startsWith('reset-failed ')),
        unorderedEquals([
          'reset-failed sshnpd.service',
          'reset-failed npt@mqtt.service',
          'reset-failed npt@old.service',
        ]),
      );
      expect(endpoint.services.units.keys, isEmpty);
    });

    test(
        'A services configuration that turns sshnpd off ends a failed daemon\'s'
        ' retries', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.unit('sshnpd.service').activeState = 'failed';
      endpoint.records.fetch = ConfigText(configText(version: 5, sshnpd: false));

      await endpoint.apply();

      expect(
        endpoint.events.where((e) => e.endsWith(' sshnpd.service')),
        ['stop sshnpd.service', 'reset-failed sshnpd.service'],
      );
      expect(endpoint.services.actions, ['stop sshnpd.service']);
    });

    test(
        'a failed unit asked off that cannot be stopped is reported failing,'
        ' saying it is still failed', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.unit('sshnpd.service').activeState = 'failed';
      endpoint.services.failingStop.add('sshnpd.service');
      endpoint.records.fetch = ConfigText(configText(version: 5, sshnpd: false));

      await endpoint.apply();

      expect(endpoint.daemonStatus['state'], 'failing');
      expect(endpoint.status['problems'], [
        'sshnpd.service is asked off but is still failed, because it'
            ' could not be stopped: sshnpd.service failed to stop',
      ]);
      expect(endpoint.events, isNot(contains('reset-failed sshnpd.service')));
    });

    test('an unwanted unit that is stopped and not failed is left alone',
        () async {
      final Endpoint endpoint = Endpoint();
      endpoint.services.unit('npt@mqtt.service').activeState = 'inactive';
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );

      await endpoint.apply();

      expect(
          endpoint.events.where((e) => e.startsWith('reset-failed ')), isEmpty);
    });

    test(
        'the arguments of a tunnel no unit and no configuration names are '
        'removed', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.state.files[startedFile('old')] = '["--passPhrase=secret"]';
      endpoint.records.fetch = ConfigText(version4());

      await endpoint.apply();

      expect(endpoint.state.files.keys, isNot(contains(startedFile('old'))));
      expect(endpoint.state.files.keys, contains(startedFile('mqtt')));
      expect(
          endpoint.services.actions, isNot(contains('stop npt@old.service')));
    });

    test(
        'the local status keeps at most $maxProblems problems of at most '
        '$maxProblemLength characters each, so status still reads it',
        () async {
      final Endpoint endpoint = Endpoint();
      final List<String> names = [for (int i = 0; i < 30; i++) 'tunnel_$i'];
      endpoint.services.failing.addAll(names.map(tunnelUnit));
      endpoint.records.fetch = ConfigText(configText(version: 4, tunnels: [
        for (final (int i, String name) in names.indexed)
          tunnel(name, localPort: 20000 + i),
      ]));
      await endpoint.apply();
      endpoint.records.fetch = RecordReadFailed('y' * 500);

      await endpoint.apply();

      final List<String> problems =
          (endpoint.status['problems'] as List).cast<String>();
      expect(problems, hasLength(maxProblems));
      expect(problems.first,
          'The configuration could not be read in this run: ${'y' * 151}');
      expect(problems.first, hasLength(maxProblemLength));
      expect(
        describeServices(
          settings: endpoint1,
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
        ),
        allOf(contains('tunnel tunnel_29'),
            isNot(contains('Status: the last one could not be read'))),
      );
    });

    test(
        'a configuration on the atServer that is turned down exits 0 and is '
        'named in the status', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.records.fetch = ConfigText(configText(version: 5, extra: {
        'unknown': true,
      }));

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect((endpoint.status['turnedDown'] as Map)['version'], 5);
      expect(endpoint.inForce, 4);
    });

    test('a refused reset-failed changes no status', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.refusedReset.add('npt@mqtt.service');
      endpoint.records.fetch = ConfigText(
        configText(version: 5, tunnels: [tunnel('mqtt', on: false)]),
      );

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(endpoint.events, contains('reset-failed npt@mqtt.service'));
      expect(endpoint.tunnelStatus('mqtt')['state'], 'off');
      expect(endpoint.status['problems'].toString(),
          contains('not permitted to manage units'));
    });

    test(
        'a unit that exits after the run that started it is failing from its '
        'restart count at the next', () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records.fetch = ConfigText(version4());
      await endpoint.apply();
      expect(endpoint.tunnelStatus('mqtt')['state'], 'running');
      endpoint.services.unit('npt@mqtt.service')
        ..activeState = 'activating'
        ..restarts = 4;
      endpoint.events.clear();

      await endpoint.apply();

      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.tunnelStatus('mqtt'), {
        'name': 'mqtt',
        'state': 'failing',
        'restarts': 4,
      });
    });

    test(
        'a record that cannot be read keeps the saved configuration and '
        'names the problem', () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      final int written = endpoint.records.written.length;
      endpoint.records.fetch = const RecordReadFailed('cannot decrypt');

      final String? error = await endpoint.apply();

      expect(error, isNull);
      expect(endpoint.services.actions, isEmpty);
      expect(endpoint.inForce, 4);
      expect(endpoint.records.written, hasLength(written + 1));
      expect(
        describeServices(
          settings: endpoint1,
          appliedText: endpoint.state.files[appliedFile],
          statusText: endpoint.state.files[statusFile],
        ),
        contains('Problem: The configuration could not be read in this run:'
            ' cannot decrypt\n'),
      );
    });

    test(
        'a status that is not JSON is shown as one that could not be read',
        () {
      final String shown = describeServices(
        statusText: 'not json',
        settings: endpoint1,
      );

      expect(shown, contains('Status: the last one could not be read'));
    });
  });

  group('atsc services', () {
    late StringBuffer out;
    late StringBuffer err;
    late List<List<String>> calls;
    late FakeRecordStore records;
    late List<List<String>> nptRuns;

    ServicesHost host() => ServicesHost(
          settingsPath: path.join(scratch.path, 'sshnpd.yaml'),
          stateDir: path.join(scratch.path, 'state'),
          clock: FakeClock(),
          services: SystemctlServiceManager(run: (exe, args) async {
            calls.add(args);
            return ProcessResult(
              0,
              0,
              args.first == 'show' ? shownUnits(args) : '',
              '',
            );
          }),
          records: (_) => records,
          npt: (args) async => nptRuns.add(args),
          root: () => false,
          packageVersion: testPackageVersion,
          installedAt: () => null,
          stopAsked: neverAsked,
          out: out,
          err: err,
        );

    setUp(() {
      out = StringBuffer();
      err = StringBuffer();
      calls = [];
      nptRuns = [];
      records = FakeRecordStore();
      Directory(path.join(scratch.path, 'state')).createSync();
      File(path.join(scratch.path, 'sshnpd.yaml')).writeAsStringSync(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'device:\n  name: endpoint_1\n'
        'services:\n  config-atsign: "@vault"\n',
      );
    });

    test(
        'apply runs the composition of the timer, from argument parsing to '
        'the state directory', () async {
      records.fetch =
          ConfigText(configText(version: 3, tunnels: [tunnel('mqtt')]));

      final int code = await runServices(['apply'], host());

      expect(code, 0, reason: '$err');
      expect(calls, contains(equals(['start', 'npt@mqtt.service'])));
      final String state = path.join(scratch.path, 'state');
      for (final String name in [appliedFile, acceptedFile]) {
        expect(
          FileStat.statSync(path.join(state, name)).mode & 0x1ff,
          0x180,
          reason: name,
        );
      }
      expect(File(path.join(state, 'npt@mqtt.args')).existsSync(), isTrue);
      expect('$out', startsWith('Configuration: version 3\nLast run: '));

      out.clear();
      expect(await runServices(['status'], host()), 0);
      expect('$out', startsWith('Configuration: version 3\nLast run: '));
    }, testOn: '!windows');

    test(
        'status, for a user who can read only the status, shows the status '
        'alone', () async {
      records.fetch =
          ConfigText(configText(version: 3, tunnels: [tunnel('mqtt')]));
      expect(await runServices(['apply'], host()), 0);
      final String state = path.join(scratch.path, 'state');
      final List<String> hidden = [
        appliedFile,
        acceptedFile,
        lockFile,
        restartsFile,
        'npt@mqtt.args',
        storageDir,
      ];
      for (final String name in hidden) {
        Process.runSync('chmod', ['000', path.join(state, name)]);
      }
      addTearDown(() {
        for (final String name in hidden) {
          Process.runSync('chmod', ['700', path.join(state, name)]);
        }
      });
      out.clear();

      expect(await runServices(['status'], host()), 0, reason: '$err');

      expect('$out'.split('\n').where((l) => !l.startsWith('Last run')), [
        'Configuration: version 3',
        'Reads configuration schemas: 1',
        'NoPorts: version $testPackageVersion, install time not known',
        'sshnpd       state failing  restarts 0',
        'tunnel mqtt  state failing  restarts 0',
        '',
      ]);
    }, testOn: '!windows', skip: _root ? 'root can read any file' : null);

    test(
        'status, when the settings file cannot be used, shows the status '
        'without the saved configuration', () async {
      final File settings = File(path.join(scratch.path, 'sshnpd.yaml'));
      final String twoCharacters =
          settings.readAsStringSync().replaceFirst('name: endpoint_1', 'name: ab');
      settings.writeAsStringSync(twoCharacters);
      records.fetch =
          ConfigText(configText(version: 3, tunnels: [tunnel('mqtt')]));
      expect(await runServices(['apply'], host()), 0, reason: '$err');
      out.clear();

      expect(await runServices(['status'], host()), 0, reason: '$err');
      final String twoCharacterOut = '$out';
      expect(twoCharacterOut, startsWith('Configuration: version 3'),
          reason: 'the control: a two-character device name is read');

      settings.writeAsStringSync(twoCharacters.replaceFirst('name: ab', 'name: a'));
      out.clear();

      expect(await runServices(['status'], host()), 0, reason: '$err');
      final String oneCharacter = '$out';

      settings.writeAsStringSync('not: [valid');
      out.clear();

      expect(await runServices(['status'], host()), 0, reason: '$err');
      expect(oneCharacter, '$out',
          reason: 'the same as for a settings file that cannot be parsed');
      expect(oneCharacter, isNot(twoCharacterOut),
          reason: 'it differs from the status with the saved configuration');
    }, testOn: '!windows');

    test(
        'status, for a user who cannot read the settings file, says so in one '
        'line and shows the status', () async {
      records.fetch =
          ConfigText(configText(version: 3, tunnels: [tunnel('mqtt')]));
      expect(await runServices(['apply'], host()), 0, reason: '$err');
      final String settings = path.join(scratch.path, 'sshnpd.yaml');
      Process.runSync('chmod', ['000', settings]);
      addTearDown(() => Process.runSync('chmod', ['600', settings]));
      out.clear();

      expect(await runServices(['status'], host()), 0);

      expect('$err', '$settings could not be read: Permission denied\n');
      expect('$out', startsWith('Configuration: version 3\nLast run: '));
      expect('$out', contains('tunnel mqtt  state failing  restarts 0\n'));
    }, testOn: '!windows', skip: _root ? 'root can read any file' : null);

    test('status exits 1 when it cannot read the last status', () async {
      final File status = File(path.join(scratch.path, 'state', statusFile))
        ..createSync(recursive: true)
        ..writeAsBytesSync([0xff]);

      expect(await runServices(['status'], host()), 1);

      expect('$err', startsWith('${status.path} could not be read ('));
      expect('$out', isEmpty);
    });

    test('tunnel runs npt with the saved arguments and records them', () async {
      records.fetch =
          ConfigText(configText(version: 3, tunnels: [tunnel('mqtt')]));
      expect(await runServices(['apply'], host()), 0);
      final File record =
          File(path.join(scratch.path, 'state', 'npt@mqtt.args'));
      record.deleteSync();

      expect(await runServices(['tunnel', 'mqtt'], host()), 0);

      expect(nptRuns.single, contains('--local-port=11883'));
      expect(jsonDecode(record.readAsStringSync()), nptRuns.single);

      err.clear();
      expect(await runServices(['tunnel', 'printer'], host()), 78);
      expect('$err', contains('lists no tunnel "printer"'));
      expect(nptRuns, hasLength(1));
    }, testOn: '!windows');

    test(
        'with a settings file that names no device, tunnel exits 78 and '
        'status exits 0, each saying what is wrong', () async {
      final String settings = path.join(scratch.path, 'sshnpd.yaml');
      File(settings).writeAsStringSync(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        'services:\n  config-atsign: "@vault"\n',
      );

      expect(await runServices(['tunnel', 'mqtt'], host()), 78);
      expect('$err', '$settings names no device at /device/name\n');
      expect(nptRuns, isEmpty);

      err.clear();
      expect(await runServices(['status'], host()), 0);
      expect('$err', '$settings names no device at /device/name\n');
    }, testOn: '!windows');

    test('tunnel refuses a state directory this user cannot write', () async {
      final String state = path.join(scratch.path, 'state');
      Directory(state).createSync();
      Process.runSync('chmod', ['555', state]);
      addTearDown(() => Process.runSync('chmod', ['755', state]));

      expect(await runServices(['tunnel', 'mqtt'], host()), 1);

      expect('$err', contains('not writable'));
      expect(nptRuns, isEmpty);
    }, testOn: '!windows', skip: _root ? 'root can write any directory' : null);

    test('apply reports any failure it did not expect, and exits 1', () async {
      records.failWith = StateError('the record store broke');

      expect(await runServices(['apply'], host()), 1);

      expect('$err', 'apply failed: Bad state: the record store broke\n');
    });

    test('records prints one line per record, and needs nothing on the host',
        () async {
      File(path.join(scratch.path, 'sshnpd.yaml')).deleteSync();
      Directory(path.join(scratch.path, 'state')).deleteSync();

      expect(await runServices(['records'], host()), 0, reason: '$err');

      expect('$out', 'config @<atsign>:config.<device>.fleet.atsc@<config>\n'
          'status @<config>:status.<device>.fleet.atsc@<atsign>\n');
      expect('$err', isEmpty);
      expect(calls, isEmpty);
      expect(records.reads, 0);
      expect(Directory(path.join(scratch.path, 'state')).existsSync(), isFalse);
    });

    test('records takes no arguments', () async {
      expect(await runServices(['records', 'extra'], host()), 1);
      expect(await runServices(['records', '--file', 'x'], host()), 1);
      expect('$out', isEmpty);
    });

    test('the help of services and of records states what a line promises',
        () async {
      expect(await runServices(['--help'], host()), 0);
      expect('$out', contains('  records '));
      expect('$out', contains('lines may be added'));
      out.clear();

      expect(await runServices(['records', '--help'], host()), 0);

      expect('$out', contains('Prints one line, "<role> <key>"'));
      expect('$out', contains('A role word is stable'));
      expect('$out', contains('match each line it depends on exactly'));
    });

    test('--help lists the subcommands and the exit codes', () async {
      expect(await runServices(['--help'], host()), 0);

      expect('$out', contains('  apply '));
      expect('$out', contains('  status '));
      expect('$out', contains('  tunnel '));
      expect('$out', contains('Exit codes: 0 when'));
      expect('$out'.replaceAll(RegExp(r'\s+'), ' '),
          contains('; 78 when tunnel cannot use it or has no tunnel to run.'));
    });

    test('refuses arguments it does not take', () async {
      for (final List<String> args in [
        <String>[],
        ['generate'],
        ['apply', 'extra'],
        ['apply', '--config', 'other.yaml'],
        ['apply', '--state-dir', '/tmp/x'],
        ['status', '--file', 'x'],
        ['tunnel'],
        ['tunnel', 'mqtt', 'database'],
      ]) {
        err.clear();
        final int code = await runServices(args, host());
        expect(code, args.isEmpty ? 0 : 1, reason: '$args');
      }
    });
  });

  test(
      'when the saved configuration is read back, then it goes through '
      'ServicesConfig.read', () {
    final String hugeVersion =
        version4().replaceFirst('"version":4', '"version":1e400');
    expect(hugeVersion, contains('1e400'));

    ServicesConfig? decode(String config) => decodeSavedConfig(
        '{"atsign":"@endpoint_1","device":"endpoint_1","configAtsign":"@vault",'
        '"config":$config}',
        endpoint1);

    expect(decode(hugeVersion), isNull);
    final ServicesConfig? saved = decode(version4());
    expect(saved?.version, 4);
    expect(saved?.tunnels.single.name, 'mqtt');
  });

  test(
      'set-services-user.sh names one user in all three units and the rule, '
      'and gives that user the state directory', () {
    final String me = '${Process.runSync('id', ['-un']).stdout}'.trim();
    // User= lines take the numeric uid (old systemd refuses dotted names,
    // and a number is unambiguous); only the polkit rule takes the name.
    final String uid = '${Process.runSync('id', ['-u']).stdout}'.trim();
    final String root = path.join(scratch.path, 'root');
    final String units = path.join('bundles', 'shell', 'systemd.nfpm');
    final String script = path.join(units, 'set-services-user.sh');
    final String shipped =
        File(path.join(units, 'sshnpd.service.d', 'override.conf'))
            .readAsStringSync();
    expect(shipped, contains('\nUser=1000'));
    final String other = shipped.replaceFirst('\nUser=1000', '\nUser=nobody');
    final File daemon = File(path.join(
        root, 'etc/systemd/system/sshnpd.service.d/override.conf'))
      ..createSync(recursive: true)
      ..writeAsStringSync(other);

    final ProcessResult result = Process.runSync(
      'sh',
      [script, me],
      environment: {'NOPORTS_ROOT': root},
    );

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(
      daemon.readAsStringSync().trimRight(),
      shipped.replaceFirst('\nUser=1000', '\nUser=$uid').trimRight(),
    );
    for (final String unit in ['npt@', 'atsc-apply']) {
      expect(
        File(path.join(
                root, 'etc/systemd/system/$unit.service.d/override.conf'))
            .readAsStringSync(),
        contains('\n[Service]\nUser=$uid\n'),
        reason: unit,
      );
    }
    final String rules = File(
      path.join(root, 'etc/polkit-1/rules.d/50-noports-services.rules'),
    ).readAsStringSync();
    expect(rules, contains('subject.user !== "$me"'));
    expect(rules, isNot(contains('NOPORTS_USER"')));
    final String state = path.join(root, 'var/lib/noports/services');
    expect(FileStat.statSync(state).mode & 0x1ff, 0x1ed);
    final String group = '${Process.runSync('id', ['-gn']).stdout}'.trim();
    expect(
      '${Process.runSync('stat', [
            if (Platform.isMacOS) '-f%Su:%Sg' else '-c%U:%G',
            state
          ]).stdout}'
          .trim(),
      '$me:$group',
    );

    final ProcessResult refused = Process.runSync(
      'sh',
      [script, 'no_such_user_here'],
      environment: {'NOPORTS_ROOT': path.join(scratch.path, 'other')},
    );
    expect(refused.exitCode, 1);
    expect(Directory(path.join(scratch.path, 'other')).existsSync(), isFalse);
  }, testOn: '!windows');

  test(
      'set-services-user.sh leaves sshnpd\'s User= line as it is when it '
      'already names the same account, by uid', () {
    final String me = '${Process.runSync('id', ['-un']).stdout}'.trim();
    final String uid = '${Process.runSync('id', ['-u']).stdout}'.trim();
    final String root = path.join(scratch.path, 'root');
    final String units = path.join('bundles', 'shell', 'systemd.nfpm');
    final String mine =
        File(path.join(units, 'sshnpd.service.d', 'override.conf'))
            .readAsStringSync()
            .replaceFirst('\nUser=1000', '\nUser=$uid');
    expect(mine, contains('\nUser=$uid'));
    final File daemon = File(path.join(
        root, 'etc/systemd/system/sshnpd.service.d/override.conf'))
      ..createSync(recursive: true)
      ..writeAsStringSync(mine);

    final ProcessResult result = Process.runSync(
      'sh',
      [path.join(units, 'set-services-user.sh'), me],
      environment: {'NOPORTS_ROOT': root},
    );

    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect('${result.stdout}', isEmpty,
        reason: 'the override already names $me, '
            'so there is nothing to restart');
    expect(daemon.readAsStringSync(), mine);
    for (final String unit in ['npt@', 'atsc-apply']) {
      expect(
        File(path.join(
                root, 'etc/systemd/system/$unit.service.d/override.conf'))
            .readAsStringSync(),
        contains('\n[Service]\nUser=$uid\n'),
        reason: unit,
      );
    }
  }, testOn: '!windows');

  test(
      'Naming a services user leaves the daemon\'s settings file alone and '
      'says how to check the daemon', () {
    final String me = '${Process.runSync('id', ['-un']).stdout}'.trim();
    final String uid = '${Process.runSync('id', ['-u']).stdout}'.trim();
    final String script =
        path.join('bundles', 'shell', 'systemd.nfpm', 'set-services-user.sh');
    final String root = path.join(scratch.path, 'root');
    final File daemon = File(path.join(
        root, 'etc/systemd/system/sshnpd.service.d/override.conf'))
      ..createSync(recursive: true)
      ..writeAsStringSync('[Service]\nUser=nobody\n');
    final File settings = File(path.join(root, 'etc/noports/sshnpd.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('atsign:\n');
    expect(Process.runSync('chmod', ['000', settings.path]).exitCode, 0);
    String owners(String file) => '${Process.runSync('stat', [
          if (Platform.isMacOS) '-f%Su:%Sg:%Lp' else '-c%U:%G:%a',
          file
        ]).stdout}'
        .trim();
    final String owned = owners(settings.path);
    final DateTime modified = settings.statSync().modified;
    expect(owned, endsWith(':0'), reason: 'the user cannot read the file');

    ProcessResult run() => Process.runSync(
          'sh',
          [script, me],
          environment: {'NOPORTS_ROOT': root},
        );
    final ProcessResult named = run();

    expect(named.exitCode, 0, reason: '${named.stderr}');
    expect(daemon.readAsStringSync(), '[Service]\nUser=$uid\n');
    for (final String unit in ['npt@', 'atsc-apply']) {
      expect(
        File(path.join(
                root, 'etc/systemd/system/$unit.service.d/override.conf'))
            .readAsStringSync(),
        contains('\n[Service]\nUser=$uid\n'),
        reason: unit,
      );
    }
    expect(owners(settings.path), owned);
    expect(settings.statSync().modified, modified);
    expect(
      '${named.stdout}'.trimRight().split('\n'),
      [
        '$script: restart sshnpd to run it as $me ($uid), '
            'then check it with: systemctl status sshnpd',
      ],
    );
    expect('${named.stderr}', isEmpty);

    final ProcessResult again = run();
    expect(again.exitCode, 0, reason: '${again.stderr}');
    expect('${again.stdout}', isEmpty,
        reason: 'the override already names $me, '
            'so there is nothing to restart');
  }, testOn: '!windows');

  test(
      'set-services-user.sh changes nothing when sshnpd has no override, or '
      'one with no User= line', () {
    final String me = '${Process.runSync('id', ['-un']).stdout}'.trim();
    final String script =
        path.join('bundles', 'shell', 'systemd.nfpm', 'set-services-user.sh');

    final String none = path.join(scratch.path, 'none');
    final ProcessResult absent = Process.runSync(
      'sh',
      [script, me],
      environment: {'NOPORTS_ROOT': none},
    );
    expect(absent.exitCode, 1);
    expect('${absent.stderr}', contains('does not exist'));
    expect(Directory(none).existsSync(), isFalse);

    final String bare = path.join(scratch.path, 'bare');
    final File daemon = File(path.join(
        bare, 'etc/systemd/system/sshnpd.service.d/override.conf'))
      ..createSync(recursive: true)
      ..writeAsStringSync('[Service]\n');
    final ProcessResult noLine = Process.runSync(
      'sh',
      [script, me],
      environment: {'NOPORTS_ROOT': bare},
    );
    expect(noLine.exitCode, 1);
    expect('${noLine.stderr}', contains('has no User= line'));
    expect(daemon.readAsStringSync(), '[Service]\n');
    expect(
      Directory(path.join(bare, 'etc/systemd/system/npt@.service.d'))
          .existsSync(),
      isFalse,
    );
  }, testOn: '!windows');

  test("the system clock's elapsed time moves on with its sleeps", () async {
    const SystemClock clock = SystemClock();
    final Duration before = clock.elapsed;

    await clock.sleep(const Duration(milliseconds: 20));

    expect(clock.elapsed - before,
        greaterThanOrEqualTo(const Duration(milliseconds: 19)));
  });

  test('a run is asked to stop by SIGTERM and by SIGINT', () async {
    for (final ProcessSignal signal in [
      ProcessSignal.sigterm,
      ProcessSignal.sigint,
    ]) {
      final Process process = await Process.start(
        Platform.resolvedExecutable,
        ['run', path.join('test', 'services_stop_asked.dart')],
      );
      final Stream<String> lines = process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .asBroadcastStream();
      final Future<String> last = lines.last;
      await lines.firstWhere((line) => line == 'waiting');

      process.kill(signal);

      expect(await last, 'stopping', reason: '$signal');
      expect(await process.exitCode, 0, reason: '$signal');
    }
  });

  group('atsc services, on disk', () {
    test('npt is given a passphrase only when the settings file sets one',
        () async {
      final DiskEndpoint withOne = DiskEndpoint(passPhrase: testPassPhrase);
      withOne.records.fetch = ConfigText(version4());
      expect(await runServices(['apply'], withOne.host()), 0);
      expect(await runServices(['tunnel', 'mqtt'], withOne.host()), 0);

      final DiskEndpoint without = DiskEndpoint();
      without.records.fetch = ConfigText(version4());
      expect(await runServices(['apply'], without.host()), 0);
      expect(await runServices(['tunnel', 'mqtt'], without.host()), 0);

      expect(withOne.nptRuns.single.last, '--passPhrase=$testPassPhrase');
      expect(withOne.nptRuns.single.where((a) => a.startsWith('--passPhrase')),
          hasLength(1));
      expect(without.nptRuns.single.where((a) => a.startsWith('--passPhrase')),
          isEmpty);
      expect(without.nptRuns.single, isNotEmpty);
    }, testOn: '!windows');
  });
}

/// A file that is there for the first [_looks] times it is looked for.
class _VanishingFile extends Fake implements File {
  @override
  final String path;
  int _looks;

  _VanishingFile(this.path, this._looks);

  @override
  bool existsSync() => _looks-- > 0;
}

class _MockAtClient extends Mock implements AtClient {}

/// A monitor that opens no connection.
class _FakeMonitor extends Fake implements Monitor {
  @override
  NotificationListenerState targetState =
      NotificationListenerState.notConnected;

  @override
  void start() => targetState = NotificationListenerState.listening;
}

class _FakeAddressFinder extends Fake implements SecondaryAddressFinder {}

class _MockAtClientImpl extends Mock implements AtClientImpl {}
