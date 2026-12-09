import 'dart:io';

import 'package:path/path.dart' as path;

/// The default directory `atsc services` keeps its state in on Linux.
const String defaultStateDir = '/var/lib/noports/services';

/// The saved configuration in force, and where it came from.
const String appliedFile = 'applied.json';

/// Each unit's systemd restart count at the last run.
const String restartsFile = 'restarts.json';

/// The status of the last run.
const String statusFile = 'status.json';

/// The file a run locks while it works.
const String lockFile = 'apply.lock';

/// The files `atsc services` keeps between runs, and the lock that lets one
/// run work at a time.
abstract interface class StateDir {
  /// The text of the file [name], or null when it does not exist.
  Future<String?> read(String name);

  /// Replaces the file [name] with [text], whole or not at all.
  Future<void> write(String name, String text);

  /// Takes the run lock if no other run holds it; answers whether it did.
  Future<bool> tryLock();

  /// Releases the run lock.
  Future<void> unlock();
}

/// A [StateDir] on disk.
final class FileStateDir implements StateDir {
  /// The directory.
  final String directory;

  RandomAccessFile? _lock;

  /// Creates a state directory at [directory].
  FileStateDir(this.directory);

  File _file(String name) => File(path.join(directory, name));

  @override
  Future<String?> read(String name) async {
    final File file = _file(name);
    return file.existsSync() ? file.readAsString() : null;
  }

  @override
  Future<void> write(String name, String text) async {
    await Directory(directory).create(recursive: true);
    final File temp = _file('.$name.$pid.tmp');
    await temp.writeAsString(text, flush: true);
    await temp.rename(_file(name).path);
  }

  @override
  Future<bool> tryLock() async {
    if (_lock != null) return true;
    await Directory(directory).create(recursive: true);
    final RandomAccessFile file =
        await _file(lockFile).open(mode: FileMode.append);
    try {
      await file.lock(FileLock.exclusive);
    } on FileSystemException {
      await file.close();
      return false;
    }
    _lock = file;
    return true;
  }

  @override
  Future<void> unlock() async {
    final RandomAccessFile? file = _lock;
    _lock = null;
    if (file == null) return;
    await file.unlock();
    await file.close();
  }
}
