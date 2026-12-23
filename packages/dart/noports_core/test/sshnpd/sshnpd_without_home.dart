import 'package:noports_core/sshnpd.dart';

/// Run with no HOME: starts sshnpd with [args] and prints what it refuses
/// with.
Future<void> main(List<String> args) async {
  try {
    await Sshnpd.fromCommandLineArgs(
      args,
      atClientGenerator: (_) => throw StateError('no client is made'),
      version: 'test',
    );
    print('nothing thrown');
  } on ArgumentError catch (e) {
    print('${e.runtimeType}: ${e.message}');
  }
}
