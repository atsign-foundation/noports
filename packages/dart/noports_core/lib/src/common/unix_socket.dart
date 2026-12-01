import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:posix/posix.dart' show chmod;

/// Proof-of-concept support for unix domain sockets at either end of an npt
/// tunnel.
///
/// A unix socket is carried in the existing "host" fields as
/// `unix:<path>` with a port of 0, so nothing changes on the wire:
/// - entry (client) side: the local host the srv binds
/// - exit (daemon) side: the requested host the srv connects to, which must
///   be listed exactly, as `unix:<path>`, in permit-open
///
/// The grammar of a host, and of a permit-open entry, is:
/// - `unix:/<rest of an absolute path>` is a unix socket, and everything
///   after `unix:` is its path, colons included
/// - anything else which starts `<scheme>:/` or `<scheme>:\` is an endpoint
///   of a kind this version does not know (`npipe:` is reserved for Windows
///   named pipes) and is refused, never read as a host and a port
/// - everything else is a network host, or `host:port`. No host name has a
///   `/` in it, so a host which is called `unix` (`unix:22`, `unix:*`) is
///   not mistaken for a socket.
class UnixSocket {
  static const String scheme = 'unix:';

  /// What a host or permit-open entry naming a unix socket starts with.
  static const String _absolute = '$scheme/';

  static final RegExp _schemed = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):[/\\]');

  /// Longest path any platform can bind; see [maxPathBytes].
  static const int _maxPathBytesAnywhere = 107;

  /// Mode of a directory this code creates to hold entry sockets, and of the
  /// entry sockets themselves: owner only.
  static const String dirMode = '700';
  static const String socketMode = '600';

  /// Longest socket path, in bytes, that fits sockaddr_un.sun_path with its
  /// terminating NUL: 108 on Linux, 104 on Apple platforms.
  static int get maxPathBytes =>
      Platform.isLinux || Platform.isAndroid ? 107 : 103;

  static bool get supported => Platform.isLinux || Platform.isMacOS;

  /// Whether [host] names a unix socket rather than a network host.
  static bool isUnixHost(String? host) =>
      host != null && host.startsWith(_absolute);

  /// Why [host] can be neither a unix socket nor a network host, or null
  /// when it can be one of them.
  static String? hostProblem(String? host) {
    if (host == null || isUnixHost(host)) return null;
    if (host.startsWith(scheme)) {
      return '$host : the path of a unix socket must be absolute';
    }
    final String? other = _schemed.firstMatch(host)?.group(1);
    if (other != null) {
      return '$host : "$other:" endpoints are not supported,'
          ' only host:port and $scheme<absolute path>';
    }
    return null;
  }

  /// Why the permit-open [entry] could never permit anything, or null when
  /// it is a `host:port` or a well-formed `unix:<path>`.
  ///
  /// This is the same on every platform, so that a policy service may check
  /// a rule for a daemon which runs on another one. It looks only at the
  /// text: whether the path is a socket, and free of symlinks, is something
  /// only the daemon it is for can tell.
  static String? ruleProblem(String entry) {
    if (!isUnixHost(entry)) {
      final String? other = _schemed.firstMatch(entry)?.group(1);
      return other == null
          ? null
          : '$entry : "$other:" endpoints are not supported,'
                ' only host:port and $scheme<absolute path>';
    }
    final String socketPath = pathOf(entry);
    if (socketPath.contains('\u0000')) {
      return '$entry : the path contains a NUL';
    }
    if (socketPath.contains('*') || socketPath.contains('?')) {
      return '$entry : a unix socket is permitted by its exact path,'
          ' wildcards are not supported';
    }
    final List<String> parts = socketPath.split('/').sublist(1);
    if (parts.any((p) => p.isEmpty || p == '.' || p == '..')) {
      return '$entry : the path must be the exact path of the socket,'
          " with no '.', '..', '//' or trailing '/'";
    }
    final int length = utf8.encode(socketPath).length;
    if (length > _maxPathBytesAnywhere) {
      return '$entry : the path is $length bytes,'
          ' the most any platform can use is $_maxPathBytesAnywhere';
    }
    return null;
  }

  /// `unix:<path>` for [socketPath]
  static String hostFor(String socketPath) => '$scheme$socketPath';

  /// The path in a `unix:<path>` [host].
  static String pathOf(String host) {
    if (!isUnixHost(host)) {
      throw ArgumentError('$host is not a ${scheme}path');
    }
    return host.substring(scheme.length);
  }

  /// Throws an [ArgumentError] unless [socketPath] is one we are prepared to
  /// bind or connect.
  static void validatePath(String socketPath, {bool requireAbsolute = false}) {
    if (!supported) {
      throw ArgumentError('unix sockets are supported on Linux and macOS only');
    }
    if (socketPath.isEmpty) {
      throw ArgumentError('unix socket path is empty');
    }
    // Linux abstract-namespace sockets have no filesystem permissions at all
    if (socketPath.startsWith('@') || socketPath.codeUnitAt(0) == 0) {
      throw ArgumentError(
        'abstract-namespace unix sockets are not permitted: $socketPath',
      );
    }
    if (socketPath.contains('\u0000')) {
      throw ArgumentError('unix socket path contains a NUL');
    }
    if (requireAbsolute && !path.posix.isAbsolute(socketPath)) {
      throw ArgumentError('unix socket path must be absolute: $socketPath');
    }
    final int length = utf8.encode(socketPath).length;
    if (length > maxPathBytes) {
      throw ArgumentError(
        'unix socket path is $length bytes, the limit on this platform is'
        ' $maxPathBytes: $socketPath',
      );
    }
  }

  /// The address to bind or connect for [socketPath].
  static InternetAddress address(
    String socketPath, {
    bool requireAbsolute = false,
  }) {
    validatePath(socketPath, requireAbsolute: requireAbsolute);
    return InternetAddress(socketPath, type: InternetAddressType.unix);
  }

  /// Gets [socketPath] ready to be bound as an entry socket:
  /// - creates its directory, owner-only, when there isn't one; an existing
  ///   directory is used as it is, and a description of the problem is passed
  ///   to [warn] when group or others can get into it, as the directory is
  ///   the primary gate on who may connect
  /// - removes a socket nobody is listening on which a previous run left
  ///   behind
  ///
  /// Throws a [StateError] when [socketPath] is something other than a socket
  /// or is a socket which something is still listening on.
  static Future<void> prepareEntry(
    String socketPath, {
    void Function(String)? warn,
  }) async {
    validatePath(socketPath);
    final Directory dir = Directory(path.posix.dirname(socketPath));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
      chmod(dir.path, dirMode);
    } else if (dir.statSync().mode & 0x3f != 0) {
      // 0x3f == 0o077
      warn?.call(
        'Directory ${dir.path} is accessible to group or others;'
        ' the socket $socketPath will be mode $socketMode but a directory'
        ' only its owner can enter is the more dependable control',
      );
    }

    final FileSystemEntityType type = FileSystemEntity.typeSync(
      socketPath,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.unixDomainSock) {
      throw StateError('$socketPath exists and is not a socket');
    }
    try {
      final Socket probe = await Socket.connect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
        timeout: Duration(seconds: 1),
      );
      probe.destroy();
    } catch (_) {
      // Nobody is listening: stale
      File(socketPath).deleteSync();
      return;
    }
    throw StateError('$socketPath is in use by another process');
  }

  /// Makes the just-bound entry socket at [socketPath] owner-only.
  static void restrictEntry(String socketPath) {
    chmod(socketPath, socketMode);
  }

  /// The real path of the socket which the `unix:<path>` [requestedHost]
  /// refers to, when [permitOpen] allows a connection to it, or null.
  ///
  /// Allowed means that, once symlinks in the requested path are resolved,
  /// it is a socket whose path is listed in [permitOpen] exactly, as
  /// `unix:<path>`. No wildcard matches a unix socket: some (docker.sock) are
  /// root-equivalent. That holds for the daemon's own list and for the list
  /// a policy service grants a client alike, so a `*:*` written when it
  /// could only mean TCP never comes to mean a socket as well.
  static String? permittedExitPath(
    List<String> permitOpen,
    String requestedHost, {
    void Function(String)? onDenied,
  }) {
    final String requested;
    final String resolved;
    try {
      requested = pathOf(requestedHost);
      validatePath(requested, requireAbsolute: true);
      resolved = File(requested).resolveSymbolicLinksSync();
    } catch (e) {
      onDenied?.call('$requestedHost : $e');
      return null;
    }
    if (FileSystemEntity.typeSync(resolved, followLinks: false) !=
        FileSystemEntityType.unixDomainSock) {
      onDenied?.call('$requestedHost : $resolved is not a socket');
      return null;
    }
    if (!permitOpen.contains(hostFor(resolved))) {
      onDenied?.call(
        '$requestedHost : ${hostFor(resolved)} is not in permit-open'
        ' (unix sockets must be listed by their exact, symlink-free path)',
      );
      return null;
    }
    return resolved;
  }

  /// Connects to the exit socket at [socketPath], refusing to follow a
  /// symlink which has replaced it since it was checked against permit-open.
  static Future<Socket> connectExit(String socketPath) async {
    final InternetAddress address = UnixSocket.address(
      socketPath,
      requireAbsolute: true,
    );
    if (FileSystemEntity.typeSync(socketPath, followLinks: false) !=
        FileSystemEntityType.unixDomainSock) {
      throw SocketException('$socketPath is not a socket');
    }
    return Socket.connect(address, 0);
  }
}
