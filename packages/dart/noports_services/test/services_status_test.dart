import 'dart:convert';

import 'package:noports_services/noports_services.dart';
import 'package:test/test.dart';

import 'support.dart';

ParseResult<ServicesStatus> parseStatus({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
}) => ServicesStatus.parse(jsonEncode(statusMap(set: set, remove: remove)));

void main() {
  group('Given a valid status', () {
    const wire =
        '{"schema":1,"at":"2026-12-09T12:00:00.000Z",'
        '"running":{"version":5,"from":"atserver"},"turnedDown":null,'
        '"sshnpd":{"state":"running","restarts":0,"lastExit":null},'
        '"tunnels":[{"name":"mqtt","state":"failing","restarts":12,'
        '"lastExit":{"how":"exited","status":1}}]}';

    test('when it is parsed, then every field is read', () {
      final s = ServicesStatus.parse(wire).parsed;
      expect(s.schema, 1);
      expect(s.at, DateTime.utc(2026, 12, 9, 12));
      expect(s.running!.version, 5);
      expect(s.running!.from, ConfigSource.atserver);
      expect(s.turnedDown, isNull);
      expect(s.sshnpd!.state, ServiceState.running);
      expect(s.sshnpd!.restarts, 0);
      expect(s.sshnpd!.lastExit, isNull);
      final t = s.tunnels.single;
      expect(t.name, 'mqtt');
      expect(t.state, ServiceState.failing);
      expect(t.restarts, 12);
      expect(t.lastExit!.how, ExitHow.exited);
      expect(t.lastExit!.status, 1);
    });

    test('when it is encoded, then it gives the same text', () {
      expect(ServicesStatus.parse(wire).parsed.encode(), wire);
    });

    test('when two are parsed from the same text, then they are equal', () {
      final a = ServicesStatus.parse(wire).parsed;
      final b = ServicesStatus.parse(wire).parsed;
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('when one field differs, then the values are not equal', () {
      final a = ServicesStatus.parse(wire).parsed;
      final b = ServicesStatus.parse(
        wire.replaceAll('"restarts":12', '"restarts":13'),
      ).parsed;
      expect(b, isNot(a));
    });

    test('when check is called, then there are no problems', () {
      expect(ServicesStatus.parse(wire).parsed.check(), isEmpty);
    });
  });

  group('Given an endpoint with no configuration yet', () {
    test('when running, sshnpd and tunnels are empty, then it is accepted', () {
      final r = parseStatus(
        set: {'running': null, 'sshnpd': null, 'tunnels': <Object?>[]},
      );
      expectAccepted(r);
      expect(r.parsed.running, isNull);
    });
    test(
      'when it was turned down with no readable version, then it is accepted',
      () {
        final r = parseStatus(
          set: {
            'running': null,
            'sshnpd': null,
            'tunnels': <Object?>[],
            'turnedDown': {'version': null, 'reason': 'not JSON'},
          },
        );
        expectAccepted(r);
        expect(r.parsed.turnedDown!.version, isNull);
      },
    );
    test('when sshnpd is set while running is null, then it is refused', () {
      expectRefused(
        parseStatus(set: {'running': null, 'tunnels': <Object?>[]}),
        'sshnpd',
        ConfigProblemCode.inconsistent,
      );
    });
    test(
      'when tunnels are listed while running is null, then it is refused',
      () {
        expectRefused(
          parseStatus(set: {'running': null, 'sshnpd': null}),
          'tunnels',
          ConfigProblemCode.inconsistent,
        );
      },
    );
  });

  group('Given unknown fields in a status', () {
    test('when they are at every depth, then they are ignored', () {
      final m = statusMap(set: {'extra': 1});
      (m['running']! as Map<String, Object?>)['extra'] = 1;
      (m['sshnpd']! as Map<String, Object?>)['extra'] = 1;
      final tunnel =
          (m['tunnels']! as List<Object?>).single as Map<String, Object?>;
      tunnel['extra'] = {
        'a': [1],
      };
      (tunnel['lastExit']! as Map<String, Object?>)['extra'] = 1;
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
    for (final key in ['at', 'running', 'turnedDown', 'sshnpd', 'tunnels']) {
      test('when $key is missing, then it is refused', () {
        expectRefused(
          parseStatus(remove: [key]),
          key,
          ConfigProblemCode.missingField,
        );
      });
    }
    test('when running.version is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'running': {'from': 'file'},
          },
        ),
        'running.version',
        ConfigProblemCode.missingField,
      );
    });
    test('when running.from is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'running': {'version': 5},
          },
        ),
        'running.from',
        ConfigProblemCode.missingField,
      );
    });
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
          set: {
            'sshnpd': {'restarts': 0, 'lastExit': null},
          },
        ),
        'sshnpd.state',
        ConfigProblemCode.missingField,
      );
    });
    test('when sshnpd.restarts is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'sshnpd': {'state': 'off', 'lastExit': null},
          },
        ),
        'sshnpd.restarts',
        ConfigProblemCode.missingField,
      );
    });
    test('when sshnpd.lastExit is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'sshnpd': {'state': 'off', 'restarts': 0},
          },
        ),
        'sshnpd.lastExit',
        ConfigProblemCode.missingField,
      );
    });
    test('when a tunnel has no name, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'tunnels': [
              {'state': 'off', 'restarts': 0, 'lastExit': null},
            ],
          },
        ),
        'tunnels[0].name',
        ConfigProblemCode.missingField,
      );
    });
    test('when lastExit.how is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'sshnpd': {
              'state': 'off',
              'restarts': 0,
              'lastExit': {'status': 1},
            },
          },
        ),
        'sshnpd.lastExit.how',
        ConfigProblemCode.missingField,
      );
    });
    test('when lastExit.status is missing, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'sshnpd': {
              'state': 'off',
              'restarts': 0,
              'lastExit': {'how': 'killed'},
            },
          },
        ),
        'sshnpd.lastExit.status',
        ConfigProblemCode.missingField,
      );
    });
  });

  group('Given wrong types and values in a status', () {
    Map<String, Object?> sshnpd(Object? state, Object? restarts) => {
      'state': state,
      'restarts': restarts,
      'lastExit': null,
    };

    test('when running is a string, then it is refused', () {
      expectRefused(
        parseStatus(set: {'running': 'x'}),
        'running',
        ConfigProblemCode.wrongType,
      );
    });
    test('when running.from is "network", then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'running': {'version': 5, 'from': 'network'},
          },
        ),
        'running.from',
        ConfigProblemCode.unknownValue,
      );
    });
    test('when running.from is "file", then it is accepted', () {
      expectAccepted(
        parseStatus(
          set: {
            'running': {'version': 5, 'from': 'file'},
          },
        ),
      );
    });
    for (final state in ['running', 'starting', 'failing', 'off']) {
      test('when sshnpd.state is "$state", then it is accepted', () {
        expectAccepted(parseStatus(set: {'sshnpd': sshnpd(state, 0)}));
      });
    }
    test('when sshnpd.state is "stopped", then it is refused', () {
      expectRefused(
        parseStatus(set: {'sshnpd': sshnpd('stopped', 0)}),
        'sshnpd.state',
        ConfigProblemCode.unknownValue,
      );
    });
    test('when a tunnel state is "Running", then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'tunnels': [
              {
                'name': 'mqtt',
                'state': 'Running',
                'restarts': 0,
                'lastExit': null,
              },
            ],
          },
        ),
        'tunnels[0].state',
        ConfigProblemCode.unknownValue,
      );
    });
    test('when restarts is negative, then it is refused', () {
      expectRefused(
        parseStatus(set: {'sshnpd': sshnpd('running', -1)}),
        'sshnpd.restarts',
        ConfigProblemCode.outOfRange,
      );
    });
    test('when restarts is a string, then it is refused', () {
      expectRefused(
        parseStatus(set: {'sshnpd': sshnpd('running', '1')}),
        'sshnpd.restarts',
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
        'sshnpd.restarts',
        ConfigProblemCode.notAnInteger,
      );
    });
    for (final how in ['exited', 'killed', 'dumped']) {
      test('when lastExit.how is "$how", then it is accepted', () {
        expectAccepted(
          parseStatus(
            set: {
              'sshnpd': {
                'state': 'failing',
                'restarts': 1,
                'lastExit': {'how': how, 'status': 9},
              },
            },
          ),
        );
      });
    }
    test('when lastExit.how is "crashed", then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'sshnpd': {
              'state': 'failing',
              'restarts': 1,
              'lastExit': {'how': 'crashed', 'status': 9},
            },
          },
        ),
        'sshnpd.lastExit.how',
        ConfigProblemCode.unknownValue,
      );
    });
    test('when lastExit.status is a string, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'sshnpd': {
              'state': 'failing',
              'restarts': 1,
              'lastExit': {'how': 'killed', 'status': '9'},
            },
          },
        ),
        'sshnpd.lastExit.status',
        ConfigProblemCode.wrongType,
      );
    });
    test('when a tunnel name has spaces, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'tunnels': [
              {'name': 'a b', 'state': 'off', 'restarts': 0, 'lastExit': null},
            ],
          },
        ),
        'tunnels[0].name',
        ConfigProblemCode.invalidName,
      );
    });
    test('when running.version is 0, then it is refused', () {
      expectRefused(
        parseStatus(
          set: {
            'running': {'version': 0, 'from': 'file'},
          },
        ),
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
      final s = ServicesStatus(at: DateTime.utc(2026, 12, 9, 12).toLocal());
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
        turnedDown: TurnedDown(reason: 'x' * 900),
      );
      expect(s.check(), isEmpty);
      expect(ServicesStatus.parse(s.encode()).parsed.encode(), s.encode());
    });
    test('when built with an empty reason, then check refuses it', () {
      final s = ServicesStatus(
        at: DateTime.utc(2026, 12, 9),
        turnedDown: TurnedDown(reason: ''),
      );
      expect(s.check(), [
        isA<ConfigProblem>()
            .having((p) => p.path, 'path', 'turnedDown.reason')
            .having((p) => p.code, 'code', ConfigProblemCode.wrongLength),
      ]);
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
    test('when it is over 16384 bytes, then it is refused as too large', () {
      final text = jsonEncode(statusMap()) + ' ' * 16384;
      expectRefused(ServicesStatus.parse(text), '', ConfigProblemCode.tooLarge);
    });
    test('when it is exactly 16384 bytes, then it is accepted', () {
      final base = jsonEncode(statusMap());
      expectAccepted(ServicesStatus.parse(base + ' ' * (16384 - base.length)));
    });
  });
}
