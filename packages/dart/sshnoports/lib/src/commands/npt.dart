// dart core packages
import 'dart:async';
import 'dart:io';

// other packages
import 'package:args/args.dart';
// atPlatform packages
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_utils/at_utils.dart';
import 'package:duration/duration.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/npt.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/srvd.dart' show Srvd;
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/create_at_client_cli.dart' show cliParticulars;
import 'package:sshnoports/src/extended_arg_parser.dart';
// local packages
import 'package:sshnoports/src/print_version.dart';

const String _description =
    'NoPorts TCP client: opens an encrypted TCP tunnel to a service on a'
    ' remote device which has no open ports.';

/// Where, in the home directory, --local-socket puts a socket given by name
/// alone. Kept short as socket paths are limited to about 100 bytes.
const String localSocketDirName = '.noports/links';

/// Initialises [cliBase] and answers its client. Only a test replaces it.
Future<AtClient> Function(CLIBase cliBase) openNptClient = (cliBase) async {
  await cliBase.init();
  return cliBase.atClient;
};

/// The name of a per-session storage directory: the time in milliseconds
/// and this process's id, so that two npt processes started in the same
/// millisecond never share one.
String perSessionStorageId() => '${DateTime.now().millisecondsSinceEpoch}_$pid';

/// Runs npt with the command-line arguments [args].
Future<void> main(List<String> args) async {
  const int keepAliveDefaultTimeoutHours = 24;
  const int neverTimeoutDays = 365;

  AtSignLogger.root_level = 'SHOUT';
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();

  Directory? storageDir;

  bool perSessionStorage = false;

  void deleteStorage() {
    if (!perSessionStorage) {
      return;
    }

    // Windows will not let us delete files that are open
    // so will will ignore this step and leave them in %localappdata%\Temp
    if (!Platform.isWindows) {
      if (storageDir?.existsSync() ?? false) {
        stderr.writeln('${DateTime.now()} : Cleaning up temporary files');
        storageDir?.deleteSync(recursive: true);
      }
    }
  }

  /// The unix socket this process is listening on, if any. exit() does not
  /// run the cleanup which closing the socket would, so [exitProgram]
  /// removes it.
  String? boundLocalSocket;

  void exitProgram({int exitCode = 0}) {
    deleteStorage();
    final String? socket = boundLocalSocket;
    if (socket != null &&
        FileSystemEntity.typeSync(socket, followLinks: false) ==
            FileSystemEntityType.unixDomainSock) {
      try {
        File(socket).deleteSync();
      } catch (_) {}
    }
    exit(exitCode);
  }

  ArgParser parser = Npt.createArgParser();

  // Create the printUsage closure
  void printUsage({Object? error}) {
    stderr.write(
        formatCliHelp(description: _description, optionsUsage: parser.usage));
    if (error != null) {
      stderr.writeln('\n$error');
    }
  }

  final String homeDirectory = getHomeDirectory()!;

  // After parsing, this gets set to whatever the command-line specifies
  bool verbose = true;
  bool debug = false;

  await runZonedGuarded(() async {
    try {
      parser.addOption(
        'from',
        abbr: 'f',
        mandatory: true,
        help: 'This client\'s atSign',
      );
      parser.addOption(
        'to',
        abbr: 't',
        mandatory: true,
        help: 'The device daemon\'s atSign',
      );
      parser.addOption(
        'srvd',
        abbr: 'r',
        mandatory: false,
        help: 'The Relay atSign to use. Omit to auto-select '
            'the fastest available relay, or provide a comma-separated list to '
            'pick the best among them.',
      );
      parser.addOption(
        'device',
        abbr: 'd',
        mandatory: true,
        help: 'Receiving device name. $deviceNameFormatHelp',
      );
      parser.addOption(
        'local-port',
        aliases: ['lp'],
        abbr: 'l',
        help: 'client-side local port for the socket tunnel.'
            ' If not supplied, we will ask the o/s for a spare port.'
            ' Alias: --lp',
        defaultsTo: '0',
      );
      parser.addOption(
        'remote-port',
        abbr: 'p',
        aliases: ['rp'],
        help: 'The remote port required, unless --remote-socket is supplied.'
            ' Alias: --rp',
      );
      parser.addOption(
        'remote-socket',
        aliases: ['rs'],
        help: '(Linux and macOS daemons only) Absolute path of a unix socket'
            ' on the device to connect to, instead of --remote-host and'
            ' --remote-port. The daemon must list it in its --permit-open'
            ' as unix:<path>.'
            ' Alias: --rs',
      );
      parser.addOption(
        'local-socket',
        aliases: ['ls'],
        help: '(Linux and macOS only) Listen on a unix socket at this path,'
            ' instead of on --local-host and --local-port. The socket is'
            ' created accessible only to you. A bare name, such as'
            ' pg-reporting.sock, is created in ~/$localSocketDirName'
            ' Alias: --ls',
      );
      parser.addOption(
        'remote-host',
        abbr: 'h',
        aliases: ['rh'],
        defaultsTo: 'localhost',
        help: 'The remote host required'
            ' Alias: --rh',
      );
      parser.addOption(
        'local-host',
        aliases: ['lh'],
        defaultsTo: 'localhost',
        help:
            'Local IP address to bind to, or comma-separated list with fallbacks.'
            ' When specified, npt will act as a gateway by binding to the'
            ' first available IP instead of the default localhost.'
            ' If multiple IPs are provided, only the first valid one is used.'
            ' Example: --local-host 192.168.1.100,10.0.0.50'
            ' To bind to all interfaces, use 0 or 0.0.0.0'
            ' Example: --local-host 0 or --local-host 0.0.0.0'
            ' Alias: --lh',
      );
      parser.addOption(
        'key-file',
        abbr: 'k',
        mandatory: false,
        aliases: const ['keyFile'],
        help:
            'Path to this client\'s atSign\'s keyFile, if not in ~/.atsign/keys/ '
            ' Alias: --keyFile',
      );
      parser.addOption(
        'root-server',
        aliases: const ['root-domain'],
        mandatory: false,
        defaultsTo: 'root.atsign.org',
        help: 'atDirectory domain.'
            ' Alias (for backwards compatibility): --root-domain',
      );
      parser.addOption(
        'daemon-ping-timeout',
        aliases: ['dpt'],
        mandatory: false,
        defaultsTo: DefaultArgs.daemonPingTimeoutSeconds.toString(),
        help: 'Seconds the client should wait for response'
            ' after pinging a daemon.'
            ' Alias: --dpt',
      );
      parser.addFlag(
        'per-session-storage',
        aliases: ['pss'],
        defaultsTo: true,
        negatable: true,
        help: 'Use ephemeral local storage for each session.'
            ' Defaults to true, enabling you to run multiple local clients'
            ' concurrently. However: if you wish to run just one client at a'
            ' time, then you will get a performance boost if you negate this'
            ' flag.'
            ' Alias: --pss',
      );
      parser.addFlag(
        'verbose',
        abbr: 'v',
        defaultsTo: false,
        negatable: false,
        help: 'More logging',
      );
      parser.addFlag(
        'debug',
        defaultsTo: false,
        negatable: false,
        help: 'Log everything this process does, at FINEST',
      );
      parser.addFlag(
        quietFlag,
        abbr: 'q',
        defaultsTo: DefaultArgs.quiet,
        negatable: false,
        help: 'Minimal logging',
      );
      parser.addFlag('help',
          defaultsTo: false, negatable: false, help: 'Print usage');
      parser.addFlag('version',
          defaultsTo: false, negatable: false, help: 'Print version');

      parser.addFlag(
        'ipv4',
        abbr: '4',
        defaultsTo: false,
        negatable: false,
        help: 'Forces npt to bind to IPv4 addresses only',
      );

      parser.addFlag(
        'ipv6',
        abbr: '6',
        defaultsTo: false,
        negatable: false,
        help: 'Forces npt to bind to IPv6 addresses only',
      );

      parser.addFlag(
        'exit-when-connected',
        abbr: 'x',
        help: 'Instead of running the srv in the same process,'
            ' fork the srv,'
            ' print the local port to stdout,'
            ' and exit this program.',
        defaultsTo: false,
        negatable: false,
      );

      parser.addFlag(
        'keep-alive',
        abbr: 'K',
        help: 'Stay alive. If a session ends, create a new session and'
            ' re-bind to the local port. Note that a session can end due to'
            ' being unused after a configurable timeout (see the --timeout'
            ' option) which defaults to 30s; if the --keep-alive flag is'
            ' set but no specific --timeout was provided, then the timeout'
            ' is defaulted to $keepAliveDefaultTimeoutHours hours.',
        defaultsTo: false,
        negatable: false,
      );

      parser.addOption(
        'timeout',
        abbr: 'T',
        mandatory: false,
        defaultsTo: '${DefaultArgs.srvTimeoutInSeconds}s',
        help: 'How long to keep the SocketConnector open if there have been'
            ' no connections. Argument must be supplied in human readable'
            ' form e.g. as follows: "30s" or "1h" or "1h,14m,30s"'
            ' or "7d". To request a "never" timeout, use'
            ' "-T 0" which sets a timeout of $neverTimeoutDays days.\n\n'
            'Note that the timeout is operative on the daemon side so for'
            ' example if you set a timeout of 10 seconds, the session'
            ' will end in slightly less than 10 seconds from the client\'s'
            ' perspective, as a small amount of time elapses before the'
            ' client receives positive confirmation from the daemon that'
            ' it has started its session.',
      );

      parser.addOption(
        'heartbeat',
        abbr: 'H',
        mandatory: false,
        defaultsTo: '${DefaultArgs.controlChannelHeartbeatIntervalMins}m',
        help: 'How frequently to send heartbeats on the connection\'s'
            ' control channel. Heartbeats are an attempt to persuade zealous'
            ' network intermediaries that the control channel shouldn\'t be'
            ' closed due to lack of activity. Heartbeats will not be sent'
            ' to older daemons which do not support them.'
            ' Argument must be supplied in human readable'
            ' form e.g. as follows: "30s" or "1h" or "1h,14m,30s"'
            ' or "7d".',
      );

      parser.addFlag(
        'encrypt-rvd-traffic',
        aliases: ['et'],
        help: 'When true, traffic via the socket rendezvous is encrypted,'
            ' in addition to whatever encryption the traffic already has'
            ' (e.g. an ssh session).'
            ' Alias: --et',
        defaultsTo: DefaultArgs.encryptRvdTraffic,
        negatable: true,
      );

      parser.addOption('passPhrase',
          abbr: 'P',
          mandatory: false,
          help: 'The pass phrase to access the password protected atKeys file');

      parser.addOption(
        'relay-auth-mode',
        aliases: ['ram'],
        help: SshnpArg.relayAuthModeArg.help,
        allowed: RelayAuthMode.values.map((c) => c.name).toList(),
        defaultsTo: RelayAuthMode.escr.name,
      );

      parser.addFlag(
        '443',
        help: 'When true, asks the relay to use port 443 for this session',
        defaultsTo: false,
      );

      PostQuantumOptions.addTo(parser, client: true);

      // Parse Args
      ArgResults parsedArgs = parser.parse(args);

      if (parsedArgs['version'] == true) {
        printVersion();
        exit(0);
      }

      if (parsedArgs['help'] == true) {
        stdout.write(formatCliHelp(
            description: _description, optionsUsage: parser.usage));
        exit(0);
      }

      verbose = parsedArgs['verbose'];
      debug = parsedArgs['debug'];
      final postQuantum = PostQuantumOptions.fromArgResults(parsedArgs);
      String clientAtSign = parsedArgs['from'];
      String daemonAtSign = parsedArgs['to'];
      String srvdAtSign = parsedArgs['srvd'] ?? '';
      String relayNamespace = Srvd.namespace;

      try {
        clientAtSign = AtUtils.fixAtSign(clientAtSign);
        daemonAtSign = AtUtils.fixAtSign(daemonAtSign);
        // Only fix srvd atSign if it's not a list
        if (srvdAtSign.isNotEmpty && !srvdAtSign.contains(',')) {
          srvdAtSign = AtUtils.fixAtSign(srvdAtSign);
        }
      } catch (e) {
        throw ArgumentError(e.toString());
      }

      int remotePort;
      String remoteHost;
      final String? remoteSocket = parsedArgs['remote-socket'];
      if (remoteSocket != null) {
        if (parsedArgs.wasParsed('remote-port') ||
            parsedArgs.wasParsed('remote-host')) {
          throw ArgumentError('--remote-socket may not be combined with'
              ' --remote-host or --remote-port');
        }
        if (!remoteSocket.startsWith('/')) {
          throw ArgumentError('--remote-socket must be an absolute path');
        }
        remoteHost = UnixSocket.hostFor(remoteSocket);
        remotePort = 0;
      } else {
        if (parsedArgs['remote-port'] == null) {
          throw ArgumentError(
              'One of --remote-port and --remote-socket is required');
        }
        remotePort = int.parse(parsedArgs['remote-port']);
        remoteHost = parsedArgs['remote-host'];
      }
      String? localSocket = parsedArgs['local-socket'];
      if (localSocket != null) {
        if (parsedArgs.wasParsed('local-port') ||
            parsedArgs.wasParsed('local-host')) {
          throw ArgumentError('--local-socket may not be combined with'
              ' --local-host or --local-port');
        }
        if (!localSocket.contains('/')) {
          localSocket = '$homeDirectory/$localSocketDirName/$localSocket';
        } else if (!localSocket.startsWith('/')) {
          localSocket = '${Directory.current.path}/$localSocket';
        }
        UnixSocket.validatePath(localSocket);
        // Fail now, rather than once the session has been set up, if the
        // path is taken
        try {
          await UnixSocket.prepareEntry(localSocket);
        } on StateError catch (e) {
          throw SshnpError(e.message);
        }
      }
      String device = parsedArgs['device'];
      String rootDomain = parsedArgs['root-server'] ?? 'root.atsign.org';
      perSessionStorage = parsedArgs['per-session-storage'];
      int localPort = int.parse(parsedArgs['local-port']);
      bool inline = !parsedArgs['exit-when-connected'];
      bool quiet = parsedArgs[quietFlag];
      bool keepAlive = parsedArgs['keep-alive'];

      // Do we have a valid device name?
      // First of all let's snakify it
      device = snakifyDeviceName(device);
      // and now check it against desired regex
      if (invalidDeviceName(device)) {
        throw ArgumentError(invalidDeviceNameMsg);
      }

      // A listen progress listener for the CLI
      // Will only log if verbose is false, since if verbose is true
      // there will already be a boatload of log messages.
      // However, will NOT log if the quiet flag has been set.
      void logProgress(String s) {
        if (!verbose && !quiet) {
          stderr.writeln('${DateTime.now()} : $s');
        }
      }

      if (keepAlive && !inline) {
        // keep alive only applies when running inline
        throw ArgumentError('--keep-alive and --exit-when-connected'
            ' are mutually exclusive');
      }

      // Windows will not let us delete files in use so
      // We will point storage to temp directory and let OS clean up
      late String uniqueID;
      if (perSessionStorage) {
        uniqueID = perSessionStorageId();
      } else {
        uniqueID = 'single';
      }
      if (Platform.isWindows) {
        storageDir = Directory(standardAtClientStoragePath(
          baseDir: Platform.environment['TEMP']!,
          atSign: clientAtSign,
          progName: '.npt',
          uniqueID: uniqueID,
        ));
      } else {
        storageDir = Directory(standardAtClientStoragePath(
          baseDir: homeDirectory,
          atSign: clientAtSign,
          progName: '.npt',
          uniqueID: uniqueID,
        ));
      }
      storageDir?.createSync(recursive: true);

      ProcessSignal.sigint.watch().listen((signal) {
        exitProgram(exitCode: 130);
      });
      if (!Platform.isWindows) {
        ProcessSignal.sigterm.watch().listen((signal) {
          exitProgram(exitCode: 0);
        });
      }

      CLIBase cliBase = CLIBase(
          atSign: clientAtSign,
          atKeysFilePath: parsedArgs['key-file'],
          nameSpace: DefaultArgs.namespace,
          rootDomain: rootDomain,
          homeDir: getHomeDirectory(),
          storageDir: storageDir?.path,
          verbose: parsedArgs['verbose'],
          syncDisabled: true,
          passPhrase: parsedArgs['passPhrase'],
          preference: postQuantum.preference()
            ..atClientParticulars = cliParticulars('atsc.npt'));
      if (!verbose) AtSignLogger.root_level = 'SHOUT';

      if (debug) {
        AtSignLogger.root_level = 'finest';
        cliBase.logger.logger.level = Level.FINEST;
      }

      await completePostQuantumStartUp(
        await openNptClient(cliBase),
        program: 'client',
        publishes: clientPostQuantumNamespaces,
      );

      String timeoutArg = parsedArgs['timeout'];
      if (timeoutArg == '0') {
        // "never" timeout - make it a year
        logProgress('Requested "never" timeout: set to $neverTimeoutDays days');
        timeoutArg = '${neverTimeoutDays}d';
      }
      // If we're doing keep-alive but we didn't get a specific timeout
      // then we'll set the timeout to [keepAliveDefaultTimeoutHours] hours
      if (keepAlive && !parsedArgs.wasParsed('timeout')) {
        logProgress('Requested keep-alive without specifying a timeout:'
            ' setting timeout to $keepAliveDefaultTimeoutHours hours');
        timeoutArg = '${keepAliveDefaultTimeoutHours}h';
      }

      // Determine address type from IPv4/IPv6 flags
      InternetAddressType? addressType;
      if (parsedArgs['ipv4'] && parsedArgs['ipv6']) {
        stderr.writeln('Error: Cannot specify both --ipv4 and --ipv6 flags');
        exitProgram(exitCode: 1);
      } else if (parsedArgs['ipv4']) {
        addressType = InternetAddressType.IPv4;
      } else if (parsedArgs['ipv6']) {
        addressType = InternetAddressType.IPv6;
      }

      // Parse and validate local host with address type filtering
      final hostsString = parsedArgs['local-host'] as String;
      final parsedHosts = HostValidator.parseHostsList(hostsString);

      // Find the first host that can actually bind to the port
      final localHost = await HostValidator.findBindableHost(
          hostsString, localPort,
          addressType: addressType);

      String? resolvedLocalHost;
      String?
          originalLocalHost; // Keep track of the original hostname for display
      if (localSocket != null) {
        resolvedLocalHost = UnixSocket.hostFor(localSocket);
      } else if (localHost != null) {
        originalLocalHost = localHost; // Store the original hostname
        final resolvedAddress = await HostValidator.resolveHost(localHost,
            addressType: addressType);
        if (resolvedAddress != null) {
          resolvedLocalHost = resolvedAddress.address;
          if (!quiet) {
            if (parsedHosts.length == 1) {
              stderr.writeln(
                  '${DateTime.now()} : Will bind to local host: $localHost (${resolvedAddress.address})');
            } else {
              stderr.writeln(
                  '${DateTime.now()} : Will bind to local host: $localHost (${resolvedAddress.address}) (first bindable from: ${parsedHosts.join(', ')})');
            }
          }
        }
      }

      // Validate that resolved IP matches the requested address type
      if (resolvedLocalHost != null && addressType != null) {
        final resolvedAddress = InternetAddress.tryParse(resolvedLocalHost);
        if (resolvedAddress != null) {
          if (addressType == InternetAddressType.IPv4 &&
              resolvedAddress.type != InternetAddressType.IPv4) {
            stderr.writeln(
                'Error: --ipv4 flag specified but resolved to IPv6 address: $resolvedLocalHost');
            exitProgram(exitCode: 1);
          } else if (addressType == InternetAddressType.IPv6 &&
              resolvedAddress.type != InternetAddressType.IPv6) {
            stderr.writeln(
                'Error: --ipv6 flag specified but resolved to IPv4 address: $resolvedLocalHost');
            exitProgram(exitCode: 1);
          }
        }
      }

      if (resolvedLocalHost == null) {
        final addressTypeStr = addressType == InternetAddressType.IPv4
            ? ' (IPv4 only)'
            : addressType == InternetAddressType.IPv6
                ? ' (IPv6 only)'
                : '';
        stderr.writeln(
            'Error: No bindable hosts found for port $localPort in: ${parsedHosts.join(', ')}$addressTypeStr');
        exitProgram(exitCode: 1);
      }

      // auto select the best relay if none is specified
      if (srvdAtSign.isEmpty || srvdAtSign.contains(',')) {
        logProgress(
          'No relay supplied, will find the lowest-latency relay available; '
          'this may take up to 25 seconds',
        );
        List<Atsign>? rvAtSigns;
        if (srvdAtSign.isNotEmpty) {
          rvAtSigns =
              srvdAtSign.split(',').map((a) => a.trim().toAtsign()).toList();
        }
        final rs = RelaySelector(
          atClient: cliBase.atClient,
          clientAtSign: clientAtSign,
          sshnpdAtSign: daemonAtSign,
          device: device,
          rootDomain: rootDomain,
        );
        srvdAtSign = await rs.selectBestRelay(rvAtSigns: rvAtSigns);
        relayNamespace = rs.namespaceFor(srvdAtSign);
      }

      NptParams params = NptParams(
        clientAtSign: clientAtSign,
        sshnpdAtSign: daemonAtSign,
        srvdAtSign: srvdAtSign,
        remoteHost: remoteHost,
        remotePort: remotePort,
        device: device,
        localPort: localPort,
        verbose: verbose,
        rootDomain: rootDomain,
        inline: inline,
        daemonPingTimeout:
            Duration(seconds: int.parse(parsedArgs['daemon-ping-timeout'])),
        encryptRvdTraffic: parsedArgs['encrypt-rvd-traffic'],
        relayAuthMode:
            RelayAuthMode.values.byName(parsedArgs['relay-auth-mode']),
        // Prescriptive only when the user actually passed the flag (this parser
        // has a defaultsTo, so the value alone can't tell explicit from default).
        relayAuthModeExplicit: parsedArgs.wasParsed('relay-auth-mode'),
        relayNamespace: relayNamespace,
        timeout: parseDuration(timeoutArg),
        controlChannelHeartbeat: parseDuration(parsedArgs['heartbeat']),
        localHost: resolvedLocalHost,
        only443: parsedArgs['443'],
      );

      while (true) {
        final npt = Npt.create(
          params: params,
          atClient: cliBase.atClient,
        );

        npt.progressStream?.listen((s) => logProgress(s));

        try {
          final actualLocalPort = await npt.run();
          params.localPort = actualLocalPort;

          if (localSocket != null) {
            // When not inline, the socket belongs to the srv we forked
            boundLocalSocket = inline ? localSocket : null;
            logProgress('npt is listening on unix socket $localSocket');

            if (!inline) {
              stdout.writeln(localSocket);
            }
          } else {
            // Show detailed binding address with original hostname and resolved IP
            String resolvedIP =
                params.localHost!; // This is now the resolved IP
            String hostDisplay = originalLocalHost ??
                resolvedIP; // Use original hostname if available

            logProgress(
                'npt is listening on $hostDisplay:$actualLocalPort ($resolvedIP:$actualLocalPort)');

            if (!inline) {
              stdout.writeln('$actualLocalPort');
            }
          }
        } on TimeoutException catch (e) {
          logProgress(e.toString());
          await npt.close();
          if (!keepAlive) {
            throw SshnpError(e.toString());
          }
        } on SshnpError catch (e) {
          logProgress(e.toString());
          await npt.close();
          if (!keepAlive) {
            rethrow;
          }
        } catch (e) {
          logProgress(e.toString());
          await npt.close();
          if (!keepAlive) {
            rethrow;
          }
        }

        await npt.done;
        // Closing the session removed the socket
        boundLocalSocket = null;

        if (keepAlive) {
          logProgress('Session ended, keep-alive is set:'
              ' will wait 5 seconds and retry');
          await Future.delayed(Duration(seconds: 5));
        } else {
          if (inline) {
            logProgress('Session ended');
          }
          // not keeping alive - break out of the "while (true)"
          break;
        }
      }

      exitProgram(exitCode: 0);
    } on ArgumentError catch (error) {
      printUsage(error: error);
      exitProgram(exitCode: 1);
    } on FormatException catch (error) {
      printUsage(error: error);
      exitProgram(exitCode: 1);
    } on StartRefusedException {
      exitProgram(exitCode: 1);
    } on SshnpException catch (error, stackTrace) {
      stderr.writeln('\nError : $error');
      if (verbose) {
        stderr.writeln('\nStack Trace: $stackTrace');
      }
      exitProgram(exitCode: 1);
    } on AtKeysUnusableException {
      // NOTE CLIBase.init has already said why on stderr
      exitProgram(exitCode: 1);
    } catch (error, stackTrace) {
      stderr.writeln('\nError : $error');
      stderr.writeln('\nStack Trace: $stackTrace');
      exitProgram(exitCode: 1);
    }
  }, (Object error, StackTrace stackTrace) async {
    if (error is SshnpError) {
      stderr.writeln('\nError: $error');
    } else {
      stderr.writeln('\nError: $error');
      stderr.writeln('\nStack Trace: $stackTrace');
    }
    exitProgram(exitCode: 1);
  });
}
