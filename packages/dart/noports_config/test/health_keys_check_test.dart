import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noports_config/features/config/model/sshnpd_config_document.dart';
import 'package:noports_config/features/health/health_checks.dart';
import 'package:noports_config/features/keys/keys_repository.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/service_manager.dart';

import 'config_cubit_test.dart' show usableKeys;

/// KeysFileCheck never touches the service; HealthContext just wants one.
class _NoService extends ServiceManager {
  @override
  String get serviceName => 'sshnpd';
  @override
  String get logSourceDescription => 'nowhere';
  @override
  Future<ServiceStatus> status() async =>
      const ServiceStatus(state: ServiceState.running);
  @override
  Future<void> start({bool adoptUser = false}) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<String> recentLogs({int lines = 200}) async => '';
  @override
  Future<bool> isElevated() async => false;
}

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('noports_health_test');
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  HealthContext ctx({int? serviceUid}) {
    final paths = DaemonPaths.forTest(
      configDir: Directory('${tmp.path}/etc'),
      binDir: Directory('${tmp.path}/bin'),
      userHomeDir: Directory('${tmp.path}/home'),
      serviceHomeDir: Directory('${tmp.path}/other-home'),
      serviceUid: serviceUid,
    );
    return HealthContext(
      doc: SshnpdConfigDocument.parse('atsign:\n  atsign: "@dev"\n'),
      paths: paths,
      services: _NoService(),
      keys: KeysRepository(paths: paths),
      configExists: true,
    );
  }

  File userKeyfile(HealthContext c) => File(c.paths.keysFileFor('@dev').path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(usableKeys);

  test('keys only this user sees fail the check where the daemon reads '
      'everything (LocalSystem)', () async {
    final c = ctx(); // serviceUid null: the Windows shape.
    userKeyfile(c);
    final r = await KeysFileCheck().run(c);
    expect(r.level, CheckLevel.fail);
    expect(r.message, contains('Save the configuration'));
  });

  test(
    'a keyfile every account can read is flagged; a private one passes',
    () async {
      final f = File('${tmp.path}/k/@dev_key.atKeys')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(usableKeys);
      final paths = DaemonPaths.forTest(
        configDir: Directory('${tmp.path}/etc'),
        binDir: Directory('${tmp.path}/bin'),
        userHomeDir: Directory('${tmp.path}/home'),
      );
      final c = HealthContext(
        doc: SshnpdConfigDocument.parse(
          'atsign:\n  atsign: "@dev"\n  keys: ${f.path}\n',
        ),
        paths: paths,
        services: _NoService(),
        keys: KeysRepository(paths: paths),
        configExists: true,
      );
      Process.runSync('chmod', ['644', f.path]);
      var r = await KeysFileCheck().run(c);
      expect(r.level, CheckLevel.warn, reason: r.message);
      expect(r.message, contains('every account'));
      Process.runSync('chmod', ['600', f.path]);
      r = await KeysFileCheck().run(c);
      expect(r.level, CheckLevel.pass);
    },
    skip: Platform.isWindows
        ? 'POSIX mode semantics: covered on the Linux and macOS runners'
        : false,
  );

  group(
    'a unit on another POSIX account',
    () {
      const nobody = 65534;

      test('is not failed over a file it cannot read', () async {
        final c = ctx(serviceUid: nobody);
        final mine = userKeyfile(c);
        Process.runSync('chmod', ['600', mine.path]);
        final r = await KeysFileCheck().run(c);
        expect(r.level, CheckLevel.warn);
        expect(r.message, contains('cannot read it'));
      });

      test('passes on its own keys when they are visible', () async {
        final c = ctx(serviceUid: nobody);
        final mine = userKeyfile(c);
        Process.runSync('chmod', ['600', mine.path]);
        File('${c.paths.serviceHomeDir!.path}/.atsign/keys/@dev_key.atKeys')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(usableKeys);
        final r = await KeysFileCheck().run(c);
        expect(r.level, CheckLevel.pass);
        expect(r.message, contains("the daemon's own account"));
      });

      test('fails toward a save once it can read this user\'s file', () async {
        final c = ctx(serviceUid: nobody);
        final mine = userKeyfile(c);
        Process.runSync('chmod', ['644', mine.path]);
        final r = await KeysFileCheck().run(c);
        expect(r.level, CheckLevel.fail);
        expect(r.message, contains('Save the configuration'));
      });
    },
    skip: Platform.isLinux
        ? false
        : 'POSIX owner/mode semantics: covered on the Linux CI runner',
  );
}
