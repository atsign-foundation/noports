import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/memory.dart';
import 'package:test/test.dart';

import 'fake_atserver.dart';

void main() {
  Future<AtClient> open(
    FakeAtServer server,
    String atSign, {
    PqPosture posture = PqPosture.legacy,
    SigningAlgoType? authenticationKeyAlgorithm,
    FakeEnrollment? enrollment,
  }) async {
    final client = await Atsign(atSign).open(
      keys: InMemoryAtKeysIo.holding(
          atSign, (enrollment ?? server[atSign].firstEnrollment).keys),
      preference: AtClientPreference(
        posture: posture,
        authenticationKeyAlgorithm: authenticationKeyAlgorithm,
      )
        ..namespace = 'test'
        ..rootDomain = 'fake.atserver.test'
        ..notificationReplay = const NotificationReplay.connect(),
      storage: InMemoryAtClientStorage(atSign: atSign),
      lookUps: server.lookUps,
      secondaryAddressFinder: server.addressFinder,
      serviceFactory: server.serviceFactory,
    );
    addTearDown(client.stop);
    return client;
  }

  test('a server gives every atSign and enrollment a key pair of its own',
      () {
    final server = FakeAtServer()
      ..addAtSign('@alice')
      ..addAtSign('@bob');
    final extra = server['@alice'].enroll(
      appName: 'test',
      deviceName: 'second',
      namespaces: const {'*': 'rw'},
    );
    final publicKeys = [
      for (final atSign in ['@alice', '@bob']) ...[
        server[atSign].encryptionKeyPair.atPublicKey.publicKey,
        server[atSign].firstEnrollment.apkamPublicKey,
        server[atSign].primaryEnrollment.apkamPublicKey,
      ],
      extra.apkamPublicKey,
    ];

    expect(publicKeys.toSet(), hasLength(publicKeys.length),
        reason: 'every atSign and enrollment holds a distinct RSA key');
  });

  test('a second server reuses the first server\'s key pairs', () {
    final first = FakeAtServer()..addAtSign('@alice');
    final second = FakeAtServer()..addAtSign('@carol');

    expect(
      identical(
        second['@carol'].encryptionKeyPair,
        first['@alice'].encryptionKeyPair,
      ),
      isTrue,
      reason: 'servers take pairs from one pool rather than generating',
    );
  });

  test('a post-quantum client retrofits itself to an ML-DSA enrollment and'
      ' seeds its namespace', () async {
    final server = FakeAtServer()..addAtSign('@alice');
    final client = await open(server, '@alice', posture: PqPosture.pqReady);
    // ignore: experimental_member_use
    await (client as AtClientImpl).pqBootstrap!.startupComplete;

    final alice = server['@alice'];
    final successor = alice.enrollments.values
        .singleWhere((e) => e.retrofitPredecessor == alice.firstEnrollment);
    expect(successor.signingAlgo, 'mldsa65');
    expect(client.enrollmentId, successor.id);
    expect(
      server.connections
          .where((c) => c.enrollment == successor)
          .expand((c) => c.commands),
      contains(startsWith('pkam:signingAlgo:mldsa65:')),
    );
    expect(alice.firstEnrollment.status, 'approved',
        reason: 'a root predecessor keeps its life');
    expect(alice.recordAt('public:__nskey.test@alice'), isNotNull,
        reason: "a * grant seeds the client's own namespace");
    expect(successor.apskLinks, isNotEmpty,
        reason: "enroll:link stores a link on the enrollment's _apsk"
            ' record');
    final read = await client.get(
        AtKey.fromString('public:_apsk.${successor.id}.a.__e@alice'),
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true);
    expect(read.metadata?.appMetadata?.additional?['apskLinks'],
        successor.apskLinks,
        reason: 'the client reads the stored links back from the _apsk'
            ' record');
    expect(server.unhandled, isEmpty);
  });

  test('a grant on the last label of a key decides before a longer grant',
      () async {
    final server = FakeAtServer()..addAtSign('@alice');
    final alice = server['@alice'];
    Future<String?> writeAs(String device, Map<String, String> grants) async {
      final client = await open(server, '@alice',
          enrollment: alice.enroll(
              appName: 'grants', deviceName: device, namespaces: grants));
      try {
        return await client.getRemoteSecondary()!.executeCommand(
            'update:x.request_ports.relays.sshnp@alice value\n',
            auth: true);
      } finally {
        await client.stop();
      }
    }

    await expectLater(
      writeAs('a', {'relays.sshnp': 'rw', 'sshnp': 'r'}),
      throwsA(isA<AtException>()),
    );
    expect(
      await writeAs('b', {'sshnp': 'rw', 'relays.sshnp': 'r'}),
      matches(RegExp(r'^data:')),
    );
    expect(
      await writeAs('c', {'relays.sshnp': 'w'}),
      matches(RegExp(r'^data:')),
    );
  });

  test('an update with :nc stores the record and records no commit',
      () async {
    final server = FakeAtServer()..addAtSign('@alice');
    final remote = (await open(server, '@alice')).getRemoteSecondary()!;

    final withNc = await remote.executeCommand(
        'update:nc:nocommit.test@alice value\n',
        auth: true);
    final control = await remote.executeCommand(
        'update:committed.test@alice value\n',
        auth: true);

    expect(withNc, 'data:-1');
    expect(control, matches(RegExp(r'^data:[0-9]+$')));
    expect(server['@alice'].recordAt('nocommit.test@alice')?.value, 'value');
  });

  test("enroll:update merges metadata into the caller's own enrollment only",
      () async {
    final server = FakeAtServer()..addAtSign('@alice');
    final alice = server['@alice'];
    final other = alice.enroll(
      appName: 'other',
      deviceName: 'elsewhere',
      namespaces: const {'test': 'rw'},
    );
    final remote = (await open(server, '@alice')).getRemoteSecondary()!;
    final own = alice.firstEnrollment.id;
    Future<String?> update(String id, Map<String, dynamic> metadata) =>
        remote.executeCommand(
          'enroll:update:${jsonEncode({
                'enrollmentId': id,
                'metadata': metadata,
              })}\n',
          auth: true,
        );

    final answer = await update(own, {'a': 1});
    await update(own, {'b': 2});

    expect(answer, contains('{"enrollmentId":"$own","status":"approved"}'));
    expect(alice.firstEnrollment.metadata, {'a': 1, 'b': 2});
    await expectLater(
      update(other.id, {'a': 1}),
      throwsA(isA<InternalServerException>()),
    );
    expect(other.metadata, isNull);
    expect(server.unhandled, isEmpty);
  });

  test('a client reads a key another atSign shared with it', () async {
    final server = FakeAtServer()
      ..addAtSign('@alice')
      ..addAtSign('@bob');
    final alice = await open(server, '@alice');
    final bob = await open(server, '@bob');
    await alice.put(
      AtKey.fromString('@bob:greeting.test@alice'),
      'hello bob',
      putRequestOptions: PutRequestOptions()..useRemoteAtServer = true,
    );

    final read = await bob.get(AtKey.fromString('@bob:greeting.test@alice'));

    expect(read.value, 'hello bob');
    expect(server.unhandled, isEmpty);
    expect(
      server.connections
          .where((c) => c.atSign.atSign == '@bob')
          .expand((c) => c.commands),
      contains(startsWith('lookup:')),
    );
  });

  test('a client opens on the fake and authenticates as its enrollment',
      () async {
    final server = FakeAtServer();
    final alice = server.addAtSign('@alice');

    final client = await Atsign('@alice').open(
      keys: InMemoryAtKeysIo.holding('@alice', alice.firstEnrollment.keys),
      preference: AtClientPreference()
        ..namespace = 'sshnp'
        ..rootDomain = 'fake.atserver.test'
        ..notificationReplay = const NotificationReplay.connect(),
      storage: InMemoryAtClientStorage(atSign: '@alice'),
      lookUps: server.lookUps,
      secondaryAddressFinder: server.addressFinder,
      serviceFactory: server.serviceFactory,
    );
    addTearDown(client.stop);

    expect(server.unhandled, isEmpty);
    expect(
      server.connections.map((c) => c.enrollment?.id),
      contains(alice.firstEnrollment.id),
    );
  });

  Future<List<Map<String, dynamic>>> sendBatch(
    AtClient client,
    List<String> commands,
  ) async {
    final reply = await client.getRemoteSecondary()!.executeCommand(
        'batch:${jsonEncode([
              for (var i = 0; i < commands.length; i++)
                {'id': i + 1, 'command': commands[i]},
            ])}\n',
        auth: true);
    return [
      for (final entry
          in jsonDecode(reply!.replaceFirst(RegExp('^data:'), '')) as List)
        {
          'id': entry['id'],
          ...(entry['response'] as Map<String, dynamic>),
        },
    ];
  }

  test('Given a batch holding an update and a notify, when a client sends it,'
      ' then the fake stores the record, delivers the notification, and'
      ' records each entry as its own command', () async {
    final server = FakeAtServer()
      ..addAtSign('@alice')
      ..addAtSign('@bob');
    final alice = await open(server, '@alice');
    const update = 'update:isEncrypted:false:batched.test@alice hello';
    const notify = 'notify:id:wake-1:update:messageType:key:ttln:900000'
        ':isEncrypted:false:@bob:wake.test@alice';

    final answers = await sendBatch(alice, [update, notify]);

    expect(answers.map((a) => a['id']), [1, 2]);
    expect(answers.map((a) => a['error_code']), [null, null],
        reason: 'neither entry is refused');
    expect(server['@alice'].recordAt('batched.test@alice')?.value, 'hello',
        reason: 'the update entry stored its record');
    expect(server['@alice'].writes, contains('batched.test@alice'));
    final delivered = server['@bob'].received.singleWhere(
        (n) => n.key == '@bob:wake.test@alice',
        orElse: () => fail('bob received no notification for wake.test'));
    expect(delivered.from, '@alice');
    expect(answers[1]['data'], 'wake-1',
        reason: 'the notify entry answers the notification id');
    expect(delivered.id, 'wake-1');
    expect(server['@alice'].sentStatus[delivered.id], 'delivered');
    final commands = server.connections
        .where((c) => c.atSign.atSign == '@alice')
        .expand((c) => c.commands)
        .toList();
    expect(commands.where((c) => c == update), hasLength(1),
        reason: 'the update entry is recorded as its own command');
    expect(commands.where((c) => c == notify), hasLength(1),
        reason: 'the notify entry is recorded as its own command');
    expect(commands.indexOf(update), lessThan(commands.indexOf(notify)));
    expect(server.unhandled, isEmpty);
  });

  test('Given a batch holding a verb the fake serves only when sent alone,'
      ' when a client sends it, then that entry is answered AT0003 and'
      ' recorded as unhandled', () async {
    final server = FakeAtServer()..addAtSign('@alice');
    final alice = await open(server, '@alice');
    const unserved = 'delete:batched.test@alice';
    const served = 'update:served.test@alice value';

    final answers = await sendBatch(alice, [unserved, served]);

    expect(answers[0]['error_code'], 'AT0003');
    expect(answers[0]['error_message'], unserved);
    expect(answers[0]['data'], isNull);
    expect(server.unhandled, [unserved]);
    expect(
      server.connections
          .where((c) => c.atSign.atSign == '@alice')
          .expand((c) => c.commands),
      contains(unserved),
      reason: 'the unserved entry is recorded as its own command',
    );
    expect(answers[1]['error_code'], isNull,
        reason: 'an entry the fake serves is unaffected by its neighbour');
    expect(server['@alice'].recordAt('served.test@alice')?.value, 'value');
  });

  test('Given a batch whose update is held and whose notify is failed, when a'
      ' client sends it, then each entry meets the hold and the failure the'
      ' same command sent alone would', () async {
    final server = FakeAtServer()
      ..addAtSign('@alice')
      ..addAtSign('@bob');
    final alice = await open(server, '@alice');
    const update = 'update:isEncrypted:false:batched.test@alice hello';
    const notify = 'notify:id:wake-1:update:messageType:key:ttln:900000'
        ':isEncrypted:false:@bob:wake.test@alice';
    final held = <String>[];
    final release = Completer<void>();
    server['@alice']
      ..holdCommand = ((command) {
        if (!command.startsWith('update:')) return null;
        held.add(command);
        return release.future;
      })
      ..failCommand = (command) => command.startsWith('notify:');

    final answering = sendBatch(alice, [update, notify]);
    while (held.isEmpty) {
      await Future.delayed(const Duration(milliseconds: 10));
    }
    await Future.delayed(const Duration(milliseconds: 100));

    expect(held, [update], reason: 'the hold sees the batched update');
    expect(server['@alice'].recordAt('batched.test@alice'), isNull,
        reason: 'the held update is not served until released');
    expect(
      server.connections
          .where((c) => c.atSign.atSign == '@alice')
          .expand((c) => c.commands),
      isNot(contains(notify)),
      reason: 'the notify waits for the update before it',
    );
    release.complete();
    final answers = await answering;

    expect(server['@alice'].recordAt('batched.test@alice')?.value, 'hello');
    expect(answers[0]['error_code'], isNull);
    expect(answers[1]['error_code'], 'AT0011',
        reason: 'the failure reaches the batched notify');
    expect(server['@bob'].received, isEmpty,
        reason: 'a failed notify delivers nothing');
    expect(server.unhandled, isEmpty);
  });
}
