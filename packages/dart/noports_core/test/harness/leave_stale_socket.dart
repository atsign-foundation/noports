import 'dart:io';

/// Binds a unix socket at the path given, then dies without removing it, as
/// a killed process would. Run by npt_unix_socket_test.dart.
Future<void> main(List<String> args) async {
  await ServerSocket.bind(
    InternetAddress(args.single, type: InternetAddressType.unix),
    0,
  );
  // exit() skips the cleanup which closing the socket would do
  exit(0);
}
