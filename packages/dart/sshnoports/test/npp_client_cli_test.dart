import 'dart:async';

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
}
