import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:npe2e/build_resolution.dart';

/// Resolves the production relay's digest and the Latest `v` release once,
/// prints them, and hands them to later steps through `GITHUB_OUTPUT` and the
/// job summary through `GITHUB_STEP_SUMMARY` when those are set. Exits 1,
/// naming what it could not resolve, when either cannot be resolved.
Future<void> main(List<String> args) async {
  final ArgParser parser = ArgParser()
    ..addOption(
      'repository',
      defaultsTo: productionRelayRepository,
      help: 'Image repository whose `latest` tag names the production relay',
    )
    ..addOption(
      'platform',
      help:
          'Platform the relay must hold an image for; defaults to the '
          'Docker daemon\'s',
    )
    ..addOption(
      'release-repository',
      defaultsTo: releaseRepository,
      help: 'GitHub repository whose Latest release is the released version',
    )
    ..addOption(
      'github-api',
      defaultsTo: 'https://api.github.com',
      help: 'GitHub API base URL',
    )
    ..addOption(
      'timeout-seconds',
      defaultsTo: '60',
      help: 'Bound on each lookup',
    )
    ..addFlag('help', abbr: 'h', negatable: false);
  final ArgResults options = parser.parse(args);
  if (options['help'] as bool) {
    print(parser.usage);
    return;
  }
  final Duration timeout = Duration(
    seconds: int.parse(options['timeout-seconds'] as String),
  );

  try {
    final String platform =
        options['platform'] as String? ?? await _dockerPlatform(timeout);
    final ResolvedBuilds builds = await resolveBuilds(
      inspect: (ref) => _inspectImageIndex(ref, timeout),
      fetchLatestRelease: (repository) => _fetchLatestRelease(
        Uri.parse(options['github-api'] as String),
        repository,
        timeout,
      ),
      platform: platform,
      repository: options['repository'] as String,
      releases: options['release-repository'] as String,
      timeout: timeout,
    );
    final String summary = builds.summaryMarkdown();
    print(summary);
    await _appendTo('GITHUB_STEP_SUMMARY', summary);
    await _appendTo(
      'GITHUB_OUTPUT',
      'production_relay_digest=${builds.productionRelayDigest}\n'
          'released_version=${builds.releasedVersion}\n',
    );
  } on ResolutionException catch (e) {
    final String message = 'Could not resolve the builds under test: $e';
    stderr.writeln(message);
    await _appendTo(
      'GITHUB_STEP_SUMMARY',
      '### Builds under test\n\n$message\n',
    );
    exitCode = 1;
  }
}

Future<void> _appendTo(String variable, String text) async {
  final String? path = Platform.environment[variable];
  if (path == null || path.isEmpty) return;
  await File(path).writeAsString(text, mode: FileMode.append);
}

Future<String> _dockerPlatform(Duration timeout) async {
  final String platform = (await _run(
    'docker',
    ['version', '--format', '{{.Server.Os}}/{{.Server.Arch}}'],
    timeout,
    'the Docker daemon, for its platform',
  )).trim();
  if (!RegExp(r'^[a-z0-9]+/[a-z0-9]+$').hasMatch(platform)) {
    throw ResolutionException(
      'the Docker daemon named no platform (it printed "$platform")',
    );
  }
  return platform;
}

Future<String> _inspectImageIndex(String ref, Duration timeout) => _run(
  'docker',
  ['buildx', 'imagetools', 'inspect', ref, '--format', '{{json .Manifest}}'],
  timeout,
  'the registry, for $ref',
);

Future<String> _run(
  String executable,
  List<String> args,
  Duration timeout,
  String what,
) async {
  final Process process = await Process.start(executable, args);
  final Future<String> out = process.stdout.transform(utf8.decoder).join();
  final Future<String> err = process.stderr.transform(utf8.decoder).join();
  final int code = await process.exitCode.timeout(
    timeout,
    onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      throw ResolutionException(
        '$what: no answer within ${timeout.inSeconds} s',
      );
    },
  );
  if (code != 0) {
    throw ResolutionException('$what: exit $code: ${(await err).trim()}');
  }
  return out;
}

Future<String> _fetchLatestRelease(
  Uri api,
  String repository,
  Duration timeout,
) async {
  final HttpClient client = HttpClient()..connectionTimeout = timeout;
  try {
    final HttpClientRequest request = await client.getUrl(
      api.replace(path: '/repos/$repository/releases/latest'),
    );
    request.headers.set('Accept', 'application/vnd.github+json');
    final String? token =
        Platform.environment['GITHUB_TOKEN'] ??
        Platform.environment['GH_TOKEN'];
    if (token != null && token.isNotEmpty) {
      request.headers.set('Authorization', 'Bearer $token');
    }
    final HttpClientResponse response = await request.close().timeout(timeout);
    final String body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(timeout);
    if (response.statusCode != 200) {
      throw ResolutionException(
        'GitHub, for the Latest release of $repository: '
        'HTTP ${response.statusCode}',
      );
    }
    return body;
  } finally {
    client.close(force: true);
  }
}
