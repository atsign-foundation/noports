import 'package:npe2e/revocation_tests/stops_at_once.dart';
import 'package:test/test.dart';

/// What a strict v6 npt prints against a v5.20.0 daemon in a revocation pack
/// run, whitespace as printed.
const String _printed = '''
Connecting ... Connected
SHOUT|2026-12-06 03:08:15.114089| post-quantum |Post-quantum posture pqActive; legacy encryption not allowed (--[no-]allow-legacy-encryption); KEMs ml-kem-1024,x-wing (--kems)
2026-12-06 03:08:15.222792 : Will bind to local host: 127.0.0.1 (127.0.0.1)
2026-12-06 03:08:15.223125 : Sending daemon feature check request
2026-12-06 03:08:15.237096 : Device "w1_v5_d5200" on @rv4d has no post-quantum key, so nothing was sent to it; leaving out --no-allow-legacy-encryption allows the session, sending with the encryption earlier releases use

Error : Device "w1_v5_d5200" on @rv4d has no post-quantum
key, so nothing was sent to it; leaving out --no-allow-legacy-encryption
allows the session, sending with the encryption earlier releases use
2026-12-06 03:08:15.237132 : Cleaning up temporary files
''';

void main() {
  const Duration quick = Duration(milliseconds: 175);

  test('what npt printed passes', () {
    expect(
      stopsAtOnceProblems(port: null, output: _printed, elapsed: quick),
      isEmpty,
    );
  });

  test('the words pass when a line break falls inside them', () {
    expect(
      stopsAtOnceProblems(
        port: null,
        output: _printed.substring(_printed.indexOf('Error : ')),
        elapsed: quick,
      ),
      isEmpty,
    );
  });

  test('a run that opened a tunnel fails', () {
    expect(stopsAtOnceProblems(port: 2222, output: _printed, elapsed: quick), [
      'npt opened a tunnel on port 2222',
    ]);
  });

  test('a run that does not say the device has no post-quantum key fails', () {
    expect(
      stopsAtOnceProblems(
        port: null,
        output: _printed.replaceAll('no post-quantum', 'no'),
        elapsed: quick,
      ),
      ['npt did not say "$noPostQuantumKeyWords"'],
    );
  });

  test('a run that does not name the flag fails', () {
    expect(
      stopsAtOnceProblems(
        port: null,
        output: _printed.replaceAll('allows the', 'permits the'),
        elapsed: quick,
      ),
      ['npt did not say "$flagAllowsWords"'],
    );
  });

  test('a run that waited for the daemon fails', () {
    expect(
      stopsAtOnceProblems(
        port: null,
        output: _printed,
        elapsed: stopsAtOnceWithin,
      ),
      ['npt took 15000 ms, not under 15 s'],
    );
  });
}
