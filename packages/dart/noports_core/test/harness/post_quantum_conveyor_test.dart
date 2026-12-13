/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth.dart' show CryptographicMaterialRole;
import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:noports_core/commands.dart';
import 'package:noports_core/npt.dart';
import 'package:noports_core/src/commands/at_activate/at_activate.dart'
    show conveyorAskInterval, conveyorUsage;
import 'package:noports_core/src/commands/utils/enrolling_posture.dart'
    show ApproverClientOpener;
import 'package:noports_core/src/common/post_quantum.dart'
    show postQuantumStartUpLimit;
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

const String alice = NoPortsHarness.clientAtSign;
const String bob = NoPortsHarness.daemonAtSign;
const String relay = NoPortsHarness.relayAtSign;
const Timeout long = Timeout(Duration(seconds: 150));
const String ready =
    'Ready: other keyfiles of $alice can now start NoPorts v6; keep this'
    ' running until each has run v6 once, then press Ctrl-C';

String minted(String namespace) =>
    'Minted $alice\'s post-quantum key at "$namespace"';

String waitingFor(String namespace) =>
    'Waiting for "$namespace": this keyfile does not hold the private half of'
    ' $alice\'s key there; run any NoPorts v6 client on the keyfile that first'
    ' ran v6';

String answering(String enrollmentId, String namespace) =>
    'Enrollment $enrollmentId asked for the private half of $alice\'s key at'
    ' "$namespace"';

/// Keeps everything written to it.
class _Written implements Stdout {
  final StringBuffer text = StringBuffer();

  List<String> get lines => const LineSplitter().convert(text.toString());

  /// When each line written with [writeln] was written.
  final Map<String, DateTime> writtenAt = {};

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) {
    writtenAt.putIfAbsent('$object', DateTime.now);
    text.writeln(object);
  }

  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      text.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => text.writeCharCode(charCode);

  @override
  void add(List<int> data) => text.write(utf8.decode(data));

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A conveyor running in this process: what it prints, and its exit code
/// once [stop] has sent it an interrupt.
class _Conveyor {
  _Conveyor(this.exitCode, this.out, this.err, this._signals);

  final Future<int> exitCode;
  final _Written out;
  final _Written err;
  final StreamController<ProcessSignal> _signals;

  /// Sends it an interrupt and answers its exit code, failing when it has
  /// not exited within [limit].
  Future<int> stop({Duration limit = const Duration(seconds: 30)}) {
    _signals.add(ProcessSignal.sigint);
    return exitCode.timeout(limit);
  }
}

/// Waits until [holds] answers true, checking every 100 milliseconds for at
/// most [limit], and fails naming [what] when it never does.
Future<void> until(
  FutureOr<bool> Function() holds,
  String what, {
  Duration limit = const Duration(seconds: 60),
}) async {
  final watch = Stopwatch()..start();
  while (!await holds()) {
    if (watch.elapsed > limit) fail('$what did not happen within $limit');
    await Future.delayed(const Duration(milliseconds: 100));
  }
}

/// The kids of the namespace privates [keys] holds for [namespace].
Set<String> privatesFor(AtKeys keys, String namespace) => {
  for (final material in keys.atSignKeys)
    if (material.role == CryptographicMaterialRole.privateDecapsulation &&
        material.keyId.startsWith('nskey.$namespace.'))
      material.keyId.substring('nskey.$namespace.'.length),
};

/// The KEMs [atSign]'s key at [namespace] offers, or null when it publishes
/// none there.
Set<String>? publishedAt(FakeAtServer server, String atSign, String namespace) {
  final record = server[atSign].recordAt('public:__nskey.$namespace$atSign');
  if (record == null) return null;
  final Map envelope = jsonDecode(record.value);
  final Map payload = jsonDecode(
    utf8.decode(base64Url.decode(base64Url.normalize(envelope['payload']))),
  );
  return {for (final key in payload['keys'] as List) key['alg'] as String};
}

/// The namespaces [atSign] has published a post-quantum key at.
Set<String> namespacesOf(FakeAtServer server, String atSign) => {
  for (final w in server[atSign].writes)
    if (RegExp('^public:__nskey\\.(.+)$atSign\$').firstMatch(w) case final m?)
      m.group(1)!,
};

void main() {
  late NoPortsHarness harness;
  late FakeAtSign fake;

  /// The clients the conveyor opened.
  final List<AtClient> opened = [];

  setUp(() {
    harness = NoPortsHarness.create();
    fake = harness.server[alice];
    addTearDown(() => conveyorAskInterval = const Duration(seconds: 60));
  });

  tearDown(() async {
    for (final client in opened) {
      await client.stop();
    }
    opened.clear();
  });

  /// The client the conveyor runs on, opened on the harness's atServer as
  /// at_client_cli's `createAtClient` opens it.
  Future<AtClient> openOnFake({
    required String atSign,
    String? atKeysFilePath,
    String? rootDomain,
    String? passPhrase,
    PqPosture? posture,
    bool waitForPqStartup = true,
    int maxConnectAttempts = 5,
    String? appName,
    String? appVersion,
  }) async {
    final client = await Atsign(atSign).open(
      keys: CliKeys.fileFor(
        atSign,
        path: atKeysFilePath,
        passPhrase: passPhrase,
      ),
      preference: AuthCliArgs.preferenceUnder(posture)
        ..namespace = auth_cli.commandNamespace
        ..rootDomain = 'fake.atserver.test'
        ..notificationReplay = const NotificationReplay.connect()
        ..atClientParticulars = (AtClientParticulars()
          ..appName = appName
          ..appVersion = appVersion),
      storage: InMemoryAtClientStorage(atSign: atSign),
      lookUps: harness.server.lookUps,
      secondaryAddressFinder: harness.server.addressFinder,
      serviceFactory: harness.server.serviceFactory,
    );
    opened.add(client);
    if (waitForPqStartup) await auth_cli.awaitStartupTail(client);
    return client;
  }

  /// A keyfile, at [name] in the harness's home, holding [enrollment]'s keys,
  /// recording its grants when [recordsGrants].
  Future<String> keyfileOf(
    FakeEnrollment enrollment, {
    String name = 'conveyor.atKeys',
    bool recordsGrants = false,
  }) async {
    final file = path.join(harness.home.path, name);
    enrollment.keysRecordGrants = recordsGrants;
    await FileAtKeysIo(filePath: (_) => file).write(alice, enrollment.keys);
    return file;
  }

  /// An approved enrollment of [alice] granted [grants].
  FakeEnrollment enrolled(String device, Map<String, String> grants) =>
      fake.enroll(appName: 'noports', deviceName: device, namespaces: grants);

  /// Starts `at_activate conveyor` on [keyfile] against the harness's
  /// atServer, its clients opened by [openClient] when given.
  ///
  /// Every command names an atDirectory on this machine that refuses
  /// connections, so a command that reached at_client_cli's own connections
  /// fails here instead of asking at_client_cli's default atDirectory.
  _Conveyor conveyor(
    String keyfile, {
    List<String> options = const [],
    ApproverClientOpener? openClient,
  }) {
    final out = _Written();
    final err = _Written();
    final signals = StreamController<ProcessSignal>.broadcast();
    addTearDown(signals.close);
    final exitCode = IOOverrides.runZoned(
      () => runAtActivate(
        [
          'conveyor',
          '-a',
          alice,
          '-k',
          keyfile,
          ...options,
          '-r',
          'localhost:1',
        ],
        program: 'atsc.at_activate',
        programVersion: 'test',
        openClient: openClient ?? openOnFake,
        stopSignals: signals.stream,
      ),
      stdout: () => out,
      stderr: () => err,
    );
    return _Conveyor(exitCode, out, err, signals);
  }

  /// Waits for [running] to print [line], failing with what it printed when
  /// it does not within [limit].
  Future<void> printed(
    _Conveyor running,
    String line, {
    Duration limit = const Duration(seconds: 60),
  }) async {
    var exited = false;
    unawaited(running.exitCode.whenComplete(() => exited = true));
    await until(
      () {
        if (exited && !running.out.lines.contains(line)) {
          fail(
            'the conveyor exited without printing "$line"; it printed'
            ' ${running.out.lines} and on stderr ${running.err.lines}',
          );
        }
        return running.out.lines.contains(line);
      },
      'the conveyor printing "$line" (it printed ${running.out.lines})',
      limit: limit,
    );
  }

  /// The client the conveyor runs at the post-quantum posture.
  AtClientImpl conveyorClient() =>
      opened.lastWhere((c) => c.getPreferences()!.posture.configuresPqProviders)
          as AtClientImpl;

  /// A v6 client of [alice] from [keys], started allowing legacy encryption when [flag],
  /// its start-up complete.
  Future<AtClient> v6Client(
    WrittenAtKeysIo keys, {
    String namespace = 'sshnp',
    List<String> publishes = clientPostQuantumNamespaces,
    bool flag = false,
  }) async {
    final client = await harness.openClient(
      alice,
      namespace: namespace,
      keys: keys,
      postQuantum: PostQuantumOptions(allowLegacyEncryption: flag),
    );
    await completePostQuantumStartUp(
      client,
      program: 'client',
      publishes: publishes,
    );
    return client;
  }

  /// The commands the fake did not understand.
  Iterable<String> unhandled() => harness.server.unhandled;

  group('44. The conveyor publishes the keys NoPorts clients need when nobody'
      ' has', () {
    for (final (row, keyfile) in <(String, Future<String> Function())>[
      (
        'primary keys',
        () => keyfileOf(harness.server[alice].primaryEnrollment),
      ),
      (
        'an enrollment granted "*" and "__manage", its grants not in its'
            ' keyfile',
        () => keyfileOf(fake.firstEnrollment),
      ),
      (
        'an enrollment granted "sshnp" and "sshrvd", its grants in its'
            ' keyfile',
        () => keyfileOf(
          enrolled('conveyor', {'sshnp': 'rw', 'sshrvd': 'rw'}),
          recordsGrants: true,
        ),
      ),
    ]) {
      test('44. The conveyor publishes the keys NoPorts clients need when'
          ' nobody has: $row', () async {
        final file = await keyfile();
        expect(
          namespacesOf(harness.server, alice),
          isEmpty,
          reason: 'no program of $alice has run v6',
        );

        final running = conveyor(file);
        await printed(running, ready);

        expect(running.out.lines, [minted('sshnp'), minted('sshrvd'), ready]);
        for (final namespace in clientPostQuantumNamespaces) {
          expect(publishedAt(harness.server, alice, namespace), {
            'ml-kem-1024',
            'x-wing',
          }, reason: 'its key at $namespace holds the KEMs of scenario 3');
        }
        expect(
          namespacesOf(
            harness.server,
            alice,
          ).where((n) => n.endsWith('.sshnp') || n.endsWith('.sshrvd')),
          isEmpty,
          reason: 'it mints at no device namespace',
        );
        final keys = await FileAtKeysIo(filePath: (_) => file).read(alice);
        for (final namespace in clientPostQuantumNamespaces) {
          expect(
            privatesFor(keys, namespace),
            hasLength(2),
            reason: 'its keyfile holds both private halves at $namespace',
          );
        }

        expect(await running.stop(), 0);
        expect(unhandled(), isEmpty);
      }, timeout: long);
    }
  });

  test('45. The conveyor asks for a key it does not hold, and says what it is'
      ' waiting for', () async {
    expect(
      conveyorAskInterval,
      const Duration(seconds: 60),
      reason: 'it asks again every 60 seconds',
    );
    conveyorAskInterval = const Duration(seconds: 2);
    final firstKeys = FileAtKeysIo(
      filePath: (_) => path.join(harness.home.path, 'first.atKeys'),
    );
    await firstKeys.write(alice, fake.firstEnrollment.keys);
    final first = await v6Client(firstKeys, publishes: ['sshnp']);
    final held = privatesFor(await firstKeys.read(alice), 'sshnp');
    expect(held, isNotEmpty);
    await first.stop();

    final file = await keyfileOf(
      enrolled('conveyor', {'*': 'rw', '__manage': 'rw'}),
    );
    final running = conveyor(file);
    await printed(running, waitingFor('sshnp'));
    int asked() =>
        fake.writes.where((w) => w.endsWith('.__ssenv.sshnp$alice')).length;
    await until(() => asked() >= 1, 'the conveyor asking for it');
    final askedAtFirst = asked();
    await Future.delayed(conveyorAskInterval * 2.5);
    expect(
      asked(),
      greaterThanOrEqualTo(askedAtFirst + 2),
      reason: 'it asks again every ${conveyorAskInterval.inSeconds} seconds',
    );
    expect(running.out.lines, [waitingFor('sshnp'), minted('sshrvd')]);
    conveyorAskInterval = const Duration(minutes: 5);
    final askedBefore = asked();
    await until(
      () => asked() > askedBefore,
      'the conveyor asking once more, then not for five minutes',
      limit: const Duration(seconds: 10),
    );

    final began = DateTime.now();
    final again = await harness.openClient(
      alice,
      namespace: 'sshnp',
      keys: firstKeys,
      postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
    );
    await (again as AtClientImpl).pqBootstrap!.startupComplete;
    final startedUp = DateTime.now();
    await printed(running, ready, limit: const Duration(seconds: 20));
    final readyAt = running.out.writtenAt[ready]!;
    // ignore: avoid_print
    print(
      'Conveyor timing: the holder\'s start-up took'
      ' ${startedUp.difference(began).inMilliseconds} ms; the conveyor printed'
      ' Ready ${readyAt.difference(began).inMilliseconds} ms after the holder'
      ' began, ${readyAt.difference(startedUp).inMilliseconds} ms after its'
      ' start-up completed',
    );
    expect(
      privatesFor(
        await FileAtKeysIo(filePath: (_) => file).read(alice),
        'sshnp',
      ),
      held,
      reason: 'the conveyor holds the private half',
    );

    expect(await running.stop(), 0);
    expect(unhandled(), isEmpty);
  }, timeout: long);

  test('45. The conveyor asks for a key it does not hold, and says what it is'
      ' waiting for: asking again only every interval, not when another key'
      ' arrives', () async {
    conveyorAskInterval = const Duration(minutes: 5);
    final holderKeys = InMemoryAtKeysIo.holding(
      alice,
      fake.firstEnrollment.keys,
    );
    await (await v6Client(holderKeys, publishes: ['sshnp'])).stop();
    final relayKeys = InMemoryAtKeysIo.holding(
      alice,
      enrolled('relays', {'sshrvd': 'rw'}).keys,
    );
    await (await v6Client(
      relayKeys,
      namespace: 'sshrvd',
      publishes: ['sshrvd'],
    )).stop();
    final int conveyorFrom = harness.server.connections.length;
    int conveyorTo = -1;
    int asksAtSshrvd() => [
      for (final c in harness.server.connections.sublist(
        conveyorFrom,
        conveyorTo < 0 ? null : conveyorTo,
      ))
        for (final command in c.commands)
          if (command.startsWith('update:') &&
              command.contains('.__ssenv.sshrvd$alice'))
            command,
    ].length;

    final file = await keyfileOf(
      enrolled('conveyor', {'*': 'rw', '__manage': 'rw'}),
    );
    final running = conveyor(file);
    await printed(running, waitingFor('sshrvd'));
    await until(() => asksAtSshrvd() > 0, 'the conveyor asking at "sshrvd"');
    var asked = asksAtSshrvd();
    await until(() {
      final now = asksAtSshrvd();
      final settled = now == asked;
      asked = now;
      return settled;
    }, 'its first asks settling');
    await Future.delayed(const Duration(seconds: 2));
    asked = asksAtSshrvd();

    conveyorTo = harness.server.connections.length;
    await v6Client(holderKeys, publishes: ['sshnp']);
    await until(
      () async => privatesFor(
        await FileAtKeysIo(filePath: (_) => file).read(alice),
        'sshnp',
      ).isNotEmpty,
      'the key at "sshnp" arriving from the enrollment that holds it',
    );
    await Future.delayed(const Duration(seconds: 3));

    expect(
      asksAtSshrvd(),
      asked,
      reason:
          'the key at "sshnp" arriving does not make it ask again at'
          ' "sshrvd"',
    );
    expect(await running.stop(), 0);
  }, timeout: long);

  test('46. A keyfile\'s first v6 session opens while the conveyor'
      ' runs', () async {
    final echo = await startEchoServer();
    await harness.startRelay();
    await harness.startDaemon(
      permitOpen: ['127.0.0.1:${echo.port}', 'localhost:22'],
      device: 'pump',
      enrollment: harness.server[bob].enroll(
        appName: 'noports',
        deviceName: 'pump',
        namespaces: const {
          'pump.sshnp': 'rw',
          'pump.devices.policy.sshnp': 'rw',
          'pump.sessions.relays.sshnp': 'rw',
        },
      ),
      managerAtsigns: [alice],
      postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
      addSshPublicKeys: true,
    );

    final conveyorFile = await keyfileOf(fake.firstEnrollment);
    final running = conveyor(conveyorFile);
    await printed(running, ready);
    final conveyed = await FileAtKeysIo(
      filePath: (_) => conveyorFile,
    ).read(alice);

    final clientKeys = FileAtKeysIo(
      filePath: (_) => path.join(harness.home.path, 'client.atKeys'),
    );
    await clientKeys.write(
      alice,
      enrolled('client', {'sshnp': 'rw', 'sshrvd': 'rw'}).keys,
    );
    expect(
      privatesFor(await clientKeys.read(alice), 'sshnp'),
      isEmpty,
      reason: 'the keyfile has never run v6',
    );
    final client = await v6Client(clientKeys, flag: true);

    for (final namespace in clientPostQuantumNamespaces) {
      await until(
        () async =>
            privatesFor(await clientKeys.read(alice), namespace).length ==
            privatesFor(conveyed, namespace).length,
        'the client\'s keyfile holding the private halves at $namespace',
      );
      expect(
        privatesFor(await clientKeys.read(alice), namespace),
        privatesFor(conveyed, namespace),
        reason: 'the conveyor sent it the private halves at $namespace',
      );
      await printed(running, answering(client.enrollmentId!, namespace));
    }

    final npt = Npt.create(
      params: NptParams(
        clientAtSign: alice,
        sshnpdAtSign: bob,
        srvdAtSign: relay,
        remoteHost: '127.0.0.1',
        remotePort: echo.port,
        device: 'pump',
        localPort: 0,
        localHost: '127.0.0.1',
        inline: true,
        timeout: const Duration(seconds: 30),
        relayAuthMode: RelayAuthMode.escr,
      ),
      atClient: client,
    );
    addTearDown(npt.close);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      await npt.run(),
    );
    addTearDown(socket.destroy);
    final echoed = StringBuffer();
    final arrived = Completer<void>();
    const message = 'first v6 session';
    socket.listen((bytes) {
      echoed.write(utf8.decode(bytes));
      if (echoed.length >= message.length && !arrived.isCompleted) {
        arrived.complete();
      }
    });
    socket.write(message);
    await arrived.future.timeout(const Duration(seconds: 10));
    expect(echoed.toString(), message, reason: 'the session opens');

    final relayAnswer = client.notificationService
        .subscribe(regex: r'answer\.sshrvd', shouldDecrypt: true)
        .first;
    final peer = await harness.openClient(
      bob,
      namespace: 'sshrvd',
      postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
    );
    await (peer as AtClientImpl).pqBootstrap!.startupComplete;
    await peer.notificationService.notify(
      NotificationParams.forUpdate(
        AtKey()
          ..key = 'answer'
          ..namespace = 'sshrvd'
          ..sharedBy = bob
          ..sharedWith = alice,
        value: 'sealed to $alice at sshrvd',
      ),
      waitForFinalDeliveryStatus: false,
      checkForFinalDeliveryStatus: false,
    );
    expect(
      (await relayAnswer.timeout(const Duration(seconds: 30))).value,
      'sealed to $alice at sshrvd',
      reason: 'it opens what a peer seals to its key at "sshrvd"',
    );
    final conveyance = harness.server[alice].received.lastWhere(
      (n) => n.from == bob && n.key.contains('.__ck.'),
    );
    expect(
      (conveyance.metadata!['appMetadata'] as Map)['ns'],
      'sshrvd',
      reason: 'the peer sealed its content key to the key at "sshrvd"',
    );

    expect(await running.stop(), 0);
    expect(unhandled(), isEmpty);
  }, timeout: long);

  group('47. The conveyor does not start on a keyfile that could not'
      ' answer', () {
    for (final (access, grants, recordsGrants) in [
      ('read-write "sshnp" only', {'sshnp': 'rw'}, false),
      ('read-only "sshnp" and "sshrvd"', {'sshnp': 'r', 'sshrvd': 'r'}, true),
      ('read-write "pump.sshnp" only', {'pump.sshnp': 'rw'}, false),
    ]) {
      test('47. The conveyor does not start on a keyfile that could not'
          ' answer: $access', () async {
        final enrollment = enrolled('conveyor', grants);
        final file = await keyfileOf(enrollment, recordsGrants: recordsGrants);
        final running = conveyor(file);

        expect(await running.exitCode.timeout(const Duration(seconds: 60)), 1);
        expect(
          running.err.text.toString(),
          contains(
            'The conveyor needs read-write access to "sshnp" and "sshrvd";'
            ' this keyfile\'s enrollment has'
            ' ${grants.entries.map((g) => '${g.key}:${g.value}').join(', ')}',
          ),
        );
        expect(running.out.lines, isEmpty);
        expect(
          namespacesOf(harness.server, alice),
          isEmpty,
          reason: '$alice publishes no key',
        );
        expect(
          fake.enrollments.values.where(
            (e) => e.retrofitPredecessor == enrollment,
          ),
          isEmpty,
          reason: 'its keyfile was not moved to a post-quantum enrollment',
        );
        expect(
          opened.where(
            (c) => c.getPreferences()!.posture.configuresPqProviders,
          ),
          isEmpty,
          reason: 'it opened no client at a post-quantum posture',
        );
        expect(
          opened,
          hasLength(recordsGrants ? 0 : 1),
          reason: recordsGrants
              ? 'its keyfile says what its enrollment may do'
              : 'it asked the atServer what its enrollment may do',
        );
        expect(unhandled(), isEmpty);
      }, timeout: long);
    }
  });

  test('48. The conveyor approves nothing', () async {
    fake.passcodes.add('ABC123');
    final running = conveyor(await keyfileOf(fake.firstEnrollment));
    await printed(running, ready);
    final announced = conveyorClient().notificationService
        .subscribe(regex: r'\.new\.enrollments\.__manage', shouldDecrypt: false)
        .first;

    FakeEnrollment? filed;
    fake.onEnrollmentRequest = (request) async {
      filed = request;
      final AtNotification announcement = await announced.timeout(
        const Duration(seconds: 20),
      );
      expect(
        announcement.key,
        startsWith('${request.id}.new.enrollments.__manage'),
        reason: 'the request was announced to the running conveyor',
      );
      await Future.delayed(const Duration(seconds: 5));
      expect(request.status, 'pending', reason: 'the request stays pending');
      request.status = 'denied';
    };
    final requested = await IOOverrides.runZoned(
      () => runAtActivate(
        [
          'enroll',
          '-a',
          alice,
          '-k',
          path.join(harness.home.path, 'requested.atKeys'),
          '-s',
          'ABC123',
          '-p',
          'noports',
          '-d',
          'pump',
          '-n',
          'sshnp:rw',
          '-r',
          'localhost:1',
        ],
        program: 'atsc.at_activate',
        programVersion: 'test',
        settings: (settings) => _OnFake(settings, harness.server),
      ),
      stderr: () => _Written(),
      stdout: () => _Written(),
    );
    expect(filed, isNotNull, reason: 'an enrollment request arrived');
    expect(requested, isNot(0), reason: 'the request was never approved');
    expect(filed!.status, 'denied', reason: 'only the test decided it');
    expect(
      running.out.lines.where((l) => l.startsWith('Enrollment ')),
      isEmpty,
    );

    expect(await running.stop(), 0);
  }, timeout: long);

  test('49. The conveyor answers only enrollments of its own Atsign that have'
      ' access to the key', () async {
    final running = conveyor(await keyfileOf(fake.firstEnrollment));
    await printed(running, ready);
    final conveyorKeys = await FileAtKeysIo(
      filePath: (_) => path.join(harness.home.path, 'conveyor.atKeys'),
    ).read(alice);
    final sshnpKids = privatesFor(conveyorKeys, 'sshnp');
    expect(sshnpKids, isNotEmpty, reason: 'it holds the key at "sshnp"');

    final otherKeys = InMemoryAtKeysIo.holding(
      alice,
      enrolled('relays', {'sshrvd': 'rw'}).keys,
    );
    final other = await v6Client(otherKeys, namespace: 'sshrvd', publishes: []);
    final sshrvdKids = privatesFor(conveyorKeys, 'sshrvd');
    await until(
      () async =>
          privatesFor(await otherKeys.read(alice), 'sshrvd').length ==
          sshrvdKids.length,
      'the conveyor answering the enrollment\'s request at "sshrvd", which it'
      ' may read',
    );
    expect(privatesFor(await otherKeys.read(alice), 'sshrvd'), sshrvdKids);
    await printed(running, answering(other.enrollmentId!, 'sshrvd'));

    final sharing = (other as AtClientImpl).pqBootstrap!.sharing;
    int sentAtSshnp() =>
        fake.writes.where((w) => w.endsWith('.__ssenv.sshnp$alice')).length;
    Iterable<String> linesNamingIt() =>
        running.out.lines.where((l) => l.contains(other.enrollmentId!));
    final sentBefore = sentAtSshnp();
    final linesBefore = linesNamingIt().length;

    await expectLater(
      sharing.requestSecretsFromNamespace('sshnp', namePrefix: '__nskey.'),
      throwsA(
        predicate(
          (e) => '$e'.contains('not authorised for namespace "sshnp"'),
          'the atServer refusing it the roster at "sshnp"',
        ),
      ),
      reason: 'it may not ask at "sshnp"',
    );

    final arrived = conveyorClient().pqBootstrap!.sharing.receivedEnvelopes
        .firstWhere(
          (e) =>
              e.fromEnrollmentId == other.enrollmentId &&
              e.payload['kind'] == 'request' &&
              (e.payload['want'] as List?)?.contains(
                    '__nskey.${sshnpKids.first}',
                  ) ==
                  true,
        );
    expect(
      await sharing.requestSecretsFromNamespace(
        'sshrvd',
        names: [for (final kid in sshnpKids) '__nskey.$kid'],
      ),
      1,
      reason: 'it asks the conveyor, at "sshrvd", for the key at "sshnp"',
    );
    await arrived.timeout(const Duration(seconds: 20));
    await Future.delayed(const Duration(seconds: 5));

    expect(sentAtSshnp(), sentBefore, reason: 'the conveyor sends it nothing');
    expect(
      linesNamingIt(),
      hasLength(linesBefore),
      reason: 'it prints no answer to that request',
    );
    expect(privatesFor(await otherKeys.read(alice), 'sshnp'), isEmpty);
    expect(
      running.out.lines,
      isNot(contains(answering(other.enrollmentId!, 'sshnp'))),
    );

    expect(await running.stop(), 0);
  }, timeout: long);

  test('the conveyor answers a request only when the answer policy its client'
      ' already had answers it, and says so only then', () async {
    final List<String> consulted = [];
    var answer = false;
    Future<AtClient> openWithPolicy({
      required String atSign,
      String? atKeysFilePath,
      String? rootDomain,
      String? passPhrase,
      PqPosture? posture,
      bool waitForPqStartup = true,
      int maxConnectAttempts = 5,
      String? appName,
      String? appVersion,
    }) async {
      final client = await openOnFake(
        atSign: atSign,
        atKeysFilePath: atKeysFilePath,
        rootDomain: rootDomain,
        passPhrase: passPhrase,
        posture: posture,
        waitForPqStartup: waitForPqStartup,
        maxConnectAttempts: maxConnectAttempts,
        appName: appName,
        appVersion: appVersion,
      );
      if (posture?.configuresPqProviders == true) {
        (client as AtClientImpl).pqBootstrap!.sharing.answerSecretRequests =
            (request, requester) {
              consulted.add(request.fromEnrollmentId);
              return answer;
            };
      }
      return client;
    }

    final running = conveyor(
      await keyfileOf(fake.firstEnrollment),
      openClient: openWithPolicy,
    );
    await printed(running, ready);
    final otherKeys = InMemoryAtKeysIo.holding(
      alice,
      enrolled('relays', {'sshrvd': 'rw'}).keys,
    );
    final other = await v6Client(otherKeys, namespace: 'sshrvd', publishes: []);
    await until(
      () => consulted.contains(other.enrollmentId),
      'the policy the client already had being asked',
    );
    await Future.delayed(const Duration(seconds: 4));
    expect(
      privatesFor(await otherKeys.read(alice), 'sshrvd'),
      isEmpty,
      reason:
          'that policy declined, so nothing was sent within at_client\'s'
          ' two-second answer jitter',
    );
    expect(
      running.out.lines.where((l) => l.startsWith('Enrollment ')),
      isEmpty,
    );

    answer = true;
    await (other as AtClientImpl).pqBootstrap!.sharing
        .requestSecretsFromNamespace('sshrvd', namePrefix: '__nskey.');
    await until(
      () async => privatesFor(await otherKeys.read(alice), 'sshrvd').isNotEmpty,
      'the conveyor answering once that policy answers',
    );
    await printed(running, answering(other.enrollmentId!, 'sshrvd'));
    expect(await running.stop(), 0);
  }, timeout: long);

  test('the conveyor says nothing of a request for a secret that is not a'
      ' namespace key', () async {
    final running = conveyor(await keyfileOf(fake.firstEnrollment));
    await printed(running, ready);
    final conveyorSharing = conveyorClient().pqBootstrap!.sharing;
    await conveyorSharing.secretStore.putSecret(
      Secret(namespace: 'sshrvd', name: 'app.token', value: 'pushed'),
    );
    final otherKeys = InMemoryAtKeysIo.holding(
      alice,
      enrolled('relays', {'sshrvd': 'rw'}).keys,
    );
    final other = await v6Client(otherKeys, namespace: 'sshrvd', publishes: []);
    await printed(running, answering(other.enrollmentId!, 'sshrvd'));
    Iterable<String> linesNamingIt() =>
        running.out.lines.where((l) => l.contains(other.enrollmentId!));
    final int linesBefore = linesNamingIt().length;

    final arrived = conveyorSharing.receivedEnvelopes.firstWhere(
      (e) =>
          e.fromEnrollmentId == other.enrollmentId &&
          e.payload['kind'] == 'request' &&
          (e.payload['want'] as List?)?.contains('app.token') == true,
    );
    await (other as AtClientImpl).pqBootstrap!.sharing
        .requestSecretsFromNamespace('sshrvd', names: ['app.token']);
    await arrived.timeout(const Duration(seconds: 20));
    await Future.delayed(const Duration(seconds: 3));

    expect(linesNamingIt(), hasLength(linesBefore));
    expect(await running.stop(), 0);
  }, timeout: long);

  test('a conveyor started again on its keyfile says it holds the keys, and'
      ' mints none', () async {
    final file = await keyfileOf(fake.firstEnrollment);
    final first = conveyor(file);
    await printed(first, ready);
    expect(await first.stop(), 0);
    final published = {
      for (final namespace in clientPostQuantumNamespaces)
        namespace: fake.recordAt('public:__nskey.$namespace$alice')!.value,
    };

    final again = conveyor(file);
    await printed(again, ready);
    expect(again.out.lines, [
      for (final namespace in clientPostQuantumNamespaces)
        'This keyfile holds the private half of $alice\'s post-quantum key at'
            ' "$namespace"',
      ready,
    ]);
    for (final namespace in clientPostQuantumNamespaces) {
      expect(
        fake.recordAt('public:__nskey.$namespace$alice')!.value,
        published[namespace],
        reason: 'the key at $namespace is the one it minted before',
      );
    }
    expect(await again.stop(), 0);
  }, timeout: long);

  test('at_activate lists the conveyor, and says what it does', () async {
    Future<(int, String)> run(List<String> arguments) async {
      final err = _Written();
      final code = await IOOverrides.runZoned(
        () => runAtActivate(
          arguments,
          program: 'atsc.at_activate',
          programVersion: 'test',
          openClient: openOnFake,
        ),
        stdout: () => _Written(),
        stderr: () => err,
      );
      return (code, err.text.toString());
    }

    final (helped, help) = await run(['conveyor', '--help']);
    expect(helped, 0);
    expect(help, contains(conveyorUsage));
    expect(help, contains('Usage: conveyor'));
    expect(help, contains('--kems'));
    for (final listing in [
      ['--help'],
      ['help'],
    ]) {
      final (code, usage) = await run(listing);
      expect(code, 0, reason: 'at_activate ${listing.join(' ')}');
      expect(
        usage,
        contains(RegExp(r'^ *conveyor$', multiLine: true)),
        reason: 'at_activate ${listing.join(' ')} lists the conveyor',
      );
    }
    final (refused, says) = await run([
      'conveyor',
      '-a',
      alice,
      '--posture',
      'legacy',
      '-r',
      'localhost:1',
    ]);
    expect(refused, 1);
    expect(
      says,
      contains(
        'Argument error for command conveyor: --posture: the conveyor runs at'
        ' pqActive only',
      ),
    );
    expect(opened, isEmpty, reason: 'it opened no client');
  });

  test('the conveyor leaves no client storage behind, its grant check\'s'
      ' included', () async {
    final List<Directory> made = [];
    addTearDown(() {
      auth_cli.storageDir = null;
      for (final dir in made) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });
    Future<AtClient> openWithStorage({
      required String atSign,
      String? atKeysFilePath,
      String? rootDomain,
      String? passPhrase,
      PqPosture? posture,
      bool waitForPqStartup = true,
      int maxConnectAttempts = 5,
      String? appName,
      String? appVersion,
    }) {
      final dir = harness.home.createTempSync('conveyor_storage');
      made.add(dir);
      auth_cli.storageDir = dir;
      return openOnFake(
        atSign: atSign,
        atKeysFilePath: atKeysFilePath,
        rootDomain: rootDomain,
        passPhrase: passPhrase,
        posture: posture,
        waitForPqStartup: waitForPqStartup,
        maxConnectAttempts: maxConnectAttempts,
        appName: appName,
        appVersion: appVersion,
      );
    }

    final running = conveyor(
      await keyfileOf(fake.firstEnrollment),
      openClient: openWithStorage,
    );
    await printed(running, ready);
    expect(await running.stop(), 0);

    expect(
      made,
      hasLength(2),
      reason: 'it opened a client to read its grants, then its own',
    );
    expect(
      [
        for (final dir in made)
          if (dir.existsSync()) dir.path,
      ],
      isEmpty,
      reason: 'each client\'s storage is deleted',
    );
  }, timeout: long);

  group('Given another program holds the mint lock for a namespace', () {
    test('when the conveyor ensures that namespace, then it retries while the'
        ' lock is held, up to the start-up limit', () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      fake.holdCommand = (command) =>
          command.startsWith('update') &&
              command.contains('public:__nskey.sshnp$alice')
          ? release.future
          : null;
      int lockAttempts(Iterable<FakeConnection> connections) => connections
          .expand((c) => c.commands)
          .where(
            (c) =>
                c.startsWith('update:') && c.contains('_nskeylock.sshnp$alice'),
          )
          .length;

      final holder = v6Client(
        InMemoryAtKeysIo.holding(alice, fake.firstEnrollment.keys),
        publishes: ['sshnp'],
      );
      await until(
        () => lockAttempts(harness.server.connections) >= 1,
        'the other program taking the lock',
      );
      final int conveyorFrom = harness.server.connections.length;
      int conveyorAttempts() =>
          lockAttempts(harness.server.connections.skip(conveyorFrom));

      final running = conveyor(
        await keyfileOf(enrolled('conveyor', {'sshnp': 'rw', 'sshrvd': 'rw'})),
      );
      var exited = false;
      unawaited(running.exitCode.whenComplete(() => exited = true));
      await until(
        () => exited || conveyorAttempts() >= 3,
        'the conveyor asking for the lock again after its first ask',
      );
      expect(
        exited,
        isFalse,
        reason:
            'the conveyor exited while another program held the lock; it'
            ' printed ${running.out.lines} and on stderr ${running.err.lines}',
      );
      expect(
        conveyorAttempts(),
        greaterThanOrEqualTo(3),
        reason:
            'the conveyor asked for the lock at start-up and once more, and'
            ' then waited instead of asking again while another program held'
            ' it',
      );

      release.complete();
      await holder;
      await printed(running, waitingFor('sshnp'));
      expect(await running.stop(), 0);
      expect(
        running.err.lines.where((l) => l.contains('could not publish')),
        isEmpty,
      );
    }, timeout: long);

    test('when the lock is never released, then the conveyor exits 1 with the'
        ' refusal once the start-up limit passes', () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      fake.holdCommand = (command) =>
          command.startsWith('update') &&
              command.contains('public:__nskey.sshnp$alice')
          ? release.future
          : null;
      final holder = v6Client(
        InMemoryAtKeysIo.holding(alice, fake.firstEnrollment.keys),
        publishes: ['sshnp'],
      );
      unawaited(holder.then((client) => client.stop(), onError: (_) {}));
      await until(
        () => harness.server.connections
            .expand((c) => c.commands)
            .any(
              (c) =>
                  c.startsWith('update:') &&
                  c.contains('_nskeylock.sshnp$alice'),
            ),
        'the other program taking the lock',
      );
      final Duration limit = postQuantumStartUpLimit;
      postQuantumStartUpLimit = const Duration(seconds: 3);
      addTearDown(() => postQuantumStartUpLimit = limit);

      final running = conveyor(
        await keyfileOf(enrolled('conveyor', {'sshnp': 'rw', 'sshrvd': 'rw'})),
      );

      expect(await running.exitCode.timeout(const Duration(seconds: 15)), 1);
      final String refusal = running.err.lines.singleWhere(
        (l) => l.contains('could not publish'),
      );
      expect(
        refusal,
        allOf(
          startsWith(
            'The conveyor could not publish $alice\'s post-quantum key at'
            ' "sshnp" (failed: ',
          ),
          contains('holds the mint lock'),
        ),
      );
      expect(running.out.lines, isEmpty);
    }, timeout: long);
  });

  test('the conveyor exits 1 when it cannot publish a key', () async {
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final publishing = RegExp(r'nskey(lock)?\.sshrvd');
    fake.holdCommand = (command) =>
        publishing.hasMatch(command) ? release.future : null;

    final running = conveyor(await keyfileOf(fake.firstEnrollment));
    const String refused =
        'The conveyor could not publish $alice\'s post-quantum key at'
        ' "sshrvd" (timedOut)';
    await until(
      () => running.err.lines.contains(refused),
      'the conveyor saying it could not publish at "sshrvd"',
    );
    release.complete();
    expect(await running.exitCode.timeout(const Duration(seconds: 30)), 1);
    expect(running.out.lines, [minted('sshnp')]);
  }, timeout: long);

  test('the conveyor asks only for the private halves of namespace'
      ' keys', () async {
    final firstKeys = InMemoryAtKeysIo.holding(
      alice,
      fake.firstEnrollment.keys,
    );
    final holder = await v6Client(firstKeys, publishes: ['sshnp']);
    final sharing = (holder as AtClientImpl).pqBootstrap!.sharing;
    final asked = sharing.receivedEnvelopes.firstWhere(
      (e) =>
          e.fromEnrollmentId != holder.enrollmentId &&
          e.payload['kind'] == 'request' &&
          e.appNamespace == 'sshnp',
    );

    final running = conveyor(
      await keyfileOf(enrolled('conveyor', {'*': 'rw', '__manage': 'rw'})),
    );
    await printed(running, waitingFor('sshnp'));
    final request = await asked.timeout(const Duration(seconds: 30));
    expect(request.payload['namePrefix'], '__nskey.');
    expect(request.payload['want'], isNull, reason: 'it names no one key');
    await printed(running, ready);
    expect(await running.stop(), 0);
  }, timeout: long);

  group('the conveyor stops within seconds when interrupted during its'
      ' start-up', () {
    /// An opener that never finishes opening a client at the post-quantum
    /// posture when [pq], or at the legacy posture when not, and opens every
    /// other as [openOnFake] does.
    ApproverClientOpener stallingAt({required bool pq}) =>
        ({
          required String atSign,
          String? atKeysFilePath,
          String? rootDomain,
          String? passPhrase,
          PqPosture? posture,
          bool waitForPqStartup = true,
          int maxConnectAttempts = 5,
          String? appName,
          String? appVersion,
        }) => (posture?.configuresPqProviders ?? false) == pq
        ? Completer<AtClient>().future
        : openOnFake(
            atSign: atSign,
            atKeysFilePath: atKeysFilePath,
            rootDomain: rootDomain,
            passPhrase: passPhrase,
            posture: posture,
            waitForPqStartup: waitForPqStartup,
            maxConnectAttempts: maxConnectAttempts,
            appName: appName,
            appVersion: appVersion,
          );

    test('the conveyor stops within seconds when interrupted during its'
        ' start-up: while it reads its grants', () async {
      final running = conveyor(
        await keyfileOf(fake.firstEnrollment),
        openClient: stallingAt(pq: false),
      );
      await Future.delayed(const Duration(seconds: 1));
      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
      expect(running.out.lines, isEmpty);
    }, timeout: long);

    test('the conveyor stops within seconds when interrupted during its'
        ' start-up: while it opens its client', () async {
      final running = conveyor(
        await keyfileOf(fake.firstEnrollment),
        openClient: stallingAt(pq: true),
      );
      await until(() => opened.isNotEmpty, 'the conveyor reading its grants');
      await Future.delayed(const Duration(seconds: 1));
      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
      expect(running.out.lines, isEmpty);
    }, timeout: long);

    test('the conveyor stops within seconds when interrupted during its'
        ' start-up: while its client starts', () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final seeding = RegExp(r'nskey(lock)?\.at_activate');
      fake.holdCommand = (command) =>
          seeding.hasMatch(command) ? release.future : null;
      final running = conveyor(await keyfileOf(fake.firstEnrollment));
      await until(
        () => harness.server.connections
            .expand((c) => c.commands)
            .any(seeding.hasMatch),
        'the conveyor\'s client starting',
      );
      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
      expect(running.out.lines, isEmpty);
    }, timeout: long);

    test('the conveyor stops within seconds when interrupted during its'
        ' start-up: while its client starts, making no key reachable after'
        ' the interrupt', () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final seeding = RegExp(r'nskey(lock)?\.at_activate');
      fake.holdCommand = (command) =>
          seeding.hasMatch(command) ? release.future : null;
      final running = conveyor(
        await keyfileOf(fake.firstEnrollment),
        options: ['--verbose'],
      );
      await until(
        () => harness.server.connections
            .expand((c) => c.commands)
            .any(seeding.hasMatch),
        'the conveyor\'s client starting',
      );
      final int code = await running.stop(limit: const Duration(seconds: 5));
      release.complete();
      await Future.delayed(const Duration(seconds: 3));
      expect(code, 0);
      expect(
        running.err.lines.where((l) => l.contains('Stopped making')),
        isEmpty,
        reason: 'it starts making no key reachable after the interrupt',
      );
    }, timeout: long);

    test('the conveyor stops within seconds when interrupted during its'
        ' start-up: while it publishes a key', () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final publishing = RegExp(r'nskey(lock)?\.sshrvd');
      fake.holdCommand = (command) =>
          publishing.hasMatch(command) ? release.future : null;
      final running = conveyor(await keyfileOf(fake.firstEnrollment));
      await printed(running, minted('sshnp'));
      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
      expect(running.out.lines, [minted('sshnp')]);
    }, timeout: long);
  });

  group('50. The conveyor stops when interrupted', () {
    test('50. The conveyor stops when interrupted: as it finds it holds'
        ' every key', () async {
      final file = await keyfileOf(fake.firstEnrollment);
      final first = conveyor(file);
      await printed(first, ready);
      expect(await first.stop(), 0);
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final String holdsSshnp =
          'This keyfile holds the private half of $alice\'s post-quantum key'
          ' at "sshnp"';
      late final _Conveyor again;
      int lookups = 0;
      bool held = false;
      fake.holdCommand = (command) {
        if (command != 'llookup:all:public:__nskey.sshrvd$alice' ||
            !again.out.lines.contains(holdsSshnp) ||
            ++lookups < 2) {
          return null;
        }
        held = true;
        return release.future;
      };
      again = conveyor(file);
      await until(
        () => held,
        'the conveyor looking up when its key at "sshrvd" was published',
      );
      final Future<int> stopping = again.stop(
        limit: const Duration(seconds: 5),
      );
      await Future.delayed(const Duration(milliseconds: 200));
      release.complete();
      expect(await stopping, 0);
      expect(again.out.lines, isNot(contains(ready)));
    }, timeout: long);

    test('50. The conveyor stops when interrupted: while it asks for a key,'
        ' asking for no other after the interrupt', () async {
      final firstKeys = InMemoryAtKeysIo.holding(
        alice,
        fake.firstEnrollment.keys,
      );
      await (await v6Client(firstKeys, publishes: ['sshnp', 'sshrvd'])).stop();
      conveyorAskInterval = const Duration(seconds: 1);
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      bool held = false;
      final List<String> asks = [];
      fake.holdCommand = (command) {
        if (!command.startsWith('update:') ||
            !RegExp(r'\.__ssenv\.(sshnp|sshrvd)@').hasMatch(command)) {
          return null;
        }
        asks.add(command);
        if (held) return null;
        held = true;
        return release.future;
      };
      final running = conveyor(
        await keyfileOf(enrolled('conveyor', {'*': 'rw', '__manage': 'rw'})),
      );
      await until(() => held, 'the conveyor asking for a key, held');
      final Future<int> stopping = running.stop(
        limit: const Duration(seconds: 5),
      );
      await Future.delayed(const Duration(milliseconds: 200));
      final int atStop = asks.length;
      release.complete();

      expect(await stopping, 0);
      await Future.delayed(const Duration(seconds: 2));
      expect(
        asks.skip(atStop),
        isEmpty,
        reason: 'it asks for no key once interrupted',
      );
    }, timeout: long);

    test('50. The conveyor stops when interrupted: while it waits minutes to'
        ' ask again for a key', () async {
      final firstKeys = InMemoryAtKeysIo.holding(
        alice,
        fake.firstEnrollment.keys,
      );
      await (await v6Client(firstKeys, publishes: ['sshnp'])).stop();
      conveyorAskInterval = const Duration(minutes: 5);
      int asks() =>
          fake.writes.where((w) => w.endsWith('.__ssenv.sshnp$alice')).length;
      final running = conveyor(
        await keyfileOf(enrolled('conveyor', {'*': 'rw', '__manage': 'rw'})),
      );
      await printed(running, waitingFor('sshnp'));
      await until(() => asks() >= 1, 'the conveyor asking for the key');
      await Future.delayed(const Duration(seconds: 1));

      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
      expect(running.out.lines, isNot(contains(ready)));
    }, timeout: long);

    test('50. The conveyor stops when interrupted: while its ask for a key'
        ' goes unanswered by its atServer', () async {
      final firstKeys = InMemoryAtKeysIo.holding(
        alice,
        fake.firstEnrollment.keys,
      );
      await (await v6Client(firstKeys, publishes: ['sshnp'])).stop();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      bool held = false;
      fake.holdCommand = (command) {
        if (!command.startsWith('update:') ||
            !command.contains('.__ssenv.sshnp@')) {
          return null;
        }
        held = true;
        return release.future;
      };
      final running = conveyor(
        await keyfileOf(enrolled('conveyor', {'*': 'rw', '__manage': 'rw'})),
      );
      await until(() => held, 'the conveyor asking for a key, held');

      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
    }, timeout: long);

    test('50. The conveyor stops when interrupted: while its atServer does'
        ' not answer its check for a key', () async {
      final firstKeys = InMemoryAtKeysIo.holding(
        alice,
        fake.firstEnrollment.keys,
      );
      await (await v6Client(firstKeys, publishes: ['sshnp'])).stop();
      conveyorAskInterval = const Duration(seconds: 1);
      final running = conveyor(
        await keyfileOf(enrolled('conveyor', {'*': 'rw', '__manage': 'rw'})),
      );
      await printed(running, waitingFor('sshnp'));
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      bool held = false;
      fake.holdCommand = (command) {
        if (command != 'llookup:all:public:__nskey.sshnp$alice') return null;
        held = true;
        return release.future;
      };
      final client = conveyorClient();
      (CryptoConfig.forClient(client).keyRing as dynamic).forgetRemote(
        alice,
        'sshnp',
      );
      await client.getLocalSecondary()!.keyStore!.remove(
        'public:__nskey.sshnp$alice',
      );
      await until(() => held, 'the conveyor checking for the key, held');

      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
    }, timeout: long);

    test('50. The conveyor stops when interrupted: while it waits for a'
        ' key', () async {
      final firstKeys = InMemoryAtKeysIo.holding(
        alice,
        fake.firstEnrollment.keys,
      );
      await (await v6Client(firstKeys, publishes: ['sshnp'])).stop();
      conveyorAskInterval = const Duration(seconds: 1);
      int asks() =>
          fake.writes.where((w) => w.endsWith('.__ssenv.sshnp$alice')).length;
      final running = conveyor(
        await keyfileOf(enrolled('conveyor', {'*': 'rw', '__manage': 'rw'})),
      );
      await printed(running, waitingFor('sshnp'));
      final int before = asks();
      await until(
        () => asks() >= before + 2,
        'the conveyor asking again for the key at "sshnp", inside its wait',
      );
      expect(await running.stop(limit: const Duration(seconds: 5)), 0);
      expect(running.out.lines, isNot(contains(ready)));
    }, timeout: long);

    for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
      test('50. The conveyor stops when interrupted: $signal', () async {
        final process = await Process.start(Platform.resolvedExecutable, [
          'test/harness/conveyor_child.dart',
          harness.home.path,
        ]);
        addTearDown(() => process.kill(ProcessSignal.sigkill));
        final out = <String>[];
        final err = StringBuffer();
        final isReady = Completer<void>();
        process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              out.add(line);
              if (line == ready && !isReady.isCompleted) isReady.complete();
            });
        process.stderr.transform(utf8.decoder).listen(err.write);
        await Future.any([
          isReady.future,
          process.exitCode,
        ]).timeout(const Duration(seconds: 120));
        expect(
          isReady.isCompleted,
          isTrue,
          reason: 'the conveyor became ready: $out $err',
        );

        expect(process.kill(signal), isTrue);
        expect(
          await process.exitCode.timeout(const Duration(seconds: 30)),
          0,
          reason: 'it stops on $signal: $out $err',
        );
      }, timeout: long);
    }
  });
}

/// at_activate's enroller settings, connecting to [server] and keeping the
/// client's store in memory.
class _OnFake extends auth_cli.EnrollerSettings {
  _OnFake(auth_cli.EnrollerSettings settings, this.server)
    : super(
        settings.preference..rootDomain = 'fake.atserver.test',
        atKeysFilePath: settings.atKeysFilePath,
        passPhrase: settings.passPhrase,
        registrarUrl: settings.registrarUrl,
        registrarApiKey: settings.registrarApiKey,
      );

  final FakeAtServer server;

  @override
  AtLookUpFactory get lookUps => server.lookUps;

  @override
  SecondaryAddressFinder get secondaryAddressFinder => server.addressFinder;

  @override
  AtClientStorage storageFor(String atSign) =>
      InMemoryAtClientStorage(atSign: atSign);
}
