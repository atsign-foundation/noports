import 'package:at_client/at_client.dart';
import 'package:sshnoports/src/commands/npt.dart' as npt;

/// What a logger opened with the client logs at WARNING, as at_client does
/// when it sends a notification with legacy encryption.
const String clientWarning = 'falling back to legacy encryption (test)';

/// Runs npt's command on a client that opens nothing: it answers its Atsign
/// and the preference npt built for it, and fails at anything else, so a
/// test sees what npt does with its client before it uses it. Opening it
/// logs [clientWarning] from a logger made then, as at_client's are.
Future<void> main(List<String> args) {
  npt.openNptClient = (cliBase) async {
    AtSignLogger('NotificationRequestTransformer').warning(clientWarning);
    return _Unopened(cliBase.preference!);
  };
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
