import 'dart:io';

/// With `hold <file>`, holds an exclusive lock on the file until standard
/// input closes, printing "locked" once it holds it. With `probe <file>`,
/// prints "free" when a shared lock on the file can be taken at once, and
/// "held" when it cannot.
Future<void> main(List<String> args) async {
  final [String mode, String path] = args;
  if (mode == 'probe') {
    final RandomAccessFile file = await File(path).open();
    try {
      await file.lock(FileLock.shared);
      stdout.writeln('free');
    } on FileSystemException {
      stdout.writeln('held');
    }
    await file.close();
    return;
  }
  final RandomAccessFile file = await File(path).open(mode: FileMode.append);
  await file.lock(FileLock.exclusive);
  stdout.writeln('locked');
  await stdout.flush();
  await stdin.drain<void>();
  await file.unlock();
  await file.close();
}
