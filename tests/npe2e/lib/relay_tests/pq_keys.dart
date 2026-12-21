import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// The base64 public key of the active ML-DSA-65 signing key of the
/// enrollment a keyfile [keyfile] belongs to, or null when it holds none.
String? mldsa65SigningKey(Map<String, Object?> keyfile) {
  final Object? enrollmentId = keyfile['enrollmentId'];
  final Object? enrollments = keyfile['enrollments'];
  if (enrollmentId is! String || enrollments is! List) return null;
  for (final Object? enrollment in enrollments) {
    if (enrollment case {
      'enrollmentId': final String id,
      'keys': final List<Object?> keys,
    } when id == enrollmentId) {
      for (final Object? key in keys) {
        if (key case {'material': final List<Object?> material}) {
          final bool signs = material.any(
            (m) =>
                m is Map &&
                m['role'] == 'privateSigning' &&
                m['algorithm'] == 'mldsa65' &&
                m['status'] == 'active',
          );
          if (!signs) continue;
          for (final Object? m in material) {
            if (m case {
              'role': 'publicVerification',
              'algorithm': 'mldsa65',
              'bytes': final String bytes,
            }) {
              return bytes;
            }
          }
        }
      }
    }
  }
  return null;
}

/// Whether the `_apsk` record value [record] offers [publicKey], base64, as
/// an ML-DSA-65 signing key.
bool apskOffersMldsa65(String record, String publicKey) {
  try {
    if (jsonDecode(record) case {'keys': final List<Object?> keys}) {
      final List<int> wanted = base64.decode(publicKey);
      return keys.any(
        (key) =>
            key is Map &&
            key['use'] == 'sign' &&
            key['alg'] == 'mldsa65' &&
            key['pub'] is String &&
            _sameBytes(base64.decode(key['pub'] as String), wanted),
      );
    }
    return false;
  } on FormatException {
    return false;
  }
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Why the keyfile [keysFile] of [atSign] does not hold an ML-DSA-65 client
/// data signing key its enrollment's published `_apsk` record offers, or
/// null when it does. Asks [atSign]'s atServer, found through [rootDomain],
/// without authenticating, each step within [timeout].
Future<String?> pqActiveKeysFailure({
  required String atSign,
  required File keysFile,
  required String rootDomain,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final Map<String, Object?> keyfile =
      jsonDecode(await keysFile.readAsString()) as Map<String, Object?>;
  final String? publicKey = mldsa65SigningKey(keyfile);
  if (publicKey == null) {
    return '$atSign\'s keyfile holds no active ML-DSA-65 client data signing key';
  }
  final String record = '_apsk.${keyfile['enrollmentId']}.a.__e$atSign';
  final String? value;
  try {
    value = await unauthenticatedLookup(
      atSign: atSign,
      key: record,
      rootDomain: rootDomain,
      timeout: timeout,
    );
  } catch (e) {
    return 'looking up public:$record failed: $e';
  }
  if (value == null) return 'public:$record is not published';
  if (!apskOffersMldsa65(value, publicKey)) {
    return 'public:$record does not offer $atSign\'s ML-DSA-65 key';
  }
  return null;
}

/// The value of the public record [key] (`<name>@<atSign>`), or null when
/// [atSign]'s atServer, found through the atDirectory [rootDomain]
/// (`host[:port]`), does not hold it.
Future<String?> unauthenticatedLookup({
  required String atSign,
  required String key,
  required String rootDomain,
  required Duration timeout,
}) async {
  final (String rootHost, int rootPort) = _hostPort(rootDomain, 64);
  final String address = await _exchange(
    rootHost,
    rootPort,
    '${atSign.substring(1)}\n',
    timeout,
    firstLine: true,
  );
  if (address.trim() == 'null' || address.trim().isEmpty) {
    throw Exception('the atDirectory has no atServer for $atSign');
  }
  final (String host, int port) = _hostPort(
    address.trim().replaceFirst('@', ''),
    0,
  );
  final String reply = await _exchange(
    host,
    port,
    'lookup:$key\n',
    timeout,
    firstLine: false,
  );
  final String line = reply.trim();
  if (line == 'data:null') return null;
  if (line.startsWith('data:')) return line.substring('data:'.length);
  if (line.startsWith('error:')) {
    if (line.contains('AT0015') || line.contains('KeyNotFound')) return null;
    throw Exception(line);
  }
  throw Exception('unexpected reply "$line"');
}

(String, int) _hostPort(String value, int defaultPort) {
  final int colon = value.lastIndexOf(':');
  if (colon < 0) return (value, defaultPort);
  return (value.substring(0, colon), int.parse(value.substring(colon + 1)));
}

Future<String> _exchange(
  String host,
  int port,
  String request,
  Duration timeout, {
  required bool firstLine,
}) async {
  final SecureSocket socket = await SecureSocket.connect(
    host,
    port,
    timeout: timeout,
    onBadCertificate: (_) => true,
  );
  try {
    final StreamIterator<String> lines = StreamIterator(
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .map((line) => line.replaceFirst(RegExp(r'^@+'), '').trim())
          .where((line) => line.isNotEmpty),
    );
    socket.write(request);
    while (await lines.moveNext().timeout(timeout)) {
      final String line = lines.current;
      if (firstLine) return line;
      if (line.startsWith('data:') || line.startsWith('error:')) return line;
    }
    throw Exception('$host:$port closed without answering');
  } finally {
    socket.destroy();
  }
}
