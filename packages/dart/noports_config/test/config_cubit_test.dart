import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noports_config/features/config/config_repository.dart';
import 'package:noports_config/features/config/cubit/config_cubit.dart';
import 'package:noports_config/features/config/model/config_schema.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/privileged_runner.dart';
import 'package:noports_core/sshnpd.dart';

/// Runs the shell script directly; the temp dir is ours so no rights needed.
class DirectRunner extends PrivilegedRunner {
  @override
  Future<String> runShell(String script) async {
    final r = await Process.run('sh', ['-c', script]);
    if (r.exitCode != 0) throw Exception(r.stderr.toString());
    return r.stdout.toString();
  }

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<bool> alreadyPrivileged() async => true;
}

const String usableKeys =
    '{"version":1,"atsign":"@dev","keys":[],"enrollments":[],'
    '"aesPkamPublicKey":"QUFBQQ==","aesPkamPrivateKey":"QUFBQQ==",'
    '"aesEncryptPublicKey":"QUFBQQ==","aesEncryptPrivateKey":"QUFBQQ==",'
    '"selfEncryptionKey":"QUFBQQ==","apkamSymmetricKey":"QUFBQQ=="}';

void main() {
  late Directory tmp;
  late ConfigRepository repo;
  final template = File('assets/sshnpd.template.yaml').readAsStringSync();

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('noports_config_test');
    repo = ConfigRepository(
      paths: DaemonPaths.forTest(
        configDir: Directory('${tmp.path}/etc'),
        binDir: Directory('${tmp.path}/bin'),
      ),
      template: () async => template,
      runner: DirectRunner(),
    );
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('a save names keys the daemon could not otherwise find', () async {
    // The daemon resolves ~/.atsign/keys in its own account's home. Where
    // that is not this user's home (Windows, whose service runs as
    // LocalSystem), keys already in the user's profile must be written
    // into the config, or the daemon looks in its own profile and finds
    // nothing — enrolling and importing write `keys:` themselves, but keys
    // from an earlier install are only picked up at save.
    const usable = usableKeys;
    DaemonPaths pathsWith({required String serviceHome}) => DaemonPaths.forTest(
      // One config dir each: the first save writes `keys:` into its
      // file, which must not leak into the second load.
      configDir: Directory('${tmp.path}/etc-$serviceHome'),
      binDir: Directory('${tmp.path}/bin'),
      userHomeDir: Directory('${tmp.path}/home'),
      serviceHomeDir: Directory('${tmp.path}/$serviceHome'),
    );

    final far = pathsWith(serviceHome: 'systemprofile');
    File(far.keysFileFor('@dev').path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(usable);
    final cubit = ConfigCubit(
      ConfigRepository(
        paths: far,
        template: () async => template,
        runner: DirectRunner(),
      ),
    );
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    expect(cubit.state.doc!.keysFile, isNull);
    expect(await cubit.save(), isTrue, reason: cubit.state.error);
    expect(cubit.state.doc!.keysFile, far.keysFileFor('@dev').path);

    // Where the daemon's account is this user (macOS; an adopted Linux
    // unit), the daemon's own ~/.atsign/keys default works: write nothing.
    final near = pathsWith(serviceHome: 'home');
    final cubit2 = ConfigCubit(
      ConfigRepository(
        paths: near,
        template: () async => template,
        runner: DirectRunner(),
      ),
    );
    await cubit2.load();
    cubit2.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit2.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    expect(await cubit2.save(), isTrue, reason: cubit2.state.error);
    expect(cubit2.state.doc!.keysFile, isNull);
  });

  test(
    "a save never names keys the daemon's account cannot read",
    () async {
      // A Linux unit can run as another account (the deb's unit runs as
      // uid 1000). That account may have perfectly good keys of its own in
      // its ~/.atsign/keys, found by the daemon's default exactly because
      // `keys:` is empty; writing this user's path there would point the
      // daemon at a file it cannot open and break it at its next start.
      const nobody = 65534;
      final paths = DaemonPaths.forTest(
        configDir: Directory('${tmp.path}/etc-other'),
        binDir: Directory('${tmp.path}/bin'),
        userHomeDir: Directory('${tmp.path}/home'),
        serviceHomeDir: Directory('${tmp.path}/other-home'),
        serviceUid: nobody,
      );
      final keyfile = File(paths.keysFileFor('@dev').path)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(usableKeys);
      Process.runSync('chmod', ['600', keyfile.path]);
      final cubit = ConfigCubit(
        ConfigRepository(
          paths: paths,
          template: () async => template,
          runner: DirectRunner(),
        ),
      );
      await cubit.load();
      cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
      cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
      expect(await cubit.save(), isTrue, reason: cubit.state.error);
      expect(cubit.state.doc!.keysFile, isNull);

      // Once that account can read the file, a save names it as before.
      Process.runSync('chmod', ['644', keyfile.path]);
      expect(await cubit.save(), isTrue, reason: cubit.state.error);
      expect(cubit.state.doc!.keysFile, keyfile.path);
    },
    skip: Platform.isLinux
        ? false
        : 'POSIX owner/mode semantics: covered on the Linux CI runner',
  );

  test('loads template when no file, saves creates file and backup', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    expect(cubit.state.status, ConfigStatus.ready);
    expect(cubit.state.existed, isFalse);
    expect(cubit.state.isUnconfigured, isTrue);
    // Unconfigured template cannot be saved: validation blocks it.
    expect(await cubit.save(), isFalse);
    expect(repo.file.existsSync(), isFalse);

    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    expect(cubit.state.isDirty, isTrue);
    expect(cubit.state.problems, isEmpty);
    expect(await cubit.save(), isTrue);
    expect(repo.file.existsSync(), isTrue);
    expect(cubit.state.isDirty, isFalse);
    expect(cubit.state.existed, isTrue);

    // Second save makes a backup of the first.
    cubit.setField(ConfigSchema.byOption(SshnpdOption.device), 'pc');
    expect(await cubit.save(), isTrue);
    expect(File('${repo.file.path}.bak').existsSync(), isTrue);
    expect(repo.file.readAsStringSync(), contains('name: pc'));
    expect(File('${repo.file.path}.tmp').existsSync(), isFalse);
  });

  test('atsign fields store @name whatever was typed', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), 'CfgDev');
    expect(cubit.state.doc!.atsign, '@cfgdev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), [
      'client',
      '@Other',
    ]);
    expect(cubit.state.doc!.managers, ['@client', '@other']);
    cubit.setField(ConfigSchema.byOption(SshnpdOption.policyManager), 'pol');
    expect(cubit.state.doc!.policyManager, '@pol');
    // Not an atsign at all: kept as typed so validation can point at it.
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), 'bad name');
    expect(cubit.state.doc!.atsign, 'bad name');
    expect(
      cubit.state.problems.map((p) => p.message).join(),
      contains('bad name'),
    );
  });

  test('invalid manager atsigns and port bounds are reported', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['al!ce']);
    expect(
      cubit.state.problems.map((p) => p.message).join(),
      contains('"al!ce" is not a valid atsign: invalid @sign'),
    );
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@c']);
    expect(cubit.state.problems, isEmpty);
    cubit.setField(ConfigSchema.byOption(SshnpdOption.policyManager), 'a@b');
    expect(cubit.state.problems.map((p) => p.option), [
      SshnpdOption.policyManager,
    ]);
    cubit.setField(ConfigSchema.byOption(SshnpdOption.policyManager), null);

    final port = ConfigSchema.byOption(SshnpdOption.localSshdPort);
    for (final (value, ok) in [
      (0, false),
      (1, true),
      (65535, true),
      (65536, false),
      ('abc', false),
    ]) {
      cubit.setField(port, value);
      expect(
        cubit.state.problems.any((p) => p.option == SshnpdOption.localSshdPort),
        !ok,
        reason: '$value',
      );
    }
  });

  test('device name follows the daemon rule, snakified first', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@c']);
    final device = ConfigSchema.byOption(SshnpdOption.device);
    // What the daemon would accept after snakifying is accepted and stored
    // snakified.
    cubit.setField(device, 'My Laptop');
    expect(cubit.state.doc!.deviceName, 'my_laptop');
    expect(cubit.state.problems, isEmpty);
    cubit.update((d) => d.deviceName = 'Other  PC');
    expect(cubit.state.doc!.deviceName, 'other_pc');
  });

  test('device name follows the daemon rule', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@c']);
    final device = ConfigSchema.byOption(SshnpdOption.device);
    for (final bad in ['x', '-pc', 'a' * 37]) {
      cubit.setField(device, bad);
      expect(
        cubit.state.problems.map((p) => p.option),
        contains(SshnpdOption.device),
        reason: bad,
      );
    }
    cubit.setField(device, 'my-pc');
    expect(cubit.state.problems, isEmpty);
  });

  test('revert restores saved text, replaceYaml reports errors', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.update((d) {
      d.atsign = '@dev';
      d.managers = ['@c'];
    });
    await cubit.save();
    final saved = cubit.state.source;

    cubit.setField(ConfigSchema.byOption(SshnpdOption.device), 'changed');
    expect(cubit.state.isDirty, isTrue);
    cubit.revert();
    expect(cubit.state.source, saved);
    expect(cubit.state.isDirty, isFalse);

    cubit.replaceYaml('atsign: [unclosed');
    expect(cubit.state.yamlError, isNotNull);
    expect(cubit.state.source, saved); // document untouched
    cubit.replaceYaml(
      saved
          .replaceFirst("'@dev'", "'@other'")
          .replaceFirst('"@dev"', '"@other"'),
    );
    expect(cubit.state.yamlError, isNull);
    expect(cubit.state.doc!.atsign, '@other');
  });
}
