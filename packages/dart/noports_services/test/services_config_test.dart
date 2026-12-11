import 'dart:convert';

import 'package:noports_services/noports_services.dart';
import 'package:test/test.dart';

import 'support.dart';

ParseResult<ServicesConfig> parseTunnel({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
}) => ServicesConfig.parse(configWithTunnel(set: set, remove: remove));

ParseResult<ServicesConfig> parseRoot({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
}) => ServicesConfig.parse(jsonEncode(configMap(set: set, remove: remove)));

ServicesConfig longestConfig() {
  String atsign(int i) => '@${String.fromCharCode(0xD800 + i) * 55}';
  return ServicesConfig(
    schema: 1,
    version: maxVersion,
    sshnpd: false,
    tunnels: [
      for (var i = 0; i < maxTunnels; i++)
        TunnelConfig(
          name: 'tunnel_${i.toString().padLeft(2, '0')}'.padRight(36, 'x'),
          on: false,
          to: atsign(0),
          device: 'd' * 36,
          remoteHost: ['a' * 63, 'b' * 63, 'c' * 63, 'd' * 61].join('.'),
          remotePort: 65535,
          localPort: 10000 + i,
          relays: [for (var r = 0; r < maxRelays; r++) atsign(r)],
        ),
    ],
  );
}

void main() {
  group('Given a valid configuration', () {
    const wire =
        '{"schema":1,"version":5,"sshnpd":true,"tunnels":['
        '{"name":"mqtt","on":true,"to":"@hub","device":"hub",'
        '"remoteHost":"localhost","remotePort":1883,"localPort":11883,'
        '"relays":["@relay"]}]}';

    test('when it is parsed, then every field is read', () {
      final config = ServicesConfig.parse(wire).parsed;
      expect(config.schema, 1);
      expect(config.version, 5);
      expect(config.sshnpd, isTrue);
      final t = config.tunnels.single;
      expect(t.name, 'mqtt');
      expect(t.on, isTrue);
      expect(t.to, '@hub');
      expect(t.device, 'hub');
      expect(t.remoteHost, 'localhost');
      expect(t.remotePort, 1883);
      expect(t.localPort, 11883);
      expect(t.relays, ['@relay']);
    });

    test('when it is encoded, then keys come out in canonical order', () {
      final config = ServicesConfig.parse(wire).parsed;
      expect(config.encode(), wire);
      expect(jsonEncode(config.toJson()), wire);
    });

    test(
      'when keys arrive in another order, then it equals the same value',
      () {
        const shuffled =
            '{"tunnels":[{"relays":["@relay"],"localPort":11883,'
            '"remotePort":1883,"remoteHost":"localhost","device":"hub",'
            '"to":"@hub","on":true,"name":"mqtt"}],"sshnpd":true,'
            '"version":5,"schema":1}';
        final a = ServicesConfig.parse(wire).parsed;
        final b = ServicesConfig.parse(shuffled).parsed;
        expect(b, a);
        expect(b.hashCode, a.hashCode);
        expect(jsonEncode(b.toJson()), wire);
      },
    );

    test('when one field differs, then the values are not equal', () {
      final a = ServicesConfig.parse(wire).parsed;
      final b = ServicesConfig.parse(
        wire.replaceAll('"on":true', '"on":false'),
      ).parsed;
      final c = ServicesConfig.parse(
        wire.replaceAll('@relay', '@relay2'),
      ).parsed;
      expect(b, isNot(a));
      expect(c, isNot(a));
    });

    test('when check is called, then there are no problems', () {
      expect(ServicesConfig.parse(wire).parsed.check(), isEmpty);
    });

    test('when its tunnel list is changed, then the change is refused', () {
      final config = ServicesConfig.parse(wire).parsed;
      expect(() => config.tunnels.clear(), throwsUnsupportedError);
      expect(
        () => config.tunnels.single.relays.add('@x'),
        throwsUnsupportedError,
      );
    });

    test(
      'when it holds no tunnels and the daemon is off, then it is accepted',
      () {
        expectAccepted(
          ServicesConfig.parse(
            '{"schema":1,"version":1,"sshnpd":false,"tunnels":[]}',
          ),
        );
      },
    );
  });

  group('Given the schema field', () {
    test('when it is 1, then it is accepted', () {
      expectAccepted(parseRoot());
    });
    test('when it is 2, then only the schema is refused', () {
      final r = parseRoot(set: {'schema': 2, 'extra': 1});
      expectRefused(r, 'schema', ConfigProblemCode.unsupportedSchema);
      expect(r.problems, hasLength(1));
    });
    test('when it is 0, then it is refused', () {
      expectRefused(
        parseRoot(set: {'schema': 0}),
        'schema',
        ConfigProblemCode.unsupportedSchema,
      );
    });
    test('when it is missing, then it is refused', () {
      expectRefused(
        parseRoot(remove: ['schema']),
        'schema',
        ConfigProblemCode.missingField,
      );
    });
    test('when it is a string, then it is refused', () {
      expectRefused(
        parseRoot(set: {'schema': '1'}),
        'schema',
        ConfigProblemCode.wrongType,
      );
    });
    test('when it is 1.0, then it is refused as not an integer', () {
      expectRefused(
        ServicesConfig.parse(
          '{"schema":1.0,"version":5,"sshnpd":true,"tunnels":[]}',
        ),
        'schema',
        ConfigProblemCode.notAnInteger,
      );
    });
  });

  group('Given the version field', () {
    test('when it is 1 or 2147483647, then it is accepted', () {
      expectAccepted(parseRoot(set: {'version': 1}));
      expectAccepted(parseRoot(set: {'version': 2147483647}));
    });
    test('when it is 0, then it is refused', () {
      expectRefused(
        parseRoot(set: {'version': 0}),
        'version',
        ConfigProblemCode.outOfRange,
      );
    });
    test('when it is 2147483648, then it is refused', () {
      expectRefused(
        parseRoot(set: {'version': 2147483648}),
        'version',
        ConfigProblemCode.outOfRange,
      );
    });
    test('when it has a fraction, then it is refused as not an integer', () {
      expectRefused(
        ServicesConfig.parse(
          '{"schema":1,"version":5.5,"sshnpd":true,"tunnels":[]}',
        ),
        'version',
        ConfigProblemCode.notAnInteger,
      );
    });
    test(
      'when it is beyond any integer, then it is refused without throwing',
      () {
        expectRefused(
          ServicesConfig.parse(
            '{"schema":1,"version":99999999999999999999999,"sshnpd":true,"tunnels":[]}',
          ),
          'version',
          ConfigProblemCode.outOfRange,
        );
      },
    );
    for (final big in ['1e999', '-1e999', '99999999999999999999999']) {
      test('when it is $big, then it is refused as too large', () {
        final r = ServicesConfig.parse(
          '{"schema":1,"version":$big,"sshnpd":true,"tunnels":[]}',
        );
        expectRefused(r, 'version', ConfigProblemCode.outOfRange);
        expect(r.problems.single.message, contains('too large'));
      });
    }
    test('when it is 1e2, then it is refused as not an integer', () {
      expectRefused(
        ServicesConfig.parse(
          '{"schema":1,"version":1e2,"sshnpd":true,"tunnels":[]}',
        ),
        'version',
        ConfigProblemCode.notAnInteger,
      );
    });
    test('when it is missing, then it is refused', () {
      expectRefused(
        parseRoot(remove: ['version']),
        'version',
        ConfigProblemCode.missingField,
      );
    });
  });

  group('Given the sshnpd field', () {
    test('when it is false, then it is accepted', () {
      expectAccepted(parseRoot(set: {'sshnpd': false}));
    });
    test('when it is the string "true", then it is refused', () {
      expectRefused(
        parseRoot(set: {'sshnpd': 'true'}),
        'sshnpd',
        ConfigProblemCode.wrongType,
      );
    });
    test('when it is missing, then it is refused', () {
      expectRefused(
        parseRoot(remove: ['sshnpd']),
        'sshnpd',
        ConfigProblemCode.missingField,
      );
    });
  });

  group('Given the tunnels field', () {
    List<Object?> many(int n) => [
      for (var i = 0; i < n; i++)
        tunnelMap(set: {'name': 'tunnel_$i', 'localPort': 20000 + i}),
    ];

    test('when it holds 64 tunnels, then it is accepted', () {
      expectAccepted(
        ServicesConfig.parse(jsonEncode(configMap(tunnels: many(64)))),
      );
    });
    test('when it holds 65 tunnels, then it is refused', () {
      expectRefused(
        ServicesConfig.parse(jsonEncode(configMap(tunnels: many(65)))),
        'tunnels',
        ConfigProblemCode.wrongCount,
      );
    });
    test('when it is not a list, then it is refused', () {
      expectRefused(
        parseRoot(set: {'tunnels': {}}),
        'tunnels',
        ConfigProblemCode.wrongType,
      );
    });
    test('when an entry is not an object, then it is refused', () {
      expectRefused(
        ServicesConfig.parse(jsonEncode(configMap(tunnels: ['x']))),
        'tunnels[0]',
        ConfigProblemCode.wrongType,
      );
    });
    test('when it is missing, then it is refused', () {
      expectRefused(
        parseRoot(remove: ['tunnels']),
        'tunnels',
        ConfigProblemCode.missingField,
      );
    });
    test('when two tunnels share a name, then the second is refused', () {
      final json = jsonEncode(
        configMap(
          tunnels: [
            tunnelMap(),
            tunnelMap(set: {'localPort': 11884}),
          ],
        ),
      );
      expectRefused(
        ServicesConfig.parse(json),
        'tunnels[1].name',
        ConfigProblemCode.duplicateName,
      );
    });
    test(
      'when two tunnels share a local port 11883, then the second is refused',
      () {
        final json = jsonEncode(
          configMap(
            tunnels: [
              tunnelMap(),
              tunnelMap(set: {'name': 'other'}),
            ],
          ),
        );
        expectRefused(
          ServicesConfig.parse(json),
          'tunnels[1].localPort',
          ConfigProblemCode.duplicateLocalPort,
        );
      },
    );
    test('when two tunnels share a remote port, then both are accepted', () {
      final json = jsonEncode(
        configMap(
          tunnels: [
            tunnelMap(),
            tunnelMap(set: {'name': 'other', 'localPort': 11884}),
          ],
        ),
      );
      expectAccepted(ServicesConfig.parse(json));
    });
    test(
      'when a duplicate follows an invalid entry, then it is still found',
      () {
        final json = jsonEncode(
          configMap(
            tunnels: [
              tunnelMap(set: {'remotePort': 0}),
              tunnelMap(),
            ],
          ),
        );
        final r = ServicesConfig.parse(json);
        expectRefused(r, 'tunnels[0].remotePort', ConfigProblemCode.outOfRange);
        expectRefused(
          r,
          'tunnels[1].localPort',
          ConfigProblemCode.duplicateLocalPort,
        );
      },
    );
  });

  group('Given a tunnel name', () {
    for (final ok in ['mqtt', 'a_', '0x', '_a', 'a-b', 'a' * 36]) {
      test('when it is "$ok", then it is accepted', () {
        expectAccepted(parseTunnel(set: {'name': ok}));
      });
    }
    for (final bad in [
      'my tunnel',
      'a',
      'a' * 37,
      'MQTT',
      '-ab',
      'mqtt\n',
      'a b',
      '',
      'mqtt,x',
    ]) {
      test('when it is ${jsonEncode(bad)}, then it is refused', () {
        expectRefused(
          parseTunnel(set: {'name': bad}),
          'tunnels[0].name',
          ConfigProblemCode.invalidName,
        );
      });
    }
    test('when it is a number, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'name': 7}),
        'tunnels[0].name',
        ConfigProblemCode.wrongType,
      );
    });
  });

  group('Given the on field', () {
    test('when it is false, then it is accepted', () {
      expectAccepted(parseTunnel(set: {'on': false}));
    });
    test('when it is 1, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'on': 1}),
        'tunnels[0].on',
        ConfigProblemCode.wrongType,
      );
    });
  });

  group('Given the to field', () {
    test('when it is @hub, then it is accepted', () {
      expectAccepted(parseTunnel(set: {'to': '@hub'}));
    });
    test('when it is 55 characters after the @, then it is accepted', () {
      expectAccepted(parseTunnel(set: {'to': '@${'a' * 55}'}));
    });
    for (final bad in [
      'hub',
      '@Hub',
      '@h.ub',
      '@',
      '@hub@x',
      'x@hub',
      '@${'a' * 56}',
      '@hub --x',
      '@hub\n',
      '@hub;',
      '@hub,@x',
      '',
    ]) {
      test('when it is ${jsonEncode(bad)}, then it is refused', () {
        expectRefused(
          parseTunnel(set: {'to': bad}),
          'tunnels[0].to',
          ConfigProblemCode.invalidAtsign,
        );
      });
    }
  });

  group('Given the device field', () {
    test('when it is hub, then it is accepted', () {
      expectAccepted(parseTunnel(set: {'device': 'hub'}));
    });
    test('when it is "a name with spaces", then it is refused', () {
      expectRefused(
        parseTunnel(set: {'device': 'a name with spaces'}),
        'tunnels[0].device',
        ConfigProblemCode.invalidName,
      );
    });
    test('when it is 37 characters, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'device': 'a' * 37}),
        'tunnels[0].device',
        ConfigProblemCode.invalidName,
      );
    });
  });

  group('Given the remoteHost field', () {
    for (final ok in [
      'localhost',
      'example.com',
      'a-b.example.com',
      'a_b.example.com',
      'my_db',
      'db_1-x.internal',
      'Example.COM',
      '10.0.0.1',
      '::1',
      '2001:db8::1',
      '::ffff:1.2.3.4',
      '${'a' * 63}.${'b' * 63}.${'c' * 63}.${'d' * 61}',
    ]) {
      test('when it is "$ok", then it is accepted', () {
        expectAccepted(parseTunnel(set: {'remoteHost': ok}));
      });
    }
    for (final bad in [
      'localhost --srvd @x',
      '[::1]',
      'host:80',
      'fe80::1%eth0',
      '-a.com',
      'a-.com',
      'a..b',
      'a.com.',
      '',
      '256.1.1.1',
      '1.2.3',
      'a' * 64,
      '${'a' * 63}.${'b' * 63}.${'c' * 63}.${'d' * 62}',
      'localhost\n',
      '_a.com',
      'a_.com',
      'a._b.com',
      'a_b._c',
      'a b',
      'a;b',
      'a,b',
      '010.0.0.1',
      '::ffff:010.0.0.1',
      '${'0' * 250}1.0.0.1',
      '::ffff:${'0' * 250}1.2.3.4',
    ]) {
      test('when it is ${jsonEncode(bad)}, then it is refused', () {
        expectRefused(
          parseTunnel(set: {'remoteHost': bad}),
          'tunnels[0].remoteHost',
          ConfigProblemCode.invalidHost,
        );
      });
    }
    test('when it is missing, then it is refused', () {
      expectRefused(
        parseTunnel(remove: ['remoteHost']),
        'tunnels[0].remoteHost',
        ConfigProblemCode.missingField,
      );
    });
  });

  for (final field in ['remotePort', 'localPort']) {
    group('Given the $field field', () {
      final path = 'tunnels[0].$field';
      Map<String, Object?> with_(Object? v) =>
          field == 'localPort' ? {field: v} : {field: v, 'localPort': 11883};

      for (final ok in [1, 80, 1883, 65535]) {
        test('when it is $ok, then it is accepted', () {
          expectAccepted(parseTunnel(set: with_(ok)));
        });
      }
      for (final bad in [0, -1, 65536, 70000]) {
        test('when it is $bad, then it is refused', () {
          expectRefused(
            parseTunnel(set: with_(bad)),
            path,
            ConfigProblemCode.outOfRange,
          );
        });
      }
      test('when it is 80.5, then it is refused as not an integer', () {
        final json = configWithTunnel().replaceAll(
          RegExp('"$field":\\d+'),
          '"$field":80.5',
        );
        expect(json, contains('"$field":80.5'));
        expectRefused(
          ServicesConfig.parse(json),
          path,
          ConfigProblemCode.notAnInteger,
        );
      });
      test('when it is a string, then it is refused', () {
        expectRefused(
          parseTunnel(set: with_('80')),
          path,
          ConfigProblemCode.wrongType,
        );
      });
      test('when it is missing, then it is refused', () {
        expectRefused(
          parseTunnel(remove: [field]),
          path,
          ConfigProblemCode.missingField,
        );
      });
    });
  }

  group('Given the relays field', () {
    List<String> relays(int n) => [for (var i = 0; i < n; i++) '@relay$i'];

    test('when it holds 1 relay, then it is accepted', () {
      expectAccepted(
        parseTunnel(
          set: {
            'relays': ['@relay'],
          },
        ),
      );
    });
    test('when it holds 8 relays, then it is accepted', () {
      expectAccepted(parseTunnel(set: {'relays': relays(8)}));
    });
    test('when it is empty, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'relays': <String>[]}),
        'tunnels[0].relays',
        ConfigProblemCode.wrongCount,
      );
    });
    test('when it holds 9 relays, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'relays': relays(9)}),
        'tunnels[0].relays',
        ConfigProblemCode.wrongCount,
      );
    });
    test('when a relay is "relay1", then it is refused', () {
      expectRefused(
        parseTunnel(
          set: {
            'relays': ['relay1'],
          },
        ),
        'tunnels[0].relays[0]',
        ConfigProblemCode.invalidAtsign,
      );
    });
    test('when a relay is listed twice, then the second is refused', () {
      expectRefused(
        parseTunnel(
          set: {
            'relays': ['@relay', '@relay'],
          },
        ),
        'tunnels[0].relays[1]',
        ConfigProblemCode.duplicateRelay,
      );
    });
    test('when it is a string, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'relays': '@relay'}),
        'tunnels[0].relays',
        ConfigProblemCode.wrongType,
      );
    });
    test('when a relay is a number, then it is refused', () {
      expectRefused(
        parseTunnel(
          set: {
            'relays': [1],
          },
        ),
        'tunnels[0].relays[0]',
        ConfigProblemCode.wrongType,
      );
    });
    test('when it is missing, then it is refused', () {
      expectRefused(
        parseTunnel(remove: ['relays']),
        'tunnels[0].relays',
        ConfigProblemCode.missingField,
      );
    });
  });

  group('Given a field the schema does not define', () {
    test('when it is at the top level, then it is refused', () {
      expectRefused(
        parseRoot(set: {'extra': 1}),
        'extra',
        ConfigProblemCode.unknownField,
      );
    });
    test('when it is in a tunnel, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'extra': 1}),
        'tunnels[0].extra',
        ConfigProblemCode.unknownField,
      );
    });
    test(
      'when the old names host and port are used, then they are refused',
      () {
        final r = parseTunnel(
          set: {'host': 'localhost', 'port': 1883},
          remove: ['remoteHost', 'remotePort'],
        );
        expectRefused(r, 'tunnels[0].host', ConfigProblemCode.unknownField);
        expectRefused(r, 'tunnels[0].port', ConfigProblemCode.unknownField);
        expectRefused(
          r,
          'tunnels[0].remoteHost',
          ConfigProblemCode.missingField,
        );
        expectRefused(
          r,
          'tunnels[0].remotePort',
          ConfigProblemCode.missingField,
        );
      },
    );
    test('when its key is 200 characters, then it is shown as 64', () {
      final key = 'k' * 200;
      final r = parseRoot(set: {key: 1});
      final problem = r.problems.single;
      expect(problem.code, ConfigProblemCode.unknownField);
      expect(problem.path, 'k' * 64);
      expect(problem.message, startsWith('${'k' * 64} '));
    });
    test('when its key is 64 characters, then it is shown whole', () {
      final key = 'k' * 64;
      expectRefused(
        parseRoot(set: {key: 1}),
        key,
        ConfigProblemCode.unknownField,
      );
    });
    test('when its key holds an emoji at the cut, then no half is shown', () {
      final key = '${'k' * 63}😀😀';
      final problem = parseRoot(set: {key: 1}).problems.single;
      expect(problem.path, '"${'k' * 63}😀"');
    });
    test('when its key holds a line break, then it is shown JSON-escaped', () {
      final problem = parseRoot(set: {'a\nb': 1}).problems.single;
      expect(problem.path, r'"a\nb"');
      expect(problem.message, startsWith(r'"a\nb" '));
      expect(problem.path, isNot(contains('\n')));
    });
    test('when its key is empty, then it is shown as two quotes', () {
      final problem = parseRoot(set: {'': 1}).problems.single;
      expect(problem.path, '""');
      expect(problem.code, ConfigProblemCode.unknownField);
    });
    test('when its key holds a quote or an unpaired surrogate, then it is '
        'escaped', () {
      final problem = ServicesConfig.parse(
        r'{"schema":1,"version":5,"sshnpd":true,"tunnels":[],"a\"b\ud800":1}',
      ).problems.single;
      expect(problem.path, r'"a\"b\ud800"');
    });
    test('when a key differs only in case, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'LocalPort': 1}),
        'tunnels[0].LocalPort',
        ConfigProblemCode.unknownField,
      );
    });
  });

  group('Given a required field', () {
    for (final key in [
      'name',
      'on',
      'to',
      'device',
      'remoteHost',
      'remotePort',
      'localPort',
      'relays',
    ]) {
      test('when $key is missing from a tunnel, then it is refused', () {
        expectRefused(
          parseTunnel(remove: [key]),
          'tunnels[0].$key',
          ConfigProblemCode.missingField,
        );
      });
    }
    test('when a tunnel has null for a field, then it is refused', () {
      expectRefused(
        parseTunnel(set: {'name': null}),
        'tunnels[0].name',
        ConfigProblemCode.wrongType,
      );
    });
  });

  group('Given a configuration that is refused', () {
    int? versionOf(String text) => switch (ServicesConfig.parse(text)) {
      Refused(:final version) => version,
      Parsed() => fail('expected the text to be refused'),
    };

    test('when only an unknown field is wrong, then its version is given', () {
      expect(
        versionOf(
          '{"schema":1,"version":5,"sshnpd":true,"tunnels":[],"extra":1}',
        ),
        5,
      );
    });
    test('when the schema is 2, then its version is still given', () {
      expect(
        versionOf('{"schema":2,"version":6,"sshnpd":true,"tunnels":[]}'),
        6,
      );
    });
    test('when a tunnel is wrong, then its version is given', () {
      expect(
        versionOf(
          '{"schema":1,"version":7,"sshnpd":true,"tunnels":[{"name":"x"}]}',
        ),
        7,
      );
    });
    for (final text in [
      '{"schema":1,"version":0,"sshnpd":true,"tunnels":[],"extra":1}',
      '{"schema":1,"version":2147483648,"sshnpd":true,"tunnels":[],"extra":1}',
      '{"schema":1,"version":5.5,"sshnpd":true,"tunnels":[],"extra":1}',
      '{"schema":1,"version":"5","sshnpd":true,"tunnels":[],"extra":1}',
      '{"schema":1,"sshnpd":true,"tunnels":[],"extra":1}',
      '[5]',
      '{',
      '',
    ]) {
      test('when the text is $text, then no version is given', () {
        expect(versionOf(text), isNull);
      });
    }
    test('when the text is too large, then no version is given', () {
      expect(versionOf('{"version":5}${' ' * 262144}'), isNull);
    });
  });

  group('Given text that is not a configuration', () {
    final cases = {
      '': ConfigProblemCode.invalidJson,
      '{': ConfigProblemCode.invalidJson,
      'not json': ConfigProblemCode.invalidJson,
      '[]': ConfigProblemCode.wrongType,
      'null': ConfigProblemCode.wrongType,
      '"x"': ConfigProblemCode.wrongType,
      '7': ConfigProblemCode.wrongType,
    };
    cases.forEach((text, code) {
      test(
        'when it is ${jsonEncode(text)}, then it is refused without throwing',
        () {
          expectRefused(ServicesConfig.parse(text), '', code);
        },
      );
    });
    test('when it is deeply nested, then it is refused without throwing', () {
      final text = '[' * 8000 + ']' * 8000;
      expectRefused(
        ServicesConfig.parse(text),
        '',
        ConfigProblemCode.wrongType,
      );
    });
  });

  group('Given the size limit of 262144 bytes on the text parse is given', () {
    String padded(int bytes) {
      final base = jsonEncode(configMap());
      return base + ' ' * (bytes - utf8.encode(base).length);
    }

    test(
      'when a configuration text is 262145 bytes, then parse refuses it as tooLarge alone',
      () {
        final text = padded(262145);
        expect(utf8.encode(text).length, 262145);
        final r = ServicesConfig.parse(text);
        expectRefused(r, '', ConfigProblemCode.tooLarge);
        expect(r.problems, hasLength(1));
      },
    );
    test(
      'when a configuration text is exactly 262144 bytes, then parse accepts it',
      () {
        final text = padded(262144);
        expect(utf8.encode(text).length, 262144);
        expectAccepted(ServicesConfig.parse(text));
      },
    );
    test(
      'when an invalid JSON text is over the limit, then parse refuses it as tooLarge',
      () {
        expectRefused(
          ServicesConfig.parse('{' * 262145),
          '',
          ConfigProblemCode.tooLarge,
        );
      },
    );
    test('when a text has few characters but over 262144 bytes, then parse '
        'refuses it as tooLarge', () {
      final text = '{"x":"${'€' * 90000}"}';
      expect(text.length, lessThan(262144));
      expect(utf8.encode(text).length, greaterThan(262144));
      expectRefused(ServicesConfig.parse(text), '', ConfigProblemCode.tooLarge);
    });
  });

  group('Given a configuration whose every field is at its maximum', () {
    test(
      'when it has 64 tunnels whose every field encodes at its longest, then parse, read and check all accept it',
      () {
        final config = longestConfig();
        final text = config.encode();
        final bytes = utf8.encode(text).length;
        printOnFailure('encoded length: $bytes');
        expect(bytes, greaterThan(219000));
        expect(bytes, lessThanOrEqualTo(maxRecordBytes));

        expect(ServicesConfig.parse(text).parsed, config);
        expect(ServicesConfig.read(jsonDecode(text)).parsed, config);
        expect(config.check(), isEmpty);
      },
    );
  });

  group('Given a decoded JSON tree', () {
    test(
      'when ServicesConfig.read is given a valid tree, then it returns the same value parse does',
      () {
        final tree = configMap(
          tunnels: [tunnelMap(), tunnelMap(set: {'name': 'other', 'localPort': 2})],
        );
        final text = jsonEncode(tree);

        expect(ServicesConfig.read(jsonDecode(text)).parsed,
            ServicesConfig.parse(text).parsed);
        expect(ServicesConfig.read(tree).parsed,
            ServicesConfig.parse(text).parsed);
      },
    );
    test(
      'when ServicesConfig.read is given a refused tree, then it reports the same problems and version parse does',
      () {
        final tree = configMap(
          set: {'version': 7, 'extra': 1},
          tunnels: [
            tunnelMap(set: {'remotePort': 0}),
            tunnelMap(set: {'localPort': 11883}),
          ],
        );
        final text = jsonEncode(tree);
        final parsed = ServicesConfig.parse(text);

        final read = ServicesConfig.read(jsonDecode(text));

        expect(parsed.isValid, isFalse);
        expect(parsed.problems.length, greaterThan(2));
        expect(read.problems, parsed.problems);
        expect(parsed.refusedVersion, 7);
        expect(read.refusedVersion, 7);
      },
    );
    test(
      'when read is given a tree holding a value JSON cannot hold, then it refuses with wrongType and does not throw',
      () {
        expectRefused(
          ServicesConfig.read(configMap(set: {'version': DateTime.utc(2026)})),
          'version',
          ConfigProblemCode.wrongType,
        );
        expectRefused(
          ServicesConfig.read(configMap(set: {'tunnels': <Object?>{1}})),
          'tunnels',
          ConfigProblemCode.wrongType,
        );
        expectRefused(
          ServicesConfig.read(
            configMap(tunnels: [tunnelMap(set: {'relays': DateTime.utc(2026)})]),
          ),
          'tunnels[0].relays',
          ConfigProblemCode.wrongType,
        );
        expectRefused(
          ServicesConfig.read(<int, Object?>{1: 2}),
          '',
          ConfigProblemCode.wrongType,
        );
      },
    );

    test(
      'when read is given a refused tree whose compact JSON text is over 262144 bytes, then it reports wrongCount and parse refuses the text as tooLarge',
      () {
        final tree = configMap(tunnels: List<Object?>.filled(140000, 0));
        final text = jsonEncode(tree);
        expect(utf8.encode(text).length, greaterThan(maxRecordBytes));

        final r = ServicesConfig.read(tree);
        expectRefused(r, 'tunnels', ConfigProblemCode.wrongCount);
        expect(r.problems, hasLength(1));
        expectRefused(ServicesConfig.parse(text), '', ConfigProblemCode.tooLarge);
      },
    );
    test('when read is given NaN as the version, then it refuses it as outOfRange', () {
      final r = ServicesConfig.read(configMap(set: {'version': double.nan}));
      expectRefused(r, 'version', ConfigProblemCode.outOfRange);
      expect(r.problems.single.message, 'version must be an integer');
    });
    test(
      'when read is given 130000 non-objects, about 260000 bytes of text, as tunnels, then it reports one wrongCount problem',
      () {
        final tree = configMap(tunnels: List<Object?>.filled(130000, 0));
        final text = jsonEncode(tree);
        expect(text.length, greaterThan(256000));
        for (final r in [ServicesConfig.read(tree), ServicesConfig.parse(text)]) {
          expectRefused(r, 'tunnels', ConfigProblemCode.wrongCount);
          expect(r.problems, hasLength(1));
        }
      },
    );
    test(
      'when read is given 130000 non-objects, about 260000 bytes of text, as relays, then it reports one wrongCount problem',
      () {
        final tree = configMap(
          tunnels: [tunnelMap(set: {'relays': List<Object?>.filled(130000, 0)})],
        );
        final text = jsonEncode(tree);
        expect(text.length, greaterThan(256000));
        expect(text.length, lessThan(maxRecordBytes));
        for (final r in [ServicesConfig.read(tree), ServicesConfig.parse(text)]) {
          expectRefused(r, 'tunnels[0].relays', ConfigProblemCode.wrongCount);
          expect(r.problems, hasLength(1));
        }
      },
    );
  });

  group('Given a configuration built in memory', () {
    ServicesConfig build({int schema = 1, List<TunnelConfig>? tunnels}) =>
        ServicesConfig(
          schema: schema,
          version: 5,
          sshnpd: true,
          tunnels: tunnels ?? [tunnel()],
        );

    test('when it is valid, then check finds no problems', () {
      expect(build().check(), isEmpty);
    });

    final bad =
        <String, ({TunnelConfig t, String path, ConfigProblemCode code})>{
          'remotePort 70000': (
            t: tunnel(remotePort: 70000),
            path: 'tunnels[0].remotePort',
            code: ConfigProblemCode.outOfRange,
          ),
          'localPort 70000': (
            t: tunnel(localPort: 70000),
            path: 'tunnels[0].localPort',
            code: ConfigProblemCode.outOfRange,
          ),
          'name with shell text': (
            t: tunnel(name: 'my tunnel'),
            path: 'tunnels[0].name',
            code: ConfigProblemCode.invalidName,
          ),
          'to without @': (
            t: tunnel(to: 'hub'),
            path: 'tunnels[0].to',
            code: ConfigProblemCode.invalidAtsign,
          ),
          'device with spaces': (
            t: tunnel(device: 'a name with spaces'),
            path: 'tunnels[0].device',
            code: ConfigProblemCode.invalidName,
          ),
          'remoteHost with options': (
            t: tunnel(remoteHost: 'localhost --srvd @x'),
            path: 'tunnels[0].remoteHost',
            code: ConfigProblemCode.invalidHost,
          ),
          'relay without @': (
            t: tunnel(relays: ['relay1']),
            path: 'tunnels[0].relays[0]',
            code: ConfigProblemCode.invalidAtsign,
          ),
          'no relays': (
            t: tunnel(relays: []),
            path: 'tunnels[0].relays',
            code: ConfigProblemCode.wrongCount,
          ),
        };
    bad.forEach((label, c) {
      test('when it has $label, then check and parse give the same answer', () {
        final config = build(tunnels: [c.t]);
        final problems = config.check();
        expect(
          problems,
          contains(
            isA<ConfigProblem>()
                .having((p) => p.path, 'path', c.path)
                .having((p) => p.code, 'code', c.code),
          ),
        );
        expect(
          ServicesConfig.parse(jsonEncode(config.toJson())).problems,
          problems,
        );
      });
    });

    test('when two tunnels share a local port, then check and parse agree', () {
      final config = build(
        tunnels: [
          tunnel(),
          tunnel(name: 'other'),
        ],
      );
      expect(config.check(), [
        isA<ConfigProblem>()
            .having((p) => p.path, 'path', 'tunnels[1].localPort')
            .having(
              (p) => p.code,
              'code',
              ConfigProblemCode.duplicateLocalPort,
            ),
      ]);
      expect(
        ServicesConfig.parse(jsonEncode(config.toJson())).problems,
        config.check(),
      );
    });

    test('when its schema is 2, then check refuses it', () {
      expect(build(schema: 2).check(), [
        isA<ConfigProblem>()
            .having((p) => p.path, 'path', 'schema')
            .having((p) => p.code, 'code', ConfigProblemCode.unsupportedSchema),
      ]);
    });
  });

  group('Given two tunnels', () {
    final base = tunnel();
    final differing = <String, TunnelConfig>{
      'name': tunnel(name: 'other'),
      'on': tunnel(on: false),
      'to': tunnel(to: '@other'),
      'device': tunnel(device: 'other'),
      'remoteHost': tunnel(remoteHost: 'example.com'),
      'remotePort': tunnel(remotePort: 1884),
      'localPort': tunnel(localPort: 11884),
      'relays': tunnel(relays: ['@relay', '@relay2']),
    };
    test('when nothing differs, then they are equal', () {
      expect(tunnel(), base);
      expect(tunnel().hashCode, base.hashCode);
    });
    differing.forEach((field, other) {
      test('when only $field differs, then they are not equal', () {
        expect(other, isNot(base));
        expect(base, isNot(other));
      });
    });
  });

  group('Given a schema of the wrong type and other problems', () {
    test('when a sibling is also wrong, then both are reported', () {
      final r = ServicesConfig.parse(
        '{"schema":"1","version":0,"sshnpd":true,"tunnels":[]}',
      );
      expectRefused(r, 'schema', ConfigProblemCode.wrongType);
      expectRefused(r, 'version', ConfigProblemCode.outOfRange);
    });
  });

  group('Given a schema that is a string', () {
    test('when the rest is valid, then exactly one problem is reported', () {
      final r = ServicesConfig.parse(
        '{"schema":"1","version":5,"sshnpd":true,"tunnels":[]}',
      );
      expect(r.problems.map((p) => p.code), [ConfigProblemCode.wrongType]);
      expect(r.problems.single.path, 'schema');
    });
  });

  group('Given a problem', () {
    test('when it is printed, then it names the field and what to change', () {
      final p = parseTunnel(set: {'remotePort': 70000}).problems.single;
      expect(p.toString(), startsWith('tunnels[0].remotePort: '));
      expect(p.message, contains('1 to 65535'));
    });
    ConfigProblem built(ConfigProblemCode code, String path, String message) =>
        ConfigProblem(code, [path].join(), [message].join());

    test(
      'when two problems built at run time match in every field, then they are '
      'equal',
      () {
        final a = built(ConfigProblemCode.outOfRange, 'p', 'm');
        final b = built(ConfigProblemCode.outOfRange, 'p', 'm');
        expect(identical(a, b), isFalse);
        expect(a, b);
        expect(a.hashCode, b.hashCode);
      },
    );
    test('when one field differs, then the problems are not equal', () {
      final base = built(ConfigProblemCode.outOfRange, 'p', 'm');
      expect(built(ConfigProblemCode.wrongType, 'p', 'm'), isNot(base));
      expect(built(ConfigProblemCode.outOfRange, 'q', 'm'), isNot(base));
      expect(built(ConfigProblemCode.outOfRange, 'p', 'n'), isNot(base));
    });
  });
}

TunnelConfig tunnel({
  String name = 'mqtt',
  bool on = true,
  String to = '@hub',
  String device = 'hub',
  String remoteHost = 'localhost',
  int remotePort = 1883,
  int localPort = 11883,
  List<String> relays = const ['@relay'],
}) => TunnelConfig(
  name: name,
  on: on,
  to: to,
  device: device,
  remoteHost: remoteHost,
  remotePort: remotePort,
  localPort: localPort,
  relays: relays,
);
