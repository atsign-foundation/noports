import 'dart:convert';
import 'dart:io';

import 'package:noports_services/noports_services.dart';

/// The file the NoPorts package writes, as root, each time it is installed,
/// upgraded or reinstalled.
const String defaultInstallNotePath = '/var/lib/noports/installed';

/// The most bytes of the install note that are read.
const int maxInstallNoteBytes = 64;

/// When the NoPorts package was last installed, upgraded or reinstalled, from
/// the first line of the file at [file]; null when the file is missing,
/// cannot be read, or its first line is not a UTC time such as
/// `2026-12-09T11:30:00Z`. At most [maxInstallNoteBytes] bytes are read.
DateTime? readInstallTime([String file = defaultInstallNotePath]) {
  final List<int> bytes;
  try {
    final RandomAccessFile open = File(file).openSync();
    try {
      bytes = open.readSync(maxInstallNoteBytes);
    } finally {
      open.closeSync();
    }
  } on FileSystemException {
    return null;
  }
  final int end = bytes.indexOf(0x0a);
  if (end < 0 && bytes.length == maxInstallNoteBytes) return null;
  try {
    return parseTimestamp(
      utf8.decode(end < 0 ? bytes : bytes.sublist(0, end)),
    );
  } on FormatException {
    return null;
  }
}
