import 'dart:convert';

import 'package:noports_services/noports_services.dart';
import 'package:test/test.dart';

import 'support.dart';

ParseResult<ServicesStatus> parseStatus({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
  Map<String, Object?> setRunning = const {},
  List<String> removeRunning = const [],
}) => ServicesStatus.parse(
  jsonEncode(
    statusMap(
      set: set,
      remove: remove,
      setRunning: setRunning,
      removeRunning: removeRunning,
    ),
  ),
);

/// A status with every required field and no `configUnreadable`.
const wire =
    '{"schema":1,"at":"2026-12-09T12:00:00.000Z","readsSchemas":[1],'
    '"packageVersion":"6.0.1",'
    '"packageInstalledAt":"2026-12-09T11:30:00.000Z",'
    '"running":{"version":5,'
    '"sshnpd":{"state":"running","restarts":0},'
    '"tunnels":[{"name":"mqtt","state":"failing","restarts":12}]},'
    '"turnedDown":null}';

void main() {
  group('Given a valid status', () {
    test('when it is parsed, then every field is read', () {
      final s = ServicesStatus.parse(wire).parsed;
      expect(s.schema, 1);
      expect(s.at, DateTime.utc(2026, 12, 9, 12));
      expect(s.readsSchemas, [1]);
      expect(s.packageVersion, '6.0.1');
      expect(s.packageInstalledAt, DateTime.utc(2026, 12, 9, 11, 30));
      expect(s.running!.version, 5);
      expect(s.turnedDown, isNull);
      expect(s.running!.sshnpd.state, ServiceState.running);
      expect(s.running!.sshnpd.restarts, 0);
      final t = s.running!.tunnels.single;
      expect(t.name, 'mqtt');
      expect(t.state, ServiceState.failing);
      expect(t.restarts, 12);
    });

    test('when it is encoded, then it gives the same text', () {
      expect(ServicesStatus.parse(wire).parsed.encode(), wire);
    });

    test(
      'when the text is changed in one field, then the encoding differs',
      () {
        final changed = ServicesStatus.parse(
          wire.replaceAll('"restarts":12', '"restarts":13'),
        ).parsed;
        expect(changed.running!.tunnels.single.restarts, 13);
        expect(
          changed.encode(),
          wire.replaceAll('"restarts":12', '"restarts":13'),
        );
      },
    );

    test('when check is called, then there are no problems', () {
      expect(ServicesStatus.parse(wire).parsed.check(), isEmpty);
    });
  });

  group('Given an endpoint with no configuration yet', () {
    test('when running is null, then it is accepted', () {
      final r = parseStatus(set: {'running': null});
      expectAccepted(r);
      expect(r.parsed.running, isNull);
    });
    test(
      'when it was turned down with no readable version, then it is accepted',
      () {
        final r = parseStatus(
          set: {
            'running': null,
            'turnedDown': {'version': null, 'reason': 'not JSON'},
          },
        );
        expectAccepted(r);
        expect(r.parsed.turnedDown!.version, isNull);
      },
    );
  });

  group('Given unknown fields in a status', () {
    test('when they are at every depth, then they are ignored', () {
      final m = statusMap(set: {'extra': 1});
      final running = m['running']! as Map<String, Object?>;
      running['extra'] = 1;
      (running['sshnpd']! as Map<String, Object?>)['extra'] = 1;
      final tunnel =
          (running['tunnels']! as List<Object?>).single as Map<String, Object?>;
      tunnel['extra'] = {
        'a': [1],
      };
      final r = ServicesStatus.parse(jsonEncode(m));
      expectAccepted(r);
      expect(
        r.parsed.encode(),
        ServicesStatus.parse(jsonEncode(statusMap())).parsed.encode(),
      );
    });
    test('when one is inside turnedDown, then it is ignored', () {
      expectAccepted(
        parseStatus(
          set: {
            'turnedDown': {'version': 6, 'reason': 'no', 'extra': true},
          },
        ),
      );
    });
  });

  group('Given the schema field of a status', () {
    test('when it is 2, then it is refused', () {
      expectRefused(
        parseStatus(set: {'schema': 2}),
        'schema',
        ConfigProblemCode.unsupportedSchema,
      );
    });
    test('when it is missing, then it is refused', () {
      expectRefused(
        parseStatus(remove: ['schema']),
        'schema',
        ConfigProblemCode.missingField,
      );
    });
  });

  group('Given a required field of a status', () {
    for (final key in ['at', 'readsSchemas', 'running', 'turnedDown']) {
      test('when $key is missing, then it is refused', () {
        expectRefused(
          parseStatus(remove: [key]),
          key,
          ConfigProblemCode.missingField,
        );
      });
    }
    for (final key in ['version', 'sshnpd', 'tunnels']) {
      test('when running.$key is missing, then it is refused', () {
        expectRefused(
          parseStatus(removeRunning: [key]),
          'running.$key',
          ConfigProblemCode.missingField,
        );
      });
    }
    test('when turnedDown.reason is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'turnedDown': {'version': 6},
          },
        ),
        'turnedDown.reason',
        ConfigProblemCode.missingField,
      );
    });
    test('when turnedDown.version is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'turnedDown': {'reason': 'x'},
          },
        ),
        'turnedDown.version',
        ConfigProblemCode.missingField,
      );
    });
    test('when sshnpd.state is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          setRunning: {
            'sshnpd': {'restarts': 0},
          },
        ),
        'running.sshnpd.state',
        ConfigProblemCode.missingField,
      );
    });
    test('when sshnpd.restarts is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          setRunning: {
            'sshnpd': {'state': 'off'},
          },
        ),
        'running.sshnpd.restarts',
        ConfigProblemCode.missingField,
      );
    });
    test('when a tunnel has no name, then it is refused', () {
      expectRefused(
        parseStatus(
          setRunning: {
            'tunnels': [
              {'state': 'off', 'restarts': 0},
            ],
          },
        ),
        'running.tunnels[0].name',
        ConfigProblemCode.missingField,
      );
    });
  });

  group('Given wrong types and values in a status', () {
    Map<String, Object?> sshnpd(Object? state, Object? restarts) => {
      'state': state,
      'restarts': restarts,
    };

    test('when running is a string, then it is refused', () {
      expectRefused(
        parseStatus(set: {'running': 'x'}),
        'running',
        ConfigProblemCode.wrongType,
      );
    });
    for (final state in ['running', 'failing', 'off']) {
      test('when sshnpd.state is "$state", then it is accepted', () {
        expectAccepted(parseStatus(setRunning: {'sshnpd': sshnpd(state, 0)}));
      });
    }
    for (final state in ['starting', 'stopped']) {
      test('when sshnpd.state is "$state", then it is refused', () {
        expectRefused(
          parseStatus(setRunning: {'sshnpd': sshnpd(state, 0)}),
          'running.sshnpd.state',
          ConfigProblemCode.unknownValue,
        );
      });
    }
    test('when a tunnel state is "starting", then it is refused', () {
      expectRefused(
        parseStatus(
          setRunning: {
            'tunnels': [
              {'name': 'mqtt', 'state': 'starting', 'restarts': 0},
            ],
          },
        ),
        'running.tunnels[0].state',
        ConfigProblemCode.unknownValue,
      );
    });
    test('when a tunnel state is "Running", then it is refused', () {
      expectRefused(
        parseStatus(
          setRunning: {
            'tunnels': [
              {'name': 'mqtt', 'state': 'Running', 'restarts': 0},
            ],
          },
        ),
        'running.tunnels[0].state',
        ConfigProblemCode.unknownValue,
      );
    });
    test('when restarts is negative, then it is refused', () {
      expectRefused(
        parseStatus(setRunning: {'sshnpd': sshnpd('running', -1)}),
        'running.sshnpd.restarts',
        ConfigProblemCode.outOfRange,
      );
    });
    test('when restarts is a string, then it is refused', () {
      expectRefused(
        parseStatus(setRunning: {'sshnpd': sshnpd('running', '1')}),
        'running.sshnpd.restarts',
        ConfigProblemCode.wrongType,
      );
    });
    test('when restarts has a fraction, then it is refused', () {
      final text = jsonEncode(
        statusMap(),
      ).replaceAll('"restarts":0', '"restarts":0.5');
      expect(text, contains('0.5'));
      expectRefused(
        ServicesStatus.parse(text),
        'running.sshnpd.restarts',
        ConfigProblemCode.notAnInteger,
      );
    });
    test('when a tunnel name has spaces, then it is refused', () {
      expectRefused(
        parseStatus(
          setRunning: {
            'tunnels': [
              {'name': 'a b', 'state': 'off', 'restarts': 0},
            ],
          },
        ),
        'running.tunnels[0].name',
        ConfigProblemCode.invalidName,
      );
    });
    test('when running.version is 0, then it is refused', () {
      expectRefused(
        parseStatus(setRunning: {'version': 0}),
        'running.version',
        ConfigProblemCode.outOfRange,
      );
    });
  });

  group('Given the at field', () {
    test(
      'when it is a UTC time with a fraction, then it is accepted and kept',
      () {
        final r = parseStatus(set: {'at': '2026-12-09T12:00:00.25Z'});
        expect(r.parsed.at, DateTime.utc(2026, 12, 9, 12, 0, 0, 250));
        expect(r.parsed.toJson()['at'], '2026-12-09T12:00:00.250Z');
      },
    );
    test('when it is built from a local time, then it is stored in UTC', () {
      final s = ServicesStatus(
        at: DateTime.utc(2026, 12, 9, 12).toLocal(),
        readsSchemas: const [1],
        packageVersion: '6.0.1',
        packageInstalledAt: null,
        configUnreadable: null,
      );
      expect(s.at.isUtc, isTrue);
      expect(s.toJson()['at'], '2026-12-09T12:00:00.000Z');
    });
    for (final bad in [
      '2026-12-09 12:00:00Z',
      '2026-12-09T12:00:00+00:00',
      '2026-12-09T12:00:00',
      '2026-12-09T12:00:00z',
      '2026-02-30T00:00:00Z',
      '2026-13-01T00:00:00Z',
      '2026-12-09T24:00:00Z',
      '2026-12-09T12:60:00Z',
      '2026-12-09T12:00:60Z',
      '2026-00-09T12:00:00Z',
      '2026-12-00T12:00:00Z',
      'x2026-12-09T12:00:00Z',
      '2026-12-09T12:00:00Zx',
      '2026-12-09T12:00:00.1234567Z',
      '-2026-12-09T12:00:00Z',
      '+2026-12-09T12:00:00Z',
      ' 2026-12-09T12:00:00Z',
      '2026-12-09T12:00:00Z ',
      '2026-12-09T12:00:00ZZ',
      '2026-12-09T12:00:00Z+01:00',
      '2026-12-09T12:00:00Z\n',
      '12026-12-09T12:00:00Z',
      '2026-12-09T12:00:00.Z',
      '2026-12-09',
      'yesterday',
      '',
    ]) {
      test('when it is ${jsonEncode(bad)}, then it is refused', () {
        expectRefused(
          parseStatus(set: {'at': bad}),
          'at',
          ConfigProblemCode.invalidTimestamp,
        );
      });
    }
    test('when it is a number, then it is refused', () {
      expectRefused(
        parseStatus(set: {'at': 1}),
        'at',
        ConfigProblemCode.wrongType,
      );
    });
    test('when it is a leap day, then it is accepted', () {
      expectAccepted(parseStatus(set: {'at': '2028-02-29T00:00:00Z'}));
      expectRefused(
        parseStatus(set: {'at': '2026-02-29T00:00:00Z'}),
        'at',
        ConfigProblemCode.invalidTimestamp,
      );
    });
  });

  group('Given further status cases', () {
    test(
      'when running.tunnels is a string, then exactly one problem is reported',
      () {
        final r = ServicesStatus.parse(
          '{"schema":1,"at":"2026-12-09T12:00:00Z","readsSchemas":[1],'
          '"packageVersion":"6.0.1","packageInstalledAt":null,'
          '"running":{"version":5,'
          '"sshnpd":{"state":"off","restarts":0},'
          '"tunnels":"x"},"turnedDown":null}',
        );
        expectRefused(r, 'running.tunnels', ConfigProblemCode.wrongType);
        expect(r.problems, hasLength(1));
      },
    );
    test('when the schema is 2, then exactly one problem is reported', () {
      final r = ServicesStatus.parse(
        '{"schema":2,"at":"nope","readsSchemas":7,"running":7,'
        '"turnedDown":7,"extra":1}',
      );
      expectRefused(r, 'schema', ConfigProblemCode.unsupportedSchema);
      expect(r.problems, hasLength(1));
    });
    test(
      'when the schema is a string, then exactly one problem is reported',
      () {
        final r = ServicesStatus.parse(
          '{"schema":"1","at":"2026-12-09T12:00:00Z","readsSchemas":[1],'
          '"packageVersion":"6.0.1","packageInstalledAt":null,'
          '"running":null,"turnedDown":null}',
        );
        expect(r.problems.map((p) => p.code), [ConfigProblemCode.wrongType]);
        expect(r.problems.single.path, 'schema');
      },
    );
    test('when turnedDown.version is 0, then it is refused', () {
      expectRefused(
        ServicesStatus.parse(
          '{"schema":1,"at":"2026-12-09T12:00:00Z","readsSchemas":[1],'
          '"packageVersion":"6.0.1","packageInstalledAt":null,'
          '"running":null,"turnedDown":{"version":0,"reason":"no"}}',
        ),
        'turnedDown.version',
        ConfigProblemCode.outOfRange,
      );
    });
    test('when a tunnel has restarts -1, then it is refused', () {
      expectRefused(
        ServicesStatus.parse(
          '{"schema":1,"at":"2026-12-09T12:00:00Z","readsSchemas":[1],'
          '"packageVersion":"6.0.1","packageInstalledAt":null,'
          '"running":{"version":5,'
          '"sshnpd":{"state":"off","restarts":0},'
          '"tunnels":[{"name":"mqtt","state":"off","restarts":-1}]},'
          '"turnedDown":null}',
        ),
        'running.tunnels[0].restarts',
        ConfigProblemCode.outOfRange,
      );
    });
  });

  group('Given restart counts in a status', () {
    Map<String, Object?> daemon(Object? restarts) => {
      'sshnpd': {'state': 'failing', 'restarts': restarts},
    };

    for (final ok in [0, 2147483647]) {
      test('when restarts is $ok, then it is accepted', () {
        expectAccepted(parseStatus(setRunning: daemon(ok)));
      });
    }
    for (final bad in [2147483648, -1]) {
      test('when restarts is $bad, then it is refused', () {
        expectRefused(
          parseStatus(setRunning: daemon(bad)),
          'running.sshnpd.restarts',
          ConfigProblemCode.outOfRange,
        );
      });
    }
    test('when a tunnel has restarts 2147483648, then it is refused', () {
      expectRefused(
        ServicesStatus.parse(
          '{"schema":1,"at":"2026-12-09T12:00:00Z","readsSchemas":[1],'
          '"packageVersion":"6.0.1","packageInstalledAt":null,'
          '"running":{"version":5,'
          '"sshnpd":{"state":"off","restarts":0},'
          '"tunnels":[{"name":"mqtt","state":"off","restarts":2147483648}]},'
          '"turnedDown":null}',
        ),
        'running.tunnels[0].restarts',
        ConfigProblemCode.outOfRange,
      );
    });
    for (final big in ['1e999', '-1e999']) {
      test('when restarts is $big, then it is refused as too large', () {
        final r = ServicesStatus.parse(
          '{"schema":1,"at":"2026-12-09T12:00:00Z","readsSchemas":[1],'
          '"packageVersion":"6.0.1","packageInstalledAt":null,'
          '"running":{"version":5,'
          '"sshnpd":{"state":"off","restarts":$big},'
          '"tunnels":[]},"turnedDown":null}',
        );
        expectRefused(
          r,
          'running.sshnpd.restarts',
          ConfigProblemCode.outOfRange,
        );
        expect(r.problems, hasLength(1));
      });
    }
  });

  group('Given the tunnels listed in a status', () {
    Map<String, Object?> tunnel(String name) => {
      'name': name,
      'state': 'off',
      'restarts': 0,
    };

    test('when a name is listed twice, then the second is refused', () {
      expectRefused(
        parseStatus(
          setRunning: {
            'tunnels': [tunnel('mqtt'), tunnel('web'), tunnel('mqtt')],
          },
        ),
        'running.tunnels[2].name',
        ConfigProblemCode.duplicateName,
      );
    });
    test('when the names differ, then they are accepted', () {
      expectAccepted(
        parseStatus(
          setRunning: {
            'tunnels': [tunnel('mqtt'), tunnel('web')],
          },
        ),
      );
    });
  });

  group('Given a running configuration', () {
    test('when sshnpd is null, then it is refused', () {
      expectRefused(
        parseStatus(setRunning: {'sshnpd': null}),
        'running.sshnpd',
        ConfigProblemCode.wrongType,
      );
    });
    test('when tunnels is null, then it is refused', () {
      expectRefused(
        parseStatus(setRunning: {'tunnels': null}),
        'running.tunnels',
        ConfigProblemCode.wrongType,
      );
    });
    test('when it holds no tunnels, then it is accepted', () {
      expectAccepted(parseStatus(setRunning: {'tunnels': <Object?>[]}));
    });
    test('when sshnpd is set, then it is accepted', () {
      expectAccepted(parseStatus());
    });
  });

  group('Given the readsSchemas field', () {
    for (final ok in [
      [1],
      [1, 2],
      [2, 5, 9],
      [for (var i = 1; i <= 16; i++) i],
      [2147483647],
    ]) {
      test('when it is ${jsonEncode(ok)}, then it is accepted', () {
        final r = parseStatus(set: {'readsSchemas': ok});
        expectAccepted(r);
        expect(r.parsed.readsSchemas, ok);
      });
    }
    for (final (bad, path, code) in [
      (<int>[], 'readsSchemas', ConfigProblemCode.wrongCount),
      (
        [for (var i = 1; i <= 17; i++) i],
        'readsSchemas',
        ConfigProblemCode.wrongCount,
      ),
      ([0], 'readsSchemas[0]', ConfigProblemCode.outOfRange),
      ([-1], 'readsSchemas[0]', ConfigProblemCode.outOfRange),
      ([2147483648], 'readsSchemas[0]', ConfigProblemCode.outOfRange),
      ([1, 1], 'readsSchemas[1]', ConfigProblemCode.outOfRange),
      ([2, 1], 'readsSchemas[1]', ConfigProblemCode.outOfRange),
      (['1'], 'readsSchemas[0]', ConfigProblemCode.wrongType),
      ([1.5], 'readsSchemas[0]', ConfigProblemCode.notAnInteger),
      (1, 'readsSchemas', ConfigProblemCode.wrongType),
      (null, 'readsSchemas', ConfigProblemCode.wrongType),
    ]) {
      test('when it is ${jsonEncode(bad)}, then it is refused', () {
        expectRefused(parseStatus(set: {'readsSchemas': bad}), path, code);
      });
    }
    test('when it is built empty, then check refuses it', () {
      final s = ServicesStatus(
        at: DateTime.utc(2026),
        readsSchemas: const [],
        packageVersion: '6.0.1',
        packageInstalledAt: null,
        configUnreadable: null,
      );
      expect(s.check().map((p) => p.code), [ConfigProblemCode.wrongCount]);
    });
    test('when it is built from a list, then the list is copied', () {
      final schemas = [1];
      final s = ServicesStatus(
        at: DateTime.utc(2026),
        readsSchemas: schemas,
        packageVersion: '6.0.1',
        packageInstalledAt: null,
        configUnreadable: null,
      );
      schemas.add(2);
      expect(s.readsSchemas, [1]);
      expect(() => s.readsSchemas.add(3), throwsUnsupportedError);
    });
  });

  group('Given a schema of the wrong type in a status', () {
    test('when a sibling is also wrong, then both are reported', () {
      final r = ServicesStatus.parse(
        '{"schema":"1","at":"nope","readsSchemas":[1],'
        '"packageVersion":"6.0.1","packageInstalledAt":null,'
        '"running":null,"turnedDown":null}',
      );
      expectRefused(r, 'schema', ConfigProblemCode.wrongType);
      expectRefused(r, 'at', ConfigProblemCode.invalidTimestamp);
    });
  });

  group('Given the reason of a turned-down configuration', () {
    Map<String, Object?> down(String reason) => {
      'turnedDown': {'version': 6, 'reason': reason},
    };

    test('when parsing 500 characters, then it is accepted', () {
      expectAccepted(parseStatus(set: down('a' * 500)));
    });
    test('when parsing 501 characters, then it is refused', () {
      expectRefused(
        parseStatus(set: down('a' * 501)),
        'turnedDown.reason',
        ConfigProblemCode.wrongLength,
      );
    });
    test('when parsing an empty reason, then it is refused', () {
      expectRefused(
        parseStatus(set: down('')),
        'turnedDown.reason',
        ConfigProblemCode.wrongLength,
      );
    });
    test('when parsing 500 code points that take 1000 UTF-16 units, then it is '
        'accepted', () {
      expectAccepted(parseStatus(set: down('😀' * 500)));
    });
    test('when parsing 501 code points, then it is refused', () {
      expectRefused(
        parseStatus(set: down('😀' * 501)),
        'turnedDown.reason',
        ConfigProblemCode.wrongLength,
      );
    });
    test('when building with 600 characters, then it is cut to 500', () {
      expect(TurnedDown(reason: 'a' * 600).reason, 'a' * 500);
    });
    test('when building with 500 characters, then it is kept whole', () {
      expect(TurnedDown(reason: 'a' * 500).reason, 'a' * 500);
    });
    test(
      'when building cuts through an emoji, then the emoji is dropped whole',
      () {
        final cut = TurnedDown(reason: '${'a' * 499}😀😀').reason;
        expect(cut, '${'a' * 499}😀');
        expect(cut.runes.length, 500);
        expect(cut.codeUnits.last, isNot(inInclusiveRange(0xD800, 0xDBFF)));
      },
    );
    test('when a cut reason is encoded, then it parses back', () {
      final s = ServicesStatus(
        at: DateTime.utc(2026, 12, 9),
        readsSchemas: const [1],
        packageVersion: '6.0.1',
        packageInstalledAt: null,
        configUnreadable: null,
        turnedDown: TurnedDown(reason: 'x' * 900),
      );
      expect(s.check(), isEmpty);
      expect(ServicesStatus.parse(s.encode()).parsed.encode(), s.encode());
    });
    test('when built with an empty reason, then check refuses it', () {
      final s = ServicesStatus(
        at: DateTime.utc(2026, 12, 9),
        readsSchemas: const [1],
        packageVersion: '6.0.1',
        packageInstalledAt: null,
        configUnreadable: null,
        turnedDown: TurnedDown(reason: ''),
      );
      expect(s.check(), [
        isA<ConfigProblem>()
            .having((p) => p.path, 'path', 'turnedDown.reason')
            .having((p) => p.code, 'code', ConfigProblemCode.wrongLength),
      ]);
    });
  });

  group('Given a status with no NoPorts version, or with no install time '
      'field', () {
    test('when it is read, then it is refused, naming the missing field', () {
      for (final key in ['packageVersion', 'packageInstalledAt']) {
        final r = parseStatus(remove: [key]);
        expectRefused(r, key, ConfigProblemCode.missingField);
        expect(r.problems, hasLength(1), reason: key);
        expect(r.problems.single.message, contains(key));
      }
    });
  });

  group('Given a status whose install time is null', () {
    test('when it is read, then it is read, with no install time', () {
      final r = parseStatus(set: {'packageInstalledAt': null});
      expectAccepted(r);
      expect(r.parsed.packageInstalledAt, isNull);
      expect(r.parsed.packageVersion, '6.0.1');
      expect(r.parsed.toJson()['packageInstalledAt'], isNull);
      expect(r.parsed.toJson().containsKey('packageInstalledAt'), isTrue);
    });
  });

  group('Given a status whose NoPorts version is empty, longer than 64 '
      'characters, or holds a character outside 0-9 A-Z a-z . + -', () {
    test('when it is read, then it is refused', () {
      for (final (bad, code) in [
        ('', ConfigProblemCode.wrongLength),
        ('a' * 65, ConfigProblemCode.wrongLength),
        ('6.0.1 ', ConfigProblemCode.invalidPackageVersion),
        ('6.0.1\n', ConfigProblemCode.invalidPackageVersion),
        ('6 0.1', ConfigProblemCode.invalidPackageVersion),
        ('6.0.1_1', ConfigProblemCode.invalidPackageVersion),
        ('6.0.1/', ConfigProblemCode.invalidPackageVersion),
        ('<b>6</b>', ConfigProblemCode.invalidPackageVersion),
        ('\u0000', ConfigProblemCode.invalidPackageVersion),
        ('v\u0663', ConfigProblemCode.invalidPackageVersion),
      ]) {
        expectRefused(
          parseStatus(set: {'packageVersion': bad}),
          'packageVersion',
          code,
        );
      }
    });
    test('when it is not a string, then it is refused', () {
      expectRefused(
        parseStatus(set: {'packageVersion': 6}),
        'packageVersion',
        ConfigProblemCode.wrongType,
      );
      expectRefused(
        parseStatus(set: {'packageVersion': null}),
        'packageVersion',
        ConfigProblemCode.wrongType,
      );
    });
  });

  group('Given a NoPorts version of 1 to 64 characters from 0-9 A-Z a-z . + -',
      () {
    test('when it is read, then it is accepted and kept', () {
      for (final ok in ['6.0.1', '6.0.1-rc.1+build.5', 'a', 'A' * 64, '0']) {
        final r = parseStatus(set: {'packageVersion': ok});
        expectAccepted(r);
        expect(r.parsed.packageVersion, ok);
      }
    });
  });

  group('Given a status written before the two fields existed, read by a '
      'reader that has them', () {
    test('when it is read, then it is refused', () {
      final r = ServicesStatus.parse(
        '{"schema":1,"at":"2026-12-09T12:00:00Z","readsSchemas":[1],'
        '"running":null,"turnedDown":null}',
      );
      expect(r.isValid, isFalse);
      expect(r.problems.map((p) => p.path), [
        'packageVersion',
        'packageInstalledAt',
      ]);
      expect(r.problems.map((p) => p.code), [
        ConfigProblemCode.missingField,
        ConfigProblemCode.missingField,
      ]);
    });
  });

  group('Given the id field of a status', () {
    const id = '0123456789abcdef0123456789abcdef';

    test('when it is absent or null, then the status has none', () {
      for (final r in [
        ServicesStatus.parse(wire),
        parseStatus(set: {'id': null}),
      ]) {
        expectAccepted(r);
        expect(r.parsed.id, isNull);
        expect(r.parsed.toJson().containsKey('id'), isFalse);
      }
    });

    test('when it is set, then the text has it after at and is read back', () {
      final s = ServicesStatus.parse(
        wire.replaceFirst('"turnedDown":null', '"turnedDown":null,'
            '"configUnreadable":"other"'),
      ).parsed;

      final text = s.withId(id).encode();

      expect(
        text,
        s.encode().replaceFirst('"readsSchemas"', '"id":"$id","readsSchemas"'),
      );
      expect(ServicesStatus.parse(text).parsed.id, id);
      expect(ServicesStatus.parse(text).parsed.encode(), text);
    });

    for (final bad in [
      '',
      id.substring(1),
      '${id}0',
      '$id\n',
      id.toUpperCase(),
      id.replaceFirst('0', 'g'),
      id.replaceFirst('0', ' '),
      id.replaceFirst('0', '\u0660'),
    ]) {
      test('when it is ${jsonEncode(bad)}, then it is refused', () {
        expectRefused(
          parseStatus(set: {'id': bad}),
          'id',
          ConfigProblemCode.invalidStatusId,
        );
        expect(isStatusId(bad), isFalse);
      });
    }

    test('when it is not a string, then it is refused', () {
      for (final bad in [
        1,
        true,
        [id],
        {'id': id},
      ]) {
        expectRefused(
          parseStatus(set: {'id': bad}),
          'id',
          ConfigProblemCode.wrongType,
        );
      }
    });

    test('when it is badly built, then check refuses it', () {
      final s = ServicesStatus.parse(wire).parsed.withId('no id');
      expect(s.check().map((p) => p.code), [ConfigProblemCode.invalidStatusId]);
    });
  });

  group('Given the configUnreadable field of a status', () {
    test('when a status has no such key, then it is read as none and encodes '
        'to the same text', () {
      final s = ServicesStatus.parse(wire).parsed;
      expect(s.configUnreadable, isNull);
      expect(s.encode(), wire);
      expect(s.toJson().containsKey('configUnreadable'), isFalse);
    });

    test('when it is null, then it is read as none and not written', () {
      final r = parseStatus(set: {'configUnreadable': null});
      expectAccepted(r);
      expect(r.parsed.configUnreadable, isNull);
      expect(r.parsed.encode(), wire);
    });

    test('when it holds each value, then the status round-trips and the key '
        'follows turnedDown', () {
      for (final value in ConfigUnreadable.values) {
        final built = ServicesStatus.parse(wire).parsed;
        final s = ServicesStatus(
          at: built.at,
          readsSchemas: built.readsSchemas,
          packageVersion: built.packageVersion,
          packageInstalledAt: built.packageInstalledAt,
          running: built.running,
          configUnreadable: value,
        );
        expect(s.check(), isEmpty, reason: value.name);
        expect(s.toJson().keys.last, 'configUnreadable', reason: value.name);
        expect(s.toJson()['configUnreadable'], value.name);
        expect(
          s.encode(),
          '${wire.substring(0, wire.length - 1)},'
          '"configUnreadable":"${value.name}"}',
        );
        final back = ServicesStatus.parse(s.encode()).parsed;
        expect(back.configUnreadable, value);
        expect(back.encode(), s.encode());
      }
    });

    test('when it holds a value this reader does not know, then the whole '
        'status is refused', () {
      for (final bad in ['refused', 'Missing_Key', 'MissingKey', '']) {
        final r = parseStatus(set: {'configUnreadable': bad});
        expectRefused(r, 'configUnreadable', ConfigProblemCode.unknownValue);
        expect(r.problems, hasLength(1), reason: bad);
      }
    });

    test('when it is not a string, then it is refused', () {
      for (final bad in [1, true, <Object?>[]]) {
        expectRefused(
          parseStatus(set: {'configUnreadable': bad}),
          'configUnreadable',
          ConfigProblemCode.wrongType,
        );
      }
    });
  });

  group('Given the packageInstalledAt field', () {
    test('when it is a UTC time, then it is kept in UTC', () {
      final r = parseStatus(set: {'packageInstalledAt': '2026-12-09T11:30:00Z'});
      expect(r.parsed.packageInstalledAt, DateTime.utc(2026, 12, 9, 11, 30));
      expect(
        r.parsed.toJson()['packageInstalledAt'],
        '2026-12-09T11:30:00.000Z',
      );
    });
    test('when it is built from a local time, then it is stored in UTC', () {
      final s = ServicesStatus(
        at: DateTime.utc(2026, 12, 9, 12),
        readsSchemas: const [1],
        packageVersion: '6.0.1',
        packageInstalledAt: DateTime.utc(2026, 12, 9, 11, 30).toLocal(),
        configUnreadable: null,
      );
      expect(s.packageInstalledAt!.isUtc, isTrue);
      expect(s.toJson()['packageInstalledAt'], '2026-12-09T11:30:00.000Z');
    });
    for (final bad in [
      '2026-12-09T11:30:00+00:00',
      '2026-12-09T11:30:00',
      '2026-02-30T00:00:00Z',
      'yesterday',
      '',
    ]) {
      test('when it is ${jsonEncode(bad)}, then it is refused', () {
        expectRefused(
          parseStatus(set: {'packageInstalledAt': bad}),
          'packageInstalledAt',
          ConfigProblemCode.invalidTimestamp,
        );
      });
    }
    test('when it is a number, then it is refused', () {
      expectRefused(
        parseStatus(set: {'packageInstalledAt': 1}),
        'packageInstalledAt',
        ConfigProblemCode.wrongType,
      );
    });
  });

  group('Given text that is not a status', () {
    for (final text in ['', '{', '[]', 'null', '"x"']) {
      test(
        'when it is ${jsonEncode(text)}, then it is refused without throwing',
        () {
          expect(ServicesStatus.parse(text).isValid, isFalse);
          expect(ServicesStatus.parse(text).problems, isNotEmpty);
        },
      );
    }
  });

  group('Given the size limit of 262144 bytes on the text parse is given', () {
    String padded(int bytes) {
      final base = jsonEncode(statusMap());
      return base + ' ' * (bytes - utf8.encode(base).length);
    }

    test(
      'when a status text is 262145 bytes, then parse refuses it as tooLarge alone',
      () {
        final text = padded(262145);
        expect(utf8.encode(text).length, 262145);
        final r = ServicesStatus.parse(text);
        expectRefused(r, '', ConfigProblemCode.tooLarge);
        expect(r.problems, hasLength(1));
      },
    );
    test(
      'when a status text is exactly 262144 bytes, then parse accepts it',
      () {
        final text = padded(262144);
        expect(utf8.encode(text).length, 262144);
        expectAccepted(ServicesStatus.parse(text));
      },
    );
    test(
      'when an invalid JSON text is over the limit, then parse refuses it as tooLarge',
      () {
        expectRefused(
          ServicesStatus.parse('{' * 262145),
          '',
          ConfigProblemCode.tooLarge,
        );
      },
    );
  });

  group('Given a status from an endpoint', () {
    ParseResult<ServicesStatus> parseTunnels(int count) => ServicesStatus.parse(
      jsonEncode(
        statusMap(
          setRunning: {
            'tunnels': [
              for (var i = 0; i < count; i++)
                {'name': 'tunnel_$i', 'state': 'off', 'restarts': 0},
            ],
          },
        ),
      ),
    );

    test('when it lists 65 tunnels, then parse refuses it with wrongCount', () {
      final r = parseTunnels(65);
      expectRefused(r, 'running.tunnels', ConfigProblemCode.wrongCount);
      expect(r.problems, hasLength(1));
    });
    test('when it lists 64 tunnels, then parse accepts it', () {
      expectAccepted(parseTunnels(64));
    });
    test('when a 65-tunnel status is checked, then check reports wrongCount', () {
      final status = ServicesStatus(
        at: DateTime.utc(2026, 12, 9),
        readsSchemas: const [1],
        packageVersion: '6.0.1',
        packageInstalledAt: null,
        configUnreadable: null,
        running: RunningConfig(
          version: 5,
          sshnpd: const ServiceStatus(state: ServiceState.running, restarts: 0),
          tunnels: [
            for (var i = 0; i < 65; i++)
              TunnelStatus(
                name: 'tunnel_$i',
                state: ServiceState.off,
                restarts: 0,
              ),
          ],
        ),
      );
      expect(status.check(), [
        isA<ConfigProblem>()
            .having((p) => p.path, 'path', 'running.tunnels')
            .having((p) => p.code, 'code', ConfigProblemCode.wrongCount),
      ]);
    });
    test(
      'when it lists 130000 non-objects, about 260000 bytes of text, as tunnels, then it reports one wrongCount problem',
      () {
        final tree = statusMap(
          setRunning: {'tunnels': List<Object?>.filled(130000, 0)},
        );
        final text = jsonEncode(tree);
        expect(text.length, greaterThan(256000));
        for (final r in [ServicesStatus.read(tree), ServicesStatus.parse(text)]) {
          expectRefused(r, 'running.tunnels', ConfigProblemCode.wrongCount);
          expect(r.problems, hasLength(1));
        }
      },
    );
    test(
      'when it lists 130000 non-objects, about 260000 bytes of text, as readsSchemas, then it reports one wrongCount problem',
      () {
        final tree = statusMap(
          set: {'readsSchemas': List<Object?>.filled(130000, 0)},
        );
        final text = jsonEncode(tree);
        expect(text.length, greaterThan(256000));
        expect(text.length, lessThan(maxRecordBytes));
        for (final r in [ServicesStatus.read(tree), ServicesStatus.parse(text)]) {
          expectRefused(r, 'readsSchemas', ConfigProblemCode.wrongCount);
          expect(r.problems, hasLength(1));
        }
      },
    );
  });

  group('Given a decoded JSON tree', () {
    test(
      'when ServicesStatus.read is given a valid tree, then it returns the same value parse does',
      () {
        final tree = statusMap();
        final text = jsonEncode(tree);

        expect(
          ServicesStatus.read(jsonDecode(text)).parsed.encode(),
          ServicesStatus.parse(text).parsed.encode(),
        );
        expect(
          ServicesStatus.read(tree).parsed.encode(),
          ServicesStatus.parse(text).parsed.encode(),
        );
      },
    );
    test(
      'when ServicesStatus.read is given a refused tree, then it reports the same problems parse does',
      () {
        final tree = statusMap(
          set: {'at': 'yesterday'},
          setRunning: {'version': 0},
        );
        final text = jsonEncode(tree);
        final parsed = ServicesStatus.parse(text);

        final read = ServicesStatus.read(jsonDecode(text));

        expect(parsed.problems.length, greaterThan(1));
        expect(read.problems, parsed.problems);
      },
    );
    test(
      'when read is given a tree whose JSON text would be over 262144 bytes, then it accepts it and parse refuses the text',
      () {
        final tree = statusMap(set: {'note': 'x' * maxRecordBytes});
        final text = jsonEncode(tree);
        expect(utf8.encode(text).length, greaterThan(maxRecordBytes));

        expectAccepted(ServicesStatus.read(jsonDecode(text)));
        expectRefused(ServicesStatus.parse(text), '', ConfigProblemCode.tooLarge);
      },
    );
    test(
      'when read is given a tree holding a value JSON cannot hold, then it refuses with wrongType and does not throw',
      () {
        expectRefused(
          ServicesStatus.read(statusMap(set: {'at': DateTime.utc(2026)})),
          'at',
          ConfigProblemCode.wrongType,
        );
        expectRefused(
          ServicesStatus.read(statusMap(set: {'readsSchemas': <Object?>{1}})),
          'readsSchemas',
          ConfigProblemCode.wrongType,
        );
        expectRefused(
          ServicesStatus.read(<int, Object?>{1: 2}),
          '',
          ConfigProblemCode.wrongType,
        );
      },
    );
  });
}
