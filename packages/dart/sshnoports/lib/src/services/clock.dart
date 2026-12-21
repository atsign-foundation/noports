/// The time, and a way to wait.
abstract interface class Clock {
  /// The current time.
  DateTime now();

  /// Completes after [duration].
  Future<void> sleep(Duration duration);
}

/// The system clock.
final class SystemClock implements Clock {
  /// Creates the system clock.
  const SystemClock();

  @override
  DateTime now() => DateTime.now();

  @override
  Future<void> sleep(Duration duration) => Future.delayed(duration);
}
