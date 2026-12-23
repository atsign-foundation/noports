import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:mutex/mutex.dart';
import 'package:noports_core/src/common/at_ssh_key_util/authorized_public_key.dart';
import 'package:noports_core/src/common/io_types.dart';
import 'package:noports_core/sshnp.dart';
import 'package:noports_core/utils.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:path/path.dart' as path;
import 'package:posix/posix.dart' show PosixException, chmod;

class LocalSshKeyUtil implements AtSshKeyUtil {
  static const _sshKeygenArgMap = {
    SupportedSshAlgorithm.rsa: ['-t', 'rsa', '-b', '4096'],
    SupportedSshAlgorithm.ed25519: ['-t', 'ed25519', '-a', '100'],
  };

  static final Map<String, AtSshKeyPair> _keyPairCache = {};

  /// One lock per `authorized_keys` path, shared by every instance, so that
  /// concurrent edits in this process don't lose each other's changes.
  static final Map<String, Mutex> _authorizedKeysLocks = {};

  String get _authorizedKeysPath =>
      path.normalize('$sshHomeDirectory/authorized_keys');

  Future<T> _editAuthorizedKeys<T>(Future<T> Function(File file) edit) {
    final filePath = _authorizedKeysPath;
    return (_authorizedKeysLocks[filePath] ??= Mutex()).protect(
      () => edit(fs.file(filePath)),
    );
  }

  @visibleForTesting
  final FileSystem fs;

  final String homeDirectory;
  late final String sshHomeDirectory;
  late final String sshnpHomeDirectory;
  bool cacheKeys;

  LocalSshKeyUtil({
    String? homeDirectory,
    this.cacheKeys = true,
    @visibleForTesting this.fs = const LocalFileSystem(),
  }) : homeDirectory = homeDirectory == null || homeDirectory.isEmpty
           ? getHomeDirectory(throwIfNull: true)!
           : homeDirectory {
    sshHomeDirectory = path.normalize('${this.homeDirectory}/.ssh/');
    sshnpHomeDirectory = path.normalize('${this.homeDirectory}/.sshnp/');

    if (!fs.directory(sshHomeDirectory).existsSync()) {
      fs.directory(sshHomeDirectory).createSync(recursive: true);
    }
    if (!fs.directory(sshnpHomeDirectory).existsSync()) {
      fs.directory(sshnpHomeDirectory).createSync(recursive: true);
    }
    if (!Platform.isWindows) {
      try {
        chmod(sshHomeDirectory, '700');
        chmod(sshnpHomeDirectory, '700');
      } on PosixException catch (e, s) {
        throw SshnpError(e.toString(), error: e, stackTrace: s);
      } catch (_) {
        rethrow;
      }
    }
  }

  bool get isValidPlatform =>
      Platform.isLinux || Platform.isMacOS || Platform.isWindows;

  String get _defaultDirectory => sshnpHomeDirectory;

  String get username => getUserName(throwIfNull: true)!;

  List<File> _filesFromIdentifier({required String identifier}) {
    return [
      fs.file(path.normalize(identifier)),
      fs.file(path.normalize('$identifier.pub')),
    ];
  }

  @override
  Future<List<File>> addKeyPair({
    required AtSshKeyPair keyPair,
    String? identifier,
  }) async {
    var files = _filesFromIdentifier(
      identifier: identifier ?? keyPair.identifier,
    );
    await Future.wait([
      files[0].create(recursive: true),
      files[1].create(recursive: true),
    ]).catchError((e) => throw e);

    await Future.wait([
      files[0].writeAsString(keyPair.privateKeyContents),
      files[1].writeAsString(keyPair.publicKeyContents),
    ]).catchError((e) => throw e);

    if (!Platform.isWindows) {
      try {
        chmod(files[0].path, '600');
        chmod(files[1].path, '644');
      } on PosixException catch (e, s) {
        throw SshnpError(e.toString(), error: e, stackTrace: s);
      } catch (_) {
        rethrow;
      }
    }

    return files;
  }

  @override
  Future<AtSshKeyPair> getKeyPair({
    required String identifier,
    String? passphrase,
  }) async {
    if (_keyPairCache.containsKey((identifier))) {
      return _keyPairCache[(identifier)]!;
    }
    var files = _filesFromIdentifier(identifier: identifier);
    var keyPair = AtSshKeyPair.fromPem(
      await files[0].readAsString(),
      identifier: identifier,
      passphrase: passphrase,
    );

    if (cacheKeys) {
      _keyPairCache[identifier] = keyPair;
    }
    return keyPair;
  }

  @override
  Future<List<FileSystemEntity>> deleteKeyPair({
    required String identifier,
  }) async {
    var files = _filesFromIdentifier(identifier: identifier);

    return Future.wait(files.map((f) => f.delete())).catchError((e) => throw e);
  }

  @override
  Future<AtSshKeyPair> generateKeyPair({
    required String identifier,
    SupportedSshAlgorithm algorithm = DefaultArgs.sshAlgorithm,
    String? directory,
    String? passphrase,
    @visibleForTesting ProcessRunner processRunner = Process.run,
  }) async {
    String workingDirectory = directory ?? _defaultDirectory;

    await processRunner(
        'ssh-keygen',
        [
          ..._sshKeygenArgMap[algorithm]!,
          '-f',
          identifier,
          '-q',
          '-N',
          '',
        ],
        workingDirectory: workingDirectory);

    String pemText =
        await fs.file(path.join(workingDirectory, identifier)).readAsString();

    return AtSshKeyPair.fromPem(
      pemText,
      passphrase: passphrase,
      directory: workingDirectory,
      identifier: identifier,
    );
  }

  /// Add the public key to the authorized_keys file.
  Future<void> authorizePublicKey({
    required String sshPublicKey,
    required int localSshdPort,
    String sessionId = '',
    String permissions = '',
  }) async {
    // Check to see if the ssh public key is
    // supported keys by the dartssh2 package
    if (!sshPublicKey.startsWith(
      RegExp(
        r'^(ecdsa-sha2-nistp)|(rsa-sha2-)|(ssh-rsa)|(ssh-ed25519)|(ecdsa-sha2-nistp)',
      ),
    )) {
      throw ('$sshPublicKey does not look like a public key');
    }

    // Check to see if the ssh Publickey is already in the authorized_keys file.
    // If not, then append it.
    await _editAuthorizedKeys((authKeys) async {
      await _createAuthorizedKeysIfMissing(authKeys);
      var authKeysContent = await authKeys.readAsString();
      if (authKeysContent.isNotEmpty && !authKeysContent.endsWith('\n')) {
        await authKeys.writeAsString('\n', mode: FileMode.append);
      }

      if (!authKeysContent.contains(sshPublicKey)) {
        if (permissions.isNotEmpty && !permissions.startsWith(',')) {
          permissions = ',$permissions';
        }
        // Set up a safe authorized_keys file, for the ssh tunnel
        await authKeys.writeAsString(
          'command="echo \\"ssh session complete\\";sleep 20"'
          ',PermitOpen="localhost:$localSshdPort"'
          '$permissions'
          ' '
          '${sshPublicKey.trim()}'
          ' '
          'sshnp_ephemeral_$sessionId\n',
          mode: FileMode.append,
          flush: true,
        );
      }
    });
  }

  /// Removes the key [authorizePublicKey] added for [sessionId]: every
  /// `authorized_keys` line ending in exactly ` sshnp_ephemeral_<sessionId>`.
  Future<void> deauthorizePublicKey(String sessionId) async {
    try {
      await _editAuthorizedKeys((file) async {
        // read into List of strings
        final List<String> lines = await file.readAsLines();
        // find the line we want to remove
        lines.removeWhere(
          (element) => element.endsWith(' sshnp_ephemeral_$sessionId'),
        );
        // Write back the file and add a \n
        await file.writeAsString(lines.join('\n'));
        await file.writeAsString('\n', mode: FileMode.writeOnlyAppend);
      });
    } catch (e) {
      throw SshnpError(
        'Failed to remove ephemeral key from authorized_keys',
        error: e,
      );
    }
  }

  /// Adds [key] to `authorized_keys` as one line allowing logins only from
  /// the loopback address, followed by [permissions], unless a line there
  /// already holds its key data; a missing `authorized_keys` is created
  /// readable only by its owner.
  ///
  /// Throws an [ArgumentError] when [permissions] hold a newline or a `from`
  /// option.
  Future<PublicKeyAddition> addPublicKey({
    required AuthorizedPublicKey key,
    String permissions = '',
  }) async {
    final String line = key.line(permissions: permissions);
    return _editAuthorizedKeys((authKeys) async {
      await _createAuthorizedKeysIfMissing(authKeys);
      final Uint8List content = await authKeys.readAsBytes();
      for (final String l in latin1.decode(content).split('\n')) {
        final held = authorizedKeysLineKey(l.replaceFirst(RegExp(r'\r+$'), ''));
        if (held != null && held.keyData == key.keyData) {
          return held.loopbackOnly
              ? PublicKeyAddition.alreadyPresent
              : PublicKeyAddition.alreadyPresentWithoutLoopback;
        }
      }
      final String separator =
          content.isEmpty || content.last == 0x0a ? '' : '\n';
      await authKeys.writeAsString(
        '$separator$line',
        mode: FileMode.append,
        flush: true,
      );
      return PublicKeyAddition.added;
    });
  }

  Future<void> _createAuthorizedKeysIfMissing(File authKeys) async {
    if (await authKeys.exists()) {
      return;
    }
    await authKeys.create(recursive: true);
    if (!Platform.isWindows) {
      try {
        chmod(authKeys.path, '600');
      } on PosixException catch (e, s) {
        throw SshnpError(e.toString(), error: e, stackTrace: s);
      }
    }
  }
}

/// What [LocalSshKeyUtil.addPublicKey] did with a key.
enum PublicKeyAddition {
  /// It added the key's line.
  added,

  /// The key was already on a line allowing logins only from the loopback
  /// address, which it left as it is.
  alreadyPresent,

  /// The key was already on a line without the loopback `from=` option,
  /// which it left as it is.
  alreadyPresentWithoutLoopback,
}
