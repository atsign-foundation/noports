import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_version.dart';

// When the npe2e tests run against atServers on the host, as they do on the
// VE in CI and locally (reached via `/etc/hosts` overrides such as
// `127.0.0.1 vip.ve.atsign.zone`), mirror those overrides into the containers
// (daemon / relay / policy server / containerised client). A container can't
// reach the host on 127.0.0.1, so each mapped name is re-pointed at
// `host-gateway`, Docker's route back to the host.
//
// Scoped to `*.atsign.zone` names mapped to 127.0.0.1: that covers the atsign
// test domains without touching unrelated /etc/hosts entries, and it leaves
// deliberate black-holes (e.g. `127.1.1.1 unreachable.atsign.zone`) alone.
List<String> hostGatewayAddHostArgs() {
  final File hostsFile = File('/etc/hosts');
  if (!hostsFile.existsSync()) {
    return const <String>[];
  }

  final Set<String> names = <String>{};
  for (String line in hostsFile.readAsLinesSync()) {
    final int hash = line.indexOf('#');
    if (hash >= 0) {
      line = line.substring(0, hash);
    }
    final List<String> parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2 || parts.first != '127.0.0.1') {
      continue;
    }
    for (final String name in parts.skip(1)) {
      if (name.endsWith('.atsign.zone')) {
        names.add(name);
      }
    }
  }

  final List<String> args = <String>[];
  for (final String name in names) {
    args.add('--add-host');
    args.add('$name:host-gateway');
  }
  return args;
}

/// A C release's tag, such as `c1.2.1`.
final RegExp _cRelease = RegExp(r'^c\d+\.\d+\.\d+$');

DockerImage dockerImageForVersion(final NoPortsVersion version) {
  final Language language = version.language;
  final String versionTag = version.version;

  if (versionTag == 'current') {
    return DockerImage.current(language: language);
  } else if (versionTag.startsWith('v') ||
      (language == Language.c && _cRelease.hasMatch(versionTag))) {
    return DockerImage.release(language: language, version: versionTag);
  } else {
    return DockerImage.branch(language: language, branch: versionTag);
  }
}

/// Collects stdout and stderr from a [Process] into string buffers.
/// Returns a record of (stdout, stderr) after the process completes.
Future<(String, String)> _captureProcessOutput(final Process process) async {
  final StringBuffer stdoutBuf = StringBuffer();
  final StringBuffer stderrBuf = StringBuffer();
  await Future.wait([
    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach((chunk) => stdoutBuf.write(chunk)),
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach((chunk) => stderrBuf.write(chunk)),
  ]);
  return (stdoutBuf.toString(), stderrBuf.toString());
}

/// The pauses before the second and third attempts at building an image.
const List<Duration> imageBuildPauses = [
  Duration(seconds: 20),
  Duration(seconds: 60),
];

/// How many of its last lines a failed build's output keeps: enough for a
/// CMake download failure, whose report runs to about 500 lines.
const int imageBuildOutputLines = 600;

/// Runs [build] until it exits 0, at most once more than there are [pauses],
/// waiting each pause in turn between attempts. Each failed attempt but the
/// last prints its last [tailLines] lines of output; when the last attempt
/// fails, this throws with them, adding [context] to the message.
Future<void> buildImageWithRetries(
  final String imageName,
  final Future<Process> Function() build, {
  final String context = '',
  final List<Duration> pauses = imageBuildPauses,
  final int tailLines = imageBuildOutputLines,
}) async {
  final int attempts = pauses.length + 1;
  for (int attempt = 1;; attempt++) {
    final Process process = await build();
    final (String stdout, String stderr) = await _captureProcessOutput(process);
    final int exitCode = await process.exitCode;
    if (exitCode == 0) {
      if (attempt > 1) {
        print('Built docker image $imageName on attempt $attempt of $attempts');
      }
      return;
    }
    final String output = _lastLines(
      [stdout.trimRight(), stderr.trimRight()]
          .where((s) => s.isNotEmpty)
          .join('\n'),
      tailLines,
    );
    if (attempt == attempts) {
      throw Exception(
        'Failed to build docker image $imageName in $attempts attempts'
        '$context (exit $exitCode); its output ends:\n$output',
      );
    }
    print(
      'Building docker image $imageName failed on attempt $attempt of'
      ' $attempts (exit $exitCode); its output ends:\n$output',
    );
    await Future.delayed(pauses[attempt - 1]);
  }
}

/// The last [count] lines of [text].
String _lastLines(final String text, final int count) {
  final List<String> lines = text.trimRight().split('\n');
  return lines.skip(lines.length > count ? lines.length - count : 0).join('\n');
}

Future<DockerImage> ensureDockerImageVersion({
  required final NoPortsVersion daemonVersion,
  final bool skipBuildCurrent = false,
}) async {
  final DockerImage dockerImage = dockerImageForVersion(daemonVersion);

  if (dockerImage.tag == 'current') {
    if (!skipBuildCurrent) {
      await buildImageWithRetries(dockerImage.fullImageName, dockerImage.build);
    }
  } else {
    final Process pullProcess = await dockerImage.pull(quiet: true);
    final (String pullStdout, String pullStderr) = await _captureProcessOutput(
      pullProcess,
    );
    final int pullExitCode = await pullProcess.exitCode;
    if (pullExitCode != 0) {
      print(
        'docker pull failed for ${dockerImage.fullImageName}'
        ' (exit $pullExitCode) — falling back to build.'
        '\npull stdout:\n$pullStdout'
        '\npull stderr:\n$pullStderr',
      );
      await buildImageWithRetries(
        dockerImage.fullImageName,
        dockerImage.build,
        context: ', after its pull failed',
      );
    }
  }

  if (!(await dockerImage.existsOnMachine())) {
    throw Exception(
      'Docker image ${dockerImage.fullImageName} should have been built or pulled, but it does not exist on machine',
    );
  }

  return dockerImage;
}

/// Pulls the production relay [image] by its digest within [timeout], and
/// throws when the pull fails or overruns: it is never built here.
Future<DockerImage> pullProductionRelayImage(
  final DockerImage image, {
  final Duration timeout = const Duration(minutes: 5),
  final Future<Process> Function(DockerImage) pull = _pullQuietly,
}) async {
  if (image.imageType != DockerImageType.production) {
    throw ArgumentError.value(
      image.fullImageName,
      'image',
      'is not production',
    );
  }
  final Process process = await pull(image);
  final Future<(String, String)> output = _captureProcessOutput(process);
  final int exitCode = await process.exitCode.timeout(
    timeout,
    onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      return -1;
    },
  );
  if (exitCode != 0) {
    final (String stdout, String stderr) = await output;
    throw Exception(
      exitCode == -1
          ? 'Pulling the production relay ${image.fullImageName} did not '
                'finish within ${timeout.inSeconds} s'
          : 'Pulling the production relay ${image.fullImageName} failed '
                '(exit $exitCode): ${stdout.trim()} ${stderr.trim()}',
    );
  }
  return image;
}

Future<Process> _pullQuietly(final DockerImage image) =>
    image.pull(quiet: true);

Future<List<DockerImage>> ensureDockerImagesVersionBuiltParallel({
  required final List<NoPortsVersion> versions,
  final bool skipBuildCurrent = false,
}) {
  final Map<String, NoPortsVersion> deduped = {};
  for (final NoPortsVersion version in versions) {
    deduped['${version.language.name}:${version.version}'] = version;
  }

  return Future.wait(
    deduped.values.map((version) {
      return ensureDockerImageVersion(
        daemonVersion: version,
        skipBuildCurrent: skipBuildCurrent,
      );
    }),
  );
}

Future<DockerInstance> runDockerInstance({
  required final DockerImage dockerImage,
  required final String testRunId,
  required final Directory logsDirectory,
  required final List<String> entrypoint,
  final String uniqueIdentifier = '',
  final String? containerName,
  final List<VolumeMapping> volumeMappings = const <VolumeMapping>[],
  final List<PortMapping> portMappings = const <PortMapping>[],
  final Map<String, String> environment = const <String, String>{},
  final String? networkName,
  final String? networkAlias,
  final List<String> additionalDockerArgs = const <String>[],
  final bool quiet = false,
  final bool removeWhenStopped = true,
  final bool printCommand = true,
}) async {
  final DockerInstance dockerInstance = DockerInstance(
    dockerImage: dockerImage,
    testRunId: testRunId,
    uniqueIdentifier: uniqueIdentifier,
    containerName: containerName,
  );
  final File stdoutLogFile = File(
    '${logsDirectory.path}/${dockerInstance.containerName}_stdout.log',
  );
  final File stderrLogFile = File(
    '${logsDirectory.path}/${dockerInstance.containerName}_stderr.log',
  );

  await dockerInstance.run(
    entrypoint: entrypoint,
    quiet: quiet,
    removeWhenStopped: removeWhenStopped,
    printCommand: printCommand,
    volumeMappings: volumeMappings,
    portMappings: portMappings,
    environment: environment,
    networkName: networkName,
    networkAlias: networkAlias,
    additionalDockerArgs: additionalDockerArgs,
    stdoutLogFile: stdoutLogFile,
    stderrLogFile: stderrLogFile,
  );

  return dockerInstance;
}
