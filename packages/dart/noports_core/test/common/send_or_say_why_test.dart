import 'package:at_client/at_client.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/src/common/post_quantum.dart' show sendOrSayWhy;
import 'package:test/test.dart';

import '../sshnp/sshnp_mocks.dart';

void main() {
  test('a send that throws, rather than answering a result, is said not sent'
      ' at SHOUT, with its stack trace, and does not throw', () async {
    final logger = AtSignLogger('send or say why');
    final said = <LogRecord>[];
    logger.logger.level = Level.ALL;
    final listening = logger.logger.onRecord.listen(said.add);
    addTearDown(listening.cancel);

    final bool sent = await sendOrSayWhy(
      logger,
      MockAtClient(),
      Future<NotificationResult>.error(ArgumentError('no such provider')),
      what: '@b:ping.pump.sshnp@a',
      peer: '@b',
    );

    expect(sent, isFalse);
    expect(said.map((r) => (r.level, r.message.split('\n').first)), [
      (
        Level.SHOUT,
        'Did not send @b:ping.pump.sshnp@a: Invalid argument(s): no such'
            ' provider',
      ),
      (Level.SHOUT, 'Stack Trace:'),
    ]);
  });
}
