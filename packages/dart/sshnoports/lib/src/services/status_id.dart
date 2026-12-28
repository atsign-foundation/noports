import 'dart:math';

final Random _random = Random.secure();

/// A new status id, from 16 bytes of the system's secure random source.
String randomStatusId() => [
      for (int i = 0; i < 16; i++)
        _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
