import 'dart:async';

import 'package:at_client_flutter/at_client_flutter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:npt_flutter/app.dart';
import 'package:npt_flutter/features/favorite/models/favorite.dart';
import 'package:npt_flutter/features/profile/profile.dart';

class _FakeProfileBloc extends Fake implements ProfileBloc {
  _FakeProfileBloc(this.uuid) : _state = ProfileInitial(uuid);

  @override
  final String uuid;

  ProfileState _state;
  bool holdLoad = false;
  final StreamController<ProfileState> _controller =
      StreamController<ProfileState>.broadcast();
  final List<ProfileEvent> events = <ProfileEvent>[];

  @override
  ProfileState get state => _state;

  @override
  Stream<ProfileState> get stream => _controller.stream;

  @override
  bool get isClosed => false;

  Profile get _profile => Profile(
    uuid,
    displayName: uuid,
    sshnpdAtsign: '@device'.toAtsign(),
    deviceName: 'device',
    remotePort: 22,
    localPort: 2222,
  );

  void _moveTo(ProfileState state) {
    _state = state;
    _controller.add(state);
  }

  @override
  void add(ProfileEvent event) {
    events.add(event);
    if (event is ProfileLoadEvent) {
      _moveTo(ProfileLoading(uuid));
      if (holdLoad) return;
      scheduleMicrotask(() => _moveTo(ProfileLoaded(uuid, profile: _profile)));
    } else if (event is ProfileStartEvent) {
      _moveTo(ProfileStarting(uuid, profile: _profile));
      scheduleMicrotask(() => _moveTo(ProfileStarted(uuid, profile: _profile)));
    }
  }
}

class _FakeProfileCache extends Fake implements ProfileCacheCubit {
  final Map<String, _FakeProfileBloc> blocs = <String, _FakeProfileBloc>{};

  @override
  ProfileBloc getProfileBloc(String uuid) =>
      blocs.putIfAbsent(uuid, () => _FakeProfileBloc(uuid));
}

void main() {
  group('FavoriteType', () {
    test('should have correct jsonKey values', () {
      expect(FavoriteType.profile.jsonKey, equals('profile'));
    });

    test('fromJsonKey should return correct type for valid key', () {
      expect(FavoriteType.fromJsonKey('profile'), equals(FavoriteType.profile));
    });

    test('fromJsonKey should return null for invalid key', () {
      expect(FavoriteType.fromJsonKey('invalid'), isNull);
      expect(FavoriteType.fromJsonKey(''), isNull);
    });
  });

  group('Favorite.fromJson', () {
    test('should create FavoriteProfile for valid profile JSON', () {
      final json = {'type': 'profile', 'uuid': 'test-uuid-123'};

      final result = Favorite.fromJson(json);

      expect(result, isA<FavoriteProfile>());
      expect(result!.uuid, equals('test-uuid-123'));
      expect(result.type, equals(FavoriteType.profile));
    });

    test('should return null for invalid type', () {
      final json = {'type': 'invalid', 'uuid': 'test-uuid-123'};

      final result = Favorite.fromJson(json);

      expect(result, isNull);
    });

    test('should handle valid JSON with all required fields', () {
      final json = {'type': 'profile', 'uuid': 'test-uuid-456'};

      final result = Favorite.fromJson(json);

      expect(result, isNotNull);
      expect(result, isA<FavoriteProfile>());
      expect(result!.uuid, equals('test-uuid-456'));
    });
  });

  group('FavoriteProfile', () {
    const testUuid = 'test-uuid-123';
    late FavoriteProfile favoriteProfile;

    setUp(() {
      favoriteProfile = const FavoriteProfile(uuid: testUuid);
    });

    test('should create instance with correct values', () {
      expect(favoriteProfile.uuid, equals(testUuid));
      expect(favoriteProfile.type, equals(FavoriteType.profile));
    });

    test(
      'should handle string representation and JSON serialization correctly',
      () {
        // Test toString
        final stringResult = favoriteProfile.toString();
        expect(stringResult, equals('FavoriteProfile(uuid: $testUuid)'));

        // Test JSON serialization
        final json = favoriteProfile.toJson();
        expect(json['uuid'], equals(testUuid));
        expect(json['type'], equals('profile'));

        // Test JSON deserialization
        final deserializedResult = FavoriteProfile.fromJson(json);
        expect(deserializedResult.uuid, equals(testUuid));
        expect(deserializedResult.type, equals(FavoriteType.profile));
      },
    );

    test('should handle profile management operations correctly', () {
      // Test profileIds
      expect(favoriteProfile.profileIds, equals([testUuid]));

      // Test containsProfile
      expect(favoriteProfile.containsProfile(testUuid), isTrue);
      expect(favoriteProfile.containsProfile('different-uuid'), isFalse);

      // Test isLoadedInProfiles
      final profiles = [testUuid, 'other-uuid'];
      expect(favoriteProfile.isLoadedInProfiles(profiles), isTrue);
    });

    test('isLoadedInProfiles should return false when uuid is not in list', () {
      final profiles = ['other-uuid', 'another-uuid'];
      expect(favoriteProfile.isLoadedInProfiles(profiles), isFalse);
    });

    test('isFavoriteMatch should return true for matching Profile', () {
      final profile = Profile(
        testUuid,
        displayName: 'Test Profile',
        sshnpdAtsign: '@test_device'.toAtsign(),
        deviceName: 'test-device',
        remotePort: 22,
        localPort: 2222,
      );

      expect(favoriteProfile.isFavoriteMatch(profile), isTrue);
    });

    test('isFavoriteMatch should return false for non-matching Profile', () {
      final profile = Profile(
        'different-uuid',
        displayName: 'Test Profile',
        sshnpdAtsign: '@test_device'.toAtsign(),
        deviceName: 'test-device',
        remotePort: 22,
        localPort: 2222,
      );

      expect(favoriteProfile.isFavoriteMatch(profile), isFalse);
    });

    test('equality should work correctly', () {
      const favorite1 = FavoriteProfile(uuid: testUuid);
      const favorite2 = FavoriteProfile(uuid: testUuid);
      const favorite3 = FavoriteProfile(uuid: 'different-uuid');

      expect(favorite1, equals(favorite2));
      expect(favorite1, isNot(equals(favorite3)));
    });

    test('JSON round-trip should preserve data', () {
      final json = favoriteProfile.toJson();
      final restored = FavoriteProfile.fromJson(json);

      expect(restored.uuid, equals(favoriteProfile.uuid));
      expect(restored.type, equals(favoriteProfile.type));
      expect(restored, equals(favoriteProfile));
    });
  });

  group('Favorite base class toJson', () {
    test('should include type in JSON', () {
      const favoriteProfile = FavoriteProfile(uuid: 'test-uuid');
      final json = favoriteProfile.toJson();

      expect(json.containsKey('type'), isTrue);
      expect(json['type'], equals('profile'));
    });
  });

  group('FavoriteProfile.toggle on a connection not loaded yet (#3227)', () {
    const uuid = 'folded-away';
    late _FakeProfileCache cache;
    late ProfileStartQueueCubit queue;

    Future<void> pumpApp(WidgetTester tester) async {
      cache = _FakeProfileCache();
      queue = ProfileStartQueueCubit(cache);
      addTearDown(() async {
        queue.clear();
        await queue.close();
      });
      await tester.pumpWidget(
        MultiBlocProvider(
          providers: [
            BlocProvider<LogsCubit>(create: (_) => LogsCubit()),
            BlocProvider<EnableLoggingCubit>(
              create: (_) => EnableLoggingCubit(),
            ),
            RepositoryProvider<ProfileCacheCubit>.value(value: cache),
            BlocProvider<ProfileStartQueueCubit>.value(value: queue),
          ],
          child: MaterialApp(
            navigatorKey: App.navState,
            home: const SizedBox.shrink(),
          ),
        ),
      );
    }

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }

    testWidgets('loads it, then starts it', (tester) async {
      await pumpApp(tester);

      const FavoriteProfile(uuid: uuid).toggle();
      await settle(tester);

      final bloc = cache.blocs[uuid]!;
      expect(bloc.events.whereType<ProfileLoadEvent>(), hasLength(1));
      expect(bloc.events.whereType<ProfileStartEvent>(), hasLength(1));
      expect(bloc.state, isA<ProfileStarted>());
      expect(queue.isWaiting(uuid), isFalse);
    });

    testWidgets('a click while another view loads it starts it once loaded', (
      tester,
    ) async {
      await pumpApp(tester);
      final bloc = cache.getProfileBloc(uuid) as _FakeProfileBloc;
      bloc._state = ProfileLoading(uuid);

      const FavoriteProfile(uuid: uuid).toggle();
      bloc._moveTo(ProfileLoaded(uuid, profile: bloc._profile));
      await settle(tester);

      expect(bloc.events.whereType<ProfileStartEvent>(), hasLength(1));
      expect(bloc.state, isA<ProfileStarted>());
    });

    testWidgets('a second click while it waits cancels the start', (
      tester,
    ) async {
      await pumpApp(tester);
      cache.getProfileBloc('first');
      queue.add(['first']);
      final first = cache.blocs['first']!;
      first.events.clear();
      first._state = ProfileLoading('first');

      const FavoriteProfile(uuid: uuid).toggle();
      expect(queue.isWaiting(uuid), isTrue);

      const FavoriteProfile(uuid: uuid).toggle();
      expect(queue.isWaiting(uuid), isFalse);

      first._moveTo(ProfileLoaded('first', profile: first._profile));
      await settle(tester);
      final bloc = cache.blocs[uuid]!;
      expect(bloc.events, isEmpty);
    });

    testWidgets('a second click while it loads cancels the start', (
      tester,
    ) async {
      await pumpApp(tester);
      final bloc = cache.getProfileBloc(uuid) as _FakeProfileBloc;
      bloc.holdLoad = true;

      const FavoriteProfile(uuid: uuid).toggle();
      await settle(tester);
      expect(bloc.state, isA<ProfileLoading>());

      const FavoriteProfile(uuid: uuid).toggle();
      bloc._moveTo(ProfileLoaded(uuid, profile: bloc._profile));
      await settle(tester);

      expect(bloc.events.whereType<ProfileStartEvent>(), isEmpty);
      expect(queue.isWaiting(uuid), isFalse);
    });

    testWidgets('a click once it has loaded while waiting cancels the start', (
      tester,
    ) async {
      await pumpApp(tester);
      cache.getProfileBloc('first');
      queue.add(['first']);
      final first = cache.blocs['first']!;
      first._state = ProfileLoading('first');

      const FavoriteProfile(uuid: uuid).toggle();
      final bloc = cache.blocs[uuid]!;
      bloc._state = ProfileLoaded(uuid, profile: bloc._profile);

      const FavoriteProfile(uuid: uuid).toggle();
      expect(queue.isWaiting(uuid), isFalse);

      first._moveTo(ProfileLoaded('first', profile: first._profile));
      await settle(tester);
      expect(bloc.events, isEmpty);
    });
  });
}
