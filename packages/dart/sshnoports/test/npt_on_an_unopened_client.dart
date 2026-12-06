import 'package:at_client/at_client.dart';
import 'package:sshnoports/src/commands/npt.dart' as npt;

/// Runs npt's command on a client that opens nothing: it answers its Atsign
/// and the preference npt built for it, and fails at anything else, so a
/// test sees what npt does with its client before it uses it.
Future<void> main(List<String> args) {
  npt.openNptClient = (cliBase) async => _Unopened(cliBase.preference!);
  return npt.main(args);
}

class _Unopened implements AtClient {
  _Unopened(this._preference);

  final AtClientPreference _preference;

  @override
  AtClientPreference getPreferences() => _preference;

  @override
  String getCurrentAtSign() => '@client';

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}
