/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'package:at_client/at_client.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:test/test.dart';

import 'client_session_rig.dart';

void main() {
  for (final make in clients) {
    final String name = make(ClientWorld()).name;
    test(
      '14. Without the flag, a v6 client stops at once on a v5 daemon and'
      ' says how to reach it: $name, refused at its session request',
      () async {
        final world = ClientWorld();
        final client = make(world);
        world.refuse = (p) => p.atKey.key == client.daemonRequestKey
            ? NamespaceKeyUnavailableException(
                daemonAtSign,
                '$deviceName.sshnp',
              )
            : null;
        final outcome = client.start();

        await world.answerPing(client, pingResponse(escr: true));
        await world.answerRelay(client);

        expect(
          await outcome.timeout(const Duration(seconds: 5)),
          isA<SshnpError>().having(
            (e) => '$e',
            'says',
            'Device "$deviceName" on $daemonAtSign has no post-quantum key,'
                ' so nothing was sent to it; --allow-legacy-encryption allows'
                ' the session, sending with the encryption earlier releases'
                ' use',
          ),
          reason: 'it stops without waiting for an answer',
        );
        expect(world.sentTo(client.daemonRequestKey), hasLength(1));
      },
    );
  }
}
