import 'dart:convert';
import 'dart:io';
import 'package:npe2e/docker_image.dart';
import 'package:npe2e/log_fragment.dart';
import 'package:npe2e/process_utils.dart';
import 'package:path/path.dart' as path;

class VolumeMapping {
  final String local;
  final String container;

  VolumeMapping({required this.local, required this.container});
}

/// Where a container's program finds its keyfile.
const String containerKeysDirectory = '/atsign/.atsign/keys';

/// Mounts a copy of [keys], in a directory of its own beside it, at
/// [containerKeysDirectory], so a container's program reads and writes its
/// keyfile at the same name there. Each call makes a new copy.
///
/// A v6 program writes its keyfile by renaming a new file over it, which a
/// single bind-mounted file refuses, and the container runs as a user other
/// than the one that made the copy.
VolumeMapping keyfileVolume(File keys) {
  final Directory mounts = Directory(path.join(keys.parent.path, 'mounts'))
    ..createSync(recursive: true);
  final Directory own = mounts.createTempSync('${path.basename(keys.path)}.');
  final File copy = keys.copySync(path.join(own.path, path.basename(keys.path)));
  // NOTE the container's user must be able to lock, write and rename here
  for (final (String mode, String target) in [
    ('777', own.path),
    ('666', copy.path),
  ]) {
    final ProcessResult chmod = Process.runSync('chmod', [mode, target]);
    if (chmod.exitCode != 0) {
      throw Exception('Could not chmod $mode $target: ${chmod.stderr}');
    }
  }
  return VolumeMapping(
    local: own.absolute.path,
    container: containerKeysDirectory,
  );
}

class PortMapping {
  final String? hostIp;
  final String? hostPort;
  final String containerPort;
  final String protocol;

  PortMapping({
    this.hostIp,
    this.hostPort,
    required this.containerPort,
    this.protocol = 'tcp',
  });

  String toDockerArg() {
    final String suffix = protocol.isEmpty ? '' : '/$protocol';
    if (hostPort == null || hostPort!.isEmpty) {
      return '$containerPort$suffix';
    }
    if (hostIp == null || hostIp!.isEmpty) {
      return '$hostPort:$containerPort$suffix';
    }
    return '$hostIp:$hostPort:$containerPort$suffix';
  }
}

class DockerInstance {
  final DockerImage dockerImage;
  final String testRunId;
  late String containerName; // image tag
  Process? process; // instantiated from run()
  File? stdoutLogFile; // instantiated from run()
  File? stderrLogFile; // instantiated from run()

  final List<LogFragment> _activeFragments = [];

  DockerInstance({
    required this.dockerImage,
    required this.testRunId,
    String uniqueIdentifier = '',
    String? containerName,
  }) {
    if (containerName != null) {
      this.containerName = containerName;
    } else {
      this.containerName = _getDockerContainerName(
        language: dockerImage.language.name,
        tag: dockerImage.imageType == DockerImageType.production
            ? 'production'
            : dockerImage.tag,
        testRunId: testRunId,
      );
      if (uniqueIdentifier.isNotEmpty) {
        this.containerName += '$uniqueIdentifier';
      }
    }
  }

  Future<Process> run({
    final List<String> entrypoint = const <String>[],
    final List<VolumeMapping> volumeMappings = const <VolumeMapping>[],
    final List<PortMapping> portMappings = const <PortMapping>[],
    final Map<String, String> environment = const <String, String>{},
    final String? networkName,
    final String? networkAlias,
    final List<String> additionalDockerArgs = const <String>[],
    final bool quiet = false,
    final bool removeWhenStopped = true,
    final bool printCommand = true,
    File? stdoutLogFile, // holds logs for full container life-time
    File? stderrLogFile, // holds logs for full container life-time
  }) async {
    const String executable = 'docker';

    // construct args
    final List<String> args = ['run', '--name', containerName];
    if (quiet) {
      args.add('--quiet');
    }
    if (removeWhenStopped) {
      args.add('--rm');
    }
    if (networkName != null) {
      args.add('--network');
      args.add(networkName);
    }
    if (networkAlias != null) {
      args.add('--network-alias');
      args.add(networkAlias);
    }
    for (final PortMapping portMapping in portMappings) {
      args.add('--publish');
      args.add(portMapping.toDockerArg());
    }
    for (final MapEntry<String, String> entry in environment.entries) {
      args.add('--env');
      args.add('${entry.key}=${entry.value}');
    }
    for (final VolumeMapping volumeMapping in volumeMappings) {
      args.add('--volume');
      args.add('${volumeMapping.local}:${volumeMapping.container}');
    }
    args.addAll(additionalDockerArgs);
    args.add(dockerImage.fullImageName);
    args.addAll(entrypoint);

    if (stdoutLogFile != null && stderrLogFile != null) {
      this.stdoutLogFile = stdoutLogFile;
      this.stderrLogFile = stderrLogFile;
      await stdoutLogFile.create(recursive: true);
      await stderrLogFile.create(recursive: true);
    } else if (stdoutLogFile == null && stderrLogFile != null ||
        stdoutLogFile != null && stderrLogFile == null) {
      throw Exception(
        'Both stdoutLogFile and stderrLogFile must be provided to capture logs.',
      );
    }

    // `docker run` stays attached to the container process, so capturing its
    // stdout/stderr gives us full-life container logs from process start.
    final Process process = await startCommand(
      executable,
      args,
      printCommand: printCommand,
      stdoutLogFile: stdoutLogFile,
      stderrLogFile: stderrLogFile,
    );
    this.process = process;
    return process;
  }

  Future<bool> isActive() async {
    // docker ps --filter "name=npe2e_dart_DockerImageType.release_v5.9.4"
    const String executable = 'docker';
    final List<String> args = [
      'ps',
      '-q' // quiet , if container is found, it will print something out in stdout
          '--filter',
      containerName,
    ];

    final ProcessResult processResult = await runCommand(
      executable,
      args,
      printCommand: false,
    );
    if (processResult.stdout.length > 0) {
      // since we're using `-q`, the length will be > 0 if the container is active
      return true;
    } else {
      return false;
    }
  }

  Future<ProcessResult> stop({String? logDirectory}) async {
    const String executable = 'docker';
    final List<String> args = ['container', 'stop', containerName];
    final ProcessResult processResult = await runCommand(
      executable,
      args,
      printCommand: false,
    );
    return processResult;
  }

  LogFragment createLogFragment({
    required File stdoutFile,
    required File stderrFile,
    bool printCommand = true,
  }) {
    final fragment = LogFragment(
      stdoutFile: stdoutFile,
      stderrFile: stderrFile,
      processStarter: () async {
        final String since = DateTime.now().toUtc().toIso8601String();
        final Process process = await startCommand('docker', [
          'logs',
          '--since',
          since,
          '-f',
          containerName,
        ], printCommand: printCommand);

        // Listen to stdout and write to file
        process.stdout
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())
            .listen((line) {
              stdoutFile.writeAsStringSync('$line\n', mode: FileMode.append);
            });

        // Listen to stderr and write to file
        process.stderr
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())
            .listen((line) {
              stderrFile.writeAsStringSync('$line\n', mode: FileMode.append);
            });

        return process;
      },
    );

    _activeFragments.add(fragment);
    return fragment;
  }

  void removeLogFragment(LogFragment fragment) {
    _activeFragments.remove(fragment);
  }

  Future<void> stopAllLogFragments() async {
    for (final fragment in List.from(_activeFragments)) {
      await fragment.stop();
      removeLogFragment(fragment);
    }
  }
}

String _getDockerContainerName({
  required final String language,
  required final String tag,
  required final String testRunId,
}) {
  final String containerName = 'npe2e_${language}_${tag}_$testRunId';
  return containerName;
}
