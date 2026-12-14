import 'dart:convert';
import 'dart:io';

import 'package:noports_services/noports_services.dart';

/// The file the NoPorts package writes, as root, each time it is installed,
/// upgraded or reinstalled.
const String defaultInstallNotePath = '/var/lib/noports/installed';

/// When the NoPorts package was last installed, upgraded or reinstalled, from
/// the first line of the file at [file]; null when the file is missing,
/// cannot be read, or its first line is not a UTC time such as
/// `2026-12-09T11:30:00Z`.
DateTime? readInstallTime([String file = defaultInstallNotePath]) {
  final List<int> bytes;
  try {
    bytes = File(file).readAsBytesSync();
  } on FileSystemException {
    return null;
  }
  final int end = bytes.indexOf(0x0a);
  try {
    return parseTimestamp(
      utf8.decode(end < 0 ? bytes : bytes.sublist(0, end)),
    );
  } on FormatException {
    return null;
  }
}
