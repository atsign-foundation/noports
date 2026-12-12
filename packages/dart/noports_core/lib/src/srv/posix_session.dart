import 'dart:io';

import 'package:posix/posix.dart' as posix;

/// Makes this process the leader of a new POSIX session, so that a signal
/// sent to the process group of the program that started it does not reach
/// it.
///
/// Returns whether this process now leads a new session: false on Windows,
/// and when the operating system refuses because this process already leads
/// its process group.
bool leadNewPosixSession() {
  if (Platform.isWindows) return false;
  return posix.setsid() != -1;
}
