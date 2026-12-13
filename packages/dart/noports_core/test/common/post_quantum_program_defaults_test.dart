/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'package:noports_core/npa.dart' show NPAParams;
import 'package:noports_core/npp.dart' show NPPCLIParams, NPPParams;
import 'package:noports_core/srvd.dart' show SrvdParams;
import 'package:test/test.dart';

/// Whether each program with a parser of its own allows legacy encryption,
/// given [option] ("" for neither option).
Future<Map<String, bool>> allowed(String option) async {
  final extra = [if (option.isNotEmpty) option];
  return {
    'relay': (await SrvdParams.fromArgs([
      '-a',
      '@relay',
      '-i',
      '127.0.0.1',
      ...extra,
    ])).postQuantum.allowLegacyEncryption,
    'npp_atserver': (await NPAParams.fromArgs([
      '-a',
      '@policy',
      ...extra,
    ])).postQuantum.allowLegacyEncryption,
    'npp': NPPParams.fromArgs([
      '-a',
      '@policy',
      ...extra,
    ]).postQuantum.allowLegacyEncryption,
    'npp_client': NPPCLIParams.fromArgs([
      '-a',
      '@policy',
      ...extra,
    ]).postQuantum.allowLegacyEncryption,
  };
}

void main() {
  const title = '2a. Every program allows legacy unless started strict';

  for (final (option, expected) in [
    ('', true),
    ('--no-allow-legacy-encryption', false),
    ('--allow-legacy-encryption', true),
  ]) {
    test('$title: relay, policy services and npp_client, '
        '${option.isEmpty ? 'neither option' : '"$option"'}', () async {
      final Map<String, bool> parsed = await allowed(option);

      expect(parsed.keys, ['relay', 'npp_atserver', 'npp', 'npp_client']);
      for (final MapEntry(key: program, value: allows) in parsed.entries) {
        expect(allows, expected, reason: program);
      }
    });
  }
}
