import 'package:at_client_flutter/at_client_flutter.dart';
import 'package:npt_flutter/util/constants.dart';
import 'package:package_info_plus/package_info_plus.dart';

class AtClientMethods {
  /// The preference the app's client opens with: the atDirectory at
  /// [rootDomain], the app's namespace, and atsc.desktop, at the app's
  /// version, as the app it names to its atServer.
  static Future<AtClientPreference> loadAtClientPreference(
    String rootDomain,
  ) async {
    final PackageInfo packageInfo = await PackageInfo.fromPlatform();
    return AtClientPreference()
      ..rootDomain = rootDomain
      ..namespace = Constants.namespace
      ..atClientParticulars = (AtClientParticulars()
        ..appName = 'atsc.desktop'
        ..appVersion = packageInfo.version);
  }

  /// The client the app is using, or null before one has been adopted.
  static AtClient? currentClientOrNull() {
    try {
      return AtClientManager.getInstance().atClient;
    } on StateError {
      return null;
    }
  }

  /// Stops the client the app is using, if any. Opening an atsign whose
  /// client is still live is refused, so every sign in stops the previous
  /// client first.
  static Future<void> stopCurrentClient() async {
    await currentClientOrNull()?.stop();
  }

  /// Makes [client] the one the rest of the app uses.
  static void adopt(AtClient client) {
    AtClientManager.getInstance().use(client);
  }

  /// Opens a client for [atsign] on [keys] and adopts it, stopping the
  /// previous client first. The client comes back offline as readily as
  /// online; `client.connection.current` says which, and whether the
  /// atServer refused the keys.
  static Future<AtClient> openAndAdopt({
    required Atsign atsign,
    required AtKeysIo keys,
    required String rootDomain,
  }) async {
    await stopCurrentClient();
    final client = await const AtsignFlows().open(
      atsign,
      keys: keys,
      preference: await loadAtClientPreference(rootDomain),
    );
    adopt(client);
    return client;
  }
}
