import 'dart:ffi';
import 'dart:io';

import 'package:noports_core/srv.dart';

/// Prints this process's id, then its session id before and after
/// [leadNewPosixSession], then what that call returned.
void main() {
  final getsid = DynamicLibrary.process()
      .lookupFunction<Int32 Function(Int32), int Function(int)>('getsid');
  final int before = getsid(0);
  final bool led = leadNewPosixSession();
  stdout.writeln('$pid $before ${getsid(0)} $led');
}
