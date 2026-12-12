import 'dart:io';

import 'package:posix/posix.dart' as posix;

/// Makes this process the leader of a new POSIX session, so that a signal
/// sent to the process group of the program that started it does not reach
/// it.
///
/// Does nothing on Windows, or when the operating system refuses because
/// this process already leads its process group.
void leadNewPosixSession() {
  if (Platform.isWindows) return;
  posix.setsid();
}
