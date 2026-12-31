import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mocktail/mocktail.dart';
import 'package:noports_core/npp.dart';
import 'package:test/test.dart';

import '../bin/npp_client.dart' as cli;

/// Fails each read the way a policy request that could not be sent does.
class UnsentNppClient extends Fake implements NppClient {
  Never _fail() => throw StateError('send failed');

  @override
  Future<Set<Client>> getAllClients() async => _fail();

  @override
  Future<Set<ClientGroup>> getAllClientGroups() async => _fail();

  @override
  Future<Set<ClientGroupMember>> getAllClientGroupMembers() async => _fail();

  @override
  Future<Set<Daemon>> getAllDaemons() async => _fail();

  @override
  Future<Set<Service>> getAllServices() async => _fail();

  @override
  Future<Set<ServiceACL>> getAllServiceACLs() async => _fail();
}

/// Hands out [lines] one per read, and throws once they run out: a menu reads
/// end of input for ever.
class _Typed extends Fake implements Stdin {
  _Typed(List<String> lines) : lines = [...lines];

  final List<String> lines;

  @override
  String? readLineSync({
    Encoding encoding = systemEncoding,
    bool retainNewlines = false,
  }) => lines.isEmpty
      ? throw StateError('nothing more was typed')
      : lines.removeAt(0);
}

/// Keeps everything written to it.
class _Written extends Fake implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  bool get supportsAnsiEscapes => false;
}

/// Returns the entries it holds, and records what it is asked to change.
class RecordingNppClient extends Fake implements NppClient {
  Set<Client> clients = {};
  Set<ClientGroup> clientGroups = {};
  Set<ClientGroupMember> clientGroupMembers = {};
  Set<Daemon> daemons = {};
  Set<Service> services = {};
  Set<ServiceACL> serviceACLs = {};

  /// What has been sent to be put.
  final List<PolicyEntry> put = [];

  @override
  Future<String> putClient(Client client) async => _put(client);

  @override
  Future<String> putClientGroup(ClientGroup clientGroup) async =>
      _put(clientGroup);

  @override
  Future<String> putClientGroupMember(
    ClientGroupMember clientGroupMember,
  ) async => _put(clientGroupMember);

  @override
  Future<String> putDaemon(Daemon daemon) async => _put(daemon);

  @override
  Future<String> putService(Service service) async => _put(service);

  @override
  Future<String> putServiceACL(ServiceACL serviceACL) async => _put(serviceACL);

  String _put(PolicyEntry entry) {
    put.add(entry);
    return 'new';
  }

  /// The arguments of each edit sent.
  final List<Map<String, Object?>> edits = [];

  /// What the policy service says to refuse an edit, when it does.
  String? refusal;

  @override
  Future<bool> edit({
    required String target,
    required String id,
    String? label,
    bool clearLabel = false,
    List<String>? tags,
  }) async {
    if (refusal != null) {
      throw Exception(refusal);
    }
    edits.add({
      'target': target,
      'id': id,
      'label': label,
      'clearLabel': clearLabel,
      'tags': tags,
    });
    return true;
  }

  @override
  Future<Set<Client>> getAllClients() async => clients;

  @override
  Future<Set<ClientGroup>> getAllClientGroups() async => clientGroups;

  @override
  Future<Set<ClientGroupMember>> getAllClientGroupMembers() async =>
      clientGroupMembers;

  @override
  Future<Set<Daemon>> getAllDaemons() async => daemons;

  @override
  Future<Set<Service>> getAllServices() async => services;

  @override
  Future<Set<ServiceACL>> getAllServiceACLs() async => serviceACLs;
}

final RegExp _ansi = RegExp('\x1B\\[[0-9;]*m');

/// What a menu option printed and wrote, without colours.
class _Session {
  _Session(this.printed, this.written);

  final List<String> printed;
  final String written;
}

/// Runs menu [option] against [client] with a person typing [typed], all of
/// which the option must read.
Future<_Session> _run(
  String option,
  NppClient client, [
  List<String> typed = const [],
]) async {
  final printed = <String>[];
  final input = _Typed(typed);
  final output = _Written();
  await runZoned(
    () => IOOverrides.runZoned(
      () => cli.runMenuOption(option, client),
      stdin: () => input,
      stdout: () => output,
    ),
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) =>
          printed.add(line.replaceAll(_ansi, '')),
    ),
  );
  expect(input.lines, isEmpty, reason: 'everything typed is read');
  expect(
    printed.where((l) => l.contains('nothing more was typed')),
    isEmpty,
    reason: 'no prompt is left unanswered',
  );
  return _Session(printed, output.text.toString().replaceAll(_ansi, ''));
}

/// The create option of each type, with what a person types and picks before
/// its label prompt.
const Map<String, (String, List<String>)> _creations = {
  'client': ('9', ['Alice', '@alice']),
  'client group': ('10', ['Finance']),
  'client group member': ('11', ['1', '1']),
  'daemon': ('12', ['@daemon']),
  'service': ('13', ['1', 'laptop', 'group']),
  'service ACL': ('14', ['1', '1', 'localhost:22']),
};

const String _yes = '1';
const String _no = '2';

/// A client holding what the create options offer to pick from.
RecordingNppClient _pickable() => RecordingNppClient()
  ..clients = {Client(id: 'c1', name: 'Alice', atSign: '@alice')}
  ..clientGroups = {ClientGroup(id: 'g1', name: 'Finance')}
  ..daemons = {Daemon(id: 'd1', atSign: '@daemon')}
  ..services = {
    Service(
      id: 's1',
      daemonId: 'd1',
      deviceName: 'default',
      deviceGroupName: '__none__',
    ),
  };

/// Creates a [type], typing [typed] from its label prompt on.
Future<_Session> _create(
  String type,
  RecordingNppClient client,
  List<String> typed,
) {
  final (option, before) = _creations[type]!;
  return _run(option, client, [...before, ...typed]);
}

String? _refOf(PolicyEntry entry) => switch (entry) {
  ClientGroup() => entry.ref,
  ServiceACL() => entry.ref,
  _ => null,
};

bool _hasRef(String type) => type == 'client group' || type == 'service ACL';

/// What a person picks at the choice of type.
const String _editClient = '1';
const String _editDaemon = '4';

/// A client holding one client with the [label] and [tags].
RecordingNppClient _editable({String? label, List<String>? tags}) =>
    RecordingNppClient()
      ..clients = {
        Client(
          id: 'c1',
          name: 'Alice',
          atSign: '@alice',
          label: label,
          tags: tags,
        ),
      };

/// The edit sent for the client [_editable] holds.
Map<String, Object?> _clientEdit({
  String? label,
  bool clearLabel = false,
  List<String>? tags,
}) => {
  'target': 'Client',
  'id': 'c1',
  'label': label,
  'clearLabel': clearLabel,
  'tags': tags,
};

void main() {
  group('Given the npp_client CLI connected to a policy service', () {
    test('npp_client reports a request it could not send', () async {
      for (final option in [
        '3',
        '4',
        '5',
        '6',
        '7',
        '8',
        '11',
        '13',
        '14',
        '15',
        '16',
        '17',
        '18',
        '19',
        '20',
      ]) {
        final printed = <String>[];
        await expectLater(
          runZoned(
            () => cli.runMenuOption(option, UnsentNppClient()),
            zoneSpecification: ZoneSpecification(
              print: (self, parent, zone, line) => printed.add(line),
            ),
          ),
          completes,
          reason: 'option $option returns to the menu',
        );
        expect(
          printed.where(
            (l) => l.contains('Request failed: Bad state: send failed'),
          ),
          hasLength(1),
          reason: 'option $option prints the failure with its cause',
        );
        expect(
          printed.where((l) => l.contains('#0 ')),
          isEmpty,
          reason: 'option $option prints no stack trace',
        );
      }
    });
  });

  group('A listing shows what an entry carries', () {
    const tags = ['finance', 'emea'];
    const label = 'Finance laptops';

    final examples = <String, (String, RecordingNppClient, String)>{
      'client': (
        '3',
        RecordingNppClient()
          ..clients = {
            Client(
              id: '1',
              name: 'Alice',
              atSign: '@alice',
              tags: tags,
              label: label,
            ),
          },
        '',
      ),
      'client group': (
        '4',
        RecordingNppClient()
          ..clientGroups = {
            ClientGroup(
              id: '1',
              name: 'Finance',
              tags: tags,
              ref: 'cc:g-17',
              label: label,
            ),
          },
        ' | ref: cc:g-17',
      ),
      'client group member': (
        '5',
        RecordingNppClient()
          ..clientGroupMembers = {
            ClientGroupMember(
              id: '1',
              clientId: 'c',
              clientGroupId: 'g',
              tags: tags,
              label: label,
            ),
          },
        '',
      ),
      'daemon': (
        '6',
        RecordingNppClient()
          ..daemons = {
            Daemon(id: '1', atSign: '@daemon', tags: tags, label: label),
          },
        '',
      ),
      'service': (
        '7',
        RecordingNppClient()
          ..services = {
            Service(
              id: '1',
              daemonId: 'd',
              deviceName: 'default',
              deviceGroupName: '__none__',
              tags: tags,
              label: label,
            ),
          },
        '',
      ),
      'service ACL': (
        '8',
        RecordingNppClient()
          ..serviceACLs = {
            ServiceACL(
              id: '1',
              serviceId: 's',
              clientGroupId: 'g',
              permitOpen: 'localhost:22',
              tags: tags,
              ref: 'cc:r-42',
              label: label,
            ),
          },
        ' | ref: cc:r-42',
      ),
    };

    for (final MapEntry(key: type, value: (option, client, ref))
        in examples.entries) {
      test('A listing shows an entry\'s tags, ref and label ($type)', () async {
        final session = await _run(option, client);

        expect(
          session.printed.singleWhere((l) => l.contains('[0]')),
          endsWith(' | tags: finance, emea$ref | label: Finance laptops'),
        );
      });
    }

    test('A listing adds nothing for an entry that carries none of them',
        () async {
      final client = RecordingNppClient()
        ..clients = {Client(id: '1', name: 'Alice', atSign: '@alice')};

      final session = await _run('3', client);

      expect(
        session.printed.singleWhere((l) => l.contains('[0]')),
        '  [0]: id: 1 | atSign: @alice | name: Alice',
      );
    });
  });

  group('Creating an entry asks for a label and tags, and each may be skipped',
      () {
    for (final type in _creations.keys) {
      test('Creating an entry with a label and tags ($type)', () async {
        final client = _pickable();

        final session = await _create(type, client, [
          'Finance laptops',
          'finance, emea',
          if (_hasRef(type)) '',
          _yes,
        ]);

        expect(
          session.printed,
          containsAllInOrder([
            '  label: Finance laptops',
            '  tags: finance, emea',
          ]),
        );
        expect(client.put.single.label, 'Finance laptops');
        expect(client.put.single.tags, ['finance', 'emea']);
        expect(_refOf(client.put.single), isNull);
      });
    }

    test('Pressing Enter at the label and tags prompts sends neither', () async {
      final client = _pickable();

      final session = await _create('client', client, ['', '', _yes]);

      expect(client.put.single.label, isNull);
      expect(client.put.single.tags, isNull);
      expect(
        session.printed.where(
          (l) => l.startsWith('  label:') || l.startsWith('  tags:'),
        ),
        isEmpty,
      );
    });

    for (final type in _creations.keys.where(_hasRef)) {
      test('Creating a client group or a service ACL with a ref ($type)',
          () async {
        final client = _pickable();

        final session = await _create(type, client, ['', '', 'cc:g-17', _yes]);

        expect(session.printed, contains('  ref: cc:g-17'));
        expect(_refOf(client.put.single), 'cc:g-17');
      });
    }

    for (final type in _creations.keys.where((type) => !_hasRef(type))) {
      test('Only a client group and a service ACL are asked for a ref ($type)',
          () async {
        final client = _pickable();

        final session = await _create(type, client, ['', '', _yes]);

        expect(session.written, contains('Enter tags'));
        expect(session.written, isNot(contains('Enter ref')));
        expect(client.put, hasLength(1));
      });
    }

    final refused = <String, (String, String)>{
      'a label of 501 characters': ('label', 'a' * 501),
      '"Finance"': ('tags', 'Finance'),
      '","': ('tags', ','),
      '"has space"': ('ref', 'has space'),
    };
    const prompts = ['label', 'tags', 'ref'];
    const accepted = ['Finance laptops', 'finance', 'cc:g-17'];

    for (final MapEntry(key: value, value: (field, typed))
        in refused.entries) {
      test('A value the policy service would refuse is asked for again '
          '($field, $value)', () async {
        final problem = switch (field) {
          'label' => labelProblem(typed),
          'tags' => tagsProblem(typed.split(',')),
          _ => refProblem(typed),
        }!;
        final at = prompts.indexOf(field);

        for (final last in ['', accepted[at]]) {
          final answers = ['', '', ''];
          answers[at] = last;
          final client = _pickable();

          final session = await _create('client group', client, [
            ...answers.take(at),
            typed,
            typed,
            ...answers.skip(at),
            _yes,
          ]);

          expect(session.printed.where((l) => l == problem), hasLength(2));
          expect('Enter $field'.allMatches(session.written), hasLength(3));
          final sent = client.put.single;
          expect(
            [sent.label, sent.tags?.join(), _refOf(sent)],
            [for (final answer in answers) answer.isEmpty ? null : answer],
          );
        }
      });
    }

    test('Declining the confirmation sends nothing', () async {
      final client = _pickable();

      await _create('client', client, ['Finance laptops', '', _no]);

      expect(client.put, isEmpty);
    });
  });

  group('Editing changes only what the person changed', () {
    test('Editing an entry\'s label and leaving its tags', () async {
      final client = _editable(label: 'old', tags: ['a']);

      final session = await _run('21', client, [
        _editClient,
        '0',
        'new',
        '',
        _yes,
      ]);

      expect(session.printed, contains('  label: old -> new'));
      expect(session.printed.where((l) => l.startsWith('  tags:')), isEmpty);
      expect(client.edits, [_clientEdit(label: 'new')]);
    });

    test('Editing an entry\'s tags and leaving its label', () async {
      final client = _editable(label: 'old', tags: ['a']);

      final session = await _run('21', client, [
        _editClient,
        '0',
        '',
        'a, b',
        _yes,
      ]);

      expect(session.printed, contains('  tags: a -> a, b'));
      expect(session.printed.where((l) => l.startsWith('  label:')), isEmpty);
      expect(client.edits, [
        _clientEdit(tags: ['a', 'b']),
      ]);
    });

    test('Typing "-" at the label prompt clears the label', () async {
      final client = _editable(label: 'old');

      final session = await _run('21', client, [
        _editClient,
        '0',
        '-',
        '',
        _yes,
      ]);

      expect(session.printed, contains('  label: old -> (none)'));
      expect(client.edits, [_clientEdit(clearLabel: true)]);
    });

    test('Typing "-" at the tags prompt clears the tags', () async {
      final client = _editable(tags: ['a']);

      final session = await _run('21', client, [
        _editClient,
        '0',
        '',
        '-',
        _yes,
      ]);

      expect(session.printed, contains('  tags: a -> (none)'));
      expect(client.edits, [_clientEdit(tags: [])]);
    });

    test('Pressing Enter at both prompts sends nothing', () async {
      final client = _editable(label: 'old', tags: ['a']);

      final session = await _run('21', client, [_editClient, '0', '', '']);

      expect(session.printed, contains('Nothing was changed'));
      expect(client.edits, isEmpty);
    });

    final secondOfEach = <String, String>{
      'Client': 'c2',
      'ClientGroup': 'g2',
      'ClientGroupMember': 'm2',
      'Daemon': 'd2',
      'Service': 's2',
      'ServiceACL': 'a2',
    };

    for (final (index, MapEntry(key: target, value: id))
        in secondOfEach.entries.indexed) {
      test('An edit can be made to any type of entry ($target)', () async {
        final client = RecordingNppClient()
          ..clients = {
            Client(id: 'c1', name: 'Alice', atSign: '@alice'),
            Client(id: 'c2', name: 'Bob', atSign: '@bob'),
          }
          ..clientGroups = {
            ClientGroup(id: 'g1', name: 'Finance'),
            ClientGroup(id: 'g2', name: 'Sales'),
          }
          ..clientGroupMembers = {
            ClientGroupMember(id: 'm1', clientId: 'c1', clientGroupId: 'g1'),
            ClientGroupMember(id: 'm2', clientId: 'c2', clientGroupId: 'g2'),
          }
          ..daemons = {
            Daemon(id: 'd1', atSign: '@daemon'),
            Daemon(id: 'd2', atSign: '@other'),
          }
          ..services = {
            Service(
              id: 's1',
              daemonId: 'd1',
              deviceName: 'one',
              deviceGroupName: '__none__',
            ),
            Service(
              id: 's2',
              daemonId: 'd2',
              deviceName: 'two',
              deviceGroupName: '__none__',
            ),
          }
          ..serviceACLs = {
            ServiceACL(
              id: 'a1',
              serviceId: 's1',
              clientGroupId: 'g1',
              permitOpen: 'localhost:22',
            ),
            ServiceACL(
              id: 'a2',
              serviceId: 's2',
              clientGroupId: 'g2',
              permitOpen: 'localhost:80',
            ),
          };

        await _run('21', client, ['${index + 1}', '1', 'new', '', _yes]);

        expect(client.edits, [
          {
            'target': target,
            'id': id,
            'label': 'new',
            'clearLabel': false,
            'tags': null,
          },
        ]);
      });
    }

    test('Typing "-" with spaces around it at the tags prompt clears the tags',
        () async {
      final client = _editable(tags: ['a']);

      await _run('21', client, [_editClient, '0', '', ' - ', _yes]);

      expect(client.edits, [_clientEdit(tags: [])]);
    });

    test('A value the policy service would refuse is asked for again in an edit',
        () async {
      final client = _editable(label: 'old', tags: ['a']);

      final session = await _run('21', client, [
        _editClient,
        '0',
        ' padded',
        'new',
        'Finance',
        'b',
        _yes,
      ]);

      expect(session.printed, contains(labelProblem(' padded')));
      expect(session.printed, contains(tagsProblem(['Finance'])));
      expect(client.edits, [
        _clientEdit(label: 'new', tags: ['b']),
      ]);
    });

    final leavings = <String, List<String>>{
      'Cancel at the type': ['7'],
      'Enter at the entry': [_editClient, ''],
    };

    for (final typed in ['1', '-1', 'x']) {
      test('A number that is not a listed entry sends nothing ($typed)',
          () async {
        final client = _editable(label: 'old');

        final session = await _run('21', client, [_editClient, typed]);

        expect(
          session.printed,
          contains('No entry is numbered "$typed", so nothing is changed'),
        );
        expect(client.edits, isEmpty);
      });
    }

    for (final MapEntry(key: how, value: typed) in leavings.entries) {
      test('Leaving the choice of type or of entry sends nothing ($how)',
          () async {
        final client = _editable(label: 'old');

        final session = await _run('21', client, typed);

        expect(session.printed, contains('Cancelled edit'));
        expect(client.edits, isEmpty);
      });
    }

    test('A type with no entries has nothing to edit', () async {
      final client = RecordingNppClient();

      final session = await _run('21', client, [_editDaemon]);

      expect(session.printed, contains('No Daemon entries found.'));
      expect(client.edits, isEmpty);
    });

    test('Declining the confirmation sends nothing', () async {
      final client = _editable(label: 'old');

      await _run('21', client, [_editClient, '0', 'new', '', _no]);

      expect(client.edits, isEmpty);
    });

    test('An edit the policy service refuses is reported', () async {
      final client = _editable(label: 'old')..refusal = 'no such entry';

      // _run completing is the menu returning.
      final session = await _run('21', client, [
        _editClient,
        '0',
        'new',
        '',
        _yes,
      ]);

      expect(
        session.printed,
        contains('\n✗ Request failed: Exception: no such entry'),
      );
    });
  });
}
