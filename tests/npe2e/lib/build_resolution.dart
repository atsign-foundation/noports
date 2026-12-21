import 'dart:async';
import 'dart:convert';

/// The repository of the production relay's srvd image.
const String productionRelayRepository = 'atsigncompany/srvd';

/// The tag that names the production relay's srvd image.
const String productionRelayTag = 'latest';

/// The tag a relay promotion moves beside [productionRelayTag].
const String promotionTag = 'prod';

/// The repository whose Latest release names the released client and daemon.
const String releaseRepository = 'atsign-foundation/noports';

/// An image digest as a registry names it.
final RegExp imageDigestPattern = RegExp(r'^sha256:[0-9a-f]{64}$');

/// A `v` release's tag, such as `v5.18.2`.
final RegExp releaseTagPattern = RegExp(r'^v\d+\.\d+\.\d+$');

/// What the job could not resolve, and why.
class ResolutionException implements Exception {
  final String message;

  ResolutionException(this.message);

  @override
  String toString() => message;
}

/// Prints the image index `ref` names as JSON, the form
/// `docker buildx imagetools inspect --format '{{json .Manifest}}'` prints.
typedef ImageIndexInspector = Future<String> Function(String ref);

/// Returns the JSON GitHub serves for a repository's Latest release.
typedef LatestReleaseFetcher = Future<String> Function(String repository);

/// An image index: its digest and the platforms it holds an image for.
typedef ImageIndex = ({String digest, List<String> platforms});

/// The builds a job tests, resolved once when it starts.
class ResolvedBuilds {
  final DateTime resolvedAt;
  final String productionRelayDigest;
  final String? promotionDigest;
  final String? promotionError;
  final String releasedVersion;

  ResolvedBuilds({
    required this.resolvedAt,
    required this.productionRelayDigest,
    required this.promotionDigest,
    required this.promotionError,
    required this.releasedVersion,
  });

  /// Whether the [promotionTag] digest is known and differs from the
  /// production relay's.
  bool get promotionDiffers =>
      promotionDigest != null && promotionDigest != productionRelayDigest;

  /// The job summary's section naming these builds, in Markdown.
  String summaryMarkdown() {
    final String promotion = promotionDigest == null
        ? 'not resolved: $promotionError'
        : promotionDiffers
        ? '`$promotionDigest` **differs from `$productionRelayTag`**'
        : '`$promotionDigest` (the same as `$productionRelayTag`)';
    return [
      '### Builds under test',
      '',
      '| | |',
      '|---|---|',
      '| Resolved at | ${resolvedAt.toUtc().toIso8601String()} |',
      '| Production relay | `$productionRelayRepository:$productionRelayTag` '
          '= `$productionRelayDigest` |',
      '| `$productionRelayRepository:$promotionTag` | $promotion |',
      '| Released version | `$releasedVersion` '
          '(the Latest release of $releaseRepository) |',
      '',
    ].join('\n');
  }
}

/// Reads the digest and platforms of the image index [json] describes.
ImageIndex parseImageIndex(String ref, String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    throw ResolutionException(
      '$ref: the registry answered with no image index',
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw ResolutionException(
      '$ref: the registry answered with no image index',
    );
  }
  final Object? digest = decoded['digest'];
  if (digest is! String || !imageDigestPattern.hasMatch(digest)) {
    throw ResolutionException('$ref names no image digest');
  }
  final Object? manifests = decoded['manifests'];
  if (manifests is! List) {
    throw ResolutionException(
      '$ref names one image, not an index of platforms',
    );
  }
  final List<String> platforms = [
    for (final Object? manifest in manifests)
      if (manifest case {
        'platform': {'os': final String os, 'architecture': final String arch},
      })
        if (os != 'unknown')
          [
            os,
            arch,
            if (manifest['platform'] case {'variant': final String variant})
              variant,
          ].join('/'),
  ];
  return (digest: digest, platforms: platforms);
}

/// The tag of the Latest release GitHub's [json] describes, which must be a
/// `v` release.
String parseLatestRelease(String repository, String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    throw ResolutionException(
      'GitHub answered with no Latest release of $repository',
    );
  }
  final Object? tag = decoded is Map<String, Object?>
      ? decoded['tag_name']
      : null;
  if (tag is! String) {
    throw ResolutionException(
      'GitHub answered with no Latest release of $repository',
    );
  }
  if (!releaseTagPattern.hasMatch(tag)) {
    throw ResolutionException(
      'the Latest release of $repository is $tag, not a `v` release',
    );
  }
  return tag;
}

/// Resolves [productionRelayTag] to a digest that holds an image for
/// [platform], the [promotionTag] digest beside it, and the Latest `v`
/// release, each lookup bounded by [timeout].
///
/// Throws a [ResolutionException] naming what it could not resolve. The
/// [promotionTag] digest is reported, never required.
Future<ResolvedBuilds> resolveBuilds({
  required ImageIndexInspector inspect,
  required LatestReleaseFetcher fetchLatestRelease,
  required String platform,
  String repository = productionRelayRepository,
  String releases = releaseRepository,
  Duration timeout = const Duration(seconds: 60),
  DateTime Function() now = DateTime.now,
}) async {
  final DateTime resolvedAt = now().toUtc();
  final String latestRef = '$repository:$productionRelayTag';
  final ImageIndex latest = parseImageIndex(
    latestRef,
    await _bounded(
      'the registry, for $latestRef',
      timeout,
      () => inspect(latestRef),
    ),
  );
  if (!latest.platforms.contains(platform)) {
    throw ResolutionException(
      '$latestRef names no image for $platform '
      '(it holds ${latest.platforms.join(', ')})',
    );
  }

  final String promotionRef = '$repository:$promotionTag';
  String? promotionDigest;
  String? promotionError;
  try {
    promotionDigest = parseImageIndex(
      promotionRef,
      await _bounded(
        'the registry, for $promotionRef',
        timeout,
        () => inspect(promotionRef),
      ),
    ).digest;
  } on ResolutionException catch (e) {
    promotionError = e.message;
  }

  final String releasedVersion = parseLatestRelease(
    releases,
    await _bounded(
      'GitHub, for the Latest release of $releases',
      timeout,
      () => fetchLatestRelease(releases),
    ),
  );

  return ResolvedBuilds(
    resolvedAt: resolvedAt,
    productionRelayDigest: latest.digest,
    promotionDigest: promotionDigest,
    promotionError: promotionError,
    releasedVersion: releasedVersion,
  );
}

Future<String> _bounded(
  String what,
  Duration timeout,
  Future<String> Function() lookup,
) async {
  try {
    return await Future.sync(lookup).timeout(timeout);
  } on TimeoutException {
    throw ResolutionException('$what: no answer within ${timeout.inSeconds} s');
  } on ResolutionException {
    rethrow;
  } catch (e) {
    throw ResolutionException('$what: $e');
  }
}
