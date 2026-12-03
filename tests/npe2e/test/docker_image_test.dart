import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_utils.dart';
import 'package:npe2e/noports_version.dart';
import 'package:test/test.dart';

void main() {
  group('dockerImageForVersion', () {
    test('a C release is built from its release tarball', () {
      final image = dockerImageForVersion(
        NoPortsVersion.fromLanguageVersionString('c:c1.2.1'),
      );

      expect(image.imageType, DockerImageType.release);
      expect(image.dockerfile, endsWith('Dockerfile.c.release'));
      expect(
        image.buildArgs(),
        containsAllInOrder(['--build-arg', 'release=1.2.1']),
      );
    });

    test('a Dart release is built from its release assets', () {
      final image = dockerImageForVersion(
        NoPortsVersion.fromLanguageVersionString('d:v5.18.2'),
      );

      expect(image.imageType, DockerImageType.release);
      expect(image.dockerfile, endsWith('Dockerfile.dart.release'));
      expect(
        image.buildArgs(),
        containsAllInOrder(['--build-arg', 'release=v5.18.2']),
      );
    });

    test('a branch name is built from that branch', () {
      for (final version in ['c:trunk', 'd:trunk', 'c:c3015269a']) {
        expect(
          dockerImageForVersion(
            NoPortsVersion.fromLanguageVersionString(version),
          ).imageType,
          DockerImageType.branch,
          reason: version,
        );
      }
    });

    test('a relay promotion is the srvd image it published, by digest', () {
      final image = dockerImageForVersion(
        NoPortsVersion.fromLanguageVersionString('d:r5.17.0'),
      );

      expect(image.imageType, DockerImageType.promoted);
      expect(
        image.fullImageName,
        'atsigncompany/srvd@${promotedSrvdDigests['r5.17.0']}',
      );
      expect(image.srvdPath, '/usr/local/at/srvd');
    });

    test('a promotion candidate is its canary srvd image, by digest', () {
      final version = NoPortsVersion.fromLanguageVersionString(
        'd:canary-v5.20.0',
      );
      final image = dockerImageForVersion(version);

      expect(image.imageType, DockerImageType.promoted);
      expect(
        image.fullImageName,
        'atsigncompany/srvd@${promotedSrvdDigests['canary-v5.20.0']}',
      );
      expect(version.getCleanVersionString(), '5.20.0');
    });

    test('a relay promotion with no recorded digest is refused', () {
      expect(
        () => dockerImageForVersion(
          NoPortsVersion.fromLanguageVersionString('d:r9.9.9'),
        ),
        throwsArgumentError,
      );
    });

    test('current is built from this checkout', () {
      final image = dockerImageForVersion(
        NoPortsVersion.fromLanguageVersionString('c:current'),
      );

      expect(image.imageType, DockerImageType.current);
      expect(image.tag, 'current');
      expect(
        image.fullImageName,
        'atsigncompany/noports_npe2e_c:${currentImageTag()}',
      );
    });
  });

  group('currentImageTag', () {
    test('is current when the variable is unset or empty', () {
      expect(currentImageTag({}), 'current');
      expect(currentImageTag({currentImageTagVariable: ''}), 'current');
    });

    test('is the variable when it is set', () {
      expect(currentImageTag({currentImageTagVariable: 'run-a1'}), 'run-a1');
    });

    test('refuses a value Docker cannot use as a tag', () {
      for (final String value in ['a:b', '-a', 'a/b', 'x' * 129]) {
        expect(
          () => currentImageTag({currentImageTagVariable: value}),
          throwsArgumentError,
          reason: value,
        );
      }
    });
  });
}
