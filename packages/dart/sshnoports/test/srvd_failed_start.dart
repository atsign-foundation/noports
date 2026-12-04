import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sshnoports/src/commands/srvd.dart' as srvd;

class _MockAtClient extends Mock implements AtClient {}

/// Runs srvd with [args] and an atClient whose enrollment's grants cannot be
/// read, so that its `init()` fails.
Future<void> main(List<String> args) async {
  final atClient = _MockAtClient();
  when(() => atClient.enrollmentId).thenReturn('an-enrollment');
  when(() => atClient.getLocalSecondary()).thenReturn(null);
  await srvd.main(args, atClientGenerator: (_) => atClient);
}
