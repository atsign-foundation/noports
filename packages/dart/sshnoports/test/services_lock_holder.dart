import 'dart:io';

/// Holds an exclusive lock on the file named by the first argument until its
/// standard input closes, printing "locked" once it holds it.
Future<void> main(List<String> args) async {
  final RandomAccessFile file = await File(args.single).open(
    mode: FileMode.append,
  );
  await file.lock(FileLock.exclusive);
  stdout.writeln('locked');
  await stdout.flush();
  await stdin.drain<void>();
  await file.unlock();
  await file.close();
}
