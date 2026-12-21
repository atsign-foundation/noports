/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'dart:io';

import 'package:test/test.dart';

/// The commands that read or write records shared with the other programs of
/// their Atsign, each with the code that first loads or serves them.
const Map<String, (String, String)> _commands = {
  'npp': ('lib/src/commands/npp.dart', 'switch(nppParams.persistenceMethod)'),
  'npp_atserver': ('lib/src/commands/npp_atserver.dart', 'handler.init()'),
  'np_admin': ('lib/src/commands/np_admin.dart', 'api.init()'),
};

void main() {
  // NOTE: these tests read the commands' source, since each command's main
  // opens its own client and exits; what the line says is tested in
  // noports_core.
  for (final MapEntry(key: command, value: (path, loads)) in _commands.entries) {
    test('$command logs the own-Atsign records start line once, before it'
        ' loads anything', () {
      final String source = File(path).readAsStringSync();
      const String call = 'shoutOwnAtsignRecordsStartLine(';

      const String startUp = 'completePostQuantumStartUp(';

      expect(RegExp(RegExp.escape(call)).allMatches(source), hasLength(1));
      expect(
        RegExp(RegExp.escape(startUp)).allMatches(source),
        hasLength(1),
      );
      expect(
        source.indexOf(startUp),
        lessThan(source.indexOf(call)),
        reason: 'the line comes once $command has started',
      );
      expect(source.contains(loads), isTrue, reason: '$command loads: $loads');
      expect(
        source.indexOf(call),
        lessThan(source.indexOf(loads)),
        reason: 'the line comes before $command loads its records',
      );
    });
  }
}
