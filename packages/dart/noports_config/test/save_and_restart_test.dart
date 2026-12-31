import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:noports_config/features/config/config_repository.dart';
import 'package:noports_config/features/config/cubit/config_cubit.dart';
import 'package:noports_config/features/config/model/config_schema.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/linux_service_manager.dart';
import 'package:noports_config/platform/privileged_runner.dart';
import 'package:noports_core/sshnpd.dart';

/// Records every privileged call and runs it as the current user; the
/// temp dir is ours. Each call stands for one password prompt.
class RecordingRunner extends PrivilegedRunner {
  final scripts = <String>[];

  @override
  Future<String> runShell(String script) async {
    scripts.add(script);
    // -e is stricter than the real runner's plain `sh -c`: a script that
    // passes here cannot be broken by a shell that exits on first error.
    final r = await Process.run('sh', ['-e', '-c', script]);
    if (r.exitCode != 0) throw Exception(r.stderr.toString());
    return r.stdout.toString();
  }

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<bool> alreadyPrivileged() async => false;
}

void main() {
  late Directory tmp;
  late RecordingRunner runner;
  late ConfigRepository repo;
  final template = File('assets/sshnpd.template.yaml').readAsStringSync();

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('noports_config_sr');
    runner = RecordingRunner();
    repo = ConfigRepository(
      paths: DaemonPaths.forTest(
        configDir: Directory('${tmp.path}/etc/noports'),
        binDir: Directory('${tmp.path}/bin'),
        configNeedsPrivileges: true,
      ),
      template: () async => template,
      runner: runner,
      ownerGroup: () => null,
    );
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('save and restart is one privileged call on Linux', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);

    // The unit already runs as this user here; adoption has its own tests.
    final restart = LinuxServiceManager(
      runner: runner,
      appUser: (uid: 1234, name: 'alice', group: 'alice'),
      unitUid: () => 1234,
    ).privilegedRestartScript();
    expect(restart, 'systemctl restart sshnpd');

    // Stand in for systemctl: record that the restart ran after the write.
    final marker = File('${tmp.path}/restarted');
    final ok = await cubit.save(
      andThen: 'echo restarted > ${PrivilegedRunner.q(marker.path)}',
    );
    expect(ok, isTrue);
    expect(runner.scripts, hasLength(1), reason: 'exactly one prompt');
    expect(runner.scripts.single, contains('install -m 640'));
    expect(runner.scripts.single, contains('echo restarted > '));
    expect(repo.file.existsSync(), isTrue);
    expect(marker.existsSync(), isTrue);
  });

  test(
    'paths with a space and a quote survive the shell; .bak is kept',
    () async {
      final odd = Directory("${tmp.path}/it's here/etc noports");
      final repo2 = ConfigRepository(
        paths: DaemonPaths.forTest(
          configDir: odd,
          binDir: Directory('${tmp.path}/bin'),
          configNeedsPrivileges: true,
        ),
        template: () async => template,
        runner: runner,
        ownerGroup: () => null,
      );
      final cubit = ConfigCubit(repo2);
      await cubit.load();
      cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
      cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
      expect(await cubit.save(), isTrue, reason: cubit.state.error);
      expect(repo2.file.existsSync(), isTrue);
      expect(File('${repo2.file.path}.bak').existsSync(), isFalse);

      cubit.setField(ConfigSchema.byOption(SshnpdOption.device), 'pc');
      expect(await cubit.save(), isTrue, reason: cubit.state.error);
      expect(File('${repo2.file.path}.bak').existsSync(), isTrue);
      expect(
        File('${repo2.file.path}.bak').readAsStringSync(),
        isNot(contains('name: pc')),
      );
      expect(repo2.file.readAsStringSync(), contains('name: pc'));
      // Nothing of the staging survives.
      expect(
        Directory.systemTemp.listSync().where(
          (e) => e.path.contains('noports-config-'),
        ),
        isEmpty,
      );
    },
  );

  group('daemon account (systemd User=)', () {
    LinuxServiceManager managerFor({
      required int unitUid,
      String name = 'alice',
      int uid = 1234,
    }) => LinuxServiceManager(
      runner: runner,
      dropInDir: '${tmp.path}/sshnpd.service.d',
      appUser: (uid: uid, name: name, group: name),
      unitUid: () => unitUid,
    );

    test('nothing is added when the unit already runs as this user', () {
      final m = managerFor(unitUid: 1234);
      expect(m.adoptedUser, isNull);
      expect(m.adoptUserScript(), isEmpty);
      expect(
        m.privilegedRestartScript(adoptUser: true),
        'systemctl restart sshnpd',
      );
    });

    test('nothing is added when systemd cannot be asked', () {
      final m = LinuxServiceManager(
        runner: runner,
        appUser: (uid: 1234, name: 'alice', group: 'alice'),
        unitUid: () => null,
      );
      expect(m.adoptedUser, isNull);
      expect(
        m.privilegedRestartScript(adoptUser: true),
        'systemctl restart sshnpd',
      );
    });

    test('without the user saying yes, another account is left alone', () {
      // The unit runs as somebody else; only adoptUser (the user's own
      // answer, see confirmAdoptUser) may change that.
      final m = managerFor(unitUid: 1000);
      expect(m.adoptedUser, 'alice', reason: 'so the UI knows to ask');
      expect(m.privilegedRestartScript(), 'systemctl restart sshnpd');
      expect(
        m.privilegedRestartScript(adoptUser: true),
        isNot('systemctl restart sshnpd'),
      );
    });

    test(
      "the package's User=1000 is replaced in place, like universal.sh",
      () async {
        final m = managerFor(unitUid: 1000);
        expect(m.adoptedUser, 'alice');
        final dir = Directory(m.dropInDir)..createSync(recursive: true);
        final override = File('${dir.path}/override.conf')
          ..writeAsStringSync(
            '# Configuration of sshnpd service\n[Unit]\n\n[Service]\n'
            '# MANDATORY: User to run the daemon as\nUser=1000\n',
          );
        expect(
          m.privilegedRestartScript(adoptUser: true),
          endsWith('&& systemctl daemon-reload && systemctl restart sshnpd'),
        );
        await runner.runShell(m.adoptUserScript());
        final text = override.readAsStringSync();
        expect(text, contains('\nUser=1234\n'), reason: 'the uid, always');
        expect(text, isNot(contains('1000')));
        expect(text, contains('# MANDATORY'), reason: 'edited, not replaced');
      },
    );

    test('a missing override.conf is created', () async {
      final m = managerFor(unitUid: 0);
      await runner.runShell(m.adoptUserScript());
      expect(
        File('${m.dropInDir}/override.conf').readAsStringSync(),
        '[Service]\nUser=1234\n',
      );
    });

    test('a name the shell or systemd could misread falls back to the uid', () {
      final m = managerFor(unitUid: 1000, name: 'Al Ice\$', uid: 4321);
      expect(m.adoptUserScript(), contains('User=4321'));
      expect(m.adoptUserScript(), isNot(contains('Al Ice')));
    });

    test('an account named like a uid is written as its own uid', () {
      // systemd reads User=1000 as uid 1000, never as the account whose
      // name is "1000"; so would chown. The account's real uid says the
      // same thing unambiguously.
      final m = managerFor(unitUid: 0, name: '1000', uid: 4321);
      expect(m.adoptUserScript(), contains('User=4321'));
      expect(m.adoptUserScript(), isNot(contains('User=1000')));
    });

    test('only a name the polkit rule cannot carry skips the script', () {
      LinuxServiceManager real(String name) => LinuxServiceManager(
        runner: runner,
        appUser: (uid: 4321, name: name, group: 'g'),
        unitUid: () => 1000,
      );
      // The script writes uids into User= itself, and polkit compares the
      // account's NAME, so "1000" is a fine rule string for an account
      // named "1000".
      expect(
        real('1000').adoptUserScript(),
        contains(LinuxServiceManager.setServicesUserScript),
      );
      // A name sed or the rule's quotes could misread stays out; the
      // by-hand uid edit still adopts the account, without the rule.
      final hostile = real('Al Ice').adoptUserScript();
      expect(
        hostile,
        isNot(contains(LinuxServiceManager.setServicesUserScript)),
      );
      expect(hostile, contains('User=4321'));
    });

    test('a dotted or capitalised account adopts through the uid', () {
      // systemd before v245 refuses User=John.Smith outright, so the
      // name never goes into a unit; the polkit rule is where it is
      // legal, and the script takes it there.
      final m = managerFor(unitUid: 1000, name: 'John.Smith', uid: 4321);
      expect(m.adoptUserScript(), contains('User=4321'));
      expect(m.adoptUserScript(), isNot(contains('John.Smith')));
      expect(LinuxServiceManager.ruleSafeName('John.Smith'), isTrue);
    });

    test("on the real unit path the package's set-services-user.sh is "
        'preferred, with the by-hand edit as the fallback', () {
      // No dropInDir override: the real /etc path, where the script works.
      final m = LinuxServiceManager(
        runner: runner,
        appUser: (uid: 1234, name: 'alice', group: 'alice'),
        unitUid: () => 1000,
      );
      final script = m.adoptUserScript();
      expect(script, contains(LinuxServiceManager.setServicesUserScript));
      // The script takes the NAME and resolves the uid itself: `id` reads
      // a numeric argument as a name first, so handing it a uid would pick
      // the wrong account exactly when one is named like a number.
      expect(
        script,
        contains(
          '${PrivilegedRunner.q(LinuxServiceManager.setServicesUserScript)} '
          "'alice'",
        ),
        reason: 'the script takes the name',
      );
      expect(script, contains('User=1234'), reason: 'fallback stays');
      // An installed script can be older than this app and refuse a name
      // the new rules accept; its refusal falls back to the by-hand edit.
      expect(
        script,
        contains("'alice' || { mkdir"),
        reason: 'a script refusal still adopts, by hand',
      );
      // A test directory never reaches the script, which only knows /etc.
      expect(
        managerFor(unitUid: 1000).adoptUserScript(),
        isNot(contains(LinuxServiceManager.setServicesUserScript)),
      );
    });

    test('the combined save carries the adoption in the one call', () async {
      final m = managerFor(unitUid: 1000);
      final cubit = ConfigCubit(repo);
      await cubit.load();
      cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
      cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
      // Only the adoption half can run here; stand in for systemctl.
      final ok = await cubit.save(andThen: '${m.adoptUserScript()} && true');
      expect(ok, isTrue, reason: cubit.state.error);
      expect(runner.scripts, hasLength(1), reason: 'still one prompt');
      expect(
        File('${m.dropInDir}/override.conf').readAsStringSync(),
        contains('User=1234'),
      );
    });
  });

  test(
    'with a group, the one call also sets root:<group> 640 on file and backup',
    () async {
      final recorder = RecordingRunner();
      final repo3 = ConfigRepository(
        paths: DaemonPaths.forTest(
          configDir: Directory('${tmp.path}/etc/noports'),
          binDir: Directory('${tmp.path}/bin'),
          configNeedsPrivileges: true,
        ),
        template: () async => template,
        runner: recorder,
        ownerGroup: () => 'alice',
      );
      final cubit = ConfigCubit(repo3);
      await cubit.load();
      cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
      cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
      // chown to root fails for a non-root test, which is the point: the
      // call must stop there rather than carry on.
      expect(await cubit.save(), isFalse);
      expect(recorder.scripts, hasLength(1));
      expect(recorder.scripts.single, contains("chown root:'alice'"));
      expect(recorder.scripts.single, contains('chmod 640'));
      expect(recorder.scripts.single, contains(r'"$f" || exit 1'));
    },
  );

  test('a plain save stays a single call with nothing appended', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    expect(await cubit.save(), isTrue);
    expect(runner.scripts, hasLength(1));
    expect(runner.scripts.single, isNot(contains('&& systemctl')));
  });

  test(
    'a failed restart is reported apart from the save, which stands',
    () async {
      final cubit = ConfigCubit(repo);
      await cubit.load();
      cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
      cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
      final ok = await cubit.save(andThen: 'echo boom >&2; exit 3');
      // The file was written before the restart failed: that is a saved
      // configuration with a service problem, not "could not save".
      expect(ok, isTrue);
      expect(repo.file.existsSync(), isTrue);
      expect(cubit.state.savedSource, cubit.state.doc!.source);
      expect(cubit.state.error, contains('boom'));
    },
  );

  test('a save refuses to write over an outside change unasked', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    expect(await cubit.save(), isTrue);
    expect(await cubit.changedOnDisk(), isFalse);
    // An editor or a package upgrade touches the file behind the app. The
    // gate lives in save() itself, so the wizard and the Keys tab are
    // covered too, not only the Configuration tab's button.
    repo.file.writeAsStringSync(
      '${repo.file.readAsStringSync()}\n# edited outside\n',
    );
    expect(await cubit.changedOnDisk(), isTrue);
    cubit.setField(ConfigSchema.byOption(SshnpdOption.device), 'pc2');
    expect(await cubit.save(), isFalse);
    expect(cubit.state.error, contains(ConfigCubit.changedOnDiskError));
    expect(
      repo.file.readAsStringSync(),
      contains('# edited outside'),
      reason: 'the outside edit is still there',
    );
    // Told to overwrite, it writes.
    expect(await cubit.save(overwrite: true), isTrue);
    expect(repo.file.readAsStringSync(), isNot(contains('# edited outside')));
    expect(repo.file.readAsStringSync(), contains('name: pc2'));
  });

  test(
    'a value the daemon would refuse blocks the save, in its words',
    () async {
      final cubit = ConfigCubit(repo);
      await cubit.load();
      // The form has no rule against a newline in an ssh permissions entry;
      // the daemon does (each entry becomes one authorized_keys line). The
      // save must fail with the daemon's refusal, not write the file.
      cubit.replaceYaml(r'''
atsign:
  atsign: "@dev"
access:
  managers:
    - "@client"
ssh:
  publickey-permissions:
    - "pty\npermitopen=\"host:22\""
''');
      expect(cubit.state.yamlError, isNull);
      expect(cubit.state.problems, isEmpty, reason: 'the form sees nothing');
      expect(await cubit.save(), isFalse);
      expect(cubit.state.error, contains('sshnpd would refuse'));
      expect(
        cubit.state.error,
        isNot(contains(Directory.systemTemp.path)),
        reason: 'the staged copy is nameless to the user',
      );
      expect(repo.file.existsSync(), isFalse, reason: 'nothing was written');
    },
  );

  test('a "~" keys path is refused before it reaches the daemon', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    // The shell expands "~"; the daemon opens the path as written.
    cubit.update((d) => d.keysFile = '~/.atsign/keys/@dev_key.atKeys');
    expect(await cubit.save(), isFalse);
    expect(
      cubit.state.problems.map((p) => p.message).join('\n'),
      contains('does not expand "~"'),
    );
    expect(repo.file.existsSync(), isFalse, reason: 'nothing was written');
  });

  test('a file created behind the app is an outside change too', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    expect(cubit.state.savedSource, isNull, reason: 'no file was loaded');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    // A package install writes the file while the app sits on the wizard:
    // no baseline, but writing over it unasked still loses somebody's work.
    repo.file.parent.createSync(recursive: true);
    repo.file.writeAsStringSync('atsign:\n  atsign: "@theirs"\n');
    expect(await cubit.save(), isFalse);
    expect(cubit.state.error, contains(ConfigCubit.changedOnDiskError));
    expect(repo.file.readAsStringSync(), contains('@theirs'));
    expect(await cubit.save(overwrite: true), isTrue);
    expect(repo.file.readAsStringSync(), contains('@dev'));
  });

  test('a second save during the first is refused, not run twice', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    // The gates await the disk before anything is written: without the
    // in-flight guard a double-click passed every gate twice and wrote
    // (and, installed, prompted for a password) twice.
    final first = cubit.save(andThen: 'true');
    final second = cubit.save(andThen: 'true');
    expect(await second, isFalse);
    expect(await first, isTrue);
    expect(runner.scripts, hasLength(1), reason: 'one write, one prompt');
    expect(cubit.saveInFlight, isFalse);
  });

  test('a failed attempt does not leave its error for the next one', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    expect(await cubit.save(), isTrue);
    repo.file.writeAsStringSync(
      '${repo.file.readAsStringSync()}\n# edited outside\n',
    );
    expect(await cubit.save(), isFalse);
    expect(cubit.state.error, contains(ConfigCubit.changedOnDiskError));
    // The next attempt fails at an earlier gate. That gate used to return
    // false without emitting, so a recovery loop reading [state.error]
    // saw the changed-on-disk text again and popped the wrong dialog.
    cubit.update((d) => d.keysFile = '~/.atsign/keys/@dev_key.atKeys');
    expect(await cubit.save(overwrite: true), isFalse);
    expect(
      cubit.state.error,
      isNot(contains(ConfigCubit.changedOnDiskError)),
      reason: 'each attempt speaks for itself',
    );
    expect(cubit.state.error, contains('problems'));
  });

  test('the YAML tab holding unparseable text blocks a save', () async {
    final cubit = ConfigCubit(repo);
    await cubit.load();
    cubit.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@dev');
    cubit.setField(ConfigSchema.byOption(SshnpdOption.managers), ['@client']);
    cubit.replaceYaml('atsign: [unclosed');
    expect(cubit.state.yamlError, isNotNull);
    expect(await cubit.save(), isFalse);
    expect(cubit.state.error, contains('does not parse'));
    expect(repo.file.existsSync(), isFalse, reason: 'nothing was written');
  });
}
