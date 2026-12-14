import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:meta/meta.dart';
import 'package:npt_flutter/app.dart';
import 'package:npt_flutter/features/favorite/favorite.dart';
import 'package:npt_flutter/features/profile/profile.dart';
import 'package:npt_flutter/util/profile_status.dart';

part 'favorite.g.dart';

enum FavoriteType {
  profile('profile');

  //profileGroup, //TODO
  final String jsonKey;
  const FavoriteType(this.jsonKey);

  static FavoriteType? fromJsonKey(String key) {
    return switch (key) {
      'profile' => profile,
      _ => null,
    };
  }
}

sealed class Favorite<T extends Loggable> extends Loggable {
  final String uuid;
  final FavoriteType type;

  Future<String?> get displayName;
  String? get status;
  Iterable<String> get profileIds;

  String resolveStatus(T state);

  /// These 4 functions are for interacting with favorites in the tray,
  /// since the implementation may differ by type of favoritable
  bool isFavoriteMatch(Favoritable favoritable);
  bool isLoadedInProfiles(Iterable<String> profiles);
  bool containsProfile(String uuid);
  void toggle();

  const Favorite({required this.uuid, required this.type});

  static const _typeKey = 'type';

  /// [fromJson] is a multi stage process in this class
  /// first we extract [type] from [json] then we use the
  /// appropriate factory of that type's associated class
  static Favorite? fromJson(Map<String, dynamic> json) {
    var type = FavoriteType.fromJsonKey(json[_typeKey]);

    return switch (type) {
      null => null,
      FavoriteType.profile => FavoriteProfile.fromJson(json),
    };
  }

  /// [mustCallSuper] is a reminder to include [type] in the json
  @mustCallSuper
  Map<String, dynamic> toJson() {
    return {_typeKey: type.jsonKey};
  }
}

@JsonSerializable()
class FavoriteProfile extends Favorite<ProfileState> {
  const FavoriteProfile({required super.uuid}) : super(type: FavoriteType.profile);

  @override
  List<Object?> get props => [uuid];

  @override
  String toString() {
    return 'FavoriteProfile(uuid: $uuid)';
  }

  factory FavoriteProfile.fromJson(Map<String, dynamic> json) => _$FavoriteProfileFromJson(json);

  @override
  Map<String, dynamic> toJson() {
    var json = _$FavoriteProfileToJson(this);
    json.addAll(super.toJson());
    return json;
  }

  @override
  Future<String?> get displayName async {
    var context = App.navState.currentContext;
    if (context == null) return null;
    var repo = context.read<ProfileRepository>();
    var profile = await repo.getProfile(uuid);
    if (profile == null) return null;
    return profile.displayName;
  }

  @override
  String? get status {
    var context = App.navState.currentContext;
    if (context == null) return null;
    var bloc = context.read<ProfileCacheCubit>().getProfileBloc(uuid);
    return resolveStatus(bloc.state);
  }

  @override
  String resolveStatus(ProfileState state) {
    return switch (state) {
      ProfileLoaded _ || ProfileFailedSave _ => ProfileStatus.off.message,
      ProfileStarting _ => ProfileStatus.starting.message,
      ProfileStarted _ => '${ProfileStatus.on.message} - [${(state as ProfileLoadedState).profile.localPort}]',
      ProfileStopping _ => ProfileStatus.stopping.message,
      ProfileInitial _ || ProfileLoading _ => ProfileStatus.off.message, // Show as disconnected during initialization
      ProfileFailedStart _ => ProfileStatus.failedToStart.message,
      ProfileFailedLoad _ => ProfileStatus.failedToLoad.message,
    };
  }

  @override
  bool isFavoriteMatch(Favoritable favoritable) {
    if (favoritable is! Profile) return false;
    return favoritable.uuid == uuid;
  }

  @override
  void toggle() {
    var context = App.navState.currentContext;
    if (context == null) return;

    var cache = context.read<ProfileCacheCubit>();
    var bloc = cache.getProfileBloc(uuid);
    switch (bloc.state) {
      case ProfileInitial _:
      case ProfileLoading _:
        var queue = context.read<ProfileStartQueueCubit>();
        if (queue.isWaiting(uuid)) {
          queue.remove([uuid]);
        } else {
          queue.add([uuid]);
        }
      case ProfileLoaded _:
      case ProfileFailedSave _:
      case ProfileFailedStart _:
        bloc.add(const ProfileStartEvent());
      case ProfileStarting _:
      case ProfileStarted _:
        bloc.add(const ProfileStopEvent());
      default:
        break;
    }
  }

  @override
  bool isLoadedInProfiles(Iterable<String> profiles) {
    return profiles.contains(uuid);
  }

  @override
  Iterable<String> get profileIds => [uuid];

  @override
  bool containsProfile(String uuid) {
    return uuid == this.uuid;
  }
}
