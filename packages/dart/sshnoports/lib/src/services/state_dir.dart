import 'dart:io';

import 'package:path/path.dart' as path;

/// The directory `atsc services` keeps its state in on Linux.
const String defaultStateDir = '/var/lib/noports/services';

/// The saved configuration in force, and where it came from.
const String appliedFile = 'applied.json';

/// Each unit's systemd restart count at the last run, its restarts in total and
/// when the count last rose.
const String restartsFile = 'restarts.json';

/// The status of the last run.
const String statusFile = 'status.json';

/// The status the atServer accepted at the last write, who it was accepted for
/// and when; there is none after a write that was not accepted.
const String acceptedFile = 'accepted.json';

/// The file a run locks while it works.
const String lockFile = 'apply.lock';

/// The subdirectory, private to its owner, where the Atsign's client keeps
/// its files.
const String storageDir = 'storage';

/// The subdirectory, private to its owner, where a file is written before it
/// replaces the one it is for.
const String pendingDir = '.pending';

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

  /// The names of the files the directory holds.
  Future<List<String>> names();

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

  /// The file a [write] of [name] fills before it replaces [name].
  File pendingFile(String name) =>
      File(path.join(directory, pendingDir, '$name.$pid.tmp'));

  @override
  Future<void> write(String name, String text) async {
    // NOTE a file is written where only its owner can reach it.
    final File temp = pendingFile(name);
    await temp.parent.create();
    await _chmod(temp.parent.path, '700');
    await temp.create();
    await _chmod(temp.path, name == statusFile ? '644' : '600');
    await temp.writeAsString(text, flush: true);
    await temp.rename(_file(name).path);
  }

  @override
  Future<void> delete(String name) async {
    final File file = _file(name);
    if (file.existsSync()) await file.delete();
  }

  @override
  Future<List<String>> names() async => [
        for (final FileSystemEntity e in Directory(directory).listSync())
          if (e is File) path.basename(e.path),
      ];

  @override
  Future<bool> tryLock() async {
    final File file = _file(lockFile);
    final RandomAccessFile handle = await file.open(mode: FileMode.append);
    await _chmod(file.path, '600');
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

/// Gives [file] the octal [mode]; throws [FileSystemException] when it
/// cannot.
Future<void> _chmod(String file, String mode) async {
  final ProcessResult result = await Process.run('chmod', [mode, file]);
  if (result.exitCode != 0) {
    throw FileSystemException('chmod $mode: ${result.stderr}'.trim(), file);
  }
}

/// Whether this process runs as root, by what [userId] answers, by default
/// the output of `id -u`; null when it cannot say.
bool? runningAsRoot({String Function() userId = _idU}) {
  try {
    final int? id = int.tryParse(userId().trim());
    return id == null ? null : id == 0;
  } catch (_) {
    return null;
  }
}

String _idU() => '${Process.runSync('id', ['-u']).stdout}';

const String _runAs = 'run it as the user sshnpd runs as (see User= in the'
    " sshnpd unit's override)";

/// Makes the state directory [directory] ready for a run, and answers why
/// the run must not go on, or null. It creates the directory's
/// [storageDir], with mode 0700, when it does not exist.
///
/// It refuses when [root] is true, when [root] is null because this process
/// could not tell, when the directory does not exist, and when this user
/// cannot write it.
Future<String?> prepareStateDir(
  String directory, {
  required bool? root,
}) async {
  if (root == null) {
    return 'atsc services could not read a numeric user id from id -u, so it'
        ' has changed nothing';
  }
  if (root) {
    return 'atsc services does not run as root: $_runAs';
  }
  try {
    if (!Directory(directory).existsSync()) {
      return '$directory does not exist: install the noports package, or'
          ' run /usr/lib/noports/set-services-user.sh <user> as root';
    }
    final File probe = File(path.join(directory, '.probe.$pid.tmp'));
    try {
      probe.createSync();
      probe.deleteSync();
    } on FileSystemException {
      return '$directory is not writable by this user: $_runAs';
    }
    final Directory storage = Directory(path.join(directory, storageDir));
    if (!storage.existsSync()) {
      storage.createSync();
      await _chmod(storage.path, '700');
    }
    return null;
  } catch (e) {
    // NOTE an Error too, so that no failure here ends in a stack trace.
    return '$directory could not be used: $e';
  }
}
