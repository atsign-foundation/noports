import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sshnoports/src/commands/srvd.dart' as srvd;

class _MockAtClient extends Mock implements AtClient {}

/// Runs srvd with the arguments after the first, which names how it fails:
/// `init`, with an atClient whose enrollment's grants cannot be read, so that
/// its `init()` fails; `client`, with an atClient that cannot be created.
Future<void> main(List<String> args) async {
  final atClient = _MockAtClient();
  when(() => atClient.enrollmentId).thenReturn('an-enrollment');
  when(() => atClient.getLocalSecondary()).thenReturn(null);
  await srvd.main(
    args.sublist(1),
    atClientGenerator: (_) => switch (args.first) {
      'client' => throw AtException('the keys file could not be loaded'),
      _ => atClient,
    },
  );
}
