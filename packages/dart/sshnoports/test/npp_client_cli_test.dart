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

/// Returns the entries it holds.
class RecordingNppClient extends Fake implements NppClient {
  Set<Client> clients = {};
  Set<ClientGroup> clientGroups = {};
  Set<ClientGroupMember> clientGroupMembers = {};
  Set<Daemon> daemons = {};
  Set<Service> services = {};
  Set<ServiceACL> serviceACLs = {};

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
}
