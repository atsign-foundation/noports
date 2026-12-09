import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:noports_services/noports_services.dart';
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/npt_args.dart';
import 'package:sshnoports/src/services/reconciler.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/state_dir.dart';
import 'package:sshnoports/src/services/tunnel_args.dart';
import 'package:test/test.dart';

import 'services_support.dart';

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
        '--keep-alive',
        '--timeout=0',
        '--key-file=/home/np/.atsign/keys/@endpoint_1_key.atKeys',
        '--root-server=root.atsign.org',
      ]);
    });

    test('joins several relays with commas', () {
      expect(
        nptArgs(_tunnel(relays: ['@relay', '@relay_2']), endpoint1),
        contains('--srvd=@relay,@relay_2'),
      );
    });

    test('passes a passphrase only when the settings file sets one', () {
      const DaemonSettings withPassPhrase = DaemonSettings(
        atsign: '@endpoint_1',
        device: 'endpoint_1',
        keysFile: '/k.atKeys',
        passPhrase: 'a pass phrase',
        rootServer: 'vip.ve.atsign.zone',
      );

      expect(nptArgs(_tunnel(), withPassPhrase).sublist(10), [
        '--key-file=/k.atKeys',
        '--root-server=vip.ve.atsign.zone',
        '--passPhrase=a pass phrase',
      ]);
      expect(
        nptArgs(_tunnel(), endpoint1)
            .where((a) => a.startsWith('--passPhrase')),
        isEmpty,
      );
    });
  });

  group('tunnel <name>', () {
    final String saved =
        '{"from":"atserver","config":${configText(version: 4, tunnels: [
          tunnel('mqtt'),
          tunnel('database', on: false, localPort: 15432),
        ])}}';

    test('refuses when there is no saved configuration', () {
      expect(
        () =>
            tunnelNptArgs(appliedText: null, settings: endpoint1, name: 'mqtt'),
        throwsA(isA<TunnelException>().having(
            (e) => e.message, 'message', contains('no saved configuration'))),
      );
    });

    test('refuses a tunnel the configuration does not list', () {
      expect(
        () => tunnelNptArgs(
            appliedText: saved, settings: endpoint1, name: 'printer'),
        throwsA(isA<TunnelException>().having(
            (e) => e.message, 'message', contains('no tunnel "printer"'))),
      );
    });

    test('refuses a tunnel that is switched off', () {
      expect(
        () => tunnelNptArgs(
            appliedText: saved, settings: endpoint1, name: 'database'),
        throwsA(isA<TunnelException>()
            .having((e) => e.message, 'message', contains('switched off'))),
      );
    });
  });

  group('Reconciler', () {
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

      expect(endpoint.tunnelStatus('mqtt')['state'], 'running');
      expect(endpoint.tunnelStatus('mqtt')['restarts'], 0);
    });

    test('counts restarts from zero when systemd has reset its count',
        () async {
      final Endpoint endpoint = Endpoint();
      await endpoint.running(version4());
      endpoint.services.unit('npt@mqtt.service').restarts = 9;
      await endpoint.apply();
      endpoint.services.unit('npt@mqtt.service').restarts = 1;

      await endpoint.apply();

      expect(endpoint.tunnelStatus('mqtt')['restarts'], 1);
      expect(jsonDecode(endpoint.state.files[restartsFile]!),
          {'sshnpd.service': 0, 'npt@mqtt.service': 1});
    });

    test('a status the atServer does not take leaves the run working',
        () async {
      final Endpoint endpoint = Endpoint();
      endpoint.records
        ..fetch = ConfigText(version4())
        ..failWrite = true;

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 0);
      expect(endpoint.state.files[statusFile], isNotNull);
    });

    test('a settings file it cannot read stops the run, changing nothing',
        () async {
      final Endpoint endpoint = Endpoint()
        ..settings = () => throw const SettingsException('no device');
      endpoint.records.fetch = ConfigText(version4());

      final ApplyResult result = await endpoint.apply();

      expect(result.exitCode, 1);
      expect(result.error, 'no device');
      expect(endpoint.events, isEmpty);
      expect(endpoint.state.held, isFalse);
    });
  });

  group('readDaemonSettings', () {
    String write(String yaml) {
      final File file = File(path.join(scratch.path, 'sshnpd.yaml'))
        ..writeAsStringSync(yaml);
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

    test('defaults the atDirectory and leaves out an empty passphrase', () {
      final DaemonSettings s = readDaemonSettings(write(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        '  passphrase:\ndevice:\n  name: endpoint_1\n',
      ));

      expect(s.rootServer, 'root.atsign.org');
      expect(s.passPhrase, isNull);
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

    test('refuses a file that names no Atsign', () {
      expect(
        () => readDaemonSettings(write('device:\n  name: endpoint_1\n')),
        throwsA(isA<SettingsException>()),
      );
    });

    test('refuses a file that does not exist', () {
      expect(
        () => readDaemonSettings(path.join(scratch.path, 'absent.yaml')),
        throwsA(isA<SettingsException>()
            .having((e) => e.message, 'message', contains('does not exist'))),
      );
    });
  });

  test('the records are the self keys services_config and services_status', () {
    // NOTE the record names are a contract with the management service.
    expect(configRecordKey(endpoint1).toString(),
        'services_config.endpoint_1.sshnp@endpoint_1');
    expect(statusRecordKey(endpoint1).toString(),
        'services_status.endpoint_1.sshnp@endpoint_1');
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
        [appliedFile],
      );
    });

    test('reads null for a file it does not hold', () async {
      expect(await FileStateDir(scratch.path).read(statusFile), isNull);
    });

    test('is locked while another process holds the lock', () async {
      final FileStateDir state = FileStateDir(scratch.path);
      final Process holder = await Process.start(Platform.resolvedExecutable, [
        path.join('test', 'services_lock_holder.dart'),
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

  group('atsc services arguments', () {
    test('apply reads the daemon settings and state from their defaults', () {
      final ServicesRequest r = parseServicesArgs(['apply']);

      expect(r, isA<ApplyRequest>());
      r as ApplyRequest;
      expect(r.config, '/etc/noports/sshnpd.yaml');
      expect(r.stateDir, '/var/lib/noports/services');
      expect(r.file, isNull);
    });

    test('apply takes --file, --config and --state-dir', () {
      final r = parseServicesArgs([
        'apply',
        '--file',
        'tunnels.json',
        '--config=/c.yaml',
        '--state-dir',
        '/s',
      ]) as ApplyRequest;

      expect((r.file, r.config, r.stateDir), ('tunnels.json', '/c.yaml', '/s'));
    });

    test('status takes no --file', () {
      expect(parseServicesArgs(['status']), isA<StatusRequest>());
      expect(() => parseServicesArgs(['status', '--file', 'x']),
          throwsA(isA<ServicesUsageException>()));
    });

    test('tunnel takes exactly one name', () {
      final r = parseServicesArgs(['tunnel', 'mqtt']) as TunnelRequest;
      expect(r.name, 'mqtt');

      for (final List<String> args in [
        ['tunnel'],
        ['tunnel', 'mqtt', 'database'],
      ]) {
        expect(() => parseServicesArgs(args),
            throwsA(isA<ServicesUsageException>()),
            reason: '$args');
      }
    });

    test('refuses no subcommand and an unknown one', () {
      for (final List<String> args in [
        <String>[],
        ['generate'],
        ['apply', 'extra'],
      ]) {
        expect(() => parseServicesArgs(args),
            throwsA(isA<ServicesUsageException>()),
            reason: '$args');
      }
    });

    test('--help lists the three subcommands', () {
      for (final List<String> args in [
        ['--help'],
        ['apply', '--help'],
      ]) {
        expect(parseServicesArgs(args), isA<ServicesHelp>(), reason: '$args');
      }
      final List<String> lines = servicesUsage().split('\n');
      expect(
        lines
            .skipWhile((l) => l != 'Subcommands:')
            .skip(1)
            .takeWhile((l) => l.isNotEmpty)
            .where((l) => l.startsWith('  ') && !l.startsWith('    '))
            .toList(),
        ['  apply', '  status', '  tunnel <name>'],
      );
    });
  });
}
