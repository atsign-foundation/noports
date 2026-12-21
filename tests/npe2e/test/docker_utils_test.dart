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
  final Stopwatch _clock = Stopwatch()..start();

  /// When each attempt started, measured from when this was made.
  final List<Duration> startedAt = [];

  int get calls => startedAt.length;

  Future<Process> call() {
    startedAt.add(_clock.elapsed);
    final int attempt = calls;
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

    test('when every attempt fails, then it throws after the third with its'
        ' output, having printed the two before it', () async {
      final builds = _Builds([2, 2, 2]);

      final (printed, error) = await _run(
        () => buildImageWithRetries(
          'img',
          builds.call,
          context: ', after its pull failed',
          pauses: _noPauses,
        ),
      );

      expect(builds.calls, 3);
      expect('$error', contains('Failed to build docker image img in 3'));
      expect('$error', contains('attempts, after its pull failed (exit 2)'));
      expect('$error', contains('attempt 3 line 3\nattempt 3 stderr'));
      expect(
        printed.where((p) => p.contains('failed on attempt')),
        hasLength(2),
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

      final (_, error) = await _run(
        () => buildImageWithRetries(
          'img',
          builds.call,
          pauses: [const Duration(milliseconds: 300), Duration.zero],
        ),
      );

      expect(error, isNull);
      expect(
        builds.startedAt.first,
        lessThan(const Duration(milliseconds: 300)),
        reason: 'the first attempt does not wait',
      );
      expect(
        builds.startedAt.last - builds.startedAt.first,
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

    test('when a failed build writes to both streams, then its output keeps'
        ' them on separate lines', () async {
      final (_, error) = await _run(
        () => buildImageWithRetries(
          'img',
          () => Process.start('sh', [
            '-c',
            'printf "to stdout"; printf "to stderr" >&2; exit 1',
          ]),
          pauses: const [],
        ),
      );

      expect('$error', contains('to stdout\nto stderr'));
    });

    test('the pauses between attempts are 20 s, then 60 s', () {
      expect(imageBuildPauses, [
        const Duration(seconds: 20),
        const Duration(seconds: 60),
      ]);
    });

    test('a failed build keeps its last 600 lines', () async {
      final (_, error) = await _run(
        () => buildImageWithRetries(
          'img',
          _Builds([1], lines: 700).call,
          pauses: const [],
        ),
      );

      expect('$error', contains('\nattempt 1 line 102\n'));
      expect('$error', isNot(contains('\nattempt 1 line 101\n')));
      expect('$error', contains('attempt 1 stderr'));
    });
  });
}
