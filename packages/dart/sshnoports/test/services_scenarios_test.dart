/// Catalogue: features/atsc/services.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/services.dart';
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

void main() {
  late Endpoint endpoint;

  setUp(() => endpoint = Endpoint());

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
          'access:\n  managers:\n    - "@manager"\n',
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
        '{"from":"atserver","config":${jsonEncode(jsonDecode(version4()))}}',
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

    test('An endpoint with no configuration yet is left as it is', () async {
      endpoint.records.fetch = const NoConfigRecord();

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.services.actions, isEmpty);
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
    });

    test(
        'When the atServer cannot be reached, the endpoint carries on as it '
        'was', () async {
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
          defaultLockWait + defaultRecordTimeout * 3;

      expect(timeout, greaterThan(lockAndAtServerWaits));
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
        appliedText: endpoint.state.files[appliedFile],
        statusText: endpoint.state.files[statusFile],
      );

      expect(shown.split('\n'), [
        "Configuration: version 5, from the endpoint's atServer",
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
}
