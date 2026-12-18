import 'package:sshnoports/src/services/daemon_settings.dart';

/// Reads the settings file named by the one argument, run with no HOME, and
/// prints the type of what it throws, or "read" when it throws nothing.
void main(List<String> args) {
  try {
    readDaemonSettings(args.single);
    print('read');
  } catch (e) {
    print('${e.runtimeType}: $e');
  }
}
