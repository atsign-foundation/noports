import 'dart:convert';

const String _uuid =
    '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}';

/// What a relay logs when a client asks for port 443 and it is not bound to
/// it.
const String relayRefuses443 =
    'Client requested port 443 but this relay is not bound to port 443';

/// The session a client's log says it connected, or null.
String? connectedSessionId(String clientLog) => RegExp(
  'Session ($_uuid) connected successfully',
).firstMatch(clientLog)?.group(1);

/// Whether a relay's log records a port request for [sessionId].
bool relayRecordsPortRequest(String relayLog, String sessionId) =>
    LineSplitter.split(relayLog).any(
      (line) =>
          line.contains('New session request') && line.contains(sessionId),
    );

/// The sides of [sessionId], `A` for [atSignA] and `B` for [atSignB], that a
/// relay's log says verified their authentication with ESCR.
///
/// On two ports a side's verifier names the session and side. On port 443
/// every socket is verified with ESCR, and the relay names the atSign and
/// session each verified socket is for.
Set<String> escrVerifiedSides(
  String relayLog, {
  required String sessionId,
  required String atSignA,
  required String atSignB,
}) {
  final String sid = RegExp.escape(sessionId);
  final RegExp perSide = RegExp(
    'RelayAuthVerifier(?:ESCR \\($sid side([AB])\\) \\|Verification success'
    '|Auto \\($sid side([AB])\\) \\|Auto-detected ESCR; verification success)',
  );
  final RegExp singlePort = RegExp(
    'Authenticated socket connection verified for (@\\S+) in session $sid\\b',
  );
  final Set<String> sides = {};
  for (final String line in LineSplitter.split(relayLog)) {
    final RegExpMatch? side = perSide.firstMatch(line);
    if (side != null) {
      sides.add(side.group(1) ?? side.group(2)!);
      continue;
    }
    final String? atSign = singlePort.firstMatch(line)?.group(1)?.toLowerCase();
    if (atSign == atSignA.toLowerCase()) sides.add('A');
    if (atSign == atSignB.toLowerCase()) sides.add('B');
  }
  return sides;
}

/// The script lines a refused client's container ends with, so that the
/// pack can tell npt's own exit from its time limit.
const String nptOutputBegins = 'npt stdout begins';
const String nptOutputEnds = 'npt stdout ends';
const String nptExitCodePrefix = 'npt exit code: ';

/// Why a client that asked a relay not in 443 mode for port 443 was not
/// refused as it should be, or null when it was: npt exited non-zero on its
/// own, printed no local port, and the relay logged its refusal.
String? refusalFailure({
  required int containerExitCode,
  required String clientStdout,
  required String relayLog,
}) {
  if (containerExitCode == 124) {
    return 'npt did not exit before its time limit';
  }
  final RegExpMatch? exit = RegExp(
    '^${RegExp.escape(nptExitCodePrefix)}(\\d+)\$',
    multiLine: true,
  ).firstMatch(clientStdout);
  if (exit == null) {
    return 'npt did not exit on its own (exit $containerExitCode)';
  }
  if (exit.group(1) == '0') {
    return 'npt exited 0';
  }
  final int begins = clientStdout.indexOf(nptOutputBegins);
  final int ends = clientStdout.indexOf(nptOutputEnds);
  if (begins < 0 || ends < begins) {
    return 'npt\'s output was not captured';
  }
  final String output = clientStdout.substring(
    begins + nptOutputBegins.length,
    ends,
  );
  if (LineSplitter.split(
    output,
  ).any((line) => RegExp(r'^\s*\d+\s*$').hasMatch(line))) {
    return 'npt printed a local port';
  }
  if (!relayLog.contains(relayRefuses443)) {
    return 'the relay\'s log does not say "$relayRefuses443"';
  }
  return null;
}
