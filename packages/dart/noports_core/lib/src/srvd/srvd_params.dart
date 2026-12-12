import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/srvd/build_env.dart';
import 'package:noports_core/src/srvd/loop_lag.dart';

/// How often srvd re-checks, by default, that the signing keys a live session
/// was authenticated with haven't been withdrawn.
const Duration defaultSigningKeyCheckInterval = Duration(minutes: 5);

/// How often srvd re-checks, by default, the client data signing keys of the
/// sessions it reports to a collector Atsign.
const Duration defaultReportedSigningKeyCheckInterval = Duration(seconds: 3);

class SrvdParams {
  final String atSign;
  final String homeDirectory;
  final String atKeysFilePath;
  final String passPhrase;
  final String managerAtsign;
  final String ipAddress;
  final bool verbose;
  final bool logTraffic;
  final String rootDomain;
  final bool perSessionStorage;
  final bool debug;

  /// Whether to start an isolate where all connections are to the same port
  final bool bind443;

  /// The actual port to bind to - for example in a docker env you may wish
  /// to forward port 443 on the host to some local port in the container
  final int localBindPort443;

  /// How often (seconds) to re-check that each live session's ESCR signing
  /// keys haven't been withdrawn, ending a session one of them has been
  /// withdrawn from; 0 turns the check off, [reportedSigningKeyCheckSecs]'s
  /// included.
  final int signingKeyCheckSecs;

  /// How often (seconds) to re-check the client data signing keys of the
  /// sessions this relay reports to [telemetryCollectorAtsign], as well as
  /// every [signingKeyCheckSecs]; 0 leaves them to that re-check alone.
  final int reportedSigningKeyCheckSecs;

  /// The collector Atsign this relay sends telemetry to; null sends none.
  final String? telemetryCollectorAtsign;

  /// How often (seconds) to log the main isolate's event-loop lag, for
  /// benchmarking; 0 logs none. At most [maxReportLoopLagSecs].
  final int reportLoopLagSecs;

  final PostQuantumOptions postQuantum;

  /// The longest [reportLoopLagSecs], [LoopLagProbe.maxReportEvery].
  static final int maxReportLoopLagSecs =
      LoopLagProbe.maxReportEvery.inSeconds;

  /// How long (seconds) a relayed connection stays open with nothing relayed
  /// once one end has finished sending; 0 closes it as soon as either end
  /// finishes. At most [maxHalfCloseTimeoutSecs].
  final int halfCloseTimeoutSecs;

  /// The longest [halfCloseTimeoutSecs], and its default: the Dart client and
  /// daemon wait no longer than this, so a longer wait here would gain
  /// nothing.
  static final int maxHalfCloseTimeoutSecs = tunnelHalfCloseTimeout.inSeconds;

  // Non param variables
  static final ArgParser parser = _createArgParser();

  SrvdParams({
    required this.atSign,
    required this.homeDirectory,
    required this.atKeysFilePath,
    required this.passPhrase,
    required this.managerAtsign,
    required this.ipAddress,
    required this.verbose,
    required this.logTraffic,
    required this.rootDomain,
    required this.perSessionStorage,
    required this.bind443,
    required this.localBindPort443,
    required this.signingKeyCheckSecs,
    required this.debug,
    required this.postQuantum,
    this.telemetryCollectorAtsign,
    this.reportLoopLagSecs = 0,
    int? reportedSigningKeyCheckSecs,
    int? halfCloseTimeoutSecs,
  })  : reportedSigningKeyCheckSecs = reportedSigningKeyCheckSecs ??
            defaultReportedSigningKeyCheckInterval.inSeconds,
        halfCloseTimeoutSecs =
            halfCloseTimeoutSecs ?? tunnelHalfCloseTimeout.inSeconds;

  static Future<SrvdParams> fromArgs(List<String> args) async {
    // Arg check
    ArgResults r = parser.parse(args);

    String atSign = r['atsign'];
    String homeDirectory;
    try {
      homeDirectory = getHomeDirectory(throwIfNull: true)!;
    } catch (e) {
      throw ArgumentError(e);
    }

    return SrvdParams(
      atSign: atSign,
      homeDirectory: homeDirectory,
      atKeysFilePath:
          r['key-file'] ?? getDefaultAtKeysFilePath(homeDirectory, atSign),
      passPhrase: r['pass-phrase'],
      managerAtsign: r['manager'],
      ipAddress: r['ip'],
      verbose: r['verbose'],
      logTraffic: BuildEnv.enableSnoop && r['snoop'],
      rootDomain: r['root-server'] ?? 'root.atsign.org',
      perSessionStorage: r['per-session-storage'],
      bind443: r['443'],
      localBindPort443: r['443-bind-port'] == null
          ? 443
          : int.parse(r['443-bind-port']),
      signingKeyCheckSecs: _nonNegative(
        'signing-key-check-secs',
        int.parse(r['signing-key-check-secs']),
      ),
      reportedSigningKeyCheckSecs: _nonNegative(
        'reported-signing-key-check-secs',
        int.parse(r['reported-signing-key-check-secs']),
      ),
      debug: r['debug'],
      postQuantum: PostQuantumOptions.fromArgResults(r),
      telemetryCollectorAtsign: _atsignOption(
        'telemetry-collector-atsign',
        r['telemetry-collector-atsign'],
      ),
      reportLoopLagSecs: _atMost(
        'report-loop-lag-secs',
        _nonNegative(
          'report-loop-lag-secs',
          int.parse(r['report-loop-lag-secs']),
        ),
        maxReportLoopLagSecs,
      ),
      halfCloseTimeoutSecs: _atMost(
        'half-close-timeout-secs',
        _nonNegative(
          'half-close-timeout-secs',
          int.parse(r['half-close-timeout-secs']),
        ),
        maxHalfCloseTimeoutSecs,
      ),
    );
  }

  static String? _atsignOption(String option, String? value) {
    if (value == null) return null;
    try {
      return value.toAtsign().toString();
    } catch (_) {
      throw ArgumentError('--$option must be an Atsign, but was $value');
    }
  }

  static int _nonNegative(String option, int value) => value >= 0
      ? value
      : throw ArgumentError('--$option must not be negative, but was $value');

  static int _atMost(String option, int value, int max) => value <= max
      ? value
      : throw ArgumentError('--$option must be at most $max, but was $value');

  static ArgParser _createArgParser() {
    var parser = ArgParser(
      usageLineLength: stdout.hasTerminal ? stdout.terminalColumns : null,
    );

    // Basic arguments
    parser.addOption(
      'key-file',
      abbr: 'k',
      mandatory: false,
      aliases: const ['keyFile'],
      help:
          'atSign\'s atKeys file if not in ~/.atsign/keys/'
          '  Alias: --keyFile',
    );
    parser.addOption(
      'pass-phrase',
      aliases: const ['passPhrase'],
      abbr: 'P',
      help: 'Pass Phrase to encrypt/decrypt the password protected atKeys file',
      mandatory: false,
      defaultsTo: '',
      hide: true,
    );
    parser.addOption(
      'atsign',
      abbr: 'a',
      mandatory: true,
      help: 'atSign for srvd',
    );
    parser.addOption(
      'manager',
      abbr: 'm',
      defaultsTo: 'open',
      mandatory: false,
      help:
          'Managers atSign that srvd will accept requests from. Default is any atSign can use srvd',
    );
    parser.addOption(
      'ip',
      abbr: 'i',
      mandatory: true,
      help: 'FQDN/IP address sent to clients',
    );
    parser.addFlag(
      'verbose',
      abbr: 'v',
      help: 'Show more logs (INFO and above)',
    );
    parser.addFlag(
      'debug',
      defaultsTo: false,
      help: 'Show all logs (FINEST and above)',
    );
    if (BuildEnv.enableSnoop) {
      parser.addFlag(
        'snoop',
        abbr: 's',
        defaultsTo: false,
        help: 'Log traffic passing through service',
      );
    }
    parser.addOption(
      'root-server',
      aliases: const ['root-domain'],
      mandatory: false,
      defaultsTo: 'root.atsign.org',
      help:
          'atDirectory domain.'
          ' Alias (for backwards compatibility): --root-domain',
    );
    parser.addFlag(
      'per-session-storage',
      aliases: ['pss'],
      defaultsTo: true,
      negatable: true,
      help:
          'Use ephemeral local storage for each session.'
          ' When true, allows you to run multiple srvds concurrently on the'
          ' same host, as the same user. When false, only a single local srvd'
          ' may run concurrently on the same host as the same user.'
          ' Alias: --pss',
    );
    parser.addFlag(
      '443',
      defaultsTo: false,
      help:
          'Also bind to port 443, to support clients which want to connect'
          ' only to port 443 (for ... \$reasons)',
    );
    parser.addOption(
      '443-bind-port',
      mandatory: false,
      help:
          'The actual port to bind to - for example in a docker env you may'
          ' wish to forward port 443 on the host to a different port in the'
          ' container',
    );
    parser.addOption(
      'relay-auth-detect-window-ms',
      mandatory: false,
      hide: true,
      help:
          'Has no effect, and is accepted so that existing command lines keep'
          ' working. srvd takes each side\'s relay auth mode from the session'
          ' request, or from the client\'s auth_modes notification for a side'
          ' the request leaves to it; it never decides one from how long a'
          ' socket stays silent.',
    );
    parser.addOption(
      'signing-key-check-secs',
      mandatory: false,
      defaultsTo: '${defaultSigningKeyCheckInterval.inSeconds}',
      help:
          'How often (seconds) to re-check that the signing keys each live'
          ' session was authenticated with (ESCR) are still valid. A session'
          ' is ended once the enrollment that published one of them is'
          ' revoked, superseded, deleted or expires. 0 turns the check off,'
          ' --reported-signing-key-check-secs included.',
    );
    parser.addOption(
      'reported-signing-key-check-secs',
      mandatory: false,
      defaultsTo: '${defaultReportedSigningKeyCheckInterval.inSeconds}',
      help:
          'How often (seconds) to re-check the client data signing keys of'
          ' the sessions this relay reports to --telemetry-collector-atsign,'
          ' as well as every --signing-key-check-secs. 0 leaves them to that'
          ' re-check alone.',
    );
    parser.addOption(
      'telemetry-collector-atsign',
      mandatory: false,
      help:
          'The Control Center collector Atsign to send session telemetry to,'
          ' for the sessions of Atsigns on the opted-in list it shares with'
          ' this relay. Off when absent.',
    );
    parser.addOption(
      'report-loop-lag-secs',
      mandatory: false,
      defaultsTo: '0',
      hide: true,
      help: 'How often (seconds) to log the event-loop lag, for benchmarks;'
          ' 0 logs none, and at most $maxReportLoopLagSecs.',
    );
    PostQuantumOptions.addTo(parser);
    parser.addOption(
      'half-close-timeout-secs',
      mandatory: false,
      defaultsTo: '${tunnelHalfCloseTimeout.inSeconds}',
      help:
          'How long (seconds) a relayed connection stays open with nothing'
          ' relayed once one end has finished sending, so that the other end'
          ' can still send its answer. 0 closes a connection as soon as'
          ' either end finishes. At most $maxHalfCloseTimeoutSecs, which is'
          ' also how long the Dart client and daemon wait.',
    );
    parser.addFlag(
      'help',
      defaultsTo: false,
      negatable: false,
      help: 'Print usage',
    );
    parser.addFlag(
      'version',
      defaultsTo: false,
      negatable: false,
      help: 'Print version',
    );
    return parser;
  }
}
