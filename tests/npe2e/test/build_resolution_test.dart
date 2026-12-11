import 'dart:async';
import 'dart:convert';

import 'package:npe2e/build_resolution.dart';
import 'package:test/test.dart';

const String digestA =
    'sha256:fc43234bbc253d0646e5f35cecb7e2988f210659cb87a63812dde644076d4dd4';
const String digestB =
    'sha256:44d35bf75775406afd5ad7acbab90f68de0fd85191669cbd6f38faba6d633ae1';

String indexJson(String digest, {List<String> platforms = const ['amd64']}) =>
    jsonEncode({
      'mediaType': 'application/vnd.oci.image.index.v1+json',
      'digest': digest,
      'manifests': [
        for (final String arch in platforms)
          {
            'digest': digest,
            'platform': {'architecture': arch, 'os': 'linux'},
          },
        {
          'digest': digest,
          'platform': {'architecture': 'unknown', 'os': 'unknown'},
        },
      ],
    });

String releaseJson(String tag) => jsonEncode({'tag_name': tag});

/// A registry whose tags each name a digest, counting the lookups of each.
class FakeRegistry {
  final Map<String, String> digests;
  final Map<String, int> lookups = {};

  FakeRegistry(this.digests);

  Future<String> inspect(String ref) async {
    lookups[ref] = (lookups[ref] ?? 0) + 1;
    final String? digest = digests[ref];
    if (digest == null) throw Exception('not found: $ref');
    return indexJson(digest);
  }
}

Future<ResolvedBuilds> resolveWith(
  FakeRegistry registry, {
  String release = 'v5.18.2',
}) => resolveBuilds(
  inspect: registry.inspect,
  fetchLatestRelease: (_) async => releaseJson(release),
  platform: 'linux/amd64',
  now: () => DateTime.utc(2026, 12, 3, 9, 30),
);

void main() {
  test(
    'The job names the production relay by digest before any session starts',
    () async {
      final registry = FakeRegistry({
        'atsigncompany/srvd:latest': digestA,
        'atsigncompany/srvd:prod': digestB,
      });

      final ResolvedBuilds builds = await resolveWith(registry);

      expect(builds.productionRelayDigest, digestA);
      expect(registry.lookups['atsigncompany/srvd:latest'], 1);
      final String summary = builds.summaryMarkdown();
      expect(summary, contains('`atsigncompany/srvd:latest` = `$digestA`'));
      expect(summary, contains('2026-12-03T09:30:00.000Z'));
      expect(summary, contains('`$digestB` **differs from `latest`**'));
    },
  );

  test('the summary says when prod names the same image as latest', () async {
    final ResolvedBuilds builds = await resolveWith(
      FakeRegistry({
        'atsigncompany/srvd:latest': digestA,
        'atsigncompany/srvd:prod': digestA,
      }),
    );

    expect(builds.promotionDiffers, isFalse);
    expect(builds.summaryMarkdown(), isNot(contains('differs')));
  });

  test('a prod tag that cannot be resolved is reported, not fatal', () async {
    final ResolvedBuilds builds = await resolveWith(
      FakeRegistry({'atsigncompany/srvd:latest': digestA}),
    );

    expect(builds.productionRelayDigest, digestA);
    expect(builds.summaryMarkdown(), contains('not resolved'));
  });

  test(
    'The first run after a promotion tests the newly promoted image',
    () async {
      final registry = FakeRegistry({'atsigncompany/srvd:latest': digestA});
      final ResolvedBuilds first = await resolveWith(registry);

      registry.digests['atsigncompany/srvd:latest'] = digestB;
      final ResolvedBuilds next = await resolveWith(registry);

      expect(first.productionRelayDigest, digestA);
      expect(next.productionRelayDigest, digestB);
      expect(next.summaryMarkdown(), contains(digestB));
    },
  );

  group('A run cannot identify what it is to test', () {
    test('the registry does not answer', () async {
      final Stopwatch stopwatch = Stopwatch()..start();
      await expectLater(
        resolveBuilds(
          inspect: (_) => Completer<String>().future,
          fetchLatestRelease: (_) async => releaseJson('v5.18.2'),
          platform: 'linux/amd64',
          timeout: const Duration(seconds: 1),
        ),
        throwsA(
          isA<ResolutionException>().having(
            (e) => e.message,
            'message',
            'the registry, for atsigncompany/srvd:latest: '
                'no answer within 1 s',
          ),
        ),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('the tag names no image for the runner\'s platform', () async {
      await expectLater(
        resolveBuilds(
          inspect: (_) async => indexJson(digestA, platforms: ['arm64']),
          fetchLatestRelease: (_) async => releaseJson('v5.18.2'),
          platform: 'linux/amd64',
        ),
        throwsA(
          isA<ResolutionException>().having(
            (e) => e.message,
            'message',
            'atsigncompany/srvd:latest names no image for linux/amd64 '
                '(it holds linux/arm64)',
          ),
        ),
      );
    });

    test(
      'GitHub does not answer, or the release it marks Latest is not a `v` release',
      () async {
        final registry = FakeRegistry({'atsigncompany/srvd:latest': digestA});
        await expectLater(
          resolveBuilds(
            inspect: registry.inspect,
            fetchLatestRelease: (_) => Completer<String>().future,
            platform: 'linux/amd64',
            timeout: const Duration(seconds: 1),
          ),
          throwsA(
            isA<ResolutionException>().having(
              (e) => e.message,
              'message',
              startsWith('GitHub, for the Latest release of '),
            ),
          ),
        );
        for (final String tag in ['c1.2.1', 'a1.2.3', 'r5.17.0', 'v5.20']) {
          await expectLater(
            resolveWith(registry, release: tag),
            throwsA(
              isA<ResolutionException>().having(
                (e) => e.message,
                'message',
                'the Latest release of atsign-foundation/noports is $tag, '
                    'not a `v` release',
              ),
            ),
            reason: tag,
          );
        }
      },
    );
  });

  test(
    'The job names the released version before any session starts',
    () async {
      int fetches = 0;
      final ResolvedBuilds builds = await resolveBuilds(
        inspect: FakeRegistry({'atsigncompany/srvd:latest': digestA}).inspect,
        fetchLatestRelease: (repository) async {
          fetches++;
          expect(repository, 'atsign-foundation/noports');
          return releaseJson('v5.18.2');
        },
        platform: 'linux/amd64',
      );

      expect(builds.releasedVersion, 'v5.18.2');
      expect(fetches, 1);
      expect(
        builds.summaryMarkdown(),
        allOf(contains('`v5.18.2`'), contains(digestA)),
      );
    },
  );

  group('parseImageIndex', () {
    test('lists each platform with its variant, without attestations', () {
      final String json = jsonEncode({
        'digest': digestA,
        'manifests': [
          {
            'platform': {'architecture': 'arm', 'os': 'linux', 'variant': 'v7'},
          },
          {
            'platform': {'architecture': 'unknown', 'os': 'unknown'},
          },
        ],
      });

      expect(parseImageIndex('r', json).platforms, ['linux/arm/v7']);
    });

    test('refuses a reference with no digest or no index', () {
      expect(
        () => parseImageIndex('r', jsonEncode({'digest': 'latest'})),
        throwsA(isA<ResolutionException>()),
      );
      expect(
        () => parseImageIndex('r', jsonEncode({'digest': digestA})),
        throwsA(isA<ResolutionException>()),
      );
      expect(
        () => parseImageIndex('r', 'not json'),
        throwsA(isA<ResolutionException>()),
      );
    });
  });
}
