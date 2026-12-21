import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/commands/srvd.dart' as srvd;

class _MockAtClient extends Mock implements AtClient {}

/// Runs srvd with the arguments after the first, which names how it fails:
/// `init`, with an atClient whose enrollment's grants cannot be read, so that
/// its `init()` fails; `client`, with an atClient that cannot be created;
/// `argument`, with one whose creation throws an [ArgumentError]; `other`,
/// with one whose creation throws any other exception; `postquantum`, with an
/// atClient on its Atsign's primary keys, still authenticating with RSA under
/// the post-quantum preference, so that its post-quantum start-up fails.
Future<void> main(List<String> args) async {
  final atClient = _MockAtClient();
  when(() => atClient.enrollmentId).thenReturn('an-enrollment');
  when(() => atClient.getLocalSecondary()).thenReturn(null);
  if (args.first == 'postquantum') {
    when(() => atClient.enrollmentId).thenReturn(null);
    when(() => atClient.getPreferences())
        .thenReturn(PostQuantumOptions(allowLegacyEncryption: false).preference());
    when(() => atClient.getCurrentAtSign()).thenReturn('@relay');
    when(() => atClient.atKeysIo).thenReturn(null);
  }
  await srvd.main(
    args.sublist(1),
    atClientGenerator: (_) => switch (args.first) {
      'client' => throw AtException('the keys file could not be loaded'),
      'argument' => throw ArgumentError('no such keys file'),
      'other' => throw const FormatException('the keys file is not JSON'),
      _ => atClient,
    },
  );
}
