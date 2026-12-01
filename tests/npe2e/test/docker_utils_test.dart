import 'dart:async';
import 'dart:io';

import 'package:npe2e/docker_utils.dart';
import 'package:test/test.dart';

/// An image build that exits with each of [exitCodes] in turn, printing
/// [lines] numbered lines to stdout and one line to stderr each attempt.
class _Builds {
  _Builds(this.exitCodes, {this.lines = 3});

  final List<int> exitCodes;
  final int lines;
  int calls = 0;

  Future<Process> call() {
    final int attempt = ++calls;
    return Process.start('sh', [
      '-c',
      'i=1; while [ \$i -le $lines ]; do echo "attempt $attempt line \$i";'
          ' i=\$((i + 1)); done;'
          ' echo "attempt $attempt stderr" >&2;'
          ' exit ${exitCodes[attempt - 1]}',
    ]);
  }
}

/// The lines [body] prints, and what it threw, if anything.
Future<(List<String>, Object?)> _run(Future<void> Function() body) async {
  final List<String> printed = [];
  Object? error;
  await runZoned(
    () async {
      try {
        await body();
      } catch (e) {
        error = e;
      }
    },
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => printed.add(line),
    ),
  );
  return (printed, error);
}

const List<Duration> _noPauses = [Duration.zero, Duration.zero];

void main() {
  group('Given an image build that fails now and then', () {
    test('when the third attempt succeeds, then the build succeeds, and each'
        ' failed attempt is printed', () async {
      final builds = _Builds([1, 1, 0]);

      final (printed, error) = await _run(
        () => buildImageWithRetries('img', builds.call, pauses: _noPauses),
      );

      expect(error, isNull);
      expect(builds.calls, 3);
      final failures = printed.where((p) => p.contains('failed on attempt'));
      expect(failures, hasLength(2));
      expect(failures.first, contains('attempt 1 of 3 (exit 1)'));
      expect(failures.first, contains('attempt 1 line 3'));
      expect(failures.first, contains('attempt 1 stderr'));
      expect(failures.last, contains('attempt 2 stderr'));
      expect(printed.last, 'Built docker image img on attempt 3 of 3');
    });

    test('when every attempt fails, then it throws after the third, having'
        ' printed each', () async {
      final builds = _Builds([2, 2, 2]);

      final (printed, error) = await _run(
        () => buildImageWithRetries('img', builds.call, pauses: _noPauses),
      );

      expect(builds.calls, 3);
      expect('$error', contains('Failed to build docker image img'));
      expect('$error', contains('after 3 attempts. Exit code: 2'));
      expect(
        printed.where((p) => p.contains('failed on attempt')),
        hasLength(3),
      );
    });

    test('when the first attempt succeeds, then it builds once and prints'
        ' nothing', () async {
      final builds = _Builds([0]);

      final (printed, error) = await _run(
        () => buildImageWithRetries('img', builds.call, pauses: _noPauses),
      );

      expect(error, isNull);
      expect(builds.calls, 1);
      expect(printed, isEmpty);
    });

    test('when an attempt fails, then the next waits out its pause', () async {
      final builds = _Builds([1, 0]);
      final stopwatch = Stopwatch()..start();

      final (_, error) = await _run(
        () => buildImageWithRetries(
          'img',
          builds.call,
          pauses: [const Duration(milliseconds: 300), Duration.zero],
        ),
      );

      expect(error, isNull);
      expect(
        stopwatch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 300)),
      );
    });

    test('when a failed attempt prints more lines than are kept, then only its'
        ' last lines are printed', () async {
      final builds = _Builds([1, 0], lines: 10);

      final (printed, _) = await _run(
        () => buildImageWithRetries(
          'img',
          builds.call,
          pauses: _noPauses,
          tailLines: 3,
        ),
      );

      final String failure = printed.first;
      expect(failure, contains('attempt 1 line 9'));
      expect(failure, contains('attempt 1 line 10'));
      expect(failure, contains('attempt 1 stderr'));
      expect(failure, isNot(contains('attempt 1 line 8')));
    });

    test('the pauses between attempts are 20 s, then 60 s', () {
      expect(imageBuildPauses, [
        const Duration(seconds: 20),
        const Duration(seconds: 60),
      ]);
    });
  });
}
