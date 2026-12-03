import 'dart:convert';
import 'dart:io';

import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/relay_tests/isolation.dart';
import 'package:npe2e/relay_tests/pq_keys.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';
import 'package:npe2e/relay_tests/relay_session_checks.dart';
import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_tests.dart' show branchRelayMatrixCases;
import 'package:npe2e/relay_tests/relay_tests_test_result.dart';
import 'package:npe2e/relay_tests/tests/port_443_to_normal_test.dart';
import 'package:npe2e/test_result.dart';
import 'package:test/test.dart';

/// Every scenario title in [feature], each outline expanded once per row of
/// its examples.
Set<String> scenarioTitles(String feature) {
  final List<String> lines = LineSplitter.split(feature).toList();
  final Set<String> titles = {};
  for (int i = 0; i < lines.length; i++) {
    final RegExpMatch? m = RegExp(
      r'^\s*Scenario( Outline)?: (.*)$',
    ).firstMatch(lines[i]);
    if (m == null) continue;
    final String title = m.group(2)!;
    if (m.group(1) == null) {
      titles.add(title);
      continue;
    }
    int j = i + 1;
    while (!lines[j].trim().startsWith('Examples:')) {
      j++;
    }
    List<String> cells(String row) =>
        row.trim().split('|').map((c) => c.trim()).toList()
          ..removeAt(0)
          ..removeLast();
    final List<String> header = cells(lines[j + 1]);
    for (
      int k = j + 2;
      k < lines.length && lines[k].trim().startsWith('|');
      k++
    ) {
      String expanded = title;
      final List<String> row = cells(lines[k]);
      for (int c = 0; c < header.length; c++) {
        expanded = expanded.replaceAll('<${header[c]}>', row[c]);
      }
      titles.add(expanded);
    }
  }
  return titles;
}

const String sessionId = '0b9f4c52-3a5e-4d61-9c7e-2f1d8a6b4e30';

void main() {
  group('scenario titles', () {
    final Set<String> titles = scenarioTitles(
      File('../../features/srvd/production_relay.feature').readAsStringSync(),
    );

    test('the feature file is read', () {
      expect(titles, contains(productionRelayControlTitle));
      expect(titles.length, greaterThanOrEqualTo(15));
    });

    test(
      'every title the pack gives a test is a scenario\'s, word for word',
      () {
        final List<String> packTitles = [
          for (final RelayMode mode in RelayMode.values) ...[
            productionRelayDartTitle(mode),
            branchRelayEarlierTitle(mode),
          ],
          productionRelayCTitle(RelayMode.defaultNormal),
          productionRelayCTitle(RelayMode.escrNormal),
          productionRelaySshnpTitle,
          productionRelayReleasedDaemonTitle,
          productionRelayReleasedClientTitle,
          productionRelayControlTitle,
          branchRelayMixedTitle('branch', 'earlier'),
          branchRelayMixedTitle('earlier', 'branch'),
          branchRelayMixedTitle('branch', 'branch'),
          branchRelayRefuses443Title,
          for (final String relay in ['production', 'branch'])
            for (final RelayMode mode in [
              RelayMode.escrNormal,
              RelayMode.escr443,
            ])
              pqActiveTitle(relay, mode),
          productionRelayIsolationTitle,
        ];
        for (final String title in packTitles) {
          expect(titles, contains(title), reason: title);
        }
      },
    );

    test('a branch relay matrix cell takes scenario 7, 8 or 9\'s title', () {
      String? title(bool c, bool d, bool r, RelayMode? mode) =>
          branchRelayMatrixTitle(
            clientIsBranch: c,
            daemonIsBranch: d,
            relayIsBranch: r,
            mode: mode,
          );

      expect(
        title(false, false, true, RelayMode.escr443),
        branchRelayEarlierTitle(RelayMode.escr443),
      );
      expect(
        title(true, false, true, RelayMode.defaultNormal),
        branchRelayMixedTitle('branch', 'earlier'),
      );
      expect(title(true, true, true, null), branchRelayRefuses443Title);
      expect(title(false, true, true, null), isNull);
      expect(title(true, true, false, RelayMode.defaultNormal), isNull);
    });
  });

  group(productionRelayControlTitle, () {
    test('the job\'s report names the client, daemon and relay build of '
        'every result', () {
      final NoPortsVersion released = NoPortsVersion(
        language: Language.dart,
        version: 'v5.18.2',
      );
      final RelayTestResult result = RelayTestResult(
        testName: productionRelayControlTitle,
        clientBuild: buildName(released, released),
        daemonBuild: buildName(
          NoPortsVersion(language: Language.c, version: 'current'),
          released,
        ),
        relayBuild: 'production atsigncompany/srvd@sha256:fc43',
        caseName: 'normal_to_normal',
        clientMode: 'payload',
        relayMode: 'normal',
        expectedSuccess: true,
        status: TestStatus.failed,
        exitCode: 1,
      );

      expect(result.extra, contains('client: released d:v5.18.2'));
      expect(result.extra, contains('daemon: branch c:current'));
      expect(
        result.extra,
        contains('relay: production atsigncompany/srvd@sha256:fc43'),
      );
      expect(
        buildName(
          NoPortsVersion(language: Language.dart, version: 'v5.13.0'),
          released,
        ),
        'earlier d:v5.13.0',
      );
    });
  });

  group('the relay\'s log of a session', () {
    const String relayLog =
        'INFO|srvd |New session request $sessionId for @alice to @bob\n'
        'INFO|RelayAuthVerifierAuto ($sessionId sideA) |Auto-detected ESCR; '
        'verification success\n'
        'INFO|RelayAuthVerifierESCR ($sessionId sideB) |Verification success\n';

    test('the client\'s log names the session it connected', () {
      expect(
        connectedSessionId(
          'INFO|SshnpdChannel |Session $sessionId connected successfully',
        ),
        sessionId,
      );
      expect(connectedSessionId('Session $sessionId timed out'), isNull);
    });

    test('a port request is the relay\'s, for that session', () {
      expect(relayRecordsPortRequest(relayLog, sessionId), isTrue);
      expect(
        relayRecordsPortRequest(
          'New session request params: {sessionId: $sessionId, atSignA: @alice}',
          sessionId,
        ),
        isTrue,
      );
      expect(
        relayRecordsPortRequest(
          relayLog,
          'aaaaaaaa-3a5e-4d61-9c7e-2f1d8a6b4e30',
        ),
        isFalse,
      );
    });

    test('ESCR is verified for each side on two ports, and on port 443', () {
      expect(
        escrVerifiedSides(
          relayLog,
          sessionId: sessionId,
          atSignA: '@alice',
          atSignB: '@bob',
        ),
        {'A', 'B'},
      );
      expect(
        escrVerifiedSides(
          'RelayAuthVerifierAuto ($sessionId sideA) |Auto-detected LEGACY; '
          'verification success\n'
          'RelayAuthVerifierESCR ($sessionId sideB) |Verification success\n',
          sessionId: sessionId,
          atSignA: '@alice',
          atSignB: '@bob',
        ),
        {'B'},
      );
      expect(
        escrVerifiedSides(
          'Authenticated socket connection verified for @bob in session '
          '$sessionId\n',
          sessionId: sessionId,
          atSignA: '@alice',
          atSignB: '@bob',
        ),
        {'B'},
      );
      expect(
        escrVerifiedSides(
          'Authenticated socket connection verified for @carol in session '
          '$sessionId\n'
          'Authenticated socket connection verified for @Alice in session '
          '$sessionId\n',
          sessionId: sessionId,
          atSignA: '@alice',
          atSignB: '@bob',
        ),
        {'A'},
      );
    });
  });

  group(branchRelayRefuses443Title, () {
    test('each refusal runs alone, after the sessions that may share its '
        'relay', () {
      final NoPortsVersion branch = NoPortsVersion(
        language: Language.dart,
        version: 'current',
      );
      final DockerInstance instance = DockerInstance(
        dockerImage: DockerImage.current(language: Language.dart),
        testRunId: 'r1',
      );
      final RelayInstanceCase relay = RelayInstanceCase(
        relayVersion: branch,
        relayAtsign: '@relay',
        relayOnly443: false,
        relayInstance: instance,
        relayAlias: 'relay_r1',
        metadata: 'self_normal',
        build: 'branch d:current',
      );
      final RelayDaemonTarget daemon = RelayDaemonTarget(
        daemonVersion: branch,
        deviceName: 'd',
        daemonInstance: instance,
        daemonAtsign: '@bob',
        clientAtsign: '@alice',
      );
      RelayCell cell(NptRelayCase relayCase) => RelayCell(
        title: relayCase.testName,
        clientVersion: branch,
        daemonTarget: daemon,
        relay: relay,
        relayCase: relayCase,
      );
      final List<RelayCell> cells = [
        for (final NptRelayCase relayCase in branchRelayMatrixCases)
          cell(relayCase),
        cell(port443ToNormalRelayCase),
      ];

      final schedule = scheduleRelayCells(cells);

      expect(schedule.alone.map((c) => c.relayCase), [
        port443ToNormalRelayCase,
        port443ToNormalRelayCase,
      ]);
      expect(
        schedule.together.map((c) => c.relayCase.expectSuccess),
        everyElement(isTrue),
      );
      expect(schedule.together.length + schedule.alone.length, cells.length);
    });

    String stdout(String output, int code) =>
        '$nptOutputBegins\n$output\n$nptOutputEnds\n$nptExitCodePrefix$code\n';
    const String refused = 'SEVERE|srvd |$relayRefuses443\n';

    test('npt exits non-zero on its own, with no port, and the relay says '
        'why', () {
      expect(
        refusalFailure(
          containerExitCode: 1,
          clientStdout: stdout('', 1),
          relayLog: refused,
        ),
        isNull,
      );
    });

    test('npt reaching its time limit is not a refusal', () {
      expect(
        refusalFailure(
          containerExitCode: 124,
          clientStdout: '',
          relayLog: refused,
        ),
        'npt did not exit before its time limit',
      );
    });

    test('a local port printed is not a refusal', () {
      expect(
        refusalFailure(
          containerExitCode: 0,
          clientStdout: stdout('51234', 0),
          relayLog: refused,
        ),
        'npt exited 0',
      );
      expect(
        refusalFailure(
          containerExitCode: 1,
          clientStdout: stdout('51234', 1),
          relayLog: refused,
        ),
        'npt printed a local port',
      );
    });

    test('a failure the relay does not explain is not a refusal', () {
      expect(
        refusalFailure(
          containerExitCode: 1,
          clientStdout: stdout('', 1),
          relayLog: 'INFO|srvd |monitor started\n',
        ),
        'the relay\'s log does not say "$relayRefuses443"',
      );
    });
  });

  group(productionRelayIsolationTitle, () {
    const String root = 'vip.ve.atsign.zone:12000';
    const Set<String> run = {'@alice', '@bob', '@relayp'};
    const List<String> relay = [
      '-a',
      '@relayp',
      '-k',
      '/atsign/.atsign/keys/@relayp.npe2e_relay.r1234567.atKeys',
      '--root-domain',
      root,
      '--ip',
      'relay_x',
      '-v',
    ];

    test('the production relay is given the run\'s atDirectory, relay atSign '
        'and keys', () {
      expect(
        isolationViolations(relay, rootDomain: root, runAtsigns: run),
        isEmpty,
      );
      expect(
        productionRelayViolations(
          relay,
          rootDomain: root,
          relayAtsign: '@relayp',
          keyfileName: '@relayp.npe2e_relay.r1234567.atKeys',
        ),
        isEmpty,
      );
      expect(
        productionRelayViolations(
          relay.sublist(0, 4),
          rootDomain: root,
          relayAtsign: '@relayp',
          keyfileName: '@relayp.npe2e_relay.r1234567.atKeys',
        ),
        ['it is not given --root-domain $root (given none)'],
      );
      expect(
        productionRelayViolations(
          ['-a', '@alice', ...relay.sublist(2)],
          rootDomain: root,
          relayAtsign: '@relayp',
          keyfileName: '@relayp.npe2e_relay.r1234567.atKeys',
        ),
        ['it is not given -a @relayp (given @alice)'],
      );
      expect(
        productionRelayViolations(
          [
            ...relay.sublist(0, 3),
            '/atsign/.atsign/keys/@alice.npe2e_relay.r1234567.atKeys',
            ...relay.sublist(4),
          ],
          rootDomain: root,
          relayAtsign: '@relayp',
          keyfileName: '@relayp.npe2e_relay.r1234567.atKeys',
        ),
        [
          'it is not given -k with the keyfile '
              '@relayp.npe2e_relay.r1234567.atKeys enrolled for this run '
              '(given /atsign/.atsign/keys/@alice.npe2e_relay.r1234567.atKeys)',
        ],
      );
    });

    test('a NoPorts program given no atDirectory is refused', () {
      List<String> violations(String script) => isolationViolations(
        ['/bin/bash', '-c', script],
        rootDomain: root,
        runAtsigns: run,
      );

      expect(
        violations(
          'sudo service ssh start && /usr/local/bin/sshnpd -a @bob -m @alice',
        ),
        ['it runs sshnpd with no --root-domain'],
      );
      expect(
        violations(
          "PORT=\$('/usr/local/bin/npt' -f '@alice' --root-domain '$root')\n"
          "'/usr/local/bin/sshnp' -f '@alice' -t @bob",
        ),
        ['it runs sshnp with no --root-domain'],
      );
      expect(
        violations("'/usr/local/bin/npt' -f @alice --root-domain=$root"),
        isEmpty,
      );
      expect(
        violations("'/usr/local/bin/npt' -f @alice --root-domain=example.org"),
        ['it is given the atDirectory example.org, not $root'],
      );
      expect(
        isolationViolations(
          ['-a', '@relayp', '-v'],
          rootDomain: root,
          runAtsigns: run,
        ),
        ['it runs its entrypoint with no --root-domain'],
      );
    });

    test('no container is given the production atDirectory or another '
        'atSign', () {
      expect(
        isolationViolations(
          [
            '/bin/bash',
            '-c',
            "npt -f '@alice' -t @bob --root-domain root.atsign.org",
          ],
          rootDomain: root,
          runAtsigns: run,
        ),
        [
          'it is given root.atsign.org',
          'it is given the atDirectory root.atsign.org, not $root',
        ],
      );
      expect(
        isolationViolations(
          [
            '/bin/bash',
            '-c',
            "npt -f '@alice' -t @bob -r '@relay_prod' --root-domain $root",
          ],
          rootDomain: root,
          runAtsigns: run,
        ),
        ['it is given @relay_prod, which is not one of the run\'s atSigns'],
      );
      expect(
        isolationViolations(
          [
            '/bin/bash',
            '-c',
            "'/usr/local/bin/npt' -f @alice --root-domain '$root'\n"
                'ssh atsign@localhost echo TEST PASSED',
          ],
          rootDomain: root,
          runAtsigns: run,
        ),
        isEmpty,
      );
      expect(isProductionAtDirectory('Root.AtSign.org:64'), isTrue);
    });
  });

  group('pqActive keys', () {
    final String publicKey = base64.encode(List.filled(1952, 7));
    Map<String, Object?> keyfile({String status = 'active'}) => {
      'enrollmentId': 'e1',
      'enrollments': [
        {
          'enrollmentId': 'e1',
          'keys': [
            {
              'keyId': 'sign:mldsa65:1',
              'material': [
                {
                  'role': 'privateSigning',
                  'algorithm': 'mldsa65',
                  'status': status,
                  'bytes': 'cHJpdmF0ZQ==',
                },
                {
                  'role': 'publicVerification',
                  'algorithm': 'mldsa65',
                  'status': status,
                  'bytes': publicKey,
                },
              ],
            },
          ],
        },
      ],
    };

    test('a keyfile holds its own enrollment\'s active ML-DSA-65 key', () {
      expect(mldsa65SigningKey(keyfile()), publicKey);
      expect(mldsa65SigningKey(keyfile(status: 'retired')), isNull);
      expect(mldsa65SigningKey({...keyfile(), 'enrollmentId': 'e2'}), isNull);
    });

    test('the published record offers that key', () {
      String record(String pub, {String alg = 'mldsa65'}) => jsonEncode({
        'v': 1,
        'keys': [
          {'kid': 'sign:mldsa65:1', 'use': 'sign', 'alg': alg, 'pub': pub},
        ],
      });
      expect(apskOffersMldsa65(record(publicKey), publicKey), isTrue);
      expect(
        apskOffersMldsa65(record(publicKey, alg: 'rsa2048'), publicKey),
        isFalse,
      );
      expect(
        apskOffersMldsa65(
          record(base64.encode(List.filled(1952, 8))),
          publicKey,
        ),
        isFalse,
      );
      expect(apskOffersMldsa65('not json', publicKey), isFalse);
      expect(apskOffersMldsa65(record('***'), publicKey), isFalse);
    });
  });

  group('which relay cells run, and how often', () {
    final NoPortsVersion branch = NoPortsVersion(
      language: Language.dart,
      version: 'current',
    );
    DockerInstance instance(String name) => DockerInstance(
      dockerImage: DockerImage.current(language: Language.dart),
      testRunId: 'r1',
      containerName: name,
    );
    final RelayInstanceCase relay = RelayInstanceCase(
      relayVersion: branch,
      relayAtsign: '@relay',
      relayOnly443: false,
      relayInstance: instance('relay'),
      relayAlias: 'relay_r1',
      metadata: 'self_normal',
      build: 'branch d:current',
    );
    RelayDaemonTarget daemon(String name) => RelayDaemonTarget(
      daemonVersion: branch,
      deviceName: name,
      daemonInstance: instance(name),
      daemonAtsign: '@bob',
      clientAtsign: '@alice',
    );
    RelayCell cell(RelayDaemonTarget target, {String? blockedBy}) => RelayCell(
      title: target.deviceName,
      clientVersion: branch,
      daemonTarget: target,
      relay: relay,
      relayCase: branchRelayMatrixCases.first,
      blockedBy: blockedBy,
    );

    test('a failed sshnp -s setup blocks only its daemon\'s cells', () {
      final List<RelayCell> cells = [
        cell(daemon('released')),
        cell(daemon('branch')),
        cell(daemon('released'), blockedBy: 'pq keys'),
        cell(daemon('pq')),
      ];

      final List<RelayCell> blocked = blockCellsOfFailedSetups(cells, {
        'released': 'its setup failed',
      });

      expect(blocked.map((c) => c.blockedBy), [
        'its setup failed',
        null,
        'pq keys',
        null,
      ]);
      expect(blocked.map((c) => c.title), cells.map((c) => c.title));
    });

    test('a cell through the production relay gets no outer retry', () {
      RelayCell through(NoPortsVersion relayVersion) => RelayCell(
        title: 't',
        clientVersion: branch,
        daemonTarget: daemon('d'),
        relay: RelayInstanceCase(
          relayVersion: relayVersion,
          relayAtsign: '@relay',
          relayOnly443: false,
          relayInstance: instance('relay'),
          relayAlias: 'relay_r1',
          metadata: 'self_normal',
          build: 'b',
        ),
        relayCase: branchRelayMatrixCases.first,
      );

      expect(outerRetriesFor(through(productionRelayVersion), 3), 0);
      expect(outerRetriesFor(through(branch), 3), 3);
    });

    test('no cell is blocked when every setup passed', () {
      final List<RelayCell> cells = [cell(daemon('a')), cell(daemon('b'))];

      expect(
        blockCellsOfFailedSetups(cells, {}).map((c) => c.blockedBy),
        everyElement(isNull),
      );
    });
  });
}
