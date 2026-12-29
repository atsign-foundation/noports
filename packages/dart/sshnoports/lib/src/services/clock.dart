/// The time, and a way to wait.
abstract interface class Clock {
  /// The current time, which steps when the system's clock is set.
  DateTime now();

  /// The time passed since a fixed moment, which no setting of the system's
  /// clock changes.
  Duration get elapsed;

  /// Completes after [duration].
  Future<void> sleep(Duration duration);
}

/// The system clock.
final class SystemClock implements Clock {
  /// Creates the system clock.
  const SystemClock();

  static final Stopwatch _stopwatch = Stopwatch()..start();

  @override
  DateTime now() => DateTime.now();

  @override
  Duration get elapsed => _stopwatch.elapsed;

  @override
  Future<void> sleep(Duration duration) => Future.delayed(duration);
}
