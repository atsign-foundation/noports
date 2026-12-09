import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:posix/posix.dart' as posix;

/// The directory `atsc services` keeps its state in on Linux.
const String defaultStateDir = '/var/lib/noports/services';

/// The saved configuration in force, and where it came from.
const String appliedFile = 'applied.json';

/// Each unit's systemd restart count at the last run.
const String restartsFile = 'restarts.json';

/// The status of the last run.
const String statusFile = 'status.json';

/// The file a run locks while it works.
const String lockFile = 'apply.lock';

/// The subdirectory, private to its owner, where the Atsign's client keeps
/// its files.
const String storageDir = 'storage';

/// The file holding the npt arguments the tunnel [name] was started with.
String startedFile(String name) => 'npt@$name.args';

/// The files `atsc services` keeps between runs, and the lock that lets one
/// run work at a time.
abstract interface class StateDir {
  /// The text of the file [name], or null when it does not exist.
  Future<String?> read(String name);

  /// Replaces the file [name] with [text], whole or not at all.
  Future<void> write(String name, String text);

  /// Removes the file [name], if it exists.
  Future<void> delete(String name);

  /// Takes the run lock if no other run holds it; answers whether it did.
  Future<bool> tryLock();

  /// Releases the run lock.
  Future<void> unlock();
}

/// A [StateDir] on disk, whose files only their owner can read, except
/// [statusFile], which anyone can.
final class FileStateDir implements StateDir {
  /// The directory.
  final String directory;

  RandomAccessFile? _lock;

  /// Creates a state directory at [directory], which must exist.
  FileStateDir(this.directory);

  File _file(String name) => File(path.join(directory, name));

  @override
  Future<String?> read(String name) async {
    final File file = _file(name);
    return file.existsSync() ? file.readAsString() : null;
  }

  @override
  Future<void> write(String name, String text) async {
    final File temp = _file('.$name.$pid.tmp');
    await temp.create();
    posix.chmod(temp.path, name == statusFile ? '644' : '600');
    await temp.writeAsString(text, flush: true);
    await temp.rename(_file(name).path);
  }

  @override
  Future<void> delete(String name) async {
    final File file = _file(name);
    if (file.existsSync()) await file.delete();
  }

  @override
  Future<bool> tryLock() async {
    final File file = _file(lockFile);
    final RandomAccessFile handle = await file.open(mode: FileMode.append);
    posix.chmod(file.path, '600');
    try {
      await handle.lock(FileLock.exclusive);
    } on FileSystemException {
      await handle.close();
      return false;
    }
    _lock = handle;
    return true;
  }

  @override
  Future<void> unlock() async {
    final RandomAccessFile? handle = _lock;
    _lock = null;
    // NOTE closing the file releases its lock.
    await handle?.close();
  }
}

/// Makes the state directory [directory] ready for a run by the current
/// user, and answers why the run must not go on, or null. It creates the
/// directory with mode 0755, and its [storageDir] with mode 0700, when they
/// do not exist.
///
/// It refuses when the current user cannot write the directory, and when
/// root would write into another user's directory.
String? prepareStateDir(String directory) {
  try {
    final String? created = _create(directory, '755');
    if (created != null) return created;
    final int owner = posix.stat(directory).uid;
    final int me = posix.geteuid();
    final bool writable = posix.access(directory, posix.W_OK) == 0;
    if (me != owner && (me == 0 || !writable)) {
      final String name = posix.getUserNameByUID(owner);
      return '$directory belongs to $name: run this as $name, with'
          ' sudo -u $name atsc services apply';
    }
    if (!writable) return '$directory is not writable by this user';
    return _create(path.join(directory, storageDir), '700');
  } on Exception catch (e) {
    return '$directory could not be used: $e';
  }
}

String? _create(String directory, String mode) {
  if (Directory(directory).existsSync()) return null;
  Directory(directory).createSync(recursive: true);
  posix.chmod(directory, mode);
  return FileStat.statSync(directory).mode & 0x1ff == int.parse(mode, radix: 8)
      ? null
      : 'created $directory, but could not give it mode $mode';
}
