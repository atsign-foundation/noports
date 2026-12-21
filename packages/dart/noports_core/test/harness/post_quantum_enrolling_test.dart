/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth.dart' show CryptographicMaterialRole;
import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:at_lookup/at_lookup_io.dart' show AtAuthenticator;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/commands.dart';
import 'package:noports_core/src/commands/activate/activate_params.dart';
import 'package:noports_core/src/commands/issue_keys/issue_keys_params.dart';
import 'package:noports_core/utils.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

const String alice = '@alice';
const String bob = '@bob';
const String carol = '@carol';
const String passcode = 'ABC123';
const String cramSecret = 'carols-cram-secret';
const Timeout long = Timeout(Duration(seconds: 90));
const List<String> mlKemOnly = [SecretSharingAlgos.mlKem1024];

/// Answers each line read with the next of [lines], then end of input.
class _Typed implements Stdin {
  _Typed(List<String> lines) : _lines = [...lines];

  final List<String> _lines;

  @override
  String? readLineSync({
    Encoding encoding = systemEncoding,
    bool retainNewlines = false,
  }) => _lines.isEmpty ? null : _lines.removeAt(0);

  @override
  bool get hasTerminal => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Keeps everything written to it.
class _Written implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      text.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => text.writeCharCode(charCode);

  @override
  void add(List<int> data) => text.write(utf8.decode(data));

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The activations and enrollments `noports activate` runs, each recording
/// the preference it was handed.
class _RecordingFlows extends ActivateFlows {
  _RecordingFlows(FakeAtServer server, this.preferences)
    : super(lookUps: server.lookUps, atDirectory: (_) => server.addressFinder);

  final List<AtClientPreference> preferences;

  @override
  Future<AtClient> activate(
    Atsign atsign, {
    required String cramSecret,
    required WrittenAtKeysIo keys,
    required AtClientPreference preference,
    required AtClientStorage storage,
  }) {
    preferences.add(preference);
    return super.activate(
      atsign,
      cramSecret: cramSecret,
      keys: keys,
      preference: preference,
      storage: storage,
    );
  }

  @override
  Future<PendingEnrollment> enroll(
    Atsign atsign, {
    required String otp,
    required String app,
    required String device,
    required Map<String, String> namespaces,
    required WrittenAtKeysIo keys,
    required AtClientPreference preference,
  }) {
    preferences.add(preference);
    return super.enroll(
      atsign,
      otp: otp,
      app: app,
      device: device,
      namespaces: namespaces,
      keys: keys,
      preference: preference,
    );
  }
}

/// Expects [preference] to be at pqActive, minting keys for and sealing to
/// [kems].
void expectPqActive(AtClientPreference preference, List<String> kems) {
  expect(preference.posture.writesPqByDefault, isTrue);
  expect(preference.posture.configuresPqProviders, isTrue);
  expect(preference.disallowLegacyEncryption, isTrue);
  expect(preference.keyEstablishmentAlgorithms, kems);
  expect(preference.sealsToKeyAlgorithms, kems);
}

/// Keeps every log record it is handed.
class _Capturing implements LoggingHandler {
  _Capturing(this.records);

  final List<LogRecord> records;

  @override
  void call(LogRecord record) => records.add(record);
}

/// The records logged from now until the test ends, at info and above.
List<LogRecord> logsFromStart() {
  final records = <LogRecord>[];
  final rootLevel = AtSignLogger.root_level;
  final handler = AtSignLogger.defaultLoggingHandler;
  addTearDown(() {
    AtSignLogger.root_level = rootLevel;
    AtSignLogger.defaultLoggingHandler = handler;
  });
  AtSignLogger.root_level = 'info';
  AtSignLogger.defaultLoggingHandler = _Capturing(records);
  return records;
}

/// The KEMs an enrollment's key package offers.
Set<String> kemsIn(Object? envelope) {
  final Map map = envelope is String ? jsonDecode(envelope) : envelope as Map;
  final String payload = map['payload'];
  final Map decoded = jsonDecode(
    utf8.decode(base64Url.decode(base64Url.normalize(payload))),
  );
  return {for (final key in decoded['keys'] as List) key['alg'] as String};
}

/// The kids of the namespace privates [keys] holds for [namespace].
Set<String> privatesFor(AtKeys keys, String namespace) => {
  for (final material in keys.atSignKeys)
    if (material.role == CryptographicMaterialRole.privateDecapsulation &&
        material.keyId.startsWith('nskey.$namespace.'))
      material.keyId.substring('nskey.$namespace.'.length),
};

/// Whether at_activate run with [arguments] would `onboard`, by name or as
/// the command a line starting with an option implies.
bool onboards(List<String> arguments) {
  if (arguments.isEmpty) return false;
  final first = arguments.first;
  return first == 'onboard' ||
      (first.startsWith('-') &&
          !const ['-h', '--help', '--version'].contains(first));
}

/// Whether [arguments] give any of [options], alone or as `--name=value`.
bool givesAny(List<String> arguments, List<String> options) => arguments.any(
  (a) =>
      options.contains(a) ||
      options.any((o) => o.startsWith('--') && a.startsWith('$o=')),
);

/// Whether at_activate run with [arguments] would `onboard`, by name or as
/// the command a line starting with an option implies, given no CRAM secret.
bool onboardsWithoutCramSecret(List<String> arguments) =>
    onboards(arguments) &&
    !givesAny(arguments, const [
      '-c',
      '--cramkey',
      '--license-key',
      '--cramkey-file',
    ]);

void main() {
  late NoPortsHarness harness;
  late FakeAtSign fake;
  late String keyfile;
  late String approverKeyfile;

  /// The clients issue-keys opened to approve with.
  final List<AtClient> opened = [];

  /// Whether the connections at_activate opens are refused, as when the
  /// atServer cannot be reached.
  var atServerDown = false;

  /// The preferences `noports activate` ran under.
  final List<AtClientPreference> enrolledUnder = [];

  setUp(() async {
    enrolledUnder.clear();
    atServerDown = false;
    harness = NoPortsHarness.create(atSigns: {alice, bob});
    fake = harness.server[alice]..passcodes.add(passcode);
    keyfile = path.join(harness.home.path, 'new_key.atKeys');
    approverKeyfile = path.join(harness.home.path, 'approver_key.atKeys');
    await FileAtKeysIo(
      filePath: (_) => approverKeyfile,
    ).write(alice, fake.firstEnrollment.keys);
  });

  tearDown(() async {
    for (final client in opened) {
      await client.stop();
    }
    opened.clear();
  });

  /// An approving command's client, opened on the harness's atServer from
  /// the keyfile at [atKeysFilePath] under [posture], as at_client_cli's
  /// `createAtClient` opens it.
  Future<AtClient> openOnFake({
    required String atSign,
    String? atKeysFilePath,
    String? rootDomain,
    String? passPhrase,
    PqPosture? posture,
    bool waitForPqStartup = true,
    int maxConnectAttempts = 5,
    String? appName,
    String? appVersion,
  }) async {
    final client = await Atsign(atSign).open(
      keys: CliKeys.fileFor(
        atSign,
        path: atKeysFilePath,
        passPhrase: passPhrase,
      ),
      preference: AuthCliArgs.preferenceUnder(posture)
        ..namespace = 'at_activate'
        ..rootDomain = 'fake.atserver.test'
        ..notificationReplay = const NotificationReplay.connect()
        ..atClientParticulars = (AtClientParticulars()
          ..appName = appName
          ..appVersion = appVersion),
      storage: InMemoryAtClientStorage(atSign: atSign),
      lookUps: harness.server.lookUps,
      secondaryAddressFinder: harness.server.addressFinder,
      serviceFactory: harness.server.serviceFactory,
    );
    opened.add(client);
    if (waitForPqStartup) await awaitStartupTail(client);
    return client;
  }

  /// Runs at_activate with [arguments] against the harness's atServer, with
  /// [typed] as its input and what it writes to stderr kept in [errors].
  ///
  /// Every command names an atDirectory, and every onboard that names none
  /// a registrar, on this machine that refuses connections, so a connection
  /// that bypassed the harness's fails here instead of asking
  /// at_client_cli's defaults.
  ///
  /// Throws an [ArgumentError], running nothing, for an `onboard`, named or
  /// implied, given no CRAM secret: it would ask the registrar for one.
  Future<int> atActivate(
    List<String> arguments, {
    List<String> typed = const [],
    _Written? errors,
  }) {
    if (onboardsWithoutCramSecret(arguments)) {
      throw ArgumentError.value(
        arguments,
        'arguments',
        'onboard without -c or --cramkey-file asks the registrar',
      );
    }
    return IOOverrides.runZoned(
      () => runAtActivate(
        [
          ...arguments,
          if (arguments.isNotEmpty && arguments.first != '--help') ...[
            '-r',
            'localhost:1',
          ],
          if (onboards(arguments) &&
              !givesAny(arguments, const ['-g', '--registrarUrl'])) ...[
            '-g',
            'localhost:1',
          ],
        ],
        program: 'atsc.at_activate',
        programVersion: 'test',
        connections: AtActivateConnections(
          lookUps:
              ({
                required String atSign,
                required AtRootDomain rootDomain,
                required AtAuthenticator? authenticator,
                SecondaryAddressFinder? secondaryAddressFinder,
              }) {
                if (atServerDown) {
                  throw SecondaryConnectException(
                    'Connection refused by $atSign',
                  );
                }
                return harness.server.lookUps(
                  atSign: atSign,
                  rootDomain: rootDomain,
                  authenticator: authenticator,
                  secondaryAddressFinder: secondaryAddressFinder,
                );
              },
          atDirectory: harness.server.addressFinder,
          storage: (atSign) =>
              InMemoryAtClientStorage(atSign: atSign, closedByClient: true),
        ),
      ),
      stdin: () => _Typed(typed),
      stdout: () => _Written(),
      stderr: errors == null ? null : () => errors,
    );
  }

  /// `noports activate` with [params], against the harness's atServer.
  Activate noportsActivate(ActivateParams params) => Activate(
    _RecordingFlows(harness.server, enrolledUnder),
    params,
    storage: () => InMemoryAtClientStorage(atSign: params.atsign),
  );

  /// `noports issue-keys` for [alice] on the approver's keyfile, with the
  /// command-line [options].
  IssueKeys issueKeys({List<String> options = const []}) => IssueKeys(
    IssueKeysParams.fromArgs([
      '-a',
      alice,
      '-k',
      approverKeyfile,
      '-r',
      'fake.atserver.test',
      '-d',
      'pump',
      ...options,
    ]),
    openClient: openOnFake,
  );

  /// Calls [decide] with each enrollment request filed for [alice], and
  /// answers the last.
  FakeEnrollment? Function() decidingWith(
    Future<void> Function(FakeEnrollment request) decide,
  ) {
    FakeEnrollment? filed;
    fake.onEnrollmentRequest = (request) async {
      filed = request;
      await decide(request);
    };
    return () => filed;
  }

  /// The enrollment request `at_activate enroll` filed with [options] into
  /// [into], decided by [decide] as it arrives.
  Future<FakeEnrollment> requested(
    List<String> options, {
    required Future<void> Function(FakeEnrollment request) decide,
    String? into,
  }) async {
    final filed = decidingWith(decide);
    await atActivate([
      'enroll',
      '-a',
      alice,
      '-k',
      into ?? keyfile,
      '-s',
      passcode,
      '-p',
      'noports',
      '-d',
      'pump',
      '-n',
      'sshnp:rw,sshrvd:rw',
      ...options,
    ]);
    expect(filed(), isNotNull, reason: 'at_activate filed a request');
    return filed()!;
  }

  /// The enrollment request `noports activate` filed with the command-line
  /// [options], decided by [decide] as it arrives, and its exit code.
  Future<(FakeEnrollment, int)> activateRequested({
    required Future<void> Function(FakeEnrollment request) decide,
    List<String> options = const [],
  }) async {
    final filed = decidingWith(decide);
    final code = await noportsActivate(
      ActivateParams.fromArgs([
        '$alice:enroll:otp:$passcode:name:pump',
        '-t',
        keyfile,
        '-r',
        'fake.atserver.test',
        ...options,
      ]),
    ).enroll();
    expect(filed(), isNotNull, reason: 'noports activate filed a request');
    return (filed()!, code);
  }

  /// `noports activate` activating [carol] with the command-line [options],
  /// and its exit code.
  Future<int> activateFirst({List<String> options = const []}) =>
      noportsActivate(
        ActivateParams.fromArgs([
          '$carol:cram:$cramSecret',
          '-t',
          keyfile,
          '-r',
          'fake.atserver.test',
          ...options,
        ]),
      ).cramAuthenticate();

  Future<void> deny(FakeEnrollment request) async => request.status = 'denied';

  /// A v6 client of [alice] on [keys] that holds the private half of its key
  /// at "sshnp".
  Future<AtClient> holder(WrittenAtKeysIo keys) async {
    final client = await harness.openClient(
      alice,
      namespace: 'sshnp',
      keys: keys,
      postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
    );
    await completePostQuantumStartUp(
      client,
      program: 'client',
      publishes: ['sshnp'],
    );
    expect(privatesFor(await keys.read(alice), 'sshnp'), isNotEmpty);
    return client;
  }

  /// Approves a request from [approver], as `at_activate approve` does.
  Future<void> Function(FakeEnrollment) approvedBy(AtClient approver) =>
      (request) async => await approver.enrollments.approve(request.id);

  /// The commands the fake did not understand, except sync's `stats`, which
  /// the client an enrollment or activation opens sends because at_client
  /// syncs it.
  Iterable<String> unhandled() =>
      harness.server.unhandled.where((c) => !c.startsWith('stats:'));

  /// [carol], registered and not yet activated.
  FakeAtSign unactivated() =>
      harness.server.addAtSign(carol, cramSecret: cramSecret);

  /// The `enroll:request` body the harness's atServer received for
  /// [enrollment], found by its APKAM public key.
  Map<String, dynamic> requestOf(FakeEnrollment enrollment) => [
    for (final connection in harness.server.connections)
      for (final command in connection.commands)
        if (command.startsWith('enroll:request:'))
          jsonDecode(command.substring('enroll:request:'.length))
              as Map<String, dynamic>,
  ].singleWhere((body) => body['apkamPublicKey'] == enrollment.apkamPublicKey);

  /// Expects [enrollment] to have been requested at pqActive, its client
  /// minting keys for [kems]: its request names ML-DSA-65 for authentication
  /// and for signing data, and its key package offers the first of [kems].
  void expectRequestedAtPqActive(FakeEnrollment enrollment, List<String> kems) {
    final request = requestOf(enrollment);
    expect(
      request['signingAlgo'],
      'mldsa65',
      reason: 'a post-quantum posture authenticates with ML-DSA-65',
    );
    expect(
      [
        for (final key in (request['apsk']?['keys'] as List?) ?? const [])
          key['alg'],
      ],
      ['mldsa65'],
      reason:
          'pqActive declares an ML-DSA-65 data signing key in its request,'
          ' where pqReady declares none',
    );
    expect(
      kemsIn(request['metadata']['keyPackage']),
      {kems.first},
      reason: 'a request offers the first of its client\'s KEMs',
    );
  }

  /// Expects an approving command to have run at pqActive with [kems]: the
  /// enrollment its keyfile held was replaced by one requested as
  /// [expectRequestedAtPqActive] expects, which a client authenticated as,
  /// and whose key package offers exactly [kems]. Answers that enrollment.
  FakeEnrollment expectApprovedAt(List<String> kems) {
    final successor = fake.enrollments.values.singleWhere(
      (e) => e.retrofitPredecessor == fake.firstEnrollment,
    );
    expect(successor.signingAlgo, 'mldsa65');
    expectRequestedAtPqActive(successor, kems);
    expect(
      harness.server.connections.any((c) => c.enrollment == successor),
      isTrue,
      reason: 'the approving client authenticated as the new enrollment',
    );
    expect(
      kemsIn(successor.metadata!['keyPackage']),
      kems.toSet(),
      reason: 'the approving client mints keys for each KEM in its list',
    );
    return successor;
  }

  /// Expects [client], opened by an approving command, to run at pqActive
  /// with [kems], as the enrollment [expectApprovedAt] expects.
  void expectApproverAt(AtClient client, List<String> kems) {
    expectPqActive(client.getPreferences()!, kems);
    expect(client.enrollmentId, expectApprovedAt(kems).id);
  }

  group('39. The enrolling commands run at the post-quantum posture unless'
      ' told otherwise', () {
    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: at_activate onboard', () async {
      final atSign = unactivated();
      final code = await atActivate([
        'onboard',
        '-a',
        carol,
        '-c',
        cramSecret,
        '-k',
        keyfile,
      ]);
      expect(code, 0);
      expectRequestedAtPqActive(
        atSign.firstEnrollment,
        PostQuantumOptions.defaultKems,
      );
      expect(atSign.firstEnrollment.signingAlgo, 'mldsa65');
      expect(kemsIn(atSign.firstEnrollment.metadata!['keyPackage']), {
        'ml-kem-1024',
        'x-wing',
      }, reason: 'its client ran with both KEMs once activated');
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: at_activate enroll', () async {
      final request = await requested([], decide: deny);
      expectRequestedAtPqActive(request, PostQuantumOptions.defaultKems);
      expect(request.signingAlgo, 'mldsa65');
      expect(kemsIn(request.metadata!['keyPackage']), {
        'ml-kem-1024',
      }, reason: 'a request advertises the first of its KEMs');
      expect(request.encryptedApkamSymmetricKey, isNull);
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: the client at_activate enroll opens seals to the'
        ' first of its KEMs a peer offers', () async {
      final request = await requested(
        [],
        decide: (request) async => expect(
          await atActivate([
            'approve',
            '-a',
            alice,
            '-k',
            approverKeyfile,
            '-i',
            request.id,
          ]),
          0,
        ),
      );
      expect(request.status, 'approved');

      Map decoded(String payload) => jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(payload))),
      );
      final offeredBy = <String, List<String>>{};
      final algOf = <String, String>{};
      for (final enrollment in fake.enrollments.values) {
        final keyPackage = enrollment.metadata?['keyPackage'];
        if (keyPackage == null) continue;
        final map = keyPackage is String ? jsonDecode(keyPackage) : keyPackage;
        final keys = decoded(map['payload'])['keys'] as List;
        for (final key in keys) {
          algOf[key['kid']] = key['alg'];
          offeredBy[key['kid']] = [for (final k in keys) k['alg'] as String];
        }
      }
      final sealed = [
        for (final key in fake.writes.where((w) => w.contains('.__ssenv.')))
          if (fake.recordAt(key) case final record?)
            if (decoded(jsonDecode(record.value)['payload']) case final envelope
                when envelope['from']['enrollmentId'] == request.id)
              envelope,
      ];
      expect(
        sealed,
        isNotEmpty,
        reason:
            'the client it opened asked its peers for its namespaces\''
            ' keys, sealing each request',
      );
      for (final envelope in sealed) {
        expect(
          offeredBy[envelope['kid']],
          containsAll(['ml-kem-1024', 'x-wing']),
          reason:
              'its peer offers both KEMs, so the one sealed to is the'
              ' sender\'s choice',
        );
        expect(
          (algOf[envelope['kid']], envelope['suite']),
          ('ml-kem-1024', 'ml-kem-1024-rfc9180-v1'),
          reason:
              'it seals to ml-kem-1024, the first of its KEMs, where its'
              ' peer offers x-wing too',
        );
      }
    }, timeout: long);

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: at_activate approve', () async {
      late int code;
      final request = await requested(
        [],
        decide: (request) async => code = await atActivate([
          'approve',
          '-a',
          alice,
          '-k',
          approverKeyfile,
          '-i',
          request.id,
        ]),
      );
      expect(code, 0);
      expect(request.status, 'approved');
      expectApprovedAt(PostQuantumOptions.defaultKems);
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: at_activate interactive', () async {
      final code = await atActivate(
        ['interactive', '-a', alice, '-k', approverKeyfile],
        typed: ['exit'],
      );
      expect(code, 0);
      expectApprovedAt(PostQuantumOptions.defaultKems);
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test(
      '39. The enrolling commands run at the post-quantum posture unless'
      ' told otherwise: any other at_activate command taking "--posture"',
      () async {
        final code = await atActivate([
          'list',
          '-a',
          alice,
          '-k',
          approverKeyfile,
        ]);
        expect(code, 0);
        expectApprovedAt(PostQuantumOptions.defaultKems);
        expect(unhandled(), isEmpty);
      },
      timeout: long,
    );

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: at_activate says so in its usage', () async {
      for (final arguments in [
        ['--help'],
        ['help'],
        ['enroll', '--help'],
      ]) {
        final errors = _Written();
        expect(await atActivate(arguments, errors: errors), 0);
        expect(
          errors.text.toString(),
          isNot(contains('at_client\'s default posture')),
          reason: 'at_activate ${arguments.join(' ')}',
        );
        for (final says in [
          'Unset, every command runs at pqActive',
          'Unset, every command uses ml-kem-1024,x-wing',
          'which must hold ml-kem-1024',
        ]) {
          expect(
            errors.text.toString(),
            contains(says),
            reason: 'at_activate ${arguments.join(' ')}',
          );
        }
        if (arguments.first != 'enroll') {
          expect(
            errors.text.toString(),
            startsWith('Version: test (at_client_cli '),
            reason: 'at_activate ${arguments.join(' ')}',
          );
        }
      }
    });

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: at_activate with no command onboards', () async {
      final atSign = unactivated();
      final errors = _Written();
      final code = await atActivate([
        '-a',
        carol,
        '-c',
        cramSecret,
        '-k',
        keyfile,
      ], errors: errors);
      expect(code, 0);
      expect(errors.text.toString(), contains('Deprecated: no command'));
      expectRequestedAtPqActive(
        atSign.firstEnrollment,
        PostQuantumOptions.defaultKems,
      );
      expect(atSign.firstEnrollment.signingAlgo, 'mldsa65');
    }, timeout: long);

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: noports activate, first activation', () async {
      final atSign = unactivated();
      final code = await activateFirst();
      expect(code, 0);
      expectPqActive(enrolledUnder.single, PostQuantumOptions.defaultKems);
      expect(atSign.firstEnrollment.signingAlgo, 'mldsa65');
      expect(kemsIn(atSign.firstEnrollment.metadata!['keyPackage']), {
        'ml-kem-1024',
        'x-wing',
      });
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: noports activate, enroll', () async {
      final (request, code) = await activateRequested(decide: deny);
      expect(code, 1, reason: 'the request was denied');
      expectPqActive(enrolledUnder.single, PostQuantumOptions.defaultKems);
      expect(request.signingAlgo, 'mldsa65');
      expect(kemsIn(request.metadata!['keyPackage']), {'ml-kem-1024'});
      expect(request.encryptedApkamSymmetricKey, isNull);
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test('39. The enrolling commands run at the post-quantum posture unless'
        ' told otherwise: noports issue-keys', () async {
      final (request, code) = await activateRequested(
        decide: (_) async => expect(await issueKeys().wrappedMain(), 0),
      );
      expect(code, 0);
      expect(request.status, 'approved');
      expectApproverAt(opened.single, PostQuantumOptions.defaultKems);
      expect(unhandled(), isEmpty);
    }, timeout: long);
  });

  group('40. A keyfile for a C or Arduino daemon is enrolled at the legacy'
      ' posture', () {
    /// Expects the keyfile at [keyfile] to be one for [request] holding only
    /// the flat RSA keys a v5 keyfile holds.
    Future<void> expectRsaKeyfile(FakeEnrollment request) async {
      expect(request.status, 'approved');
      expect(request.signingAlgo, 'rsa2048');
      expect(request.metadata?['keyPackage'], isNull);
      final keys = await FileAtKeysIo(filePath: (_) => keyfile).read(alice);
      expect(keys.storedEnrollmentId, request.id);
      expect(
        keys.authenticationAlgorithmFor(request.id),
        isNull,
        reason: 'the keyfile holds only flat RSA keys, as a v5 keyfile does',
      );
      final Map<String, dynamic> file = jsonDecode(
        File(keyfile).readAsStringSync(),
      );
      expect(
        file.keys,
        containsAll([
          'aesPkamPublicKey',
          'aesPkamPrivateKey',
          'aesEncryptPublicKey',
          'aesEncryptPrivateKey',
          'selfEncryptionKey',
          'enrollmentId',
        ]),
      );
      expect(unhandled(), isEmpty);
    }

    test('40. A keyfile for a C or Arduino daemon is enrolled at the legacy'
        ' posture: at_activate enroll', () async {
      final approver = await holder(
        InMemoryAtKeysIo.holding(alice, fake.firstEnrollment.keys),
      );
      final request = await requested([
        '--posture',
        'legacy',
      ], decide: approvedBy(approver));
      expect(
        requestOf(request)['metadata']?['keyPackage'],
        isNull,
        reason: 'a legacy posture configures no post-quantum provider, so its'
            ' request offers no key package',
      );
      await expectRsaKeyfile(request);
    }, timeout: long);

    test('40. A keyfile for a C or Arduino daemon is enrolled at the legacy'
        ' posture: noports activate', () async {
      final approver = await holder(
        InMemoryAtKeysIo.holding(alice, fake.firstEnrollment.keys),
      );
      final (request, code) = await activateRequested(
        decide: approvedBy(approver),
        options: ['--posture', 'legacy'],
      );
      expect(code, 0);
      expect(enrolledUnder.single.posture.configuresPqProviders, isFalse);
      await expectRsaKeyfile(request);
    }, timeout: long);
  });

  group('41. The enrolling commands take "--kems"', () {
    test(
      '41. The enrolling commands take "--kems": at_activate onboard',
      () async {
        final atSign = unactivated();
        final code = await atActivate([
          'onboard',
          '-a',
          carol,
          '-c',
          cramSecret,
          '-k',
          keyfile,
          '--kems',
          'ml-kem-1024',
        ]);
        expect(code, 0);
        expectRequestedAtPqActive(atSign.firstEnrollment, mlKemOnly);
        expect(kemsIn(atSign.firstEnrollment.metadata!['keyPackage']), {
          'ml-kem-1024',
        }, reason: 'its client ran with ML-KEM-1024 alone once activated');
        expect(unhandled(), isEmpty);
      },
      timeout: long,
    );

    test(
      '41. The enrolling commands take "--kems": at_activate enroll',
      () async {
        final approver = await holder(
          InMemoryAtKeysIo.holding(alice, fake.firstEnrollment.keys),
        );
        final request = await requested([
          '--kems',
          'ml-kem-1024',
        ], decide: approvedBy(approver));
        expect(request.status, 'approved');
        expectRequestedAtPqActive(request, mlKemOnly);
        expect(kemsIn(request.metadata!['keyPackage']), {
          'ml-kem-1024',
        }, reason: 'its client ran with ML-KEM-1024 alone once approved');

        final reordered = await requested(
          ['--kems', 'x-wing,ml-kem-1024'],
          decide: deny,
          into: path.join(harness.home.path, 'reordered.atKeys'),
        );
        expect(kemsIn(reordered.metadata!['keyPackage']), {
          'x-wing',
        }, reason: 'the request advertises the first KEM "--kems" names');
        expect(unhandled(), isEmpty);
      },
      timeout: long,
    );

    test('41. The enrolling commands take "--kems": noports activate, first'
        ' activation', () async {
      final atSign = unactivated();
      final code = await activateFirst(options: ['--kems', 'ml-kem-1024']);
      expect(code, 0);
      expectPqActive(enrolledUnder.single, mlKemOnly);
      expect(kemsIn(atSign.firstEnrollment.metadata!['keyPackage']), {
        'ml-kem-1024',
      });
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test('41. The enrolling commands take "--kems": noports activate,'
        ' enroll', () async {
      final approver = await holder(
        InMemoryAtKeysIo.holding(alice, fake.firstEnrollment.keys),
      );
      final (request, code) = await activateRequested(
        decide: approvedBy(approver),
        options: ['--kems', 'ml-kem-1024'],
      );
      expect(code, 0);
      expect(request.status, 'approved');
      expectPqActive(enrolledUnder.single, mlKemOnly);
      expect(kemsIn(request.metadata!['keyPackage']), {'ml-kem-1024'});
      expect(unhandled(), isEmpty);
    }, timeout: long);

    test('41. The enrolling commands take "--kems": checked as in scenario'
        ' 5', () async {
      final atSign = unactivated();
      final enrollments = fake.enrollments.length;
      decidingWith(deny);
      for (final (list, refuses, says) in [
        (
          'x-wing',
          'a list must hold ml-kem-1024',
          'a list must hold ml-kem-1024',
        ),
        (
          'ml-kem-768',
          '"ml-kem-768" is not a KEM at_client mints',
          '"ml-kem-768" is not a KEM this release knows',
        ),
      ]) {
        for (final (command, arguments) in [
          (
            'enroll',
            ['-a', alice, '-k', keyfile, '-s', passcode, '-p', 'noports'],
          ),
          ('onboard', ['-a', carol, '-c', cramSecret, '-k', keyfile]),
        ]) {
          final errors = _Written();
          final code = await atActivate([
            command,
            ...arguments,
            if (command == 'enroll') ...['-d', 'pump', '-n', 'sshnp:rw'],
            '--kems',
            list,
          ], errors: errors);
          expect(
            fake.enrollments.length,
            enrollments,
            reason: '$command --kems $list: none requested',
          );
          expect(
            atSign.enrollments,
            isEmpty,
            reason: '$command --kems $list: not activated',
          );
          expect(code, 1);
          expect(
            errors.text.toString(),
            contains('Argument error for command $command: --kems'),
          );
          expect(errors.text.toString(), contains(refuses));
        }
        expect(
          () => ActivateParams.fromArgs([
            '$alice:enroll:otp:$passcode:name:pump',
            '--kems',
            list,
          ]),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains(says),
            ),
          ),
        );
        expect(
          () => IssueKeysParams.fromArgs(['-a', alice, '--kems', list]),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains(says),
            ),
          ),
        );
      }
    }, timeout: long);
  });

  group('41a. An approving command seals what it conveys by "--kems"', () {
    /// A request advertising X-Wing alone, as an enrolling command whose
    /// "--kems" lists X-Wing first files, decided by [decide].
    Future<FakeEnrollment> xWingRequest(
      Future<void> Function(FakeEnrollment request) decide,
    ) => requested(['--kems', 'x-wing,ml-kem-1024'], decide: decide);

    test('41a. An approving command seals what it conveys by "--kems":'
        ' at_activate approve', () async {
      late int approving;
      final request = await xWingRequest((request) async {
        approving = await atActivate([
          'approve',
          '-a',
          alice,
          '-k',
          approverKeyfile,
          '-i',
          request.id,
          '--kems',
          'ml-kem-1024',
        ]);
        expect(request.status, 'pending', reason: 'nothing was sealed to it');
        request.status = 'denied';
      });
      expect(kemsIn(request.metadata!['keyPackage']), {'x-wing'});
      expect(approving, 1, reason: 'it will not seal to an X-Wing key');
      expectApprovedAt(mlKemOnly);
    }, timeout: long);

    test('41a. An approving command seals what it conveys by "--kems":'
        ' at_activate interactive', () async {
      late int approving;
      await xWingRequest((request) async {
        approving = await atActivate(
          [
            'interactive',
            '-a',
            alice,
            '-k',
            approverKeyfile,
            '--kems',
            'ml-kem-1024',
          ],
          typed: ['approve -i ${request.id}', 'exit'],
        );
        expect(request.status, 'pending', reason: 'nothing was sealed to it');
        request.status = 'denied';
      });
      expect(
        approving,
        1,
        reason:
            'interactive ends on the refusal to seal to an X-Wing key, as'
            ' at_client_cli\'s interactive ends at the first command that'
            ' fails when its standard input is not a terminal',
      );
      expectApprovedAt(mlKemOnly);
    }, timeout: long);

    test('41a. An approving command seals what it conveys by "--kems":'
        ' noports issue-keys', () async {
      Object? refused;
      await xWingRequest((request) async {
        try {
          await issueKeys(options: ['--kems', 'ml-kem-1024']).wrappedMain();
        } catch (e) {
          refused = e;
        }
        expect(request.status, 'pending', reason: 'nothing was sealed to it');
        request.status = 'denied';
      });
      expect(refused, isNotNull, reason: 'it will not seal to an X-Wing key');
      expectApproverAt(opened.single, mlKemOnly);
    }, timeout: long);

    test('41a. An approving command seals what it conveys by "--kems":'
        ' with its default KEMs, it seals to that X-Wing key', () async {
      late int approving;
      final request = await xWingRequest((request) async {
        approving = await atActivate([
          'approve',
          '-a',
          alice,
          '-k',
          approverKeyfile,
          '-i',
          request.id,
        ]);
      });
      expect(approving, 0);
      expect(request.status, 'approved');
    }, timeout: long);
  });

  test(
    '42. An approval conveys the Atsign\'s keys to the new enrollment',
    () async {
      final approverKeys = FileAtKeysIo(filePath: (_) => approverKeyfile);
      final approver = await holder(approverKeys);
      final held = privatesFor(await approverKeys.read(alice), 'sshnp');
      await approver.stop();

      final request = await requested(
        [],
        decide: (request) async => expect(
          await atActivate([
            'approve',
            '-a',
            alice,
            '-k',
            approverKeyfile,
            '-i',
            request.id,
          ]),
          0,
        ),
      );

      expect(request.status, 'approved');
      final keys = await FileAtKeysIo(filePath: (_) => keyfile).read(alice);
      expect(
        privatesFor(keys, 'sshnp'),
        held,
        reason:
            'the new keyfile holds the private half before its program'
            ' first starts',
      );
      expect(unhandled(), isEmpty);

      final records = logsFromStart();
      final program = await harness.openClient(
        alice,
        namespace: 'sshnp',
        keys: FileAtKeysIo(filePath: (_) => keyfile),
        postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
      );
      await completePostQuantumStartUp(
        program,
        program: 'client',
        publishes: ['sshnp'],
      );
      expect(
        records.where((r) => r.message.contains('private half')),
        isEmpty,
        reason: 'its program holds the key at its first start',
      );
      final arrived = program.notificationService
          .subscribe(regex: r'answer\.pump\.sshnp', shouldDecrypt: true)
          .first;
      final peer = await harness.openClient(
        bob,
        namespace: 'sshnp',
        postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
      );
      await (peer as AtClientImpl).pqBootstrap!.startupComplete;
      await peer.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = 'answer'
            ..namespace = 'pump.sshnp'
            ..sharedBy = bob
            ..sharedWith = alice,
          value: 'sealed to @alice',
        ),
        waitForFinalDeliveryStatus: false,
        checkForFinalDeliveryStatus: false,
      );
      final notification = await arrived.timeout(const Duration(seconds: 30));
      expect(
        notification.value,
        'sealed to @alice',
        reason:
            'it opens what a peer sealed to its Atsign, with no other'
            ' program of its Atsign running',
      );
      final conveyance = harness.server[bob].writes.lastWhere(
        (w) => w.startsWith('$alice:') && w.contains('.__ck.'),
      );
      expect(
        harness.server[bob]
            .recordAt(conveyance)!
            .metadata['appMetadata']['providerId'],
        'at/nskey/MLKEM1024',
        reason:
            'the peer sealed its content key to the key at "sshnp", not to'
            ' the Atsign\'s RSA key, which every approval sends',
      );
    },
    timeout: long,
  );

  test('42. An approval conveys the Atsign\'s keys to the new enrollment:'
      ' noports activate, approved by noports issue-keys', () async {
    final approverKeys = FileAtKeysIo(filePath: (_) => approverKeyfile);
    final approver = await holder(approverKeys);
    final held = privatesFor(await approverKeys.read(alice), 'sshnp');
    await approver.stop();

    final (request, code) = await activateRequested(
      decide: (_) async => expect(await issueKeys().wrappedMain(), 0),
    );

    expect(code, 0);
    expect(request.status, 'approved');
    expect(
      privatesFor(
        await FileAtKeysIo(filePath: (_) => keyfile).read(alice),
        'sshnp',
      ),
      held,
      reason:
          'the new keyfile holds the private half before its program'
          ' first starts',
    );
    expect(unhandled(), isEmpty);
  }, timeout: long);

  test('43. A program that does not hold a key\'s private half says what to'
      ' do, and starts', () async {
    final daemon = harness.server[bob];
    final first = await harness.openClient(
      bob,
      namespace: 'sshnp',
      postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
    );
    await completePostQuantumStartUp(
      first,
      program: 'client',
      publishes: ['sshnp'],
    );
    await first.stop();

    final records = logsFromStart();
    final sshnpd = await harness.startDaemon(
      atSign: bob,
      permitOpen: ['*:*'],
      managerAtsigns: [alice],
      enrollment: daemon.enroll(
        appName: 'noports',
        deviceName: NoPortsHarness.device,
        namespaces: const {'sshnp': 'rw', 'sshrvd': 'rw'},
      ),
      postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
    );

    final warnings = records
        .where((r) => r.level == Level.SHOUT)
        .map((r) => r.message)
        .where((m) => m.contains('private half'))
        .toList();
    expect(warnings, [
      '$bob publishes a post-quantum key at "sshnp" whose private half this'
          ' daemon\'s keyfile does not hold, so this daemon cannot open what'
          ' peers seal there until a program on a keyfile of $bob that holds'
          ' the key shares it, for example "at_activate conveyor" on such a'
          ' keyfile; start one, then restart this daemon; see the v6 upgrade'
          ' guide',
    ]);
    expect(sshnpd.initialized, isTrue, reason: 'it starts');
  }, timeout: long);

  test('at_activate approve leaves nothing in its home or temporary'
      ' directory, on the client store at_activate gives it', () async {
    final home = harness.home.createTempSync('approve_home');
    final process = await Process.start(Platform.resolvedExecutable, [
      'test/harness/approve_child.dart',
      harness.home.createTempSync('approve_keys').path,
    ], environment: {'HOME': home.path, 'TMPDIR': home.path});
    addTearDown(() => process.kill(ProcessSignal.sigkill));
    final out = process.stdout.transform(utf8.decoder).join();
    final err = process.stderr.transform(utf8.decoder).join();

    final code = await process.exitCode.timeout(const Duration(seconds: 120));

    expect(code, 0, reason: 'it approved: ${await out} ${await err}');
    expect(
      (await out).trim().split('\n').last,
      'request approved',
      reason: 'the atServer holds the request as approved: ${await out}',
    );
    expect(
      [
        for (final entry in home.listSync(recursive: true))
          path.relative(entry.path, from: home.path),
      ],
      isEmpty,
      reason:
          'its client kept its stores in memory, under a home and a'
          ' temporary directory of its own',
    );
  }, timeout: long);

  test('at_activate enroll refuses to run without "-k"', () async {
    decidingWith(deny);
    final errors = _Written();
    final code = await atActivate([
      'enroll',
      '-a',
      alice,
      '-s',
      passcode,
      '-p',
      'noports',
      '-d',
      'pump',
      '-n',
      'sshnp:rw',
    ], errors: errors);
    expect(code, 1);
    expect(
      errors.text.toString(),
      contains('The --keys option is mandatory for the "enroll" command'),
    );
  }, timeout: long);
  group('at_activate enroll gives its approval wait a limit and answers 75'
      ' where it can be run again', () {
    /// The arguments of `at_activate enroll` into [keyfile], with [options].
    List<String> enrollArgs(List<String> options) => [
      'enroll',
      '-a',
      alice,
      '-k',
      keyfile,
      '-s',
      passcode,
      '-p',
      'noports',
      '-d',
      'pump',
      '-n',
      'sshnp:rw',
      ...options,
    ];

    /// Leaves each request undecided, except that it is denied after
    /// [giveUpAfter], so a wait that was given no limit ends in the test's
    /// own words instead of the test's timeout.
    Future<void> Function(FakeEnrollment) undecided({
      Duration giveUpAfter = const Duration(seconds: 25),
    }) => (request) async {
      final denying = Timer(giveUpAfter, () => request.status = 'denied');
      addTearDown(denying.cancel);
    };

    test('Given an approval limit that is not a duration above zero,'
        ' when at_activate enroll runs, then it is refused as at_client_cli'
        ' refuses it, and no request is sent', () async {
      for (final value in ['bogus', '0s']) {
        final filed = decidingWith(deny);
        final errors = _Written();
        final code = await atActivate(
          enrollArgs(['--approval-timeout', value]),
          errors: errors,
        );
        expect(code, 1, reason: value);
        expect(
          errors.text.toString(),
          contains(
            'Argument error for command enroll: --approval-timeout must be a'
            ' duration above zero such as 5m or 300s',
          ),
          reason: value,
        );
        expect(filed(), isNull, reason: '$value: nothing was sent');
      }
    }, timeout: long);

    test('Given an approval limit of 1500ms and a request nobody decides,'
        ' when at_activate enroll runs, then it stops waiting at that limit,'
        ' exits 75, says to run it again, and the request stays pending in'
        ' the keyfile', () async {
      final filed = decidingWith(undecided());
      final errors = _Written();
      final code = await atActivate(
        enrollArgs(['--approval-timeout', '1500ms']),
        errors: errors,
      );
      final said = errors.text.toString();
      expect(code, 75, reason: said);
      expect(said, isNot(contains('ERROR: enroll')));
      expect(filed(), isNotNull);
      expect(
        said,
        contains(
          'No approval of enrollment ${filed()!.id} of $alice was seen within'
          ' 1s,500ms.',
        ),
      );
      expect(
        said,
        contains('Run the same command again to go on waiting for it.'),
      );
      final held = await FileAtKeysIo(filePath: (_) => keyfile).read(alice);
      expect(held.pendingEnrollmentIds, contains(filed()!.id));
    }, timeout: long);

    test('Given a request nobody decides and an atServer that refuses the'
        ' connection the wait opens, when at_activate enroll waits, then it'
        ' exits 75 saying the atServer could not be reached', () async {
      decidingWith((request) async {
        await undecided()(request);
        atServerDown = true;
      });
      final errors = _Written();
      final code = await atActivate(enrollArgs([]), errors: errors);
      final said = errors.text.toString();
      expect(code, 75, reason: said);
      expect(
        said,
        contains('The atServer of $alice could not be reached while waiting'),
      );
      expect(
        said,
        contains('Run the same command again to go on waiting for it.'),
      );
    }, timeout: long);

    test('Given a run an approval limit ended with 75, when the request is'
        ' approved and the same command runs again, then it resumes that'
        ' request, sends no second one, and exits 0', () async {
      var requests = 0;
      FakeEnrollment? filed;
      fake.onEnrollmentRequest = (request) async {
        requests++;
        filed = request;
        await undecided()(request);
      };
      expect(
        await atActivate(enrollArgs(['--approval-timeout', '1s'])),
        75,
        reason: 'the limit ended the first run',
      );
      expect(requests, 1);

      expect(
        await atActivate([
          'approve',
          '-a',
          alice,
          '-k',
          approverKeyfile,
          '-i',
          filed!.id,
        ]),
        0,
      );
      final errors = _Written();
      final code = await atActivate(
        enrollArgs(['--approval-timeout', '1m']),
        errors: errors,
      );
      expect(code, 0, reason: errors.text.toString());
      expect(
        errors.text.toString(),
        contains('Resuming enrollment ${filed!.id}'),
      );
      expect(requests, 1, reason: 'the second run sent no request of its own');
      expect(
        fake.enrollments.values
            .where(
              (e) => e.appName == 'noports' && e.retrofitPredecessor == null,
            )
            .map((e) => e.id),
        [filed!.id],
        reason: 'one request was filed across both runs',
      );
    }, timeout: long);

    test('Given a keyfile whose enrollment completed and an atServer that'
        ' cannot be reached, when at_activate enroll runs again, then it'
        ' exits 75 saying to run it again, and when the atServer answers'
        ' again it exits 0', () async {
      decidingWith(
        (request) async => await atActivate([
          'approve',
          '-a',
          alice,
          '-k',
          approverKeyfile,
          '-i',
          request.id,
        ]),
      );
      expect(await atActivate(enrollArgs([])), 0, reason: 'first enrollment');

      atServerDown = true;
      final errors = _Written();
      final code = await atActivate(enrollArgs([]), errors: errors);
      final said = errors.text.toString();
      expect(code, 75, reason: said);
      expect(said, contains('could not be reached to confirm enrollment'));
      expect(said, contains('Run the same command again.'));

      atServerDown = false;
      expect(await atActivate(enrollArgs([])), 0, reason: 'run again');
    }, timeout: long);

    test('Given a request the manager denies, when at_activate enroll runs,'
        ' then it still exits 1 with its error report', () async {
      decidingWith(deny);
      final errors = _Written();
      final code = await atActivate(enrollArgs([]), errors: errors);
      final said = errors.text.toString();
      expect(code, 1, reason: said);
      expect(said, contains('ERROR: enroll'));
      expect(said, isNot(contains('Run the same command again')));
    }, timeout: long);
  });

  test('the at_activate helper refuses an onboard given no CRAM secret, and'
      ' runs nothing', () {
    final requests = harness.server.connections.length;
    for (final arguments in [
      ['onboard', '-a', carol, '-k', keyfile],
      ['-a', carol, '-k', keyfile],
    ]) {
      expect(
        () => atActivate(arguments),
        throwsA(isA<ArgumentError>()),
        reason: arguments.join(' '),
      );
    }
    expect(harness.server.connections.length, requests, reason: 'none opened');
    for (final arguments in [
      ['onboard', '-a', carol, '-c', cramSecret, '-k', keyfile],
      ['-a', carol, '--cramkey-file', '-', '-k', keyfile],
      ['onboard', '-a', carol, '--license-key=$cramSecret', '-k', keyfile],
      ['enroll', '-a', alice, '-k', keyfile],
      ['--help'],
    ]) {
      expect(
        onboardsWithoutCramSecret(arguments),
        isFalse,
        reason: arguments.join(' '),
      );
    }
  });
}
