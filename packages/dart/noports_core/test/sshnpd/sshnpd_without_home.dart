import 'package:noports_core/src/common/at_ssh_key_util/local_ssh_key_util.dart';
import 'package:noports_core/sshnpd.dart';

/// Run with no HOME: starts sshnpd with [args] and prints what it refuses
/// with; with no [args], prints what a session's ssh key handling throws when
/// sshnpd has no home directory.
Future<void> main(List<String> args) async {
  try {
    if (args.isEmpty) {
      LocalSshKeyUtil(homeDirectory: '');
    } else {
      await Sshnpd.fromCommandLineArgs(
        args,
        atClientGenerator: (_) => throw StateError('no client is made'),
        version: 'test',
      );
    }
    print('nothing thrown');
  } on ArgumentError catch (e) {
    print('${e.runtimeType}: ${e.message}');
  } catch (e) {
    print('$e'.trim());
  }
}
