import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/npp.dart';
import 'package:noports_core/src/npp/npp_persistence.dart'
    show nppPersistenceLogger;
import 'package:noports_core/utils.dart'
    show
        PostQuantumOptions,
        completePostQuantumStartUp,
        policyServicePostQuantumNamespaces;
import 'package:test/test.dart';

import '../harness/noports_harness.dart';
import '../sshnp/sshnp_mocks.dart';

void main() {
  const policy = '@policy';

  late Directory directory;
  late MockAtClient atClient;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('npp_persistence_test');
    atClient = MockAtClient();
    when(() => atClient.getCurrentAtSign()).thenReturn(policy);
  });

  tearDown(() => directory.delete(recursive: true));

  /// A manager RPC handler using [directory], as npp does with
  /// `--persistence-method file`.
  Future<ManagerRpcCallbacks> callbacks() async {
    final cache = (await nppCacheFromFiles(policyDirectory: directory)).cache;
    return ManagerRpcCallbacks(
      atClient: atClient,
      nppCache: cache,
      binariesVersion: '1.2.3',
      handler: NppRequestHandler(nppCache: cache),
      nppOperationHooks: nppOperationHooksForFiles(policyDirectory: directory),
      policyAtsign: policy.toAtsign(),
      onEvent: (_) async {},
    );
  }

  Future<AtRpcResp> put(
    ManagerRpcCallbacks c,
    String target,
    Map<String, dynamic> value,
  ) => c.handleRequest(
    AtRpcReq(
      reqId: 1,
      payload: {'operation': 'put', 'target': target, 'value': value},
    ),
    policy,
  );

  /// The names of the files in [directory].
  List<String> savedFiles() =>
      directory.listSync().map((f) => f.uri.pathSegments.last).toList();

  const kinds = <(String, String, Map<String, dynamic>, Map<String, dynamic>)>[
    (
      'Client',
      'client',
      {'name': 'Alice', 'atSign': '@alice'},
      {'name': 'Mallory', 'atSign': '@mallory'},
    ),
    ('ClientGroup', 'client_group', {'name': 'g1'}, {'name': 'g2'}),
    (
      'ClientGroupMember',
      'client_group_member',
      {'clientId': 'named client', 'clientGroupId': 'named group'},
      {'clientId': 'named client', 'clientGroupId': 'named group'},
    ),
    ('Daemon', 'daemon', {'atSign': '@daemon'}, {'atSign': '@other'}),
    (
      'Service',
      'service',
      {
        'daemonId': 'named daemon',
        'deviceName': 'dev',
        'deviceGroupName': 'grp',
      },
      {
        'daemonId': 'named daemon',
        'deviceName': 'other',
        'deviceGroupName': 'grp',
      },
    ),
    (
      'ServiceACL',
      'service_acl',
      {
        'serviceId': 'named service',
        'clientGroupId': 'named group',
        'permitOpen': 'localhost:22',
      },
      {
        'serviceId': 'named service',
        'clientGroupId': 'named group',
        'permitOpen': 'localhost:9999',
      },
    ),
  ];

  /// The id npp gave the rule a successful put answers with.
  String idIn(AtRpcResp response) =>
      response.payload.values.whereType<String>().single;

  /// Puts the rules a member, service or service ACL in [kinds] names, and
  /// returns each one's id by the name [kinds] uses for it (`named client` …).
  Future<Map<String, String>> putNamedRules(ManagerRpcCallbacks c) async {
    final client = idIn(
      await put(c, 'Client', {'name': 'Carol', 'atSign': '@carol'}),
    );
    final group = idIn(await put(c, 'ClientGroup', {'name': 'g0'}));
    final daemon = idIn(await put(c, 'Daemon', {'atSign': '@named'}));
    final service = idIn(
      await put(c, 'Service', {
        'daemonId': daemon,
        'deviceName': 'named',
        'deviceGroupName': 'grp',
      }),
    );
    return {
      'named client': client,
      'named group': group,
      'named daemon': daemon,
      'named service': service,
    };
  }

  /// [value] with each rule name from [putNamedRules] swapped for its id.
  Map<String, dynamic> naming(
    Map<String, dynamic> value,
    Map<String, String> ids,
  ) => value.map((k, v) => MapEntry(k, ids[v] ?? v));

  Future<AtRpcResp> editLabel(
    ManagerRpcCallbacks c,
    String target,
    String id,
  ) => c.handleRequest(
    AtRpcReq(
      reqId: 2,
      payload: {
        'operation': 'edit',
        'target': target,
        'value': {'id': id, 'label': 'New label'},
      },
    ),
    policy,
  );

  for (final (target, suffix, first, _) in kinds) {
    test('An edit whose file write fails leaves the stored file as it was:'
        ' $target', () async {
      final c = await callbacks();
      final value = naming(first, await putNamedRules(c));
      final id = idIn(
        await put(c, target, {...value, 'label': 'Old label'}),
      );
      final file = File('${directory.path}/${id}_$suffix.json');
      final String before = await file.readAsString();
      expect(jsonDecode(before), {'id': id, 'label': 'Old label', ...value});
      // A directory in the way makes the write fail before the file changes.
      final blocker = Directory('${file.path}.incoming');
      await blocker.create();

      final failed = await editLabel(c, target, id);

      expect(failed.respType, AtRpcRespType.error);
      expect(await file.readAsString(), before);

      await blocker.delete();
      final edited = await editLabel(c, target, id);

      expect(edited.respType, AtRpcRespType.success, reason: edited.message);
      expect(jsonDecode(await file.readAsString()),
          {'id': id, 'label': 'New label', ...value});
      expect(savedFiles().where((f) => f.endsWith('.incoming')), isEmpty);
    });
  }

  test('An edit whose rename fails leaves no incoming file behind', () async {
    final c = await callbacks();
    final id = idIn(await put(c, 'ClientGroup', {'name': 'Engineers'}));
    final path = '${directory.path}/${id}_client_group.json';
    // A directory with something in it, where the file was, fails the rename.
    await File(path).delete();
    await Directory('$path/in-the-way').create(recursive: true);

    final failed = await editLabel(c, 'ClientGroup', id);

    expect(failed.respType, AtRpcRespType.error);
    expect(savedFiles().where((f) => f.endsWith('.incoming')), isEmpty);
  });

  group('Given a rule saved in a file', () {
    for (final (target, suffix, first, second) in kinds) {
      test('when a duplicate $target is put, then it is rejected and no second'
          ' file is saved', () async {
        final c = await callbacks();
        final value = naming(first, await putNamedRules(c));
        await put(c, target, value);
        final files = savedFiles();

        await expectLater(put(c, target, value), throwsA(isA<Exception>()));

        expect(savedFiles(), unorderedEquals(files));
      });

      test('when a $target with its id but other content is put, then it is'
          ' rejected and the saved rule is unchanged', () async {
        final c = await callbacks();
        final named = await putNamedRules(c);
        final value = naming(first, named);
        final id = idIn(await put(c, target, value));
        final files = savedFiles();

        final response = await put(c, target, {
          'id': id,
          ...naming(second, named),
        });

        expect(response.respType, AtRpcRespType.error);
        expect(savedFiles(), unorderedEquals(files));
        final saved = File('${directory.path}/${id}_$suffix.json');
        expect(jsonDecode(await saved.readAsString()), {'id': id, ...value});
      });
    }
  });

  /// The id key a delete of each kind of rule sends.
  const idKeys = {
    'Client': 'clientId',
    'ClientGroup': 'clientGroupId',
    'ClientGroupMember': 'clientGroupMemberId',
    'Daemon': 'daemonId',
    'Service': 'serviceId',
    'ServiceACL': 'serviceACLId',
  };

  Future<AtRpcResp> delete(ManagerRpcCallbacks c, String target, String id) =>
      c.handleRequest(
        AtRpcReq(
          reqId: 2,
          payload: {
            'operation': 'delete',
            'target': target,
            'value': {idKeys[target]!: id},
          },
        ),
        policy,
      );

  group('Given a rule saved in a file', () {
    for (final (target, _, first, _) in kinds) {
      test('when the $target is deleted, then its file is gone and it is not'
          ' loaded again', () async {
        final c = await callbacks();
        final named = await putNamedRules(c);
        final files = savedFiles();
        final id = idIn(await put(c, target, naming(first, named)));

        final response = await delete(c, target, id);

        expect(response.respType, AtRpcRespType.success);
        expect(savedFiles(), unorderedEquals(files));
        expect(
          ruleIds((await nppCacheFromFiles(policyDirectory: directory)).cache),
          unorderedEquals(named.values),
        );
      });
    }
  });

  group('Given a rule saved on the atServer', () {
    late AtClient policyClient;

    setUp(() async {
      final harness = NoPortsHarness.create(atSigns: {policy});
      policyClient = await harness.openClient(policy, namespace: 'sshnp');
    });

    Future<NppCache> load() async => (await nppCacheFromAtServer(
      atClient: policyClient,
      baseNamespace: 'sshnp',
      domainNamespace: 'npp',
    )).cache;

    /// A manager RPC handler saving to the atServer, as npp does with
    /// `--persistence-method atserver`.
    Future<ManagerRpcCallbacks> atServerCallbacks() async {
      final cache = await load();
      return ManagerRpcCallbacks(
        atClient: policyClient,
        nppCache: cache,
        binariesVersion: '1.2.3',
        handler: NppRequestHandler(nppCache: cache),
        nppOperationHooks: nppOperationHooksForAtServer(
          atClient: policyClient,
          domainNamespace: 'npp',
          baseNamespace: 'sshnp',
        ),
        policyAtsign: policy.toAtsign(),
        onEvent: (_) async {},
      );
    }

    for (final (target, _, first, _) in kinds) {
      test(
        'when the $target is deleted, then it is not loaded again',
        () async {
          final c = await atServerCallbacks();
          final named = await putNamedRules(c);
          final id = idIn(await put(c, target, naming(first, named)));
          expect(ruleIds(await load()), contains(id), reason: 'the put was saved');

          final response = await delete(c, target, id);

          expect(response.respType, AtRpcRespType.success);
          expect(ruleIds(await load()), unorderedEquals(named.values));
        },
      );
    }
  });

  /// A new, empty store of each kind npp can keep its rules in.
  Future<List<_Store>> newStores() async {
    final dir = await Directory.systemTemp.createTemp('npp_persistence_test');
    addTearDown(() => dir.delete(recursive: true));
    final harness = NoPortsHarness.create(atSigns: {policy});
    final policyClient = await harness.openClient(policy, namespace: 'sshnp');
    return [_FileStore(dir, atClient), _AtServerStore(policyClient, harness)];
  }

  /// A manager RPC handler on the rules [store] holds now, as npp has after
  /// it starts.
  Future<ManagerRpcCallbacks> start(_Store store) async {
    final cache = await store.load();
    return ManagerRpcCallbacks(
      atClient: store.atClient,
      nppCache: cache,
      binariesVersion: '1.2.3',
      handler: NppRequestHandler(nppCache: cache),
      nppOperationHooks: store.hooks(),
      policyAtsign: policy.toAtsign(),
      onEvent: (_) async {},
    );
  }

  /// Puts [value] as a [target] and returns the id npp gave it.
  Future<String> putRule(
    ManagerRpcCallbacks c,
    String target,
    Map<String, dynamic> value,
  ) async {
    final response = await put(c, target, value);
    expect(
      response.respType,
      AtRpcRespType.success,
      reason: 'putting $target $value: ${response.message}',
    );
    return response.payload[idKeys[target]!] as String;
  }

  Future<AtRpcResp> deleteRule(
    ManagerRpcCallbacks c,
    String target,
    String id,
  ) => c.handleRequest(
    AtRpcReq(
      reqId: 2,
      payload: {
        'operation': 'delete',
        'target': target,
        'value': {idKeys[target]!: id},
      },
    ),
    policy,
  );

  /// The messages npp's rule loaders log at warning while [body] runs.
  Future<List<String>> warningsDuring(Future<void> Function() body) async {
    final logger = nppPersistenceLogger.logger;
    final level = logger.level;
    logger.level = Level.ALL;
    final warnings = <String>[];
    final subscription = logger.onRecord
        .where((r) => r.level == Level.WARNING)
        .listen((r) => warnings.add(r.message));
    try {
      await body();
    } finally {
      await subscription.cancel();
      logger.level = level;
    }
    return warnings;
  }

  /// The ref a put of a [target] entry can name, if it can name one.
  Map<String, dynamic> refOf(String target) => {
    if (const {'ClientGroup', 'ServiceACL'}.contains(target))
      'ref': 'cc:@ep:dev1:web',
  };

  group(
      'Every entry type carries a label and tags; a client group and a service'
      ' ACL also carry a ref', () {
    /// The entries a get of all [target] entries answers with.
    Future<List<dynamic>> getAll(ManagerRpcCallbacks c, String target) async =>
        (await c.handleRequest(
              AtRpcReq(
                reqId: 3,
                payload: {'operation': 'get', 'target': 'all${target}s'},
              ),
              policy,
            )).payload['list']
            as List<dynamic>;

    for (final (target, kind, first, _) in kinds) {
      test('A put stores and returns its label, tags and any ref: $target',
          () async {
        for (final store in await newStores()) {
          final c = await start(store);
          final value = naming(first, await putNamedRules(c));
          final description = <String, dynamic>{
            'label': 'Build farm, rack 4',
            'tags': ['prod', 'eu-west'],
            ...refOf(target),
          };

          final id = await putRule(c, target, {...value, ...description});

          final expected = {'id': id, ...value, ...description};
          expect(await getAll(c, target), contains(equals(expected)),
              reason: store.name);
          expect(jsonDecode(await store.savedText(kind, id)), expected,
              reason: store.name);
          expect(await getAll(await start(store), target),
              contains(equals(expected)),
              reason: '${store.name}: after a restart');
        }
      });
    }

    test('An entry put without a label, tags or ref is stored as it is today',
        () async {
      for (final store in await newStores()) {
        final c = await start(store);

        final alice = await putRule(c, 'Client', {
          'name': 'Alice',
          'atSign': '@alice',
        });
        final bob = await putRule(c, 'Client', {
          'name': 'Bob',
          'atSign': '@bob',
          'tags': <String>[],
        });

        expect(await store.savedText('client', alice),
            '{"id":"$alice","name":"Alice","atSign":"@alice"}',
            reason: store.name);
        expect(await store.savedText('client', bob),
            '{"id":"$bob","name":"Bob","atSign":"@bob"}',
            reason: store.name);
        expect(
          await getAll(c, 'Client'),
          unorderedEquals([
            {'id': alice, 'name': 'Alice', 'atSign': '@alice'},
            {'id': bob, 'name': 'Bob', 'atSign': '@bob'},
          ]),
          reason: store.name,
        );
      }
    });

    test('An entry stored before labels existed loads with none', () async {
      for (final store in await newStores()) {
        // NOTE: not the key order npp writes, so a rewrite would show
        const stored = '{"atSign":"@alice","name":"Alice","id":"c1"}';
        await store.saveText('client', 'c1', stored);

        final cache = await store.load();

        final client = cache.clients.single;
        expect(client.label, isNull, reason: store.name);
        expect(client.tags, isNull, reason: store.name);
        expect(await store.savedText('client', 'c1'), stored,
            reason: '${store.name}: not rewritten');
      }
    });
  });

  group('A manager can change the label and tags of an existing entry', () {
    Future<AtRpcResp> edit(
      ManagerRpcCallbacks c,
      String target,
      Map<String, dynamic> value,
    ) => c.handleRequest(
      AtRpcReq(
        reqId: 4,
        payload: {'operation': 'edit', 'target': target, 'value': value},
      ),
      policy,
    );

    /// Every entry a get answers with, by kind.
    Future<Map<String, List<dynamic>>> getEverything(
      ManagerRpcCallbacks c,
    ) async => {
      for (final target in idKeys.keys)
        target:
            (await c.handleRequest(
                  AtRpcReq(
                    reqId: 3,
                    payload: {'operation': 'get', 'target': 'all${target}s'},
                  ),
                  policy,
                )).payload['list']
                as List<dynamic>,
    };

    /// Puts one described entry of each kind, each naming the others it can,
    /// and returns their ids by kind.
    Future<Map<String, String>> putDescribed(ManagerRpcCallbacks c) async {
      final ids = <String, String>{};
      Future<void> add(String target, Map<String, dynamic> value) async =>
          ids[target] = await putRule(c, target, {
            ...value,
            'label': 'Build farm, rack 4',
            'tags': ['prod', 'eu-west'],
            ...refOf(target),
          });
      await add('Client', {'name': 'Alice', 'atSign': '@alice'});
      await add('ClientGroup', {'name': 'admins'});
      await add('ClientGroupMember', {
        'clientId': ids['Client'],
        'clientGroupId': ids['ClientGroup'],
      });
      await add('Daemon', {'atSign': '@daemon'});
      await add('Service', {
        'daemonId': ids['Daemon'],
        'deviceName': 'dev',
        'deviceGroupName': 'grp',
      });
      await add('ServiceACL', {
        'serviceId': ids['Service'],
        'clientGroupId': ids['ClientGroup'],
        'permitOpen': 'localhost:22',
      });
      return ids;
    }

    /// The stored text of the [target] entry [putDescribed] puts, with
    /// [description] between its id and its own fields.
    String storedEntry(
      String target,
      Map<String, String> ids,
      String description,
    ) {
      final own = switch (target) {
        'Client' => '"name":"Alice","atSign":"@alice"',
        'ClientGroup' => '"name":"admins"',
        'ClientGroupMember' =>
          '"clientId":"${ids['Client']}",'
              '"clientGroupId":"${ids['ClientGroup']}"',
        'Daemon' => '"atSign":"@daemon"',
        'Service' =>
          '"daemonId":"${ids['Daemon']}",'
              '"deviceName":"dev","deviceGroupName":"grp"',
        _ =>
          '"serviceId":"${ids['Service']}",'
              '"clientGroupId":"${ids['ClientGroup']}",'
              '"permitOpen":"localhost:22"',
      };
      final ref = refOf(target)['ref'];
      final refText = ref == null ? '' : '"ref":"$ref",';
      return '{"id":"${ids[target]}",$description$refText$own}';
    }

    /// The label and tags [putDescribed] puts.
    const putLabel = 'Build farm, rack 4';
    const putTags = ['prod', 'eu-west'];

    /// Edits the [target] entry in [store] with [value], and expects the get
    /// answers, the stored entry and a restart to show it holding [described]
    /// as its label and tags, with every other field and entry as it was.
    Future<void> expectEdited(
      _Store store,
      ManagerRpcCallbacks c,
      Map<String, String> ids,
      String target,
      Map<String, dynamic> value,
      Map<String, dynamic> described,
    ) async {
      final (_, kind, _, _) = kinds.firstWhere((k) => k.$1 == target);
      final before = await getEverything(c);
      final expected = {
        ...before,
        target: [
          {
            ...(before[target]!.single as Map<String, dynamic>)
              ..remove('label')
              ..remove('tags'),
            ...described,
          },
        ],
      };

      final response = await edit(c, target, {'id': ids[target], ...value});

      final reason = '${store.name} $target $value';
      expect(response.respType, AtRpcRespType.success,
          reason: '$reason: ${response.message}');
      expect(response.payload, {'success': true}, reason: reason);
      expect(await getEverything(c), expected, reason: reason);
      final text = jsonEncode(described);
      expect(
        await store.savedText(kind, ids[target]!),
        storedEntry(target, ids, '${text.substring(1, text.length - 1)},'),
        reason: reason,
      );
      expect(await store.savedNames(kind), [ids[target]], reason: reason);
      expect(await getEverything(await start(store)), expected,
          reason: '$reason: after a restart');
    }

    for (final (target, _, _, _) in kinds) {
      test("An edit of a $target's label leaves its tags, id and other fields"
          ' unchanged', () async {
        for (final store in await newStores()) {
          final c = await start(store);
          final ids = await putDescribed(c);

          await expectEdited(
            store,
            c,
            ids,
            target,
            {'label': 'New label'},
            {'label': 'New label', 'tags': putTags},
          );
        }
      });
    }

    /// Edits an entry of each kind with [value] in each store, expecting each
    /// to then hold [described] as its label and tags.
    Future<void> expectEachEdited(
      Map<String, dynamic> value,
      Map<String, dynamic> described,
    ) async {
      for (final store in await newStores()) {
        final c = await start(store);
        final ids = await putDescribed(c);
        for (final (target, _, _, _) in kinds) {
          await expectEdited(store, c, ids, target, value, described);
        }
      }
    }

    test('An edit of tags leaves the label unchanged', () async {
      await expectEachEdited(
        {
          'tags': ['new', 'edited'],
        },
        {
          'label': putLabel,
          'tags': ['new', 'edited'],
        },
      );
    });

    test('An edit that sends a null label clears it', () async {
      await expectEachEdited({'label': null}, {'tags': putTags});
    });

    test('An edit that sends empty tags clears them', () async {
      await expectEachEdited({'tags': <String>[]}, {'label': putLabel});
      await expectEachEdited({'tags': null}, {'label': putLabel});
    });
  });

  group('Given each persistence method and a client with memberships', () {
    test('when the client is deleted and npp loads its rules again, then'
        ' neither the client nor its memberships are loaded', () async {
      for (final store in await newStores()) {
        final c = await start(store);
        final alice = await putRule(c, 'Client', {
          'name': 'Alice',
          'atSign': '@alice',
        });
        for (final name in ['admins', 'ops']) {
          final group = await putRule(c, 'ClientGroup', {'name': name});
          await putRule(c, 'ClientGroupMember', {
            'clientId': alice,
            'clientGroupId': group,
          });
        }

        final response = await deleteRule(c, 'Client', alice);

        expect(response.respType, AtRpcRespType.success, reason: store.name);
        final loaded = await store.load();
        expect(loaded.clients, isEmpty, reason: store.name);
        expect(loaded.clientGroupMembers, isEmpty, reason: store.name);
        expect(loaded.clientGroups, hasLength(2), reason: store.name);
        expect(await store.savedNames('client'), isEmpty, reason: store.name);
        expect(
          await store.savedNames('client_group_member'),
          isEmpty,
          reason: '${store.name}: membership rows left in storage',
        );
      }
    });
  });

  group('Given each persistence method and the client with the highest id'
      ' deleted', () {
    test('when npp loads its rules again and a new client is put, then its id'
        ' is one no rule has had', () async {
      for (final store in await newStores()) {
        if (store is _FileStore) {
          final had = await _inNewIsolate(
            store.directory.path,
            _putAndDeleteClient,
          );
          final bob = await _inNewIsolate(store.directory.path, _putClient);

          expect(had, isNot(contains(bob.single)), reason: store.name);
          continue;
        }
        final c = await start(store);
        final had = <String>{
          await putRule(c, 'ClientGroup', {'name': 'admins'}),
        };
        final alice = await putRule(c, 'Client', {
          'name': 'Alice',
          'atSign': '@alice',
        });
        had.add(alice);
        await deleteRule(c, 'Client', alice);

        final restarted = await start(store);
        final bob = await putRule(restarted, 'Client', {
          'name': 'Bob',
          'atSign': '@bob',
        });

        expect(had, isNot(contains(bob)), reason: store.name);
      }
    });
  });

  group("Given each persistence method and a stored membership naming a client"
      " that isn't stored", () {
    final cases = _missingReferenceCases();
    const rule = _rule;

    test('when npp loads its rules, then that membership is not loaded and a'
        ' warning names it', () async {
      for (final MapEntry(
            key: what,
            value: (stored: rules, :loads, :named),
          )
          in cases.entries) {
        for (final store in await newStores()) {
          final reason = '${store.name}: $what';
          for (final (kind, json) in rules) {
            await store.save(kind, json['id'] as String, json);
          }

          late NppCache loaded;
          final warnings = await warningsDuring(
            () async => loaded = await store.load(),
          );

          expect(ruleIds(loaded), unorderedEquals(loads), reason: reason);
          expect(
            warnings.where((w) => w.contains(rule) && w.contains(named)),
            isNotEmpty,
            reason: reason,
          );
        }
      }
    });
  });

  /// The targets of the kinds of rule npp can leave unloaded for naming a
  /// rule that isn't stored.
  const droppableTargets = {
    'client_group_member': 'ClientGroupMember',
    'service': 'Service',
    'service_acl': 'ServiceACL',
  };

  /// Whether [warning] is the load warning for the rule with id [id].
  bool warnsAbout(String warning, String id) =>
      warning.startsWith('Not loading ') && warning.contains('with id $id:');

  group("Given each persistence method and a stored rule naming a rule that"
      " isn't stored", () {
    test('when npp loads its rules, then that rule is not loaded and it is'
        ' still stored afterwards', () async {
      for (final MapEntry(key: what, value: (:stored, loads: _, named: _))
          in _missingReferenceCases().entries) {
        for (final store in await newStores()) {
          final reason = '${store.name}: $what';
          for (final (kind, json) in stored) {
            await store.save(kind, json['id'] as String, json);
          }
          final (kind, _) = stored.last;

          final loaded = await store.load();

          expect(ruleIds(loaded), isNot(contains(_rule)), reason: reason);
          expect(await store.savedNames(kind), contains(_rule),
              reason: reason);
        }
      }
    });

    test('when npp loads its rules, then the warning names where that rule is'
        ' stored and says deleting it there stops the warning', () async {
      for (final MapEntry(key: what, value: (:stored, loads: _, named: _))
          in _missingReferenceCases().entries) {
        for (final store in await newStores()) {
          final reason = '${store.name}: $what';
          for (final (kind, json) in stored) {
            await store.save(kind, json['id'] as String, json);
          }
          final (kind, _) = stored.last;

          final warnings = await warningsDuring(store.load);

          expect(
            warnings.where((w) => warnsAbout(w, _rule)),
            [store.storedAt(kind, _rule)],
            reason: reason,
          );
        }
      }
    });
  });

  group('Given each persistence method and a stored client group member or'
      ' service ACL that npp did not load because it names a rule that isn\'t'
      ' stored', () {
    test('when a manager deletes it by id, then the delete succeeds, its key'
        ' or file is gone, and the next load gives no warning for it',
        () async {
      final cases = _missingReferenceCases().entries.where(
        (c) => const {'client_group_member', 'service_acl'}
            .contains(c.value.stored.last.$1),
      );
      expect(cases, hasLength(5), reason: 'every member and ACL case');
      for (final MapEntry(key: what, value: (:stored, loads: _, named: _))
          in cases) {
        for (final store in await newStores()) {
          final reason = '${store.name}: $what';
          for (final (kind, json) in stored) {
            await store.save(kind, json['id'] as String, json);
          }
          final (kind, _) = stored.last;
          final c = await start(store);

          final response = await deleteRule(c, droppableTargets[kind]!, _rule);

          expect(response.respType, AtRpcRespType.success,
              reason: '$reason: ${response.message}');
          expect(await store.savedNames(kind), isNot(contains(_rule)),
              reason: reason);
          final again = await deleteRule(c, droppableTargets[kind]!, _rule);
          expect(again.message,
              'No ${droppableTargets[kind]} with id $_rule, so nothing is'
              ' deleted.',
              reason: '$reason: a second delete');
          final warnings = await warningsDuring(store.load);
          expect(warnings.where((w) => warnsAbout(w, _rule)), isEmpty,
              reason: reason);
        }
      }
    });
  });

  group('Given each persistence method and a stored service that npp did not'
      ' load because it names a daemon that isn\'t stored, with a service ACL'
      ' naming that service', () {
    test('when a manager deletes the service, then both are deleted from'
        ' storage and the answer lists the service ACL', () async {
      for (final store in await newStores()) {
        await store.save('client_group', 'g1', {'id': 'g1', 'name': 'g1'});
        await store.save('service', 's1', {
          'id': 's1',
          'daemonId': _missing,
          'deviceName': 'dev',
          'deviceGroupName': 'grp',
        });
        await store.save('service_acl', 'a1', {
          'id': 'a1',
          'serviceId': 's1',
          'clientGroupId': 'g1',
          'permitOpen': 'localhost:22',
        });
        final c = await start(store);

        final response = await deleteRule(c, 'Service', 's1');

        expect(response.respType, AtRpcRespType.success,
            reason: '${store.name}: ${response.message}');
        expect(await store.savedNames('service'), isEmpty, reason: store.name);
        expect(await store.savedNames('service_acl'), isEmpty,
            reason: store.name);
        expect(await store.savedNames('client_group'), ['g1'],
            reason: store.name);
        expect(
          response.payload['removed'],
          [
            {'target': 'ServiceACL', 'id': 'a1'},
          ],
          reason: store.name,
        );
        final again = await deleteRule(c, 'Service', 's1');
        expect(again.message, 'No Service with id s1, so nothing is deleted.',
            reason: '${store.name}: a second delete');
      }
    });
  });

  group('Given each persistence method and a stored client group member or'
      ' service ACL that npp did not load, naming a client or client group'
      ' that it did load', () {
    test('when that client or client group is deleted, then the member or'
        ' service ACL is deleted from storage with it, and the answer lists'
        ' it', () async {
      final cases = <(String, String, String, List<(String, Map<String, dynamic>)>)>[
        (
          'Client',
          'c1',
          'client_group_member',
          [
            ('client', {'id': 'c1', 'name': 'Alice', 'atSign': '@alice'}),
            ('client_group_member', {
              'id': _rule,
              'clientId': 'c1',
              'clientGroupId': _missing,
            }),
          ],
        ),
        (
          'ClientGroup',
          'g1',
          'client_group_member',
          [
            ('client_group', {'id': 'g1', 'name': 'g1'}),
            ('client_group_member', {
              'id': _rule,
              'clientId': _missing,
              'clientGroupId': 'g1',
            }),
          ],
        ),
        (
          'ClientGroup',
          'g1',
          'service_acl',
          [
            ('client_group', {'id': 'g1', 'name': 'g1'}),
            ('service_acl', {
              'id': _rule,
              'serviceId': _missing,
              'clientGroupId': 'g1',
              'permitOpen': 'localhost:22',
            }),
          ],
        ),
      ];
      for (final (target, id, kind, stored) in cases) {
        for (final store in await newStores()) {
          final reason = '${store.name}: $target $id, $kind';
          for (final (k, json) in stored) {
            await store.save(k, json['id'] as String, json);
          }
          final c = await start(store);

          final response = await deleteRule(c, target, id);

          expect(response.respType, AtRpcRespType.success,
              reason: '$reason: ${response.message}');
          expect(await store.savedNames(kind), isEmpty, reason: reason);
          expect(
            response.payload['removed'],
            [
              {'target': droppableTargets[kind], 'id': _rule},
            ],
            reason: reason,
          );
        }
      }
    });
  });

  group('Given no rule of a kind has a given id, loaded or not', () {
    test('when a manager deletes that id, then the delete is answered "No'
        ' <Kind> with id <id>, so nothing is deleted." and nothing changes',
        () async {
      for (final store in await newStores()) {
        for (final (kind, json) in _missingReferenceCases()
            .values
            .expand((c) => c.stored)) {
          await store.save(kind, json['id'] as String, json);
        }
        Future<Map<String, List<String>>> saved() async => {
          for (final kind in _fileKindsInTest) kind: await store.savedNames(kind),
        };
        final before = await saved();
        final c = await start(store);

        for (final target in idKeys.keys) {
          final response = await deleteRule(c, target, 'nope');

          expect(response.respType, AtRpcRespType.error,
              reason: '${store.name}: $target');
          expect(response.message, 'No $target with id nope, so nothing is'
              ' deleted.', reason: '${store.name}: $target');
        }
        expect(await saved(), before, reason: store.name);
      }
    });
  });

  group('Given a rule npp did not load whose pre-delete hook fails', () {
    test('when a manager deletes it, then the answer is an error, the rule'
        ' stays stored and still deletable, and deleting it again removes it',
        () async {
      for (final store in await newStores()) {
        await store.save('client_group', 'g1', {'id': 'g1', 'name': 'g1'});
        await store.save('client_group_member', _rule, {
          'id': _rule,
          'clientId': _missing,
          'clientGroupId': 'g1',
        });
        final cache = await store.load();
        final hooks = store.hooks();
        final delete = hooks.preDeleteClientGroupMember!;
        var fail = true;
        hooks.preDeleteClientGroupMember = (member) async {
          if (fail) {
            fail = false;
            throw Exception('hook failed');
          }
          await delete(member);
        };
        final c = ManagerRpcCallbacks(
          atClient: store.atClient,
          nppCache: cache,
          binariesVersion: '1.2.3',
          handler: NppRequestHandler(nppCache: cache),
          nppOperationHooks: hooks,
          policyAtsign: policy.toAtsign(),
          onEvent: (_) async {},
        );

        final failed = await deleteRule(c, 'ClientGroupMember', _rule);

        expect(failed.respType, AtRpcRespType.error, reason: store.name);
        expect(await store.savedNames('client_group_member'), [_rule],
            reason: store.name);

        final retried = await deleteRule(c, 'ClientGroupMember', _rule);

        expect(retried.respType, AtRpcRespType.success,
            reason: '${store.name}: ${retried.message}');
        expect(await store.savedNames('client_group_member'), isEmpty,
            reason: store.name);
      }
    });
  });

  group('Given a policy directory holding a rule file named other than its id'
      ' and kind', () {
    test('when npp loads its rules, then that rule is not loaded and a warning'
        ' names the file', () async {
      const rules = <String, Map<String, dynamic>>{
        'client': {'id': '1', 'name': 'Alice', 'atSign': '@alice'},
        'client_group': {'id': '1', 'name': 'g1'},
        'client_group_member': {
          'id': '1',
          'clientId': 'none',
          'clientGroupId': 'none',
        },
        'daemon': {'id': '1', 'atSign': '@daemon'},
        'service': {
          'id': '1',
          'daemonId': 'none',
          'deviceName': 'dev',
          'deviceGroupName': 'grp',
        },
        'service_acl': {
          'id': '1',
          'serviceId': 'none',
          'clientGroupId': 'none',
          'permitOpen': 'localhost:22',
        },
      };
      for (final MapEntry(key: kind, value: json) in rules.entries) {
        await File(
          '${directory.path}/alice_$kind.json',
        ).writeAsString(jsonEncode(json));
      }

      final logger = nppPersistenceLogger.logger;
      final level = logger.level;
      logger.level = Level.ALL;
      final warnings = <String>[];
      final subscription = logger.onRecord
          .where((r) => r.level == Level.WARNING)
          .listen((r) => warnings.add(r.message));
      late NppCache loaded;
      try {
        loaded = (await nppCacheFromFiles(policyDirectory: directory)).cache;
      } finally {
        await subscription.cancel();
        logger.level = level;
      }

      expect(loaded.clients, isEmpty);
      expect(loaded.clientGroups, isEmpty);
      expect(loaded.clientGroupMembers, isEmpty);
      expect(loaded.daemons, isEmpty);
      expect(loaded.services, isEmpty);
      expect(loaded.serviceACLs, isEmpty);
      for (final kind in rules.keys) {
        expect(
          warnings.where((w) => w.contains('alice_$kind.json')),
          isNotEmpty,
          reason: 'a warning naming alice_$kind.json',
        );
      }
    });
  });

  group("Given each persistence method and a stored rule whose key or file"
      " name doesn't carry its id", () {
    test('when npp loads its rules, then that rule is not loaded and a warning'
        ' names it', () async {
      for (final store in await newStores()) {
        await store.save('client', 'alice', {
          'id': 'alice-id',
          'name': 'Alice',
          'atSign': '@alice',
        });
        await store.save('client', 'Bob-ID', {
          'id': 'Bob-ID',
          'name': 'Bob',
          'atSign': '@bob',
        });
        await store.save('client', 'carol-id', {
          'id': 'Carol-ID',
          'name': 'Carol',
          'atSign': '@carol',
        });
        await store.save('client', 'dave', {'name': 'Dave', 'atSign': '@dave'});

        late NppCache loaded;
        final warnings = await warningsDuring(
          () async => loaded = await store.load(),
        );

        expect(
          ruleIds(loaded),
          unorderedEquals(store.foldsNames ? ['Bob-ID', 'Carol-ID'] : ['Bob-ID']),
          reason: store.name,
        );
        expect(
          warnings.where((w) => w.contains('alice-id')),
          isNotEmpty,
          reason: store.name,
        );
        expect(
          warnings.where((w) => w.contains('dave')),
          isNotEmpty,
          reason: '${store.name}: a rule with no id',
        );
        if (!store.foldsNames) {
          expect(
            warnings.where((w) => w.contains('Carol-ID')),
            isNotEmpty,
            reason: store.name,
          );
        }
      }
    });
  });

  group("Given the policy atSign's atServer holds a `cached:`, `public:` or"
      " shared key in npp's namespace", () {
    Map<String, dynamic> client(String id) =>
        {'id': id, 'name': id, 'atSign': '@$id'};

    /// Stores, as the keys c1 to c4, a cached key, a public key, a shared key
    /// and a key of another atSign, each holding a client rule.
    Future<void> storeRulesPolicyDoesNotOwn(
      NoPortsHarness harness,
      AtClient policyClient,
      AtClient otherClient,
    ) async {
      const policy = '@policy';
      const other = '@other';
      final cached = await otherClient.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = 'c1'
            ..namespace = 'client.npp.sshnp'
            ..sharedWith = policy
            ..sharedBy = other
            ..metadata = (Metadata()..ttr = 3600),
          value: jsonEncode(client('c1')),
        ),
        encryptValue: false,
      );
      expect(
        cached.notificationStatusEnum,
        NotificationStatusEnum.delivered,
        reason: 'notifying c1',
      );
      expect(
        await policyClient.put(
          AtKey.public('c2', namespace: 'client.npp.sshnp', sharedBy: policy)
              .build(),
          jsonEncode(client('c2')),
          putRequestOptions: PutRequestOptions()..useRemoteAtServer = true,
        ),
        isTrue,
        reason: 'saving a public key',
      );
      expect(
        await policyClient.put(
          AtKey()
            ..key = 'c3'
            ..namespace = 'client.npp.sshnp'
            ..sharedBy = policy
            ..sharedWith = other,
          jsonEncode(client('c3')),
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = false
            ..useRemoteAtServer = true,
        ),
        isTrue,
        reason: 'saving a shared key',
      );
      harness.server[policy].storeAsIs(
        'c4.client.npp.sshnp@other',
        jsonEncode(client('c4')),
      );
    }

    test('when npp loads its rules from the atServer, then it loads only keys'
        ' the policy atSign owns, unshared, and skips the rest with a'
        ' warning', () async {
      const policy = '@policy';
      const other = '@other';
      final harness = NoPortsHarness.create(atSigns: {policy, other});
      final policyClient = await harness.openClient(policy, namespace: 'sshnp');
      final otherClient = await harness.openClient(other, namespace: 'sshnp');
      await nppOperationHooksForAtServer(
        atClient: policyClient,
        domainNamespace: 'npp',
        baseNamespace: 'sshnp',
      ).prePutClient!(Client.fromJson(client('c0')));
      await storeRulesPolicyDoesNotOwn(harness, policyClient, otherClient);

      final logger = nppPersistenceLogger.logger;
      final level = logger.level;
      logger.level = Level.ALL;
      final warnings = <String>[];
      final subscription = logger.onRecord
          .where((r) => r.level == Level.WARNING)
          .listen((r) => warnings.add(r.message));
      late NppCache loaded;
      try {
        loaded = (await nppCacheFromAtServer(
          atClient: policyClient,
          baseNamespace: 'sshnp',
          domainNamespace: 'npp',
        )).cache;
      } finally {
        await subscription.cancel();
        logger.level = level;
      }

      expect(ruleIds(loaded), ['c0']);
      for (final skipped in [
        'cached:@policy:c1.client.npp.sshnp@other',
        'public:c2.client.npp.sshnp@policy',
        '@other:c3.client.npp.sshnp@policy',
        'c4.client.npp.sshnp@other',
      ]) {
        expect(
          warnings.where(
            (w) => w.contains(skipped) && w.contains('owns, unshared'),
          ),
          isNotEmpty,
          reason: 'a warning naming $skipped',
        );
      }
    });

    test('a key the policy Atsign does not own, or that is shared or public,'
        ' is not one of npp\'s rules: it is skipped, never fetched, and not'
        ' listed', () async {
      const policy = '@policy';
      const other = '@other';
      final harness = NoPortsHarness.create(atSigns: {policy, other});
      final policyClient = await harness.openClient(policy, namespace: 'sshnp');
      final otherClient = await harness.openClient(other, namespace: 'sshnp');
      await nppOperationHooksForAtServer(
        atClient: policyClient,
        domainNamespace: 'npp',
        baseNamespace: 'sshnp',
      ).prePutClient!(Client.fromJson(client('c0')));
      await storeRulesPolicyDoesNotOwn(harness, policyClient, otherClient);
      final commands = <String>[];
      harness.server[policy].holdCommand = (command) {
        commands.add(command);
        return null;
      };

      final load = await nppCacheFromAtServer(
        atClient: policyClient,
        baseNamespace: 'sshnp',
        domainNamespace: 'npp',
      );

      expect(ruleIds(load.cache), ['c0']);
      expect(load.notLoaded, isEmpty);
      expect(
        commands.where((c) => c.contains('c0.client.npp.sshnp')),
        isNotEmpty,
        reason: 'the rule the policy Atsign owns is fetched',
      );
      for (final stranger in ['c1', 'c2', 'c3', 'c4']) {
        expect(
          commands.where((c) => c.contains('$stranger.client.npp.sshnp')),
          isEmpty,
          reason: 'no command asks the atServer for $stranger',
        );
      }
    });
  });

  group('npp loads every stored rule, or says which it could not', () {
    const rulesNamespace = 'npp';

    setUp(() {
      final rootLevel = AtSignLogger.root_level;
      addTearDown(() => AtSignLogger.root_level = rootLevel);
      AtSignLogger.root_level = 'severe';
    });

    /// The result of loading from [store], or the exception it throws.
    Future<Object> outcome(_Store store) async {
      try {
        return await store.loadAll();
      } on NppRulesUnreadableException catch (e) {
        return e;
      }
    }

    /// The load [store] gives, which the test expects to succeed.
    Future<NppLoad> loaded(_Store store) async {
      final result = await outcome(store);
      expect(result, isA<NppLoad>(), reason: '${store.name}: $result');
      return result as NppLoad;
    }

    /// The exception [store]'s load throws, which the test expects.
    Future<NppRulesUnreadableException> refused(_Store store) async {
      final result = await outcome(store);
      expect(
        result,
        isA<NppRulesUnreadableException>(),
        reason: '${store.name}: the load returned',
      );
      return result as NppRulesUnreadableException;
    }

    test('1. A rule npp cannot read stops the load', () async {
      final harness = NoPortsHarness.create(atSigns: {policy});
      final enrollment = harness.server[policy].enroll(
        appName: 'npp',
        deviceName: 'npp',
        namespaces: {'sshnp': 'rw'},
      );
      Future<AtClient> open(WrittenAtKeysIo keys) async {
        final atClient = await harness.openClient(
          policy,
          namespace: 'sshnp',
          keys: keys,
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );
        await completePostQuantumStartUp(
          atClient,
          program: 'policy service',
          publishes: policyServicePostQuantumNamespaces,
        );
        return atClient;
      }

      final writer = await open(
        InMemoryAtKeysIo.holding(policy, enrollment.keys),
      );
      await nppOperationHooksForAtServer(
        atClient: writer,
        domainNamespace: rulesNamespace,
        baseNamespace: 'sshnp',
      ).prePutClientGroup!(ClientGroup(id: 'g1', name: 'G'));
      await writer.stop();
      final reader = await open(
        InMemoryAtKeysIo.holding(
          policy,
          harness.server[policy]
              .enroll(
                appName: 'npp2',
                deviceName: 'npp2',
                namespaces: {'sshnp': 'rw'},
              )
              .keys,
        ),
      );

      Object? returned;
      Object? thrown;
      try {
        returned = await nppCacheFromAtServer(
          atClient: reader,
          baseNamespace: 'sshnp',
          domainNamespace: rulesNamespace,
        );
      } catch (e) {
        thrown = e;
      }

      expect(returned, isNull, reason: 'no rules are returned');
      expect(thrown, isA<NppRulesUnreadableException>());
      final unread = (thrown as NppRulesUnreadableException).unread.single;
      expect(unread.storedName, 'g1.client_group.npp.sshnp@policy');
      expect(
        AtKey.fromString(unread.storedName).toString(),
        unread.storedName,
        reason: 'the name is a full atKey',
      );
      expect(unread.cause, isA<NskeyPrivateUnavailableException>());
      final message = (unread.cause as AtException).message;
      expect(message, contains('no nskey private held for @policy:sshnp'));
      expect(thrown.toString(), '${unread.storedName}: $message');
    }, timeout: const Timeout(Duration(seconds: 180)));

    test('1. A rule npp cannot read stops the load (its self encryption key'
        ' is missing)', () async {
      final store = (await newStores()).last as _AtServerStore;
      await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
      final harness = store._harness;
      final keys = harness.server[policy]
          .enroll(
            appName: 'reader',
            deviceName: 'reader',
            namespaces: {'sshnp': 'rw'},
          )
          .keys
        // ignore: deprecated_member_use
        ..defaultSelfEncryptionKey = null;
      final reader = await harness.openClient(
        policy,
        namespace: 'sshnp',
        keys: InMemoryAtKeysIo.holding(policy, keys),
      );
      final writerRead = await store.atClient.get(
        AtKey()
          ..key = 'g1'
          ..namespace = 'client_group.npp.sshnp'
          ..sharedBy = policy,
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
      );
      expect(
        writerRead.value,
        contains('"id":"g1"'),
        reason: 'the keyfile that wrote the rule opens it',
      );

      Object? returned;
      Object? thrown;
      try {
        returned = await nppCacheFromAtServer(
          atClient: reader,
          baseNamespace: 'sshnp',
          domainNamespace: 'npp',
        );
      } catch (e) {
        thrown = e;
      }

      expect(returned, isNull, reason: 'no rules are returned');
      expect(thrown, isA<NppRulesUnreadableException>());
      final unread = (thrown as NppRulesUnreadableException).unread.single;
      expect(unread.storedName, 'g1.client_group.npp.sshnp@policy');
      expect(unread.cause, isA<AtKeyNotFoundException>());
      expect(
        (unread.cause as AtException).message,
        contains('self_encryption_key'),
        reason: 'the get failed opening the rule, not finding it',
      );
    }, timeout: const Timeout(Duration(seconds: 180)));

    test('2. A rule with no value stops the load', () async {
      final store = (await newStores()).last;
      await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
      await store.saveText('client_group', 'empty', '');
      await store.saveText('client_group', 'empty2', '');

      final e = await refused(store);

      expect(
        e.unread.map((u) => u.storedName),
        unorderedEquals([
          'empty.client_group.npp.sshnp@policy',
          'empty2.client_group.npp.sshnp@policy',
        ]),
        reason: 'every rule with no value is named, not only the first',
      );
      expect(e.unread.map((u) => u.cause), everyElement(isNull));
      expect(
        e.toString().split('\n'),
        unorderedEquals([
          'empty.client_group.npp.sshnp@policy: no value',
          'empty2.client_group.npp.sshnp@policy: no value',
        ]),
      );
      final unread = e.unread.firstWhere(
        (u) => u.storedName.startsWith('empty.'),
      );
      final key = AtKey.fromString(unread.storedName);
      expect(
        (key.key, key.namespace, key.sharedBy),
        ('empty.client_group.npp', 'sshnp', policy),
        reason: 'the name round-trips as the atKey a delete takes',
      );
    });

    test('2. A rule with no value stops the load (a value that is null)',
        () async {
      final store = (await newStores()).last as _AtServerStore;
      await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
      await store.save('client_group', 'later', {'id': 'later', 'name': 'L'});
      final hidden = await store.hideWhenRead('client_group', 'later');

      final e = await refused(store);

      expect(hidden(), isTrue, reason: 'the rule was held back before its read');
      expect(e.unread.map((u) => u.storedName),
          ['later.client_group.npp.sshnp@policy']);
      expect(e.unread.single.cause, isNull);
      expect(e.toString(), 'later.client_group.npp.sshnp@policy: no value');
    });

    test('3. A rule file npp cannot read stops the load', () async {
      final store = (await newStores()).first as _FileStore;
      await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
      await store.save('client_group', 'locked', {'id': 'locked', 'name': 'L'});
      store.makeUnreadable('client_group', 'locked');

      final e = await refused(store);

      final unread = e.unread.single;
      expect(unread.storedName, store.storedName('client_group', 'locked'));
      expect(unread.cause, isA<FileSystemException>());
      expect(
        e.toString(),
        allOf(
          startsWith('${unread.storedName}: '),
          contains('Permission denied'),
        ),
      );
    });

    test('4. A rule deleted while npp loads is not an error', () async {
      for (final store in await newStores()) {
        await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
        await store.save('client_group', 'gone', {'id': 'gone', 'name': 'X'});
        final deleted = await store.deleteWhenRead('client_group', 'gone');

        final result = await loaded(store);

        expect(deleted(), isTrue, reason: '${store.name}: the delete ran');
        expect(ruleIds(result.cache), ['g1'], reason: store.name);
        expect(result.notLoaded, isEmpty, reason: store.name);
      }
    });

    /// A rule, with the others it needs, of each kind of stored rule that
    /// will never load, by what is wrong with it.
    final neverLoads =
        <
          String,
          ({
            Future<void> Function(_Store) store,
            NppNotLoadedReason reason,
            String why,
            String? id,
            String named,
            List<String> loads,
          })
        >{
          'not JSON': (
            store: (s) => s.saveText('client_group', 'bad', 'not json'),
            reason: NppNotLoadedReason.notParsed,
            why: 'it is not JSON',
            id: null,
            named: 'bad',
            loads: ['g1'],
          ),
          'a JSON array': (
            store: (s) => s.saveText('client_group', 'bad', '[]'),
            reason: NppNotLoadedReason.notParsed,
            why: 'it is not a JSON object',
            id: null,
            named: 'bad',
            loads: ['g1'],
          ),
          'JSON that is not a rule of its kind': (
            store: (s) => s.save('client_group', 'bad', {'id': 'bad'}),
            reason: NppNotLoadedReason.notParsed,
            why: 'it is not a client_group',
            id: null,
            named: 'bad',
            loads: ['g1'],
          ),
          'stored under a name other than its id': (
            store: (s) => s.save('client_group', 'bad', {
              'id': 'other',
              'name': 'B',
            }),
            reason: NppNotLoadedReason.notParsed,
            why: 'does not carry its id other',
            id: null,
            named: 'bad',
            loads: ['g1'],
          ),
          "a second client with a loaded client's atSign": (
            store: (s) async {
              await s.save('client', 'c2', {
                'id': 'c2',
                'name': 'B',
                'atSign': '@alice',
              });
              await s.save('client', 'c1', {
                'id': 'c1',
                'name': 'A',
                'atSign': '@alice',
              });
            },
            reason: NppNotLoadedReason.duplicate,
            why: 'with atSign @alice when that atSign already exists',
            id: '',
            named: '',
            loads: ['g1'],
          ),
          'a membership naming a client group that is not stored': (
            store: (s) async {
              await s.save('client', 'c1', {
                'id': 'c1',
                'name': 'A',
                'atSign': '@alice',
              });
              await s.save('client_group_member', 'm1', {
                'id': 'm1',
                'clientId': 'c1',
                'clientGroupId': 'nogroup',
              });
            },
            reason: NppNotLoadedReason.namesMissing,
            why: 'ClientGroup with id nogroup',
            id: 'm1',
            named: 'm1',
            loads: ['g1', 'c1'],
          ),
        };

    for (final MapEntry(key: row, value: want) in neverLoads.entries) {
      test('6. A rule that will never load is listed with why, and the rest'
          ' load ($row)', () async {
        for (final store in await newStores()) {
          await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
          await want.store(store);
          if (store is _FileStore) store.listLastNameFirst();

          final result = await loaded(store);

          final reason = store.name;
          final kind = switch (want.reason) {
            NppNotLoadedReason.duplicate => 'client',
            NppNotLoadedReason.namesMissing => 'client_group_member',
            NppNotLoadedReason.notParsed => 'client_group',
          };
          expect(
            result.notLoaded,
            hasLength(1),
            reason: '$reason: the one rule that will never load',
          );
          final entry = result.notLoaded.single;
          expect(entry.reason, want.reason, reason: reason);
          expect(entry.why, contains(want.why), reason: reason);
          if (want.reason == NppNotLoadedReason.duplicate) {
            final ids = ruleIds(result.cache);
            expect(ids, hasLength(2), reason: reason);
            expect(ids, contains('g1'), reason: reason);
            expect(
              ids,
              contains('c1'),
              reason: '$reason: the client stored under the first name loads',
            );
            expect(
              entry.id,
              'c2',
              reason: '$reason: the id of the client not loaded',
            );
            expect(
              entry.storedName,
              store.storedName(kind, entry.id!),
              reason: reason,
            );
          } else {
            expect(ruleIds(result.cache), unorderedEquals(want.loads),
                reason: reason);
            expect(entry.id, want.id, reason: reason);
            expect(
              entry.storedName,
              store.storedName(kind, want.named),
              reason: reason,
            );
          }
        }
      });
    }

    test('6. A rule that will never load is listed with why, and the rest'
        ' load (a rule file that is not UTF-8)', () async {
      final store = (await newStores()).first as _FileStore;
      await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
      await File(
        store.storedName('client_group', 'bad'),
      ).writeAsBytes([0xff, 0xfe, 0xfd]);

      final result = await loaded(store);

      expect(ruleIds(result.cache), ['g1']);
      final entry = result.notLoaded.single;
      expect(entry.reason, NppNotLoadedReason.notParsed);
      expect(entry.why, contains('it is not UTF-8 text'));
      expect(entry.storedName, store.storedName('client_group', 'bad'));
    });

    test('6. A rule that will never load is listed with why, and the rest'
        ' load (a policy directory path with a trailing separator)', () async {
      final store = (await newStores()).first as _FileStore;
      final withSeparator = Directory('${store.directory.path}/');
      await store.save('client_group_member', 'm1', {
        'id': 'm1',
        'clientId': 'nobody',
        'clientGroupId': 'nogroup',
      });
      final listed = withSeparator.listSync().single.path;

      final result = await nppCacheFromFiles(policyDirectory: withSeparator);

      expect(
        '${withSeparator.path}/m1_client_group_member.json',
        isNot(listed),
        reason: 'a name built from the directory path is not the listed one',
      );
      final entry = result.notLoaded.single;
      expect(entry.reason, NppNotLoadedReason.namesMissing);
      expect(entry.storedName, listed);
    });

    test('7. A load with every rule readable lists nothing as not loaded',
        () async {
      for (final store in await newStores()) {
        for (final (kind, json) in [
          ('client', {'id': 'c1', 'name': 'A', 'atSign': '@alice'}),
          ('client_group', {'id': 'g1', 'name': 'G'}),
          (
            'client_group_member',
            {'id': 'm1', 'clientId': 'c1', 'clientGroupId': 'g1'},
          ),
          ('daemon', {'id': 'd1', 'atSign': '@daemon'}),
          (
            'service',
            {
              'id': 's1',
              'daemonId': 'd1',
              'deviceName': 'dev',
              'deviceGroupName': 'grp',
            },
          ),
          (
            'service_acl',
            {
              'id': 'a1',
              'serviceId': 's1',
              'clientGroupId': 'g1',
              'permitOpen': 'localhost:22',
            },
          ),
        ]) {
          await store.save(kind, json['id']!, json);
        }

        final result = await loaded(store);

        expect(
          ruleIds(result.cache),
          unorderedEquals(['c1', 'g1', 'm1', 'd1', 's1', 'a1']),
          reason: store.name,
        );
        expect(result.notLoaded, isEmpty, reason: store.name);
      }
    });

    test('a stored rule of a kind npp does not know is skipped, not read and'
        ' not listed', () async {
      for (final store in await newStores()) {
        await store.save('client_group', 'g1', {'id': 'g1', 'name': 'G'});
        await store.saveText('widget', 'w1', '');

        final result = await loaded(store);

        expect(ruleIds(result.cache), ['g1'], reason: store.name);
        expect(result.notLoaded, isEmpty, reason: store.name);
      }
    });
  });
}

/// The ids of every rule [cache] holds.
List<String?> ruleIds(NppCache cache) => [
  ...cache.clients,
  ...cache.clientGroups,
  ...cache.clientGroupMembers,
  ...cache.daemons,
  ...cache.services,
  ...cache.serviceACLs,
].map((r) => r.id).toList();

/// Where npp keeps its rules, as `--persistence-method` chooses.
abstract class _Store {
  String get name;

  /// Whether names are folded, as atServer keys are, so `carol-id` names the
  /// rule `Carol-ID`.
  bool get foldsNames;
  AtClient get atClient;
  Future<NppCache> load();

  /// What the store's loader returns, with what it did not load.
  Future<NppLoad> loadAll();

  /// Arranges that the [kind] rule under [name] is deleted from the store
  /// after the loader lists the stored rules and before it reads that one,
  /// and returns whether that delete has run.
  Future<bool Function()> deleteWhenRead(String kind, String name);
  NppOperationHooks hooks();

  /// Saves [json] as a [kind] rule (`client`, `service_acl` …) under [name],
  /// as something other than npp's own hooks might.
  Future<void> save(String kind, String name, Map<String, dynamic> json);

  /// Saves [text] as the value of the [kind] rule under [name], whatever it
  /// holds.
  Future<void> saveText(String kind, String name, String text);

  /// The name a load gives the [kind] rule stored under [name]: the full
  /// atKey a delete takes, or the file's path.
  String storedName(String kind, String name);

  /// The names of the [kind] rules the store holds, read from the store
  /// itself rather than through npp's loader.
  Future<List<String>> savedNames(String kind);

  /// The value of the [kind] rule stored under [name], read from the store
  /// itself rather than through npp's loader.
  Future<String> savedText(String kind, String name);

  /// The end of npp's load warning for the [kind] rule stored under [name]:
  /// where it is stored and how to remove it.
  Matcher storedAt(String kind, String name);
}

class _FileStore implements _Store {
  final Directory directory;
  @override
  final AtClient atClient;

  _FileStore(this.directory, this.atClient);

  @override
  String get name => 'file';

  @override
  bool get foldsNames => false;

  @override
  Future<NppCache> load() async => (await loadAll()).cache;

  @override
  Future<NppLoad> loadAll() => nppCacheFromFiles(policyDirectory: _directory);

  late Directory _directory = directory;

  @override
  Future<bool Function()> deleteWhenRead(String kind, String name) async {
    var deleted = false;
    _directory = _Listing(
      directory,
      _replacing(storedName(kind, name), (f) => _DeletedOnRead(f, () {
        deleted = true;
      })),
    );
    return () => deleted;
  }

  /// Arranges that the loader's read of the [kind] rule under [name] fails
  /// as a file the user may not open does.
  void makeUnreadable(String kind, String name) {
    _directory = _Listing(
      directory,
      _replacing(storedName(kind, name), _Unreadable.new),
    );
  }

  /// Arranges that the file system lists the rule files last name first.
  void listLastNameFirst() {
    _directory = _Listing(
      directory,
      (entities) => [...entities]..sort((a, b) => b.path.compareTo(a.path)),
    );
  }

  @override
  NppOperationHooks hooks() =>
      nppOperationHooksForFiles(policyDirectory: directory);

  @override
  Future<void> save(String kind, String name, Map<String, dynamic> json) =>
      saveText(kind, name, jsonEncode(json));

  @override
  Future<void> saveText(String kind, String name, String text) =>
      File(storedName(kind, name)).writeAsString(text);

  @override
  String storedName(String kind, String name) =>
      '${directory.path}/${name}_$kind.json';

  @override
  Matcher storedAt(String kind, String name) => endsWith(
    'It is still stored, as the file ${directory.path}/${name}_$kind.json;'
    " delete it through npp's manager RPC, or delete that file, to stop this"
    ' warning.',
  );

  @override
  Future<String> savedText(String kind, String name) =>
      File(storedName(kind, name)).readAsString();

  @override
  Future<List<String>> savedNames(String kind) async => directory
      .listSync()
      .map((f) => f.uri.pathSegments.last)
      .where((n) => n.endsWith('_$kind.json'))
      .map((n) => n.substring(0, n.length - '_$kind.json'.length))
      .toList();
}

class _AtServerStore implements _Store {
  @override
  final AtClient atClient;

  _AtServerStore(this.atClient, this._harness);

  final NoPortsHarness _harness;

  @override
  String get name => 'atserver';

  @override
  bool get foldsNames => true;

  @override
  Future<NppCache> load() async => (await loadAll()).cache;

  @override
  Future<NppLoad> loadAll() => nppCacheFromAtServer(
    atClient: atClient,
    baseNamespace: 'sshnp',
    domainNamespace: 'npp',
  );

  @override
  Future<bool Function()> deleteWhenRead(String kind, String name) =>
      _whenRead(
        kind,
        name,
        (other, key) => other.delete(
          key,
          deleteRequestOptions: DeleteRequestOptions()
            ..useRemoteAtServer = true,
        ),
      );

  /// Arranges that the [kind] rule under [name] is held back, as one not yet
  /// available is, after the loader lists the stored rules and before it
  /// reads that one, and returns whether that has happened.
  Future<bool Function()> hideWhenRead(String kind, String name) => _whenRead(
    kind,
    name,
    (other, key) => other.put(
      key..metadata = (Metadata()..ttb = 3600000),
      'hidden',
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true,
    ),
  );

  /// Arranges that [act], on a second connection, runs on the [kind] rule
  /// under [name] after the loader lists the stored rules and before it
  /// reads that one, and returns whether it has run.
  Future<bool Function()> _whenRead(
    String kind,
    String name,
    Future<Object?> Function(AtClient other, AtKey key) act,
  ) async {
    final key = AtKey()
      ..key = name
      ..namespace = '$kind.npp.sshnp'
      ..sharedBy = atClient.getCurrentAtSign();
    // NOTE: another connection acts, because a held command holds every
    // later one on its own
    final policy = atClient.getCurrentAtSign()!;
    final other = await _harness.openClient(
      policy,
      namespace: 'sshnp',
      keys: InMemoryAtKeysIo.holding(
        policy,
        _harness.server[policy]
            .enroll(
              appName: 'deleter',
              deviceName: 'deleter',
              namespaces: {'sshnp': 'rw'},
            )
            .keys,
      ),
    );
    var done = false;
    _harness.server[policy].holdCommand = (command) {
      if (done || !command.startsWith('llookup:')) return null;
      if (!command.contains(storedName(kind, name))) return null;
      return act(other, key).then((_) => done = true);
    };
    return () => done;
  }

  @override
  NppOperationHooks hooks() => nppOperationHooksForAtServer(
    atClient: atClient,
    domainNamespace: 'npp',
    baseNamespace: 'sshnp',
  );

  @override
  Future<void> save(String kind, String name, Map<String, dynamic> json) =>
      saveText(kind, name, jsonEncode(json));

  @override
  Future<void> saveText(String kind, String name, String text) async {
    final bool saved = await atClient.put(
      AtKey()
        ..key = name
        ..namespace = '$kind.npp.sshnp'
        ..sharedBy = atClient.getCurrentAtSign(),
      text,
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true,
    );
    expect(saved, isTrue, reason: 'saving $kind $name');
  }

  @override
  String storedName(String kind, String name) =>
      '$name.$kind.npp.sshnp${atClient.getCurrentAtSign()}';

  @override
  Matcher storedAt(String kind, String name) => allOf(
    contains(
      'It is still stored, as the key'
      ' $name.$kind.npp.sshnp${atClient.getCurrentAtSign()};',
    ),
    endsWith(
      "; delete it through npp's manager RPC, or delete that key, to stop"
      ' this warning.',
    ),
  );

  @override
  Future<String> savedText(String kind, String name) async {
    final AtValue stored = await atClient.get(
      AtKey()
        ..key = name
        ..namespace = '$kind.npp.sshnp'
        ..sharedBy = atClient.getCurrentAtSign(),
      getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
    );
    return stored.value as String;
  }

  @override
  Future<List<String>> savedNames(String kind) async => [
    for (final AtKey key in await atClient.getAtKeys(
      regex: '.*\\.$kind\\.npp\\.sshnp',
      useRemoteAtServer: true,
    ))
      key.key.substring(0, key.key.length - '.$kind.npp'.length),
  ];
}

/// A policy directory whose listing is what [_list] makes of the real one's,
/// as a file system that lists in another order, or lists a file that then
/// fails, would give.
class _Listing implements Directory {
  _Listing(this._real, this._list);

  final Directory _real;
  final List<FileSystemEntity> Function(List<FileSystemEntity>) _list;

  @override
  Future<bool> exists() => _real.exists();

  @override
  String get path => _real.path;

  @override
  List<FileSystemEntity> listSync({
    bool recursive = false,
    bool followLinks = true,
  }) => _list(_real.listSync());

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('$invocation');
}

/// A listing that swaps the file at [path] for what [replace] makes of it.
List<FileSystemEntity> Function(List<FileSystemEntity>) _replacing(
  String path,
  File Function(File) replace,
) =>
    (entities) => [
      for (final entity in entities)
        if (entity is File && entity.path == path) replace(entity) else entity,
    ];

/// A file that is deleted when the loader reads it, so the loader finds it
/// gone after listing it.
class _DeletedOnRead implements File {
  _DeletedOnRead(this._real, this._onDelete);

  final File _real;
  final void Function() _onDelete;

  @override
  String get path => _real.path;

  @override
  Uri get uri => _real.uri;

  @override
  Future<Uint8List> readAsBytes() async {
    await _real.delete();
    _onDelete();
    return _real.readAsBytes();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('$invocation');
}

/// A file whose read fails as one the user may not open does.
class _Unreadable implements File {
  _Unreadable(this._real);

  final File _real;

  @override
  String get path => _real.path;

  @override
  Uri get uri => _real.uri;

  @override
  Future<Uint8List> readAsBytes() async => throw FileSystemException(
    'Cannot open file',
    _real.path,
    const OSError('Permission denied', 13),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('$invocation');
}

/// Runs [npp] in a new isolate, as a new npp process on the policy files in
/// [directory] would, and returns the ids it reports.
Future<List<String>> _inNewIsolate(
  String directory,
  Future<List<String>> Function(String directory) npp,
) => Isolate.run(() => npp(directory));

/// A manager RPC handler on the rules in [directory], as npp has after it
/// starts with `--persistence-method file`.
Future<ManagerRpcCallbacks> _startOnFiles(String directory) async {
  final cache = (await nppCacheFromFiles(
    policyDirectory: Directory(directory),
  )).cache;
  return ManagerRpcCallbacks(
    atClient: _PolicyAtClient(),
    nppCache: cache,
    binariesVersion: '1.2.3',
    handler: NppRequestHandler(nppCache: cache),
    nppOperationHooks: nppOperationHooksForFiles(
      policyDirectory: Directory(directory),
    ),
    policyAtsign: '@policy'.toAtsign(),
    onEvent: (_) async {},
  );
}

Future<String> _putOnFiles(
  ManagerRpcCallbacks c,
  String target,
  Map<String, dynamic> value,
) async {
  final response = await c.handleRequest(
    AtRpcReq(
      reqId: 1,
      payload: {'operation': 'put', 'target': target, 'value': value},
    ),
    '@policy',
  );
  return response.payload.values.whereType<String>().single;
}

/// Puts group admins and client alice, deletes alice, and returns both ids.
Future<List<String>> _putAndDeleteClient(String directory) async {
  final c = await _startOnFiles(directory);
  final group = await _putOnFiles(c, 'ClientGroup', {'name': 'admins'});
  final alice = await _putOnFiles(c, 'Client', {
    'name': 'Alice',
    'atSign': '@alice',
  });
  await c.handleRequest(
    AtRpcReq(
      reqId: 2,
      payload: {
        'operation': 'delete',
        'target': 'Client',
        'value': {'clientId': alice},
      },
    ),
    '@policy',
  );
  return [group, alice];
}

/// Puts client bob and returns its id.
Future<List<String>> _putClient(String directory) async => [
  await _putOnFiles(await _startOnFiles(directory), 'Client', {
    'name': 'Bob',
    'atSign': '@bob',
  }),
];

/// The policy Atsign's client, as far as a manager RPC handler on files
/// asks it anything.
class _PolicyAtClient implements AtClient {
  @override
  String? getCurrentAtSign() => '@policy';

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('$invocation');
}

/// Stored rules naming a rule that isn't stored, each with the ids that
/// load and the missing rule its warning names. In each, the rule under
/// test, [_rule], is the last one stored.
Map<String, _MissingReferenceCase> _missingReferenceCases() {
  const rule = _rule;
  const missing = _missing;
  const group = {'id': 'g1', 'name': 'g1'};
  const client = {'id': 'c1', 'name': 'Alice', 'atSign': '@alice'};
  const daemon = {'id': 'd1', 'atSign': '@daemon'};
  const service = {
    'id': 's1',
    'daemonId': 'd1',
    'deviceName': 'dev',
    'deviceGroupName': 'grp',
  };
  return <String, _MissingReferenceCase>{
    'membership naming a missing client': (
      stored: [
        ('client_group', group),
        ('client_group_member', {
          'id': rule,
          'clientId': missing,
          'clientGroupId': 'g1',
        }),
      ],
      loads: ['g1'],
      named: 'Client with id $missing',
    ),
    'membership naming a missing group': (
      stored: [
        ('client', client),
        ('client_group_member', {
          'id': rule,
          'clientId': 'c1',
          'clientGroupId': missing,
        }),
      ],
      loads: ['c1'],
      named: 'ClientGroup with id $missing',
    ),
    'service naming a missing daemon': (
      stored: [
        ('service', {...service, 'id': rule, 'daemonId': missing}),
      ],
      loads: [],
      named: 'Daemon with id $missing',
    ),
    'service ACL naming a missing service': (
      stored: [
        ('client_group', group),
        ('service_acl', {
          'id': rule,
          'serviceId': missing,
          'clientGroupId': 'g1',
          'permitOpen': 'localhost:22',
        }),
      ],
      loads: ['g1'],
      named: 'Service with id $missing',
    ),
    'service ACL naming a missing group': (
      stored: [
        ('daemon', daemon),
        ('service', service),
        ('service_acl', {
          'id': rule,
          'serviceId': 's1',
          'clientGroupId': missing,
          'permitOpen': 'localhost:22',
        }),
      ],
      loads: ['d1', 's1'],
      named: 'ClientGroup with id $missing',
    ),
    'service ACL naming a service that names a missing daemon': (
      stored: [
        ('client_group', group),
        ('service', {...service, 'daemonId': missing}),
        ('service_acl', {
          'id': rule,
          'serviceId': 's1',
          'clientGroupId': 'g1',
          'permitOpen': 'localhost:22',
        }),
      ],
      loads: ['g1'],
      named: 'Service with id s1',
    ),
  };
}

const _rule = 'rule-under-test';
const _missing = 'missing-id';

typedef _MissingReferenceCase = ({
  List<(String, Map<String, dynamic>)> stored,
  List<String> loads,
  String named,
});

/// The kinds of rule npp stores, as their keys and file names end.
const _fileKindsInTest = [
  'client',
  'client_group',
  'client_group_member',
  'daemon',
  'service',
  'service_acl',
];
