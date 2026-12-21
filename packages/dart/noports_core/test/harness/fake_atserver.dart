import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:at_lookup/at_lookup_io.dart';
import 'package:cryptography/dart.dart' show DartSha256;
import 'package:uuid/uuid.dart';

/// RSA key pairs every [FakeAtServer] in this isolate takes from index 0 in
/// request order: distinct within one server, repeated across servers.
final List<RsaKeyPair> _pooledKeyPairs = [];

/// An atServer for every atSign in a test, on in-memory sockets in this
/// process, so the clients above it run their real command building, framing,
/// authentication and monitor code.
///
/// A command no handler understands is answered with an error and recorded in
/// [unhandled], so a client behaviour the fake doesn't model shows up as a
/// failure naming the verb rather than as a silent wrong answer.
class FakeAtServer {
  final Map<String, FakeAtSign> _atSigns = {};
  int _pooledKeyPairsTaken = 0;

  RsaKeyPair _nextKeyPair() {
    if (_pooledKeyPairs.length <= _pooledKeyPairsTaken) {
      _pooledKeyPairs.add(RsaKeyPair.generate());
    }
    return _pooledKeyPairs[_pooledKeyPairsTaken++];
  }

  /// Commands no handler understood, as received.
  final List<String> unhandled = [];

  /// Every connection opened so far, oldest first.
  final List<FakeConnection> connections = [];

  /// The atSign called [atSign], created with an approved first enrollment,
  /// or, with a [cramSecret], not yet activated: no public key and no
  /// enrollment until a client activates it with that secret.
  FakeAtSign addAtSign(String atSign, {String? cramSecret}) {
    final name = atSign.toAtsign();
    if (_atSigns.containsKey(name)) {
      throw StateError('$name is already served by this FakeAtServer');
    }
    return _atSigns[name] = FakeAtSign._(
      this,
      name,
      _atSigns.length + 1,
      cramSecret: cramSecret,
    );
  }

  /// The atSign called [atSign], which must have been added.
  FakeAtSign operator [](String atSign) =>
      _atSigns[atSign.toAtsign()] ??
      (throw StateError('$atSign is not served by this FakeAtServer'));

  FakeAtSign? _find(String atSign) => _atSigns[atSign.toAtsign()];

  /// Builds every connection a client opens, onto this server.
  AtLookUpFactory get lookUps => ({
        required String atSign,
        required AtRootDomain rootDomain,
        required AtAuthenticator? authenticator,
        SecondaryAddressFinder? secondaryAddressFinder,
      }) =>
          AtLookUp.withSecureSocket(
            atSign: atSign,
            rootDomain: rootDomain,
            authenticator: authenticator,
            // NOTE this server's own: the caller's would ask the real
            // atDirectory.
            secondaryAddressFinder: addressFinder,
            transport: AtLookupTransport(
              transportFactory: _FakeTransportFactory(this),
            ),
          );

  /// The atDirectory: every atSign this server holds, on a port of its own.
  late final SecondaryAddressFinder addressFinder = _FakeAddressFinder(this);

  /// Serves every atSign's public records over plain HTTP on a loopback port
  /// of its own, as an atServer serves them at `GET /<atSign>/<key>`: from
  /// its key store, 404 for a record it doesn't hold or that isn't active.
  Future<FakeHttpSurface> serveHttp() async => FakeHttpSurface._(
        this,
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      );

  /// Services for a client on this server: no sync, and a notification
  /// service that finds atServers here rather than in the real atDirectory.
  late final AtServiceFactory serviceFactory = _FakeServiceFactory(this);

  FakeConnection _connect(String host, String port) {
    final atSign = _atSigns.values.where((a) => '${a.port}' == port);
    if (host != _host || atSign.isEmpty) {
      throw SocketException('no fake atServer at $host:$port');
    }
    final target = atSign.single;
    if (target.refuseConnections > 0) {
      target.refuseConnections--;
      target.connectionsRefused++;
      throw SecondaryConnectException(
        'unable to connect to atServer on $host:$port - connection refused',
      );
    }
    final connection = FakeConnection._(target);
    connections.add(connection);
    return connection;
  }

  static const _host = 'fake.atserver.test';
}

/// One atSign this [FakeAtServer] serves: its key store, enrollments and
/// notifications.
class FakeAtSign {
  FakeAtSign._(this.server, this.atSign, this.port, {this.cramSecret})
      : encryptionKeyPair = server._nextKeyPair() {
    if (cramSecret != null) return;
    _store('public:publickey$atSign',
        FakeRecord(encryptionKeyPair.atPublicKey.publicKey, _newMetadata()));
    firstEnrollment = enroll(
      appName: 'fake_atserver',
      deviceName: 'first',
      namespaces: const {'__manage': 'rw', '*': 'rw'},
    );
  }

  /// The secret a client activating this atSign presents; null for one that
  /// is already activated.
  final String? cramSecret;

  final FakeAtServer server;
  final String atSign;
  final int port;

  final RsaKeyPair encryptionKeyPair;
  final String selfEncryptionKey = AESKey.generate(32).key;
  final Map<String, FakeRecord> _keyStore = {};
  final Map<String, FakeEnrollment> enrollments = {};

  /// Notifications this atSign has received, oldest first.
  final List<FakeNotification> received = [];

  /// The final status of each notification this atSign has sent, by id.
  final Map<String, String> sentStatus = {};

  /// The keys written to this atSign's store, oldest first.
  final List<String> writes = [];

  final List<FakeConnection> _monitors = [];
  int _commitId = 0;

  /// Whether other atSigns' lookups of this atSign's public keys fail, as
  /// they do when its atServer can't be reached.
  bool unreachable = false;

  /// How many of the next connections to this atSign's atServer fail with a
  /// [SecondaryConnectException], as they do when it cannot be reached; each one that does counts
  /// down this number and up [connectionsRefused].
  int refuseConnections = 0;

  /// How many connections to this atSign's atServer failed to connect because
  /// of [refuseConnections].
  int connectionsRefused = 0;

  /// How many of the next lookups of this atSign's atServer in the
  /// atDirectory are answered as for an atSign it has no entry for, with a
  /// [SecondaryNotFoundException]; each one that is counts down this number
  /// and up [lookupsUnanswered].
  int answerNoAtServer = 0;

  /// How many lookups of this atSign's atServer in the atDirectory were
  /// answered with no entry because of [answerNoAtServer].
  int lookupsUnanswered = 0;

  /// Whether HTTP requests for this atSign's public records go unanswered,
  /// as they do when its atServer is hung or hostile.
  bool silent = false;

  /// When it holds for a notification's key, this atSign's atServer
  /// delivers the notification and then answers its sender with an AT0011
  /// error, as when the reply to a sent notification is lost.
  bool Function(String key)? deliverThenFail;

  /// When it holds for a command, this atSign's atServer answers that command
  /// with an AT0011 error, as an atServer does when it fails to serve it.
  bool Function(String command)? failCommand;

  /// When it gives a future for a command, this atSign's atServer handles
  /// that command, and every later one on its connection, only once the
  /// future completes, as a hung atServer does.
  Future<void>? Function(String command)? holdCommand;

  /// Whether this atSign's atServer predates HTTP GET, answering an HTTP
  /// request in atProtocol, while still answering lookups.
  bool predatesHttp = false;

  /// The approved enrollment every atSign starts with, granted everything,
  /// or the one its activation made.
  late final FakeEnrollment firstEnrollment;

  /// The passcodes an enrollment request may present.
  final Set<String> passcodes = {};

  /// Called with each enrollment request filed with a passcode, and awaited
  /// before the request is answered, as a manager deciding at once would.
  Future<void> Function(FakeEnrollment request)? onEnrollmentRequest;

  /// When set, this atSign's atServer answers each `enroll:fetch` only
  /// after its `delay`, and then with its `error` as an AT0011 error, or,
  /// when that is null, with the record holding its `namespace` in place of
  /// the enrollment's namespaces.
  ({Duration delay, String? error, Object? namespace})? enrollFetchFault;

  /// The enrollment standing for this atSign's primary keys, made on first
  /// use: a client holding its keys authenticates with no enrollment id.
  late final FakeEnrollment primaryEnrollment = () {
    final keyPair = server._nextKeyPair();
    return enrollments[EnrollmentConstants.primaryEnrollmentId] =
        FakeEnrollment._(
      this,
      EnrollmentConstants.primaryEnrollmentId,
      appName: 'primary',
      deviceName: 'primary',
      namespaces: const {'__manage': 'rw', '*': 'rw'},
      apkamPublicKey: keyPair.atPublicKey.publicKey,
      apkamKeyPair: keyPair,
    );
  }();

  /// An approved enrollment of this atSign with [namespaces].
  FakeEnrollment enroll({
    required String appName,
    required String deviceName,
    required Map<String, String> namespaces,
  }) {
    final keyPair = server._nextKeyPair();
    final enrollment = FakeEnrollment._(
      this,
      Uuid().v4(),
      appName: appName,
      deviceName: deviceName,
      namespaces: namespaces,
      apkamPublicKey: keyPair.atPublicKey.publicKey,
      apkamKeyPair: keyPair,
    );
    return enrollments[enrollment.id] = enrollment;
  }

  /// The record stored under [key], or null.
  FakeRecord? recordAt(String key) => _keyStore[key.toLowerCase()];

  /// Stores [value] under [key] exactly as given, as a record that no client
  /// of this atSign could have written itself.
  void storeAsIs(String key, String value) =>
      _store(key, FakeRecord(value, _newMetadata()));

  /// Delivers [notification] to this atSign exactly as given, as a
  /// notification no at_client sender would have shaped that way.
  void receiveAsIs(FakeNotification notification) => _receive(notification);

  void _store(String key, FakeRecord record) {
    writes.add(key.toLowerCase());
    _keyStore[key.toLowerCase()] = record;
  }

  int _commit(String key) {
    final k = key.toLowerCase();
    final uncommitted = k.startsWith('private:') ||
        k.startsWith('privatekey:') ||
        k.startsWith('local:') ||
        (k.startsWith('public:_') && !k.startsWith('public:__'));
    return uncommitted ? -1 : _commitId++;
  }

  Map<String, dynamic> _newMetadata() {
    final now = _timestamp(DateTime.now());
    return {
      'createdBy': atSign,
      'updatedBy': atSign,
      'createdAt': now,
      'updatedAt': now,
      'status': 'active',
      'version': 0,
      'isBinary': false,
      'isEncrypted': false,
      'immutable': false,
    };
  }

  void _receive(FakeNotification notification) {
    if (received.any((n) => n.id == notification.id)) return;
    received.add(notification);
    if (notification.ttr != null &&
        notification.operation == 'update' &&
        notification.value != null) {
      // NOTE: as an atServer caches it: with the metadata the notification
      // carried.
      final metadata = _newMetadata()
        ..addAll({
          for (final MapEntry(:key, :value)
              in (notification.metadata ?? const {}).entries)
            if (value != null) key: value,
        })
        ..['createdBy'] = notification.from
        ..['updatedBy'] = notification.from
        ..['ttr'] = notification.ttr
        ..['ccd'] = notification.ccd
        ..['isEncrypted'] = notification.isEncrypted;
      if (metadata['pubKeyHash'] case final String encoded) {
        metadata['pubKeyHash'] = jsonDecode(encoded);
      }
      _store('cached:${notification.key}',
          FakeRecord(notification.value!, metadata));
    }
    for (final monitor in [..._monitors]) {
      monitor._deliver(notification);
    }
  }
}

/// An APKAM enrollment of a [FakeAtSign]: the public key it authenticates
/// with, and that key's algorithm.
class FakeEnrollment {
  FakeEnrollment._(
    this.atSign,
    this.id, {
    required this.appName,
    required this.deviceName,
    required this.namespaces,
    required this.apkamPublicKey,
    this.signingAlgo = 'rsa2048',
    this.retrofitPredecessor,
    this.metadata,
    this.encryptedApkamSymmetricKey,
    RsaKeyPair? apkamKeyPair,
  }) : _apkamKeyPair = apkamKeyPair;

  final FakeAtSign atSign;
  final String id;
  final String appName;
  final String deviceName;
  final Map<String, String> namespaces;

  /// Base64, as the client sent it in `enroll:request`.
  final String apkamPublicKey;
  final String signingAlgo;

  /// The enrollment this one replaced with a stronger key, if any.
  final FakeEnrollment? retrofitPredecessor;

  Map<String, dynamic>? metadata;

  /// The symmetric key a legacy request wrapped to the atSign's encryption
  /// public key; null for one that advertised a key package instead.
  final String? encryptedApkamSymmetricKey;

  /// The `enroll:request` body, kept until the request is approved.
  Map<String, dynamic>? _request;

  /// What `enroll:approve` encrypted for this enrollment, by `keys:get` name.
  final Map<String, Map<String, String?>> _approvedKeys = {};

  String status = 'approved';
  DateTime? revokedAt;
  DateTime? predecessorSettledAt;

  /// Whether a connection authenticated as this enrollment has written a
  /// namespace-key advertisement.
  bool wroteAdvertisement = false;

  /// Whether this enrollment may have held a namespace private: its record
  /// has carried a key package, or it has written an advertisement.
  bool get keyHolder =>
      wroteAdvertisement || (metadata?.containsKey('keyPackage') ?? false);

  /// Whether this enrollment was a [keyHolder] when it was revoked.
  bool revokedAsKeyHolder = false;

  /// The private half, held only for an enrollment this fake minted.
  final RsaKeyPair? _apkamKeyPair;

  bool get _isRoot =>
      namespaces['*'] == 'rw' && namespaces['__manage'] == 'rw';

  /// Whether [keys] record this enrollment's namespaces, as keys made by a
  /// current enrolling tool do.
  bool keysRecordGrants = false;

  /// The keys a client authenticating as this enrollment holds.
  AtKeys get keys {
    final keys = _keysFor(
        _apkamKeyPair ?? (throw StateError('$id has no private half here')));
    if (keysRecordGrants) {
      keys.recordEnrollmentSnapshot(id, namespaces: namespaces);
    }
    return keys;
  }

  AtKeys _keysFor(RsaKeyPair apkamKeyPair) => AtKeys()
    // ignore: deprecated_member_use
    ..apkamPublicKey = AtBytes.fromString(apkamKeyPair.atPublicKey.publicKey)
    // ignore: deprecated_member_use
    ..apkamPrivateKey = AtBytes.fromString(apkamKeyPair.atPrivateKey.privateKey)
    // ignore: deprecated_member_use
    ..defaultEncryptionPublicKey =
        AtBytes.fromString(atSign.encryptionKeyPair.atPublicKey.publicKey)
    // ignore: deprecated_member_use
    ..defaultEncryptionPrivateKey =
        AtBytes.fromString(atSign.encryptionKeyPair.atPrivateKey.privateKey)
    // ignore: deprecated_member_use
    ..defaultSelfEncryptionKey = AtBytes.fromString(atSign.selfEncryptionKey)
    // ignore: deprecated_member_use
    ..enrollmentId = id;

  /// The links stored on this enrollment's `_apsk` record, by kid; empty
  /// when it has none.
  Map<String, Object?> get apskLinks {
    final appMetadata = atSign.recordAt(_apskKey)?.metadata['appMetadata'];
    final links = appMetadata is Map ? appMetadata['apskLinks'] : null;
    return links is Map ? Map<String, Object?>.from(links) : {};
  }

  String get _apskKey => 'public:_apsk.$id.a.__e${atSign.atSign}';

  /// Revokes this enrollment: its live connections close at once, and its
  /// `<id>.a.__e` records move to `<id>.r.__e`, so its published signing key
  /// is no longer found.
  void revoke() {
    status = 'revoked';
    revokedAt = DateTime.now().toUtc();
    revokedAsKeyHolder = keyHolder;
    final approved = RegExp('(^|[.:])${RegExp.escape(id)}\\.a\\.__e@');
    final store = atSign._keyStore;
    for (final key in store.keys.where(approved.hasMatch).toList()) {
      store[key.replaceFirst('.a.__e@', '.r.__e@')] = store.remove(key)!;
    }
    for (final c in atSign.server.connections) {
      if (c.enrollment == this) c._close();
    }
  }
}

extension on FakeEnrollment {
  String get _recordKey => '$id.new.enrollments.__manage${atSign.atSign}';

  Map<String, dynamic> _roster() => {
        'appName': appName,
        'deviceName': deviceName,
        'namespaces': namespaces,
        'namespace': namespaces,
        'approval': {'state': status},
        'status': status,
        if (signingAlgo != 'rsa2048') 'signingAlgo': signingAlgo,
        if (retrofitPredecessor != null)
          'retrofitPredecessorEnrollmentId': retrofitPredecessor!.id,
        if (predecessorSettledAt != null)
          'predecessorSettledAt': predecessorSettledAt!.toIso8601String(),
        'expiresAt': null,
      };

  Map<String, dynamic> _record() => {
        ..._roster(),
        'apkamPublicKey': apkamPublicKey,
        'encryptedAPKAMSymmetricKey': encryptedApkamSymmetricKey,
        if (metadata != null) 'metadata': metadata,
      };
}

/// A value an atSign stores, with the metadata it was stored with.
class FakeRecord {
  FakeRecord(this.value, this.metadata);

  String value;
  final Map<String, dynamic> metadata;

  bool get isActive {
    final now = DateTime.now().toUtc();
    final availableAt = _parse(metadata['availableAt']);
    final expiresAt = _parse(metadata['expiresAt']);
    return !(availableAt != null && availableAt.isAfter(now)) &&
        !(expiresAt != null && expiresAt.isBefore(now));
  }
}

/// A notification as a recipient's atServer holds it.
class FakeNotification {
  FakeNotification({
    required this.id,
    required this.from,
    required this.to,
    required this.key,
    required this.value,
    required this.operation,
    required this.messageType,
    required this.isEncrypted,
    required this.metadata,
    this.ttr,
    this.ccd,
  }) : epochMillis = DateTime.now().millisecondsSinceEpoch;

  final String id;
  final String from;
  final String to;
  final String key;
  final String? value;
  final String operation;
  final String messageType;
  final bool isEncrypted;
  final Map<String, dynamic>? metadata;
  final int? ttr;
  final bool? ccd;
  final int epochMillis;

  String toJson() => jsonEncode({
        'id': id,
        'from': from,
        'to': to,
        'key': key,
        'value': value,
        'operation': operation,
        'epochMillis': epochMillis,
        'messageType': 'MessageType.$messageType',
        'isEncrypted': isEncrypted,
        'metadata': metadata,
      });
}

/// One client connection to a [FakeAtSign]'s atServer.
class FakeConnection {
  FakeConnection._(this.atSign) {
    _socket = _FakeSocket(_receive);
    _socket.serverSends('@');
  }

  final FakeAtSign atSign;
  late final _FakeSocket _socket;

  /// Every command received, in order.
  final List<String> commands = [];

  /// The enrollment this connection authenticated as, once it has.
  FakeEnrollment? enrollment;

  /// Whether this connection logged in with the atSign's CRAM secret.
  bool _cram = false;

  String? _challenge;
  RegExp? _monitorRegex;
  final StringBuffer _pending = StringBuffer();
  Future<void> _handling = Future.value();

  bool get isAuthenticated => enrollment != null;

  bool get isClosed => _socket._destroyed;

  String get _prompt => isAuthenticated ? '${atSign.atSign}@' : '@';

  void _receive(String data) {
    _pending.write(data);
    var text = _pending.toString();
    _pending.clear();
    while (text.contains('\n')) {
      final line = text.substring(0, text.indexOf('\n')).trim();
      text = text.substring(text.indexOf('\n') + 1);
      if (line.isNotEmpty) _handling = _handling.then((_) => _handle(line));
    }
    _pending.write(text);
  }

  Future<void> _handle(String command) async {
    if (isClosed) return;
    commands.add(command);
    final Future<void>? hold = atSign.holdCommand?.call(command);
    if (hold != null) {
      await hold;
      if (isClosed) return;
    }
    final enrollment = this.enrollment;
    if (enrollment != null && enrollment.status != 'approved') {
      _close();
      return;
    }
    try {
      if (atSign.failCommand?.call(command) ?? false) {
        throw _VerbError('AT0011', 'the atServer failed to serve $command');
      }
      await _dispatch(command);
    } on _VerbError catch (e) {
      e.plain
          ? _plainError(e.code, e.description)
          : _error(e.code, e.description);
    }
  }

  Future<void> _dispatch(String command) async {
    if (_match(VerbSyntax.from, command) case final p?) return _from(p);
    if (_match(VerbSyntax.pkam, command) case final p?) return _pkam(p);
    if (_match(VerbSyntax.noOp, command) case final p?) return _noop(p);
    if (_match(VerbSyntax.info, command) != null) return _info();
    if (!isAuthenticated) {
      if (_cramCommand.firstMatch(command) case final m?) return _cramIn(m[1]!);
      if (_match(VerbSyntax.enroll, command) case final p?
          when p['operation'] == 'request') {
        final Map<String, dynamic> body = jsonDecode(p['enrollParams'] ?? '{}');
        return _cram ? _enrollActivation(body) : _enrollPasscodeRequest(body);
      }
      if (_match(VerbSyntax.lookup, command) case final p?) {
        return _publicLookup(p);
      }
      throw _VerbError('AT0401', 'Command cannot be executed without auth');
    }
    if (_keysGet.firstMatch(command) case final m?) return _keysGetOwn(m[1]!);
    if (_match(VerbSyntax.llookup, command) case final p?) {
      return _llookup(command, p);
    }
    if (_match(VerbSyntax.plookup, command) case final p?) return _plookup(p);
    if (_match(VerbSyntax.lookup, command) case final p?) return _lookup(p);
    if (_match(VerbSyntax.update, command) case final p?) return _update(p);
    if (_match(VerbSyntax.delete, command) case final p?) return _delete(p);
    if (_match(VerbSyntax.notifyStatus, command) case final p?) {
      return _notifyStatus(p);
    }
    if (_match(VerbSyntax.notify, command) case final p?) return _notify(p);
    if (_match(VerbSyntax.monitor, command) case final p?) return _monitor(p);
    if (_match(VerbSyntax.scan, command) case final p?) return _scan(command, p);
    if (_match(VerbSyntax.enroll, command) case final p?) {
      return _enroll(command, p);
    }
    if (_match(VerbSyntax.batch, command) case final p?) return _batch(p);
    atSign.server.unhandled.add(command);
    throw _VerbError('AT0003', 'fake atServer has no handler for: $command');
  }

  Map<String, String?>? _match(String syntax, String command) =>
      RegExp(syntax, caseSensitive: false).hasMatch(command)
          ? VerbUtil.getVerbParam(syntax, command)
          : null;

  void _from(Map<String, String?> params) {
    if (params['atSign']?.toAtsign() != atSign.atSign) {
      throw _VerbError('AT0008', 'Invalid atSign ${params['atSign']}');
    }
    _challenge = '_${Uuid().v4()}${atSign.atSign}:${Uuid().v4()}';
    _data(_challenge!);
  }

  Future<void> _pkam(Map<String, String?> params) async {
    final id = params['enrollmentId']?.trim().toLowerCase() ??
        EnrollmentConstants.primaryEnrollmentId;
    final enrollment = atSign.enrollments[id];
    if (enrollment == null) {
      throw _VerbError('AT0028', 'enrollment_id: $id is expired or invalid',
          plain: true);
    }
    const codes = {
      'denied': 'AT0025',
      'pending': 'AT0026',
      'revoked': 'AT0027',
    };
    if (enrollment.status != 'approved') {
      throw _VerbError(codes[enrollment.status] ?? 'AT0028',
          'enrollment_id: $id is ${enrollment.status}',
          plain: true);
    }
    final challenge = _challenge;
    _challenge = null;
    final hashing = params['hashingAlgo'] == 'sha512'
        ? HashingAlgoType.sha512
        : HashingAlgoType.sha256;
    final verified = challenge != null &&
        await _verifies(
          enrollment,
          utf8.encode(challenge),
          base64Decode(params['signature']!),
          hashing,
        );
    if (!verified) {
      throw _VerbError('AT0401', 'Exception: pkam authentication failed');
    }
    _settlePredecessor(enrollment);
    this.enrollment = enrollment;
    _data('success');
  }

  Future<bool> _verifies(
    FakeEnrollment enrollment,
    Uint8List message,
    Uint8List signature,
    HashingAlgoType hashing,
  ) async {
    final publicKey = base64Decode(enrollment.apkamPublicKey);
    return switch (enrollment.signingAlgo) {
      'mldsa65' => MlDsa65PureDartAlgo.verifyBytesSync(
          message,
          signature: signature,
          publicKey: publicKey,
        ),
      _ => await RsaSignatureAlgo.rsa2048(hashing: hashing)
          .verifyBytes(message, signature: signature, publicKey: publicKey),
    };
  }

  void _settlePredecessor(FakeEnrollment enrollment) {
    final predecessor = enrollment.retrofitPredecessor;
    if (predecessor == null || enrollment.predecessorSettledAt != null) return;
    if (!predecessor._isRoot) predecessor.revoke();
    enrollment.predecessorSettledAt = DateTime.now().toUtc();
  }

  Future<void> _noop(Map<String, String?> params) async {
    final delay = int.parse(params['delayMillis']!);
    if (delay > 5000) throw _VerbError('AT0022', 'delay too long');
    await Future.delayed(Duration(milliseconds: delay));
    _data('ok');
  }

  void _info() => _data(jsonEncode({
        'version': 'fake',
        'uptimeAsWords': '0 seconds',
      }));

  void _llookup(String command, Map<String, String?> params) {
    var key = '${params['atKey']}@${params['atSign']}';
    if (params['forAtSign'] case final forAtSign?) key = '@$forAtSign:$key';
    final isPublic = command.contains('public:');
    if (isPublic) key = 'public:$key';
    if (command.contains('cached:')) key = 'cached:$key';
    key = key.toLowerCase();
    if (!isPublic && !_authorized(key, write: false)) {
      throw _VerbError(
        'AT0009',
        'UnAuthorized client in request : Connection with enrollment ID'
            ' ${enrollment!.id} is not authorized to llookup key: $key',
      );
    }
    _answerLookup(params['operation'], key, atSign.recordAt(key));
  }

  void _plookup(Map<String, String?> params) {
    final owner = atSign.server._find('@${params['atSign']}');
    if (owner != null && owner != atSign && owner.unreachable) {
      throw _VerbError(
        'AT0021',
        'Unable to connect to secondary ${owner.atSign}',
      );
    }
    final key = 'public:${params['atKey']}@${params['atSign']}'.toLowerCase();
    _answerLookup(params['operation'], key, owner?.recordAt(key),
        missing: 'key not found : Exception: $key does not exist in keystore');
  }

  void _lookup(Map<String, String?> params) {
    final ownerAtSign = '@${params['atSign']}'.toAtsign();
    var key = '${params['atKey']}$ownerAtSign';
    if (!key.contains(':')) key = '${atSign.atSign}:$key';
    key = key.toLowerCase();
    if (!_authorized(key, write: false)) {
      throw _VerbError(
        'AT0009',
        'Connection with enrollment ID ${enrollment!.id} is not authorized to'
            ' lookup key: $key',
      );
    }
    // NOTE: as an atServer answers it: from this atSign's cached copy when
    // it holds one and the client has not asked for the owner's.
    final FakeRecord? cached = params['bypassCache'] == 'true'
        ? null
        : atSign.recordAt('cached:$key');
    if (cached != null && cached.isActive) {
      return _answerLookup(params['operation'], key, cached);
    }
    final record = atSign.server._find(ownerAtSign)?.recordAt(key);
    if (ownerAtSign != atSign.atSign && record == null) return _data('null');
    _answerLookup(params['operation'], key, record);
  }

  void _answerLookup(
    String? operation,
    String key,
    FakeRecord? record, {
    String? missing,
  }) {
    if (record == null) {
      throw _VerbError(
        'AT0015',
        missing ?? 'key not found : $key does not exist in keystore',
      );
    }
    if (!record.isActive) return _data('null');
    final metaData = _withoutNulls(record.metadata);
    switch (operation) {
      case 'meta':
        _data(jsonEncode(metaData));
      case 'all':
        _data(jsonEncode({
          'key': key,
          'data': record.value,
          'metaData': metaData,
        }));
      default:
        _data(record.value);
    }
  }

  void _update(Map<String, String?> params) {
    if (params['json'] != null) {
      atSign.server.unhandled.add('update:json');
      throw _VerbError('AT0003', 'fake atServer has no handler for update:json');
    }
    final key = _storedKey(params);
    if (!_authorized(key, write: true)) {
      throw _VerbError(
        'AT0009',
        'UnAuthorized client in request : Connection with enrollment ID'
            ' ${enrollment!.id} is not authorized to update key: $key',
      );
    }
    final existing = atSign.recordAt(key);
    if (existing != null && existing.metadata['immutable'] == true) {
      throw _VerbError('AT0032', 'Immutable records may not be updated');
    }
    if (key.startsWith('public:__nskey.')) {
      enrollment?.wroteAdvertisement = true;
    }
    final metadata = _mergeMetadata(params, existing?.metadata);
    final record = FakeRecord(params['value']!, metadata);
    atSign._store(key, record);
    final commitId = params['noCommit'] != null ? -1 : atSign._commit(key);
    if (params['forAtSign'] case final forAtSign?
        when '@$forAtSign'.toAtsign() != atSign.atSign) {
      _send(
        to: '@$forAtSign',
        key: key,
        value: record.value,
        operation: 'update',
        messageType: 'key',
        isEncrypted: metadata['isEncrypted'] == true,
        metadata: _notificationMetadata(metadata),
      );
    }
    _data('$commitId');
  }

  void _delete(Map<String, String?> params) {
    final key = _storedKey(params);
    const protected = {'publickey', 'signing_publickey', 'signing_privatekey'};
    if (protected.contains(params['atKey']?.toLowerCase())) {
      throw _VerbError('AT0009', "Cannot delete protected key: '$key'");
    }
    if (!_authorized(key, write: true)) {
      throw _VerbError(
        'AT0009',
        'UnAuthorized client in request : Connection with enrollment ID'
            ' ${enrollment!.id} is not authorized to delete key: $key',
      );
    }
    atSign._keyStore.remove(key);
    final commitId = atSign._commit(key);
    if (params['forAtSign'] case final forAtSign?
        when '@$forAtSign'.toAtsign() != atSign.atSign) {
      _send(
        to: '@$forAtSign',
        key: key,
        value: null,
        operation: 'delete',
        messageType: 'key',
        isEncrypted: true,
        metadata: null,
      );
    }
    _data('$commitId');
  }

  String _storedKey(Map<String, String?> params) {
    if (params['atSign'] case final owner?
        when '@$owner'.toAtsign() != atSign.atSign) {
      throw _VerbError(
          'AT0016', 'Invalid key: sharedBy must be ${atSign.atSign}');
    }
    var key = '${params['atKey']}${atSign.atSign}';
    if (params['forAtSign'] case final forAtSign?) key = '@$forAtSign:$key';
    if (params['publicScope'] != null) key = 'public:$key';
    return key.toLowerCase();
  }

  Map<String, dynamic> _mergeMetadata(
    Map<String, String?> params,
    Map<String, dynamic>? existing,
  ) {
    final now = DateTime.now();
    final metadata = {...existing ?? atSign._newMetadata()}
      ..['updatedBy'] = atSign.atSign
      ..['updatedAt'] = _timestamp(now);
    for (final field in ['ttl', 'ttb', 'ttr']) {
      if (params[field] case final v?) metadata[field] = int.parse(v);
    }
    for (final field in ['ccd', 'isBinary', 'isEncrypted', 'immutable']) {
      if (params[field] case final v?) metadata[field] = v == 'true';
    }
    for (final field in [
      'dataSignature',
      'sharedKeyEnc',
      'pubKeyCS',
      'encoding',
      'encKeyName',
      'encAlgo',
      'ivNonce',
      'skeEncKeyName',
      'skeEncAlgo',
    ]) {
      if (params[field] case final v?) metadata[field] = v;
    }
    if (params['pubKeyHash'] case final hash?) {
      metadata['pubKeyHash'] = {
        'hash': hash,
        'hashingAlgo': params['hashingAlgo'],
      };
    }
    if (params['appMetadata'] case final encoded?) {
      metadata['appMetadata'] =
          jsonDecode(utf8.decode(base64Decode(encoded)));
    }
    if (metadata['ttl'] case final int ttl when ttl > 0) {
      metadata['expiresAt'] = _timestamp(now.add(Duration(milliseconds: ttl)));
    }
    if (metadata['ttb'] case final int ttb) {
      metadata['availableAt'] =
          _timestamp(now.add(Duration(milliseconds: ttb)));
    }
    if (metadata['ttr'] case final int ttr when ttr > 0) {
      metadata['refreshAt'] = _timestamp(now.add(Duration(seconds: ttr)));
    }
    return metadata;
  }

  void _notifyStatus(Map<String, String?> params) =>
      _data(atSign.sentStatus[params['notificationId']] ?? 'null');

  void _notify(Map<String, String?> params) {
    if (params['atSign'] case final owner?
        when '@$owner'.toAtsign() != atSign.atSign) {
      throw _VerbError(
        'AT0009',
        '@$owner is not authorized to send notification as ${atSign.atSign}',
      );
    }
    final atKey = params['atKey']!;
    final forAtSign = params['forAtSign'];
    final messageType = params['messageType'] ?? 'key';
    final String key;
    if (messageType == 'text') {
      key = '@$forAtSign:$atKey';
    } else if (atKey.startsWith('public')) {
      key = '$atKey${atSign.atSign}';
    } else {
      key = '@$forAtSign:$atKey${atSign.atSign}';
    }
    if (!_authorized(key.toLowerCase(), write: true)) {
      throw _VerbError(
        'AT0009',
        'UnAuthorized client in request : Connection with enrollment ID'
            ' ${enrollment!.id} is not authorized to notify key: $key',
      );
    }
    final operation = params['operation'] ?? 'update';
    final value = params['value'];
    final ttr = int.tryParse(params['ttr'] ?? '');
    final keepsTtr = (operation == 'update' && ttr != null && value != null) ||
        (operation == 'delete' && ttr != null);
    final ttln = int.tryParse(params['ttln'] ?? '') ?? 0;
    final pubKeyHash = params['pubKeyHash'];
    final appMetadata = params['appMetadata'];
    final id = params['id'] ?? Uuid().v4();
    final bool isEncrypted;
    if (atKey.startsWith('public')) {
      isEncrypted = false;
    } else if (messageType == 'text') {
      isEncrypted = params['isEncrypted'] == 'true';
    } else {
      isEncrypted = params['isEncrypted'] != 'false';
    }
    _send(
      id: id,
      to: '@$forAtSign',
      key: key,
      value: value,
      operation: operation,
      messageType: messageType,
      isEncrypted: isEncrypted,
      ttr: keepsTtr ? ttr : null,
      ccd: keepsTtr ? params['ccd'] == 'true' : null,
      metadata: {
        'ttr': keepsTtr ? ttr : null,
        'ttl': int.tryParse(params['ttl'] ?? '') ?? 0,
        'ttb': int.tryParse(params['ttb'] ?? '') ?? 0,
        'sharedKeyEnc': params['sharedKeyEnc'],
        'pubKeyCS': params['pubKeyCS'],
        'dataSignature': null,
        'encKeyName': params['encKeyName'],
        'encAlgo': params['encAlgo'],
        'ivNonce': params['ivNonce'],
        'skeEncKeyName': params['skeEncKeyName'],
        'skeEncAlgo': params['skeEncAlgo'],
        'availableAt': 'null',
        'expiresAt': _timestamp(DateTime.now().add(
          Duration(milliseconds: ttln > 0 ? ttln : 15 * 60 * 1000),
        )),
        'pubKeyHash': pubKeyHash == null
            ? null
            : jsonEncode({
                'hash': pubKeyHash,
                'hashingAlgo': params['hashingAlgo'],
              }),
        'appMetadata': appMetadata == null
            ? null
            : jsonDecode(utf8.decode(base64Decode(appMetadata))),
      },
    );
    if (atSign.deliverThenFail?.call(key) ?? false) {
      throw _VerbError('AT0011', 'the reply to notification $id was lost');
    }
    _data(id);
  }

  /// Delivers a notification from this connection's atSign to [to]'s
  /// atServer, recording whether it arrived.
  void _send({
    String? id,
    required String to,
    required String key,
    required String? value,
    required String operation,
    required String messageType,
    required bool isEncrypted,
    required Map<String, dynamic>? metadata,
    int? ttr,
    bool? ccd,
  }) {
    final notificationId = id ?? Uuid().v4();
    final recipient = atSign.server._find(to);
    atSign.sentStatus[notificationId] =
        recipient == null ? 'errored' : 'delivered';
    recipient?._receive(FakeNotification(
      id: notificationId,
      from: atSign.atSign,
      to: to.toAtsign(),
      key: key,
      value: value,
      operation: operation,
      messageType: messageType,
      isEncrypted: isEncrypted,
      metadata: metadata,
      ttr: ttr,
      ccd: ccd,
    ));
  }

  Map<String, dynamic> _notificationMetadata(Map<String, dynamic> stored) => {
        'ttr': stored['ttr'],
        'ttl': stored['ttl'] ?? 0,
        'ttb': stored['ttb'] ?? 0,
        'sharedKeyEnc': stored['sharedKeyEnc'],
        'pubKeyCS': stored['pubKeyCS'],
        'dataSignature': null,
        'encKeyName': stored['encKeyName'],
        'encAlgo': stored['encAlgo'],
        'ivNonce': stored['ivNonce'],
        'skeEncKeyName': stored['skeEncKeyName'],
        'skeEncAlgo': stored['skeEncAlgo'],
        'availableAt': '${stored['availableAt']}',
        'expiresAt': '${stored['expiresAt']}',
        'pubKeyHash': stored['pubKeyHash'] == null
            ? null
            : jsonEncode(stored['pubKeyHash']),
        'appMetadata': stored['appMetadata'],
      };

  void _monitor(Map<String, String?> params) {
    _monitorRegex = RegExp(params['regex'] ?? '.*');
    final since = int.tryParse(params['epochMillis'] ?? '');
    if (!atSign._monitors.contains(this)) atSign._monitors.add(this);
    if (since != null) {
      for (final n in atSign.received.where((n) => n.epochMillis > since)) {
        _deliver(n);
      }
    }
  }

  void _deliver(FakeNotification notification) {
    final regex = _monitorRegex;
    if (regex == null || isClosed) return;
    final key = notification.key.toLowerCase();
    if (!_authorized(key, write: false) && !_monitorsManage(key)) return;
    if (!notification.key.contains(regex) &&
        !notification.from.replaceFirst('@', '').contains(regex)) {
      return;
    }
    _socket.serverSends('notification: ${notification.toJson()}\n');
  }

  /// Whether this connection's monitor is sent [key], a `__manage` key: only
  /// when its enrollment holds `__manage` by name, as an atServer decides.
  bool _monitorsManage(String key) {
    final enrollment = this.enrollment!;
    return enrollment.status == 'approved' &&
        enrollment.namespaces.containsKey('__manage') &&
        key.endsWith('.__manage${atSign.atSign}');
  }

  Future<void> _enroll(String command, Map<String, String?> params) async {
    final Map<String, dynamic> body =
        jsonDecode(params['enrollParams'] ?? '{}');
    final namespace = params['listNamespace'] ?? '';
    switch (params['operation']) {
      case 'fetch':
        return _enrollFetch(body);
      case 'request':
        return _enrollRequest(body);
      case 'update':
        return _enrollUpdate(command, body);
      case 'list':
        return _enrollList(body);
      case 'listns':
        _requireNamespaceAccess(namespace, 'listns');
        return _data(jsonEncode([
          for (final e in atSign.enrollments.values)
            if (e.status == 'approved' && _accessFor(e, namespace) != null)
              {
                'enrollmentId': e.id,
                'access': _accessFor(e, namespace),
                'apkamPubKey': e.apkamPublicKey,
                'metadata': e.metadata,
              },
        ]));
      case 'infons':
        _requireNamespaceAccess(namespace, 'infons');
        final revoked = [
          for (final e in atSign.enrollments.values)
            if (e.revokedAt != null && _accessFor(e, namespace) != null) e,
        ]..sort((a, b) => a.revokedAt!.compareTo(b.revokedAt!));
        final holders = revoked.where((e) => e.revokedAsKeyHolder);
        return _data(jsonEncode({
          'lastRevokedAt': revoked.lastOrNull?.revokedAt!.toIso8601String(),
          'lastKeyHolderRevokedAt':
              holders.lastOrNull?.revokedAt!.toIso8601String(),
        }));
      case 'link':
        return _enrollLink(body);
      case 'approve':
        return _enrollDecide(body, approve: true);
      case 'deny':
        return _enrollDecide(body, approve: false);
    }
    atSign.server.unhandled.add(command);
    throw _VerbError('AT0003', 'fake atServer has no handler for: $command');
  }

  /// `enroll:link`, as an atServer answers it: the links stored on the keys
  /// an approved enrollment's `_apsk` lists, one per kid, all or none.
  ///
  /// Checks each link's structure and never its signature, and replaces a
  /// stored link only when the request's `expect` equals it. The caller is
  /// the enrollment itself, or one that may approve it.
  void _enrollLink(Map<String, dynamic> body) {
    final id = (body['enrollmentId'] as String?)?.trim().toLowerCase();
    final target = atSign.enrollments[id];
    if (target == null) {
      throw _VerbError('AT0011', 'enroll:link: enrollment $id does not exist');
    }
    final caller = enrollment!;
    if (caller != target && !_mayApprove(caller, target)) {
      throw _VerbError('AT0009', 'Failed to link enrollment id: $id');
    }
    if (target.status != 'approved') {
      throw _VerbError('AT0011', 'enroll:link: enrollment $id is'
          ' ${target.status}, and only an approved enrollment takes links');
    }
    final record = atSign.recordAt(target._apskKey);
    final listed = _listedKeys(record?.value);
    final stored = target.apskLinks;
    final requested = body['links'];
    if (requested is! Map) {
      throw _VerbError('AT0022', 'enroll:link: links are mandatory');
    }
    final written = <String, Object?>{};
    for (final MapEntry(key: kid, value: request) in requested.entries) {
      final key = listed[kid];
      if (key == null || _sameKeyMaterial(key.pub, target.apkamPublicKey)) {
        throw _VerbError('AT0022', 'enroll:link: $id advertises no key $kid'
            ' that can take a link; an authentication key takes none');
      }
      if (!_isPaddedBase64(key.pub)) {
        throw _VerbError('AT0022', 'enroll:link: the key $kid is not spelt'
            ' in padded standard base64, so it takes no link');
      }
      final link = request is Map ? request['link'] : null;
      if (utf8.encode(jsonEncode(link)).length > _maxLinkBytes) {
        throw _VerbError(
            'AT0022', 'enroll:link: the link for $kid is over $_maxLinkBytes'
            ' bytes encoded');
      }
      final payload = _payloadOf(link);
      final named = payload?['enrollmentId'];
      if (payload == null ||
          named is! String ||
          named.trim().toLowerCase() != id ||
          payload['kid'] != kid ||
          payload['alg'] != key.alg ||
          payload['pub'] != key.pub) {
        throw _VerbError('AT0022', 'enroll:link: the link for $kid does not'
            ' name enrollment $id and that key');
      }
      if (!_jsonEquals((request as Map)['expect'], stored[kid])) {
        throw _VerbError('AT0032', 'enroll:link: the link stored for $kid is'
            ' not the one this request expects; read it again');
      }
      written[kid] = link;
    }
    if (record == null) {
      throw _VerbError('AT0011', 'Internal server exception');
    }
    final metadata = record.metadata;
    final appMetadata = metadata['appMetadata'];
    metadata['appMetadata'] = {
      'providerId': 'legacy',
      if (appMetadata is Map) ...appMetadata,
      'apskLinks': {...stored, ...written},
    };
    _data(jsonEncode({'enrollmentId': id, 'linked': written.keys.toList()}));
  }

  /// Whether [caller] may approve [target]: it holds `__manage` itself, and
  /// every namespace [target] holds at that access or wider.
  bool _mayApprove(FakeEnrollment caller, FakeEnrollment target) =>
      caller.status == 'approved' &&
      caller.namespaces.containsKey('__manage') &&
      target.namespaces.isNotEmpty &&
      target.namespaces.entries.every((held) {
        final access = _accessFor(caller, held.key);
        return access != null && access.contains(held.value);
      });

  Future<void> _enrollFetch(Map<String, dynamic> body) async {
    final fault = atSign.enrollFetchFault;
    if (fault != null) {
      await Future.delayed(fault.delay);
      if (fault.error != null) throw _VerbError('AT0011', fault.error!);
    }
    final id = (body['enrollmentId'] as String?)?.trim().toLowerCase();
    final target = atSign.enrollments[id];
    if (target == null) {
      throw _VerbError(
        'AT0015',
        'key not found : $id.new.enrollments.__manage${atSign.atSign}'
            ' does not exist in keystore',
      );
    }
    if (target != enrollment && enrollment!.namespaces['__manage'] == null) {
      throw _VerbError(
        'AT0009',
        'The approving enrollment does not have access to "__manage"'
            ' namespace',
      );
    }
    _data(jsonEncode({
      'appName': target.appName,
      'deviceName': target.deviceName,
      'namespace': fault == null ? target.namespaces : fault.namespace,
      'encryptedAPKAMSymmetricKey': null,
      'status': target.status,
      'expiresAt': null,
      'metadata': target.metadata,
    }));
  }

  /// A connection's own enrollment asking to be replaced by one with a
  /// stronger key, which the atServer approves at once.
  void _enrollRequest(Map<String, dynamic> body) {
    final predecessor = enrollment!;
    final apkamPublicKey = body['apkamPublicKey'] as String?;
    if (body['appName'] == null ||
        body['deviceName'] == null ||
        apkamPublicKey == null) {
      throw _VerbError('AT0022',
          'appName, deviceName and apkamPublicKey are mandatory');
    }
    if (body['apsk'] != null && body['apskLegacy'] != null) {
      throw _VerbError('AT0022', 'apsk and apskLegacy are exclusive');
    }
    if (atSign.enrollments.values
        .any((e) => e.apkamPublicKey == apkamPublicKey)) {
      throw _VerbError(
          'AT0032', 'apkamPublicKey is held by another enrollment');
    }
    final requested = body['namespaces'] as Map<String, dynamic>?;
    final String? refusal = switch (predecessor) {
      _ when predecessor.status != 'approved' => 'is not approved',
      _ when predecessor.namespaces.isEmpty => 'has no namespaces',
      _ when predecessor.retrofitPredecessor != null =>
        'is itself a replacement',
      _ when !predecessor._isRoot &&
              atSign.enrollments.values.any((e) =>
                  e.retrofitPredecessor == predecessor &&
                  e.predecessorSettledAt != null) =>
        'has already been replaced',
      _ when requested != null &&
              !(requested.length == predecessor.namespaces.length &&
                  requested.entries.every(
                      (r) => predecessor.namespaces[r.key] == r.value)) =>
        'grants differ from those requested',
      _ => null,
    };
    if (refusal != null) {
      throw _VerbError(
          'AT0009', 'Enrollment ${predecessor.id} $refusal');
    }
    final successor = FakeEnrollment._(
      atSign,
      Uuid().v4(),
      appName: body['appName'],
      deviceName: body['deviceName'],
      namespaces: Map.of(predecessor.namespaces),
      apkamPublicKey: apkamPublicKey,
      signingAlgo: body['signingAlgo'] ?? 'rsa2048',
      retrofitPredecessor: predecessor,
      metadata: body['metadata'],
    );
    atSign.enrollments[successor.id] = successor;
    _publishApsk(successor, body);
    _data(jsonEncode({'enrollmentId': successor.id, 'status': 'approved'}));
  }

  void _publishApsk(FakeEnrollment e, Map<String, dynamic> body) {
    final value = body['apskLegacy'] ??
        (body['apsk'] == null ? null : jsonEncode(body['apsk']));
    if (value == null) return;
    atSign._store('public:_apsk.${e.id}.a.__e${atSign.atSign}',
        FakeRecord(value, atSign._newMetadata()));
  }

  static final RegExp _cramCommand = RegExp(r'^cram:(.+)$');

  /// `cram:`, the digest of the atSign's CRAM secret and this connection's
  /// challenge.
  void _cramIn(String digest) {
    final secret = atSign.cramSecret;
    final challenge = _challenge;
    _challenge = null;
    if (secret == null ||
        challenge == null ||
        SHA512HashingAlgo().hash(utf8.encode('$secret$challenge')) != digest) {
      throw _VerbError('AT0401', 'Exception: cram authentication failed');
    }
    _cram = true;
    _data('success');
  }

  /// The enrollment an activation sends on its CRAM connection, approved at
  /// once as the atSign's first and granted `__manage` and every namespace
  /// on top of any it names, as an atServer grants it.
  void _enrollActivation(Map<String, dynamic> body) {
    final apkamPublicKey = body['apkamPublicKey'] as String?;
    if (apkamPublicKey == null) {
      throw _VerbError('AT0022', 'apkamPublicKey is mandatory');
    }
    final namespaces = {
      ...?(body['namespaces'] as Map?)?.cast<String, String>(),
      '__manage': 'rw',
      '*': 'rw',
    };
    final first = FakeEnrollment._(
      atSign,
      Uuid().v4(),
      appName: body['appName'] ?? '',
      deviceName: body['deviceName'] ?? '',
      namespaces: namespaces,
      apkamPublicKey: apkamPublicKey,
      signingAlgo: body['signingAlgo'] ?? 'rsa2048',
      metadata: body['metadata'],
    );
    atSign
      ..enrollments[first.id] = first
      ..firstEnrollment = first;
    _publishApsk(first, body);
    _data(jsonEncode({'enrollmentId': first.id, 'status': 'approved'}));
  }

  /// An enrollment request presenting a passcode on a connection that has
  /// not authenticated, filed as pending.
  Future<void> _enrollPasscodeRequest(Map<String, dynamic> body) async {
    if (!atSign.passcodes.contains(body['otp'])) {
      throw _VerbError('AT0011', 'invalid otp');
    }
    final apkamPublicKey = body['apkamPublicKey'] as String?;
    final namespaces = (body['namespaces'] as Map?)?.cast<String, String>();
    if (body['appName'] == null ||
        body['deviceName'] == null ||
        apkamPublicKey == null ||
        namespaces == null ||
        namespaces.isEmpty) {
      throw _VerbError('AT0022',
          'appName, deviceName, namespaces and apkamPublicKey are mandatory');
    }
    final request = FakeEnrollment._(
      atSign,
      Uuid().v4(),
      appName: body['appName'],
      deviceName: body['deviceName'],
      namespaces: namespaces,
      apkamPublicKey: apkamPublicKey,
      signingAlgo: body['signingAlgo'] ?? 'rsa2048',
      metadata: body['metadata'],
      encryptedApkamSymmetricKey: body['encryptedAPKAMSymmetricKey'],
    )
      ..status = 'pending'
      .._request = body;
    atSign.enrollments[request.id] = request;
    atSign._receive(FakeNotification(
      id: Uuid().v4(),
      from: atSign.atSign,
      to: atSign.atSign,
      key: '${request.id}.new.enrollments.__manage${atSign.atSign}',
      value: jsonEncode({
        'appName': request.appName,
        'deviceName': request.deviceName,
        'namespace': namespaces,
        'encryptedAPKAMSymmetricKey': request.encryptedApkamSymmetricKey,
      }),
      operation: 'update',
      messageType: 'key',
      isEncrypted: false,
      metadata: null,
    ));
    await atSign.onEnrollmentRequest?.call(request);
    _data(jsonEncode({'enrollmentId': request.id, 'status': 'pending'}));
  }

  /// A pending enrollment approved, storing the keys the approver encrypted
  /// for it and publishing its `_apsk`, or denied.
  void _enrollDecide(Map<String, dynamic> body, {required bool approve}) {
    final id = (body['enrollmentId'] as String?)?.trim().toLowerCase();
    final target = atSign.enrollments[id];
    if (target == null || target.status != 'pending') {
      throw _VerbError('AT0011', 'Enrollment $id is not pending');
    }
    if (!_mayApprove(enrollment!, target)) {
      throw _VerbError('AT0009', 'Enrollment ${enrollment!.id} may not decide $id');
    }
    if (!approve) {
      target.status = 'denied';
      return _data(jsonEncode({'enrollmentId': target.id, 'status': 'denied'}));
    }
    target._approvedKeys
      ..['default_enc_private_key'] = {
        'value': body['encryptedDefaultEncryptionPrivateKey'],
        'iv': body[AtConstants.apkamEncryptionPrivateKeyIV],
      }
      ..['default_self_enc_key'] = {
        'value': body[AtConstants.apkamEncryptedDefaultSelfEncryptionKey],
        'iv': body[AtConstants.apkamSelfEncryptionKeyIV],
      };
    target.status = 'approved';
    _publishApsk(target, target._request ?? const {});
    _data(jsonEncode({'enrollmentId': target.id, 'status': 'approved'}));
  }

  static final RegExp _keysGet = RegExp(
      r'^keys:get:keyName:[^.]+\.(default_enc_private_key|default_self_enc_key)'
      r'\.__manage@');

  /// `keys:get` for one of the keys an approval encrypted for this
  /// connection's own enrollment.
  void _keysGetOwn(String name) {
    final value = enrollment!._approvedKeys[name];
    if (value == null) {
      throw _VerbError('AT0015', 'key not found : $name');
    }
    _data(jsonEncode(value));
  }

  /// An unauthenticated `lookup`, which an atServer answers for this atSign's
  /// public records alone.
  void _publicLookup(Map<String, String?> params) {
    final owner = '@${params['atSign']}'.toAtsign();
    final key = 'public:${params['atKey']}$owner'.toLowerCase();
    if (owner != atSign.atSign) {
      throw _VerbError('AT0401', 'Command cannot be executed without auth');
    }
    _answerLookup(params['operation'], key, atSign.recordAt(key));
  }

  void _enrollUpdate(String command, Map<String, dynamic> body) {
    final id = (body['enrollmentId'] as String?)?.trim().toLowerCase();
    final self = enrollment!;
    if (id != self.id) {
      throw _VerbError(
          'AT0011', 'enroll:update may change only the caller\'s enrollment');
    }
    if (self.status != 'approved') {
      throw _VerbError('AT0011', 'Enrollment $id is not approved');
    }
    if (body['namespaces'] != null) {
      throw _VerbError('AT0022', 'enroll:update cannot change namespaces');
    }
    if (body['apkamPublicKey'] != null || body['signingAlgo'] != null) {
      atSign.server.unhandled.add(command);
      throw _VerbError('AT0003',
          'fake atServer does not model changing an enrollment\'s key');
    }
    final metadata = body['metadata'] as Map<String, dynamic>?;
    if (metadata == null &&
        body['apsk'] == null &&
        body['apskLegacy'] == null) {
      throw _VerbError('AT0022', 'enroll:update has nothing to update');
    }
    if (metadata != null) self.metadata = {...?self.metadata, ...metadata};
    _publishApsk(self, body);
    _data(jsonEncode({'enrollmentId': self.id, 'status': 'approved'}));
  }

  void _enrollList(Map<String, dynamic> body) {
    final caller = enrollment!;
    final manages = caller.namespaces.containsKey('__manage');
    final statuses =
        (body['enrollmentStatusFilter'] as List?)?.cast<String>();
    final listed = manages
        ? atSign.enrollments.values
            .where((e) => statuses == null || statuses.contains(e.status))
        : [caller];
    final full = !manages || caller.namespaces['__manage']!.contains('w');
    _data(jsonEncode({
      for (final e in listed) e._recordKey: full ? e._record() : e._roster(),
    }));
  }

  void _requireNamespaceAccess(String namespace, String operation) {
    final caller = enrollment!;
    if (namespace.isEmpty) {
      throw _VerbError(
          'AT0022', 'namespace is required for enroll:$operation');
    }
    if (caller.status != 'approved') {
      throw _VerbError('AT0009', 'Caller enrollment is not in approved state');
    }
    if (_accessFor(caller, namespace) == null ||
        (namespace == '__manage' &&
            !caller.namespaces.containsKey('__manage'))) {
      throw _VerbError('AT0009',
          'Caller enrollment is not authorised for namespace "$namespace"');
    }
  }

  /// The access [e] holds over [namespace]: an exact or parent-segment grant,
  /// else its `*` grant.
  String? _accessFor(FakeEnrollment e, String namespace) {
    for (final MapEntry(key: ns, value: access) in e.namespaces.entries) {
      if (ns == '*') continue;
      if (ns == namespace || namespace.endsWith('.$ns')) return access;
    }
    return e.namespaces['*'];
  }

  void _scan(String command, Map<String, String?> params) {
    final forAtSign = params['forAtSign'];
    if (params['commitLog'] != null || params['page'] != null) {
      atSign.server.unhandled.add(command);
      throw _VerbError('AT0003', 'fake atServer has no handler for: $command');
    }
    final regex = params['regex'] == null ? null : RegExp(params['regex']!);
    // NOTE: as an atServer answers a scan of another atSign's records: those
    // it shares with the scanner, each named without the scanner's prefix.
    if (forAtSign != null && forAtSign.toAtsign() != atSign.atSign) {
      final String sharedWithMe = '${atSign.atSign}:';
      _data(jsonEncode([
        for (final MapEntry(:key, value: record)
            in atSign.server[forAtSign]._keyStore.entries)
          if (record.isActive &&
              key.startsWith(sharedWithMe) &&
              (regex == null || regex.hasMatch(key)))
            key.replaceAll(sharedWithMe, ''),
      ]));
      return;
    }
    final showHidden = params['showhidden'] == 'true';
    final caller = enrollment!;
    bool hidden(String key) =>
        !(showHidden && (key.startsWith('public:__') || key.startsWith('_'))) &&
        (key.startsWith('private:') ||
            key.startsWith('privatekey:') ||
            key.startsWith('public:_') ||
            key.startsWith('_'));
    bool visible(String key) {
      if (key.startsWith('public:')) return true;
      if (caller.namespaces.isEmpty || caller.status != 'approved') {
        return false;
      }
      if (caller.namespaces.containsKey('*')) {
        return !_isForeignReserved(key, caller);
      }
      return key.contains('.') && _authorized(key, write: false);
    }

    _data(jsonEncode([
      for (final MapEntry(:key, value: record) in atSign._keyStore.entries)
        if (record.isActive &&
            (regex == null || regex.hasMatch(key)) &&
            !hidden(key) &&
            visible(key))
          key,
    ]));
  }

  bool _isForeignReserved(String key, FakeEnrollment caller) {
    final m = RegExp(r'(?:^|[.:])([^.:]+)\.[ard]\.__e@').firstMatch(key);
    return m != null && m.group(1) != caller.id;
  }


  /// Whether this connection's enrollment may read or write [key], decided as
  /// an atServer decides it: a grant on the key's last label, else the first
  /// listed grant its name ends with after a dot, else `*`.
  bool _authorized(String key, {required bool write}) {
    final enrollment = this.enrollment!;
    if (enrollment.status != 'approved') return false;
    final owner = atSign.atSign;
    final body = key.substring(0, key.lastIndexOf('@'));
    final name =
        body.contains(':') ? body.substring(body.lastIndexOf(':') + 1) : body;
    final reserved =
        RegExp(r'^(?:[^.]+\.)?([^.]+)\.[ard]\.__e$').firstMatch(name);
    if (reserved != null && reserved.group(1) != enrollment.id) {
      return !write && key.startsWith('public:');
    }
    bool writesAnywhere() => enrollment.namespaces.values.contains('rw');
    bool isRoot() =>
        enrollment.namespaces['*'] == 'rw' &&
        enrollment.namespaces['__manage'] == 'rw';
    if (RegExp('^@[^:]+:shared_key$owner\$').hasMatch(key) ||
        RegExp('^shared_key\\.[^.@]+$owner\$').hasMatch(key)) {
      return write ? writesAnywhere() : true;
    }
    if (key == 'public:publickey$owner' ||
        key == 'public:signing_publickey$owner') {
      return write ? isRoot() : true;
    }
    if (!name.contains('.')) return writesAnywhere() || !write;
    final namespace = name.substring(name.indexOf('.') + 1);
    final grants = {
      '__atserver': 'r',
      ...enrollment.namespaces,
      '${enrollment.id}.a.__e': 'rw',
    };
    final lastLabel = name.substring(name.lastIndexOf('.') + 1);
    String? access =
        lastLabel == '*' || lastLabel == '__manage' ? null : grants[lastLabel];
    if (access == null) {
      for (final MapEntry(key: granted, value: level) in grants.entries) {
        if (granted == '*' || granted == '__manage') continue;
        if ('.$namespace'.endsWith('.$granted')) {
          access = level;
          break;
        }
      }
    }
    if (access == null &&
        namespace != '__manage' &&
        !namespace.endsWith('.__manage')) {
      access = grants['*'];
    }
    if (access == null) return false;
    return access.contains(write ? 'w' : 'r');
  }

  void _close() => _socket.destroy();

  void _data(String value) {
    if (_batching) {
      _batched = value;
      return;
    }
    _socket.serverSends('data:$value\n$_prompt');
  }

  bool _batching = false;
  String? _batched;

  /// `batch`, as an atServer answers it: one entry per listed command, by id,
  /// holding its data or its error. Each entry is recorded, held, failed and
  /// served as the same command sent alone would be; only `plookup`, `update`
  /// and `notify` are served, and any other entry is answered AT0003.
  Future<void> _batch(Map<String, String?> params) async {
    final answers = [];
    for (final request in jsonDecode(params['json']!) as List) {
      final String command = request['command'];
      commands.add(command);
      final Future<void>? hold = atSign.holdCommand?.call(command);
      if (hold != null) {
        await hold;
        if (isClosed) return;
      }
      if (enrollment!.status != 'approved') {
        _close();
        return;
      }
      Map<String, Object?> response;
      _batching = true;
      try {
        if (atSign.failCommand?.call(command) ?? false) {
          throw _VerbError('AT0011', 'the atServer failed to serve $command');
        }
        if (_match(VerbSyntax.plookup, command) case final p?) {
          _plookup(p);
        } else if (_match(VerbSyntax.update, command) case final p?) {
          _update(p);
        } else if (_match(VerbSyntax.notify, command) case final p?) {
          _notify(p);
        } else {
          atSign.server.unhandled.add(command);
          throw _VerbError('AT0003', command);
        }
        response = {'data': _batched};
      } on _VerbError catch (e) {
        response = {'error_code': e.code, 'error_message': e.description};
      } finally {
        _batching = false;
      }
      answers.add({'id': request['id'], 'response': response});
    }
    _data(jsonEncode(answers));
  }

  void _error(String code, String description) => _socket.serverSends(
        'error:${jsonEncode({
          'errorCode': code,
          'errorDescription': description,
        })}\n$_prompt',
      );

  void _plainError(String code, String description) =>
      _socket.serverSends('error:$code:$description\n$_prompt');
}

/// The longest link `enroll:link` stores, measured on its JSON encoding.
const _maxLinkBytes = 16 * 1024;

/// The keys an `_apsk` value lists by kid, as an atServer reads it: a bare
/// value is one rsa2048 key under its kid, and the list form each entry
/// with a string kid, alg and pub, less any kid listed twice.
Map<String, ({String alg, String pub})> _listedKeys(String? value) {
  final text = value?.trim() ?? '';
  if (text.isEmpty) return const {};
  if (!text.startsWith('{')) {
    final kid = _kidOf(text);
    return kid == null ? const {} : {kid: (alg: 'rsa2048', pub: text)};
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const {};
  }
  final entries = decoded is Map ? decoded['keys'] : null;
  if (entries is! List) return const {};
  final keys = <String, ({String alg, String pub})>{};
  final repeated = <String>{};
  for (final entry in entries) {
    if (entry is! Map) continue;
    final (kid, alg, pub) = (entry['kid'], entry['alg'], entry['pub']);
    if (kid is! String || alg is! String || pub is! String) continue;
    if (keys.containsKey(kid)) repeated.add(kid);
    keys[kid] = (alg: alg, pub: pub);
  }
  return keys..removeWhere((kid, _) => repeated.contains(kid));
}

/// The kid of the base64 public key [pub]: the first 8 bytes of its
/// SHA-256, in hex; null when [pub] is not base64.
String? _kidOf(String pub) {
  try {
    return const DartSha256()
        .hashSync(base64Decode(pub))
        .bytes
        .take(8)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  } on FormatException {
    return null;
  }
}

/// The payload [link] signs: base64url JSON on a chain link, an object on a
/// root link; null when it carries neither.
Map<String, dynamic>? _payloadOf(Object? link) {
  if (link is! Map) return null;
  final payload = link['payload'];
  if (payload is Map) return Map<String, dynamic>.from(payload);
  if (payload is! String) return null;
  try {
    final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(payload))));
    return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
  } on FormatException {
    return null;
  }
}

/// Whether [pub] is non-empty, padded standard base64 that encodes back to
/// itself.
bool _isPaddedBase64(String pub) {
  try {
    return pub.isNotEmpty && base64Encode(base64Decode(pub)) == pub;
  } on FormatException {
    return false;
  }
}

/// Whether two base64 spellings decode to the same bytes, or, where either
/// does not decode, are the same trimmed text.
bool _sameKeyMaterial(String a, String b) {
  try {
    final (x, y) = (base64Decode(a.trim()), base64Decode(b.trim()));
    return x.length == y.length &&
        Iterable.generate(x.length).every((i) => x[i] == y[i]);
  } on FormatException {
    return a.trim() == b.trim();
  }
}

/// Whether two decoded JSON values are equal, maps compared by key.
bool _jsonEquals(Object? a, Object? b) => switch ((a, b)) {
      (Map a, Map b) => a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && _jsonEquals(a[k], b[k])),
      (List a, List b) => a.length == b.length &&
          Iterable.generate(a.length).every((i) => _jsonEquals(a[i], b[i])),
      _ => a == b,
    };

class _VerbError implements Exception {
  _VerbError(this.code, this.description, {this.plain = false});

  final String code;
  final String description;
  final bool plain;
}

String _timestamp(DateTime time) => time.toUtc().toString();

DateTime? _parse(Object? timestamp) =>
    timestamp is String ? DateTime.tryParse(timestamp) : null;

Map<String, dynamic> _withoutNulls(Map<String, dynamic> map) => {
      for (final MapEntry(:key, :value) in map.entries)
        if (value != null)
          key: value is Map<String, dynamic> ? _withoutNulls(value) : value,
    };

/// A [SecureSocket] a [FakeConnection] drives, over a real single-subscription
/// stream so pause, resume, done and error are real events.
class _FakeSocket implements SecureSocket {
  _FakeSocket(this._onWrite);

  final void Function(String data) _onWrite;
  final StreamController<Uint8List> _inbound = StreamController<Uint8List>();
  bool _destroyed = false;

  void serverSends(String data) {
    if (_destroyed || _inbound.isClosed) return;
    _inbound.add(Uint8List.fromList(utf8.encode(data)));
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _inbound.stream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  Stream<R> cast<R>() => _inbound.stream.cast<R>();

  @override
  void write(Object? object) => _record('$object');

  @override
  void writeln([Object? object = '']) => _record('$object\n');

  @override
  void add(List<int> data) => _record(utf8.decode(data));

  void _record(String data) {
    if (_destroyed) {
      throw SocketException('write to a socket the client destroyed');
    }
    // NOTE delivered on a later turn, as a real socket would, so a handler
    // can't run inside the client's write call.
    scheduleMicrotask(() => _onWrite(data));
  }

  @override
  Future<void> flush() async {}

  @override
  void destroy() {
    _destroyed = true;
    if (!_inbound.isClosed) _inbound.close();
  }

  @override
  Future<void> close() async => destroy();

  @override
  Future get done => _inbound.done;

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get remotePort => 6464;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(
        '_FakeSocket does not implement ${invocation.memberName}',
      );
}

class _FakeTransportFactory implements AtTransportFactory {
  _FakeTransportFactory(this._server);

  final FakeAtServer _server;

  @override
  Future<AtTransport> connect(
    String host,
    String port, {
    Duration? timeout,
  }) async =>
      SecureSocketTransport(_server._connect(host, port)._socket);
}

/// A [FakeAtServer]'s public records served over HTTP, as one process sees
/// them: [asked] is every path it was asked for, oldest first.
class FakeHttpSurface {
  FakeHttpSurface._(this._server, this._http) {
    _http.listen(_handle);
  }

  final FakeAtServer _server;
  final HttpServer _http;
  final List<HttpRequest> _unanswered = [];

  final List<String> asked = [];

  /// Finds every atSign on this surface.
  late final SecondaryAddressFinder addressFinder = _LoopbackFinder(_http.port);

  void _handle(HttpRequest request) async {
    asked.add(request.uri.path);
    final [atSign, key] = request.uri.pathSegments.length == 2
        ? request.uri.pathSegments
        : const ['', ''];
    final owner = _server._find(atSign);
    if (owner != null && owner.silent) {
      _unanswered.add(request);
      return;
    }
    if (owner != null && owner.unreachable) {
      (await request.response.detachSocket()).destroy();
      return;
    }
    if (owner != null && owner.predatesHttp) {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.write('error:AT0003-Invalid syntax\n');
      await socket.flush();
      socket.destroy();
      return;
    }
    final record = owner?.recordAt('public:$key${owner.atSign}');
    final response = request.response;
    if (record == null || !record.isActive) {
      response
        ..statusCode = HttpStatus.notFound
        ..write('404 Not Found');
    } else {
      response.write(record.value);
    }
    await response.close();
  }

  Future<void> close() async {
    for (final request in _unanswered) {
      (await request.response.detachSocket()).destroy();
    }
    await _http.close(force: true);
  }
}

class _LoopbackFinder extends SecondaryAddressFinder {
  _LoopbackFinder(this._port);

  final int _port;

  @override
  Future<SecondaryAddress> findSecondary(
    String atSign, {
    Duration? timeout,
  }) async =>
      SecondaryAddress(InternetAddress.loopbackIPv4.address, _port);
}

class _FakeAddressFinder extends SecondaryAddressFinder {
  _FakeAddressFinder(this._server);

  final FakeAtServer _server;

  @override
  Future<SecondaryAddress> findSecondary(
    String atSign, {
    Duration? timeout,
  }) async {
    final target = _server[atSign];
    if (target.answerNoAtServer > 0) {
      target.answerNoAtServer--;
      target.lookupsUnanswered++;
      throw SecondaryNotFoundException(
        CacheableSecondaryAddressFinder.getNotFoundExceptionMessage(atSign),
      );
    }
    return SecondaryAddress(FakeAtServer._host, target.port);
  }
}

class _FakeServiceFactory extends ServiceFactoryWithNoOpSyncService {
  _FakeServiceFactory(this._server);

  final FakeAtServer _server;

  @override
  Future<NotificationService> notificationService(
    AtClient atClient, {
    SecondaryAddressFinder? secondaryAddressFinder,
  }) =>
      super.notificationService(
        atClient,
        secondaryAddressFinder: _server.addressFinder,
      );
}
