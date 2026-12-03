import 'dart:io';
import 'package:npe2e/process_utils.dart';
import 'package:path/path.dart' as path;
import 'package:npe2e/language.dart';

enum DockerImageType {
  release, // "v5.9.4", "v5.11.3", "c0.0.1"
  branch, // "trunk", *commithash*
  current, // represents the current code on the machine (latest)
  promoted, // "r5.17.0": the srvd image a relay promotion published
}

/// The digest of the `atsigncompany/srvd` image each relay promotion tag
/// (`r5.17.0`) or promotion candidate (`canary-v5.20.0`) published, so a run
/// pulls exactly that image.
const Map<String, String> promotedSrvdDigests = {
  'r5.17.0':
      'sha256:fc43234bbc253d0646e5f35cecb7e2988f210659cb87a63812dde644076d4dd4',
  'canary-v5.18.2':
      'sha256:e141a5e09b6721947ad0920b1533c0f07273233494434daa048309cf2f1118cd',
  'canary-v5.20.0':
      'sha256:44d35bf75775406afd5ad7acbab90f68de0fd85191669cbd6f38faba6d633ae1',
};

class DockerImage {
  final Language language;
  final DockerImageType
  imageType; // imageType = release means tag is a release version like "v5.9.4". imageType = branch means tag is a branch name like "trunk" or a commit hash. imageType = current means tag is "current" and represents the current code on the machine (latest)
  final String tag; // e.g. "v5.9.4", "trunk", "commit hash", "current"
  late String fullImageName; // e.g. 'atsigncompany/e2e_lal_v2_dart:v5.9.4'

  DockerImage._({
    required this.language,
    required this.imageType,
    required this.tag,
  }) {
    fullImageName = _getFullImageName(
      language: language,
      imageType: imageType,
      tag: tag,
    );
  }

  factory DockerImage.release({
    required final Language language,
    required final String version, // e.g. "5.9.4" or "v5.9.4"
  }) {
    return DockerImage._(
      language: language,
      imageType: DockerImageType.release,
      tag: version,
    );
  }

  factory DockerImage.current({required final Language language}) {
    return DockerImage._(
      language: language,
      imageType: DockerImageType.current,
      tag: 'current',
    );
  }

  /// The srvd image published by the relay promotion [tag], such as
  /// `r5.17.0`, pulled by digest. It holds srvd only.
  factory DockerImage.promoted({required final String tag}) {
    if (!promotedSrvdDigests.containsKey(tag)) {
      throw ArgumentError('no srvd digest recorded for promotion $tag');
    }
    return DockerImage._(
      language: Language.dart,
      imageType: DockerImageType.promoted,
      tag: tag,
    );
  }

  factory DockerImage.branch({
    required final Language language,
    required final String branch, // branch name like "trunk" or a commit hash
  }) {
    return DockerImage._(
      language: language,
      imageType: DockerImageType.branch,
      tag: branch,
    );
  }

  /// The `release` build argument for a release image: the tag as written,
  /// except a C release, whose Dockerfile takes the number without its `c`.
  String get releaseBuildArg => language == Language.c && tag.startsWith('c')
      ? tag.substring(1)
      : tag;

  /// Where srvd is installed in this image.
  String get srvdPath => imageType == DockerImageType.promoted
      ? '/usr/local/at/srvd'
      : '/usr/local/bin/srvd';

  Future<bool> existsOnMachine() async {
    const String executable = 'docker';
    final List<String> args = ['images', '-q', fullImageName];
    final ProcessResult processResult = await Process.run(executable, args);
    bool exists = processResult.stdout.toString().trim().isNotEmpty;
    return exists;
  }

  Future<Process> pull({bool quiet = false}) async {
    // sudo docker pull $imageName --quiet
    const String executable = 'docker';
    final List<String> args = ['pull', '$fullImageName'];
    if (quiet) {
      args.add('--quiet');
    }
    final Process dockerProcess = await startCommand(
      executable,
      args,
    ); // for logging the command being run
    return dockerProcess;
  }

  Future<Process> build({final bool forceOverwriteCache = false}) async {
    if (!(await File(dockerfile).exists())) {
      throw Exception('Dockerfile does not exist: $dockerfile');
    }
    return startCommand(
      'docker',
      buildArgs(forceOverwriteCache: forceOverwriteCache),
    );
  }

  /// The Dockerfile this image is built from.
  String get dockerfile => path.join(
    _getDockerfilesPath(),
    'Dockerfile.${language.name}.${imageType.name}',
  );

  /// The `docker build` arguments for this image, with this directory as the
  /// build context.
  List<String> buildArgs({final bool forceOverwriteCache = false}) => [
    'build',
    '-f',
    dockerfile,
    '-t',
    fullImageName,
    '--target',
    'runtime',
    if (forceOverwriteCache) '--no-cache',
    '--progress=plain',
    if (imageType == DockerImageType.release) ...[
      '--build-arg',
      'release=$releaseBuildArg',
    ],
    '.',
  ];
}

String _getDockerfilesPath() {
  return 'tests/npe2e/tools/dockerfiles';
}

/// The environment variable naming the Docker tag that `current` images are
/// built and run under.
const String currentImageTagVariable = 'NPE2E_CURRENT_IMAGE_TAG';

final RegExp _dockerTag = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$');

/// The Docker tag for `current` images: [currentImageTagVariable] from
/// [environment], or `current` when it is unset or empty.
String currentImageTag([final Map<String, String>? environment]) {
  final String? value =
      (environment ?? Platform.environment)[currentImageTagVariable];
  if (value == null || value.isEmpty) return 'current';
  if (!_dockerTag.hasMatch(value)) {
    throw ArgumentError.value(
      value,
      currentImageTagVariable,
      'is not a valid Docker tag',
    );
  }
  return value;
}

String _getFullImageName({
  required final Language language,
  required final DockerImageType imageType,
  required final String tag,
}) {
  if (imageType == DockerImageType.promoted) {
    return 'atsigncompany/srvd@${promotedSrvdDigests[tag]}';
  }
  final String imageTag = imageType == DockerImageType.current
      ? currentImageTag()
      : tag;
  return 'atsigncompany/noports_npe2e_${language.name}:$imageTag';
}
