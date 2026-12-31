import 'package:noports_core/admin.dart';
import 'package:test/test.dart';

void main() {
  group('core create retrieve update delete', () {
    final api = PolicyService.inMemory();

    setUp(() async {
      expect(api.groups, isEmpty);
    });

    test('add group', () async {
      String n = 'sysadmins';
      String d = 'Description';

      UserGroup? ug = UserGroup.empty(name: n, description: d);
      await api.createUserGroup(ug);

      expect(api.groups.containsKey(ug.id), true);
      expect(api.groups[ug.id]!.name, n);
      expect(api.groups[ug.id]!.description, d);

      ug = await api.getUserGroup(ug.id!);
      expect(ug, isNotNull);
      expect(ug!.name, n);
      expect(ug.description, d);
      expect(ug.daemonAtSigns, isEmpty);
      expect(ug.devices, isEmpty);
      expect(ug.deviceGroups, isEmpty);
      expect(ug.userAtSigns, isEmpty);
    });

    test('update group', () async {
      String n1 = 'sysadmins';
      String d1 = 'Description';
      String n2 = 'some other group';
      String d2 = 'some other group description';

      var g1 = await api.createUserGroup(
        UserGroup.empty(name: n1, description: d1),
      );
      expect(api.groups.length, 1);

      var g2 = await api.createUserGroup(
        UserGroup.empty(name: n2, description: d2),
      );
      expect(api.groups.length, 2);

      g1 = (await api.getUserGroup(g1.id!))!;
      expect(g1.name, n1);
      expect(g1.description, d1);

      g2 = (await api.getUserGroup(g2.id!))!;
      expect(g2.name, n2);
      expect(g2.description, d2);

      await api.updateUserGroup(
        UserGroup.empty(
          id: g1.id,
          name: n1,
          description: 'Updated description',
        ),
      );
      expect(api.groups.length, 2);

      g1 = (await api.getUserGroup(g1.id!))!;
      expect(g1.name, n1);
      expect(g1.description, 'Updated description');

      g2 = (await api.getUserGroup(g2.id!))!;
      expect(g2.name, n2);
      expect(g2.description, d2);
    });

    test('delete group', () async {
      String n1 = 'sysadmins';
      String d1 = 'Description';
      String n2 = 'some other group';
      String d2 = 'some other group description';

      var g1 = await api.createUserGroup(
        UserGroup.empty(name: n1, description: d1),
      );
      expect(api.groups.length, 1);

      var g2 = await api.createUserGroup(
        UserGroup.empty(name: n2, description: d2),
      );
      expect(api.groups.length, 2);

      expect(api.groups.keys.contains(g1.id!), true);
      await api.deleteUserGroup(g1.id!);
      expect(api.groups.length, 1);
      expect(api.groups.keys.contains(g1.id!), false);
      expect(api.groups.keys.contains(g2.id!), true);
    });

    tearDown(() async {
      for (String gid in List.from(api.groups.keys)) {
        await api.deleteUserGroup(gid);
      }
    });
  });

  group('a permitOpen for a unix socket', () {
    UserGroup groupPermitting(String permitOpen, {String? id}) => UserGroup(
      id: id,
      name: 'docker',
      description: '',
      userAtSigns: ['@alice'],
      daemonAtSigns: ['@bob'],
      devices: [
        Device(name: 'dev', permitOpens: ['localhost:22', permitOpen]),
      ],
      deviceGroups: [],
    );

    test('is stored when it is the exact path of the socket', () async {
      final api = PolicyService.inMemory();

      final g = await api.createUserGroup(
        groupPermitting('unix:/run/docker.sock'),
      );

      expect(api.groups[g.id]!.devices.single.permitOpens, [
        'localhost:22',
        'unix:/run/docker.sock',
      ]);
    });

    test('is refused, on create and on update, when it could never match'
        ' or is of a kind which is not known', () async {
      final api = PolicyService.inMemory();
      final g = await api.createUserGroup(groupPermitting('unix:22'));

      for (final permitOpen in [
        'unix:/run/*.sock',
        'unix:/run/../run/docker.sock',
        r'npipe:\\.\pipe\docker_engine',
      ]) {
        await expectLater(
          api.createUserGroup(groupPermitting(permitOpen)),
          throwsArgumentError,
          reason: permitOpen,
        );
        await expectLater(
          api.updateUserGroup(groupPermitting(permitOpen, id: g.id)),
          throwsArgumentError,
          reason: permitOpen,
        );
      }
      expect(api.groups, hasLength(1));
      expect(api.groups[g.id]!.devices.single.permitOpens, [
        'localhost:22',
        'unix:22',
      ]);
    });
  });
}
