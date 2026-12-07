/// The option that makes a v6 client strict: it sends nothing to a peer with
/// no post-quantum key.
const String strictClientOption = '--no-allow-legacy-encryption';

/// What a strict v6 npt says about a daemon with no post-quantum key, in two
/// parts that the line wraps between.
const String noPostQuantumKeyWords = 'has no post-quantum key';
const String flagAllowsWords =
    'leaving out --no-allow-legacy-encryption allows the session';

/// What a v6 client started by default says once it has sent to a peer with
/// legacy encryption.
const String wentLegacyWords = 'has not been upgraded to NoPorts v6';

/// How soon a strict v6 npt stops on a v5 daemon: under the 20 seconds a
/// client waits for a daemon's answer, so a stop within it did not wait for
/// one.
const Duration stopsAtOnceWithin = Duration(seconds: 15);

/// What is wrong with a strict v6 npt's run against a daemon with no
/// post-quantum key, given the [port] it opened, the [output] it printed
/// and how long it took; empty when it stopped within [stopsAtOnceWithin] and
/// said both [noPostQuantumKeyWords] and [flagAllowsWords].
List<String> stopsAtOnceProblems({
  required int? port,
  required String output,
  required Duration elapsed,
}) {
  final String flat = output.replaceAll(RegExp(r'\s+'), ' ');
  return [
    if (port != null) 'npt opened a tunnel on port $port',
    if (!flat.contains(noPostQuantumKeyWords))
      'npt did not say "$noPostQuantumKeyWords"',
    if (!flat.contains(flagAllowsWords)) 'npt did not say "$flagAllowsWords"',
    if (elapsed >= stopsAtOnceWithin)
      'npt took ${elapsed.inMilliseconds} ms, not under'
          ' ${stopsAtOnceWithin.inSeconds} s',
  ];
}
