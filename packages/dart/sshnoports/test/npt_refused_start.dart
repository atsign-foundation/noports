import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/commands/npt.dart' as npt;

class _MockAtClient extends Mock implements AtClient {}

/// Runs npt's command on a client of its Atsign's primary keys, still
/// authenticating with RSA under the post-quantum preference, so that its
/// post-quantum start-up refuses to start.
Future<void> main(List<String> args) {
  final atClient = _MockAtClient();
  when(() => atClient.enrollmentId).thenReturn(null);
  when(() => atClient.getLocalSecondary()).thenReturn(null);
  when(() => atClient.getPreferences())
      .thenReturn(PostQuantumOptions(allowLegacyEncryption: false).preference());
  when(() => atClient.getCurrentAtSign()).thenReturn('@client');
  when(() => atClient.atKeysIo).thenReturn(null);
  npt.openNptClient = (_) async => atClient;
  return npt.main(args);
}
