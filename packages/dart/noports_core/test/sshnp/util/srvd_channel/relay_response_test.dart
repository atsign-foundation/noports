import 'dart:convert';

import 'package:noports_core/src/sshnp/util/srvd_channel/relay_messages.dart';
import 'package:test/test.dart';

void main() {
  Map<String, dynamic> answer([Map<String, dynamic> more = const {}]) => {
    'address': '127.0.0.1',
    'portA': 40001,
    'portB': 40002,
    'rvdNonce': 'rvd nonce',
    'supportsEventLogging': true,
    ...more,
  };

  group('Given a relay answer to a port request', () {
    test('it reads the namespaces listed under "namespaces", only relay'
        ' namespaces, folded', () {
      final response = RelayResponse.fromJson(
        answer({
          'namespaces': ['RELAYS.SSHNP', 'other', 3, 'sshrvd', 'sshrvd'],
        }),
      );

      expect(response.namespaces, ['sshrvd', 'relays.sshnp']);
    });

    test('with no "namespaces", it reads none and writes none', () {
      final response = RelayResponse.fromJson(answer());

      expect(response.namespaces, isNull);
      expect(
        jsonDecode(jsonEncode(response.toJson())),
        answer({'autoDetectsRelayAuth': false}),
      );
    });

    test('a "namespaces" that is not a list reads as none', () {
      for (final listed in [
        'sshrvd',
        3,
        {'sshrvd': true},
      ]) {
        expect(
          RelayResponse.fromJson(answer({'namespaces': listed})).namespaces,
          isNull,
          reason: 'namespaces: $listed',
        );
      }
    });

    test('it writes its namespaces under "namespaces"', () {
      final response = RelayResponse.fromJson(
        answer({
          'namespaces': ['sshrvd'],
        }),
      );

      expect(response.toJson()['namespaces'], ['sshrvd']);
    });
  });
}
