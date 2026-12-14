// NOTE: runs at_client_cli 1.2.0's own command functions, several of which
// it marks visible for testing; a later at_client_cli may change them.
// ignore_for_file: invalid_use_of_visible_for_testing_member
library;

import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_auth/at_auth.dart' show retrofitSerializer;
import 'package:at_auth/at_auth_io.dart' show fileRetrofitSerializer;
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:at_client_cli/src/commands/parser_usage.dart';
import 'package:at_client_cli/src/register/onboarding_util.dart';
import 'package:at_client_cli/src/util/keys_problem.dart'
    show reportKeysProblem;
import 'package:at_client_cli/src/version.dart' show packageVersion;
import 'package:at_utils/at_utils.dart' show AtUtils;
import 'package:chalkdart/chalk.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/src/commands/utils/enrolling_posture.dart';
import 'package:noports_core/src/common/post_quantum.dart';

/// The commands at_client_cli runs on a client opened from a keyfile, each
/// with whether that client waits for its post-quantum start-up first.
final Map<String, (Future<Object?> Function(ArgResults, AtClient), bool)>
_clientCommands = {
  'spp': (auth_cli.setSpp, false),
  'otp': (auth_cli.outputOtp, false),
  'interactive': (auth_cli.interactive, true),
  'list': ((ar, client) => auth_cli.list(ar, client), true),
  'fetch': (auth_cli.fetch, false),
  'approve': ((ar, client) => auth_cli.approve(ar, client), true),
  'auto': (auth_cli.autoApprove, true),
  'deny': (auth_cli.deny, false),
  'revoke': (auth_cli.revoke, false),
  'unrevoke': (auth_cli.unrevoke, false),
  'delete': (auth_cli.deleteEnrollment, false),
};

/// What NoPorts' at_activate adds to at_client_cli's usage.
const String atActivateUsageNote =
    'Every command runs at --posture $_defaultPostureName unless --posture'
    ' names another, and its client mints keys for, and seals to, the KEMs'
    ' --${PostQuantumOptions.kemsOption} names'
    ' (default ${PostQuantumOptions.defaultKemsValue}).';

const String _defaultPostureName = 'pqActive';

/// The command NoPorts adds to at_activate that conveys the private halves of
/// the keys NoPorts clients publish.
const String conveyorCommand = 'conveyor';

/// What `at_activate conveyor --help` says the command does.
const String conveyorUsage =
    'Publishes the post-quantum keys NoPorts clients need at "sshnp" and'
    ' "sshrvd", or waits until this keyfile holds their private halves, then'
    ' sends those private halves to each other keyfile of the Atsign, granted'
    ' those namespaces, that asks for them while it runs. Its keyfile needs'
    ' read-write access to "sshnp" and "sshrvd". It runs until interrupted.';

/// How often `conveyor` asks the Atsign's other enrollments again for a
/// private half its keyfile does not hold. Only a test changes it.
@visibleForTesting
Duration conveyorAskInterval = const Duration(seconds: 60);

/// Runs at_client_cli's at_activate with [arguments] as [program] at
/// [programVersion], and answers its exit code: every command at
/// [defaultEnrollingPosture] unless `--posture` names another, and every
/// client it opens minting keys for, and sealing to, the KEMs `--kems` names.
///
/// [openClient] opens an approving command's client, [settings] may replace
/// the settings `onboard` and `enroll` run with, and [stopSignals] stands for
/// the interrupt and termination signals `conveyor` stops on; all three are
/// for a test.
Future<int> runAtActivate(
  List<String> arguments, {
  required String program,
  required String programVersion,
  ApproverClientOpener openClient = createAtClient,
  auth_cli.EnrollerSettings Function(auth_cli.EnrollerSettings)? settings,
  Stream<ProcessSignal>? stopSignals,
}) async {
  _addConveyorCommand();
  _addKemsOption();
  final implicit = auth_cli.withImplicitOnboard(arguments);
  ArgResults? top;
  try {
    top = auth_cli.aca.parser.parse(implicit.arguments);
  } on FormatException {
    top = null;
  }
  final ArgResults? command = top?.command;
  final String? name = command?.name;
  if (top != null && _usageOrVersion(top, programVersion)) return 0;
  if (command == null ||
      !(name == 'onboard' ||
          name == 'enroll' ||
          name == conveyorCommand ||
          _clientCommands.containsKey(name))) {
    final code = await auth_cli.main(
      withDefaultPosture(arguments, command),
      program: program,
      programVersion: programVersion,
    );
    if (command == null) stderr.writeln(atActivateUsageNote);
    return code;
  }

  if (implicit.warning != null) stderr.writeln(implicit.warning);
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();
  retrofitSerializer = fileRetrofitSerializer;
  AtSignLogger.root_level = command.wasParsed(AuthCliArgs.argNameDebug)
      ? 'finest'
      : command.wasParsed(AuthCliArgs.argNameVerbose)
      ? 'info'
      : 'shout';
  try {
    final posture = withKems(
      AuthCliArgs.postureIn(command) ?? defaultEnrollingPosture,
      kemsIn(command),
    );
    auth_cli.EnrollerSettings enrollerSettings() {
      final at = _settingsAt(command, posture, program, programVersion);
      return settings?.call(at) ?? at;
    }

    Future<AtClient> open(PqPosture at, {required bool waitForPqStartup}) =>
        openClient(
          atSign: command[AuthCliArgs.argNameAtSign],
          atKeysFilePath: command[AuthCliArgs.argNameAtKeys],
          rootDomain: command[AuthCliArgs.argNameRootServer],
          passPhrase: command[AuthCliArgs.argNamePassPhrase],
          posture: at,
          waitForPqStartup: waitForPqStartup,
          maxConnectAttempts: AuthCliArgs.maxConnectAttemptsIn(command),
          appName: program,
          appVersion: programVersion,
        );

    switch (name) {
      case 'onboard':
        await _onboard(command, enrollerSettings);
      case 'enroll':
        await _enroll(command, enrollerSettings);
      case conveyorCommand:
        return await _conveyor(
          command,
          posture,
          open,
          stopSignals ?? _interruptOrTermination(),
        );
      default:
        final (run, waitsForStartUp) = _clientCommands[name]!;
        await run(
          command,
          await open(posture, waitForPqStartup: waitsForStartUp),
        );
    }
  } on ArgumentError catch (e) {
    stderr.writeln('Argument error for command $name: ${e.message}');
    auth_cli.aca.parser.commands[name]!.printAllCommandsUsage(
      header: 'Usage: $name',
    );
    auth_cli.aca.sharedArgsParser.printAllCommandsUsage();
    return 1;
  } on AtKeysUnusableException catch (e) {
    final String atSign = AtUtils.fixAtSign(command[AuthCliArgs.argNameAtSign]);
    final String? home = getHomeDirectory();
    reportKeysProblem(
      e,
      absentHint: e.cause == AtKeysUnusableCause.absent
          ? await auth_cli.absentKeysHint(
              e.atSign,
              command[AuthCliArgs.argNameRootServer],
            )
          : const [],
      keyfile:
          command[AuthCliArgs.argNameAtKeys] ??
          (home == null ? null : getDefaultAtKeysFilePath(home, atSign)),
      passphraseGiven:
          (command[AuthCliArgs.argNamePassPhrase] as String?)?.isNotEmpty ??
          false,
    );
    return 1;
  } catch (e) {
    final runAgain = auth_cli.reportRunAgain(e);
    if (runAgain != null) return runAgain;
    stderr.writeln('\n\n${chalk.bold(chalk.brightRed('ERROR: $name'))} : $e');
    stderr.writeln('\nPlease try again or contact support@atsign.com');
    return 1;
  } finally {
    try {
      auth_cli.deleteStorage();
    } catch (_) {}
  }
  return 0;
}

/// Prints what [top] asks for when that is at_activate's usage or its version,
/// as at_client_cli prints them but naming [programVersion] and saying what
/// an unset `--posture` means here; answers whether it printed.
bool _usageOrVersion(ArgResults top, String programVersion) {
  final parser = auth_cli.aca.parser;
  final command = top.command;
  final String? name = command?.name;
  final String version =
      'Version: $programVersion (at_client_cli $packageVersion)';
  if (top.wasParsed(AuthCliArgs.argNameHelp)) {
    stderr.writeln(version);
    _sharedUsageParser().printAllCommandsUsage(
      header: 'Arguments common to all commands: ',
    );
    parser.printAllCommandsUsage(showSubCommandParams: true);
    stderr.writeln();
  } else if (top.wasParsed(AuthCliArgs.argNameVersion) ||
      name == 'version' ||
      (name == 'onboard' && command!.wasParsed(AuthCliArgs.argNameVersion))) {
    stdout.writeln(version);
    return true;
  } else if (command != null && command.wasParsed(AuthCliArgs.argNameHelp)) {
    parser.commands[name]!.printAllCommandsUsage(
      header: 'Usage: $name',
      showSubCommandParams: true,
    );
    _sharedUsageParser().printAllCommandsUsage();
    final String usage = name == conveyorCommand
        ? conveyorUsage
        : AuthCliCommand.values.byName(name!).usage;
    stderr.writeln('\n$usage\n');
  } else if (name == 'help') {
    stderr.writeln(version);
    parser.printAllCommandsUsage(showSubCommandParams: true);
  } else {
    return false;
  }
  stderr.writeln(atActivateUsageNote);
  return true;
}

/// What at_client_cli's `--posture` help says an unset posture means.
const String _unsetPostureInAtClientCli =
    'Unset, every command runs at at_client\'s default posture';

/// The arguments every command shares, as at_client_cli's usage shows them
/// but with `--posture` saying an unset posture means [_defaultPostureName].
ArgParser _sharedUsageParser() {
  final shared = auth_cli.aca.sharedArgsParser;
  final parser = ArgParser(usageLineLength: shared.usageLineLength);
  for (final option in shared.options.values) {
    final String? help = option.name == AuthCliArgs.argNamePosture
        ? option.help?.replaceFirst(
            _unsetPostureInAtClientCli,
            'Unset, every command runs at $_defaultPostureName',
          )
        : option.help;
    if (option.isFlag) {
      parser.addFlag(
        option.name,
        abbr: option.abbr,
        help: help,
        defaultsTo: option.defaultsTo,
        negatable: option.negatable ?? true,
        hide: option.hide,
      );
    } else {
      parser.addOption(
        option.name,
        abbr: option.abbr,
        help: help,
        valueHelp: option.valueHelp,
        allowed: option.allowed,
        allowedHelp: option.allowedHelp,
        defaultsTo: option.defaultsTo,
        mandatory: option.mandatory,
        hide: option.hide,
      );
    }
  }
  return parser;
}

/// Adds `--kems` to at_client_cli's parsers: shown with the arguments every
/// command shares, and taken by each command.
void _addKemsOption() {
  final shared = auth_cli.aca.sharedArgsParser;
  if (shared.options.containsKey(PostQuantumOptions.kemsOption)) return;
  addKemsOption(shared);
  for (final parser in auth_cli.aca.parser.commands.values) {
    addKemsOption(parser, hide: true);
  }
}

/// Adds [conveyorCommand] to at_client_cli's parser, taking the arguments
/// every command shares.
void _addConveyorCommand() {
  final parser = auth_cli.aca.parser;
  if (parser.commands.containsKey(conveyorCommand)) return;
  parser.addCommand(
    conveyorCommand,
    auth_cli.aca.createSharedArgParser(hide: true),
  );
}

/// Interrupt signals, and termination signals where the platform has them.
Stream<ProcessSignal> _interruptOrTermination() {
  final List<StreamSubscription<ProcessSignal>> watching = [];
  late final StreamController<ProcessSignal> signals;
  signals = StreamController<ProcessSignal>(
    onListen: () {
      for (final signal in [
        ProcessSignal.sigint,
        if (!Platform.isWindows) ProcessSignal.sigterm,
      ]) {
        watching.add(signal.watch().listen(signals.add));
      }
    },
    onCancel: () => Future.wait([for (final w in watching) w.cancel()]),
  );
  return signals.stream;
}

/// The name nskey privates go by in a secret store and in a request for them.
const String _nskeySecretPrefix = '__nskey.';

/// Runs `conveyor` on [command]'s keyfile, opened by [open] at [posture], until
/// [stopSignals] gives a signal, during its start-up included, and answers
/// its exit code.
///
/// It refuses, publishing nothing, unless the keyfile's enrollment may read
/// and write [clientPostQuantumNamespaces]. Otherwise it makes sure the
/// Atsign publishes a key in each, asks the Atsign's other enrollments every
/// [conveyorAskInterval] for a private half its keyfile does not hold, and
/// says on stdout what it minted, holds and waits for, when it is ready, and
/// each request it answers.
Future<int> _conveyor(
  ArgResults command,
  PqPosture posture,
  Future<AtClient> Function(PqPosture at, {required bool waitForPqStartup})
  open,
  Stream<ProcessSignal> stopSignals,
) async {
  if (command.wasParsed(AuthCliArgs.argNamePosture) &&
      command[AuthCliArgs.argNamePosture] != _defaultPostureName) {
    throw ArgumentError(
      '--${AuthCliArgs.argNamePosture}: the conveyor runs at'
      ' $_defaultPostureName only',
    );
  }
  final IOSink out = stdout;
  final String atSign = AtUtils.fixAtSign(command[AuthCliArgs.argNameAtSign]);
  final stopped = Completer<void>();
  final signals = stopSignals.listen((_) {
    if (!stopped.isCompleted) stopped.complete();
  });
  Future<T?> unlessStopped<T>(Future<T> work) =>
      Future.any([work, stopped.future.then((_) => null)]);
  try {
    final grants = await unlessStopped(_grantsOf(command, atSign, open));
    if (grants == null) return 0;
    if (!clientPostQuantumNamespaces.every(
      (namespace) => _readsAndWrites(grants, namespace, atSign),
    )) {
      stderr.writeln(
        'The conveyor needs read-write access to'
        ' ${clientPostQuantumNamespaces.map((n) => '"$n"').join(' and ')};'
        ' this keyfile\'s enrollment has'
        ' ${grants.entries.map((g) => '${g.key}:${g.value}').join(', ')}',
      );
      return 1;
    }

    final DateTime startedAt = DateTime.now().toUtc();
    final Future<AtClient> opening = open(posture, waitForPqStartup: false);
    final AtClient? opened = await unlessStopped(opening);
    if (opened == null) return 0;
    final AtClient client = opened;
    try {
      if (client is! AtClientImpl || client.pqBootstrap == null) {
        throw StateError('the conveyor\'s client has no post-quantum start-up');
      }
      final sharing = client.pqBootstrap!.sharing;
      final previous = sharing.answerSecretRequests;
      sharing.answerSecretRequests = (request, requester) async {
        if (previous != null && !await previous(request, requester)) {
          return false;
        }
        final Object? want = request.payload['want'];
        final Object? prefix = request.payload['namePrefix'];
        final asked = sharing.secretStore
            .listSecrets(
              namespace: request.appNamespace,
              namePrefix: prefix is String ? prefix : null,
            )
            .where(
              (secret) =>
                  secret.name.startsWith(_nskeySecretPrefix) &&
                  (want is! List || want.contains(secret.name)),
            );
        if (asked.isNotEmpty) {
          out.writeln(
            'Enrollment ${request.fromEnrollmentId} asked for the private half'
            ' of $atSign\'s key at "${request.appNamespace}"',
          );
        }
        return true;
      };
      await unlessStopped(auth_cli.awaitStartupTail(client));
      if (stopped.isCompleted) return 0;
      // NOTE: at_client folds a notification's namespace into this one, and
      // an enrollment granted only "sshnp" and "sshrvd" is sent nothing
      // notified in "at_activate".
      client.getPreferences()!.namespace = null;

      final Set<String> waiting = {};
      for (final namespace in clientPostQuantumNamespaces) {
        final result = await unlessStopped(
          ensureReachableWithin(client, namespace),
        );
        if (result == null) return 0;
        if (!result.isReachable) {
          stderr.writeln(
            'The conveyor could not publish $atSign\'s post-quantum key at'
            ' "$namespace" (${result.outcome.name}'
            '${result.error == null ? '' : ': ${result.error}'})',
          );
          return 1;
        }
        if (!result.holdsPrivate) {
          waiting.add(namespace);
          out.writeln(
            'Waiting for "$namespace": this keyfile does not hold the private'
            ' half of $atSign\'s key there; run any NoPorts v6 client on the'
            ' keyfile that first ran v6',
          );
        } else if (await _publishedSince(
          client,
          atSign,
          namespace,
          startedAt,
        )) {
          out.writeln('Minted $atSign\'s post-quantum key at "$namespace"');
        } else {
          out.writeln(
            'This keyfile holds the private half of $atSign\'s post-quantum'
            ' key at "$namespace"',
          );
        }
      }
      if (stopped.isCompleted ||
          !await _untilHeld(client, waiting, stopped, unlessStopped)) {
        return 0;
      }

      out.writeln(
        'Ready: other keyfiles of $atSign can now start NoPorts v6; keep this'
        ' running until each has run v6 once, then press Ctrl-C',
      );
      await stopped.future;
      return 0;
    } finally {
      await client.stop();
    }
  } finally {
    await signals.cancel();
  }
}

/// The grants of the enrollment [command]'s keyfile authenticates as: what
/// the keyfile records, and otherwise what a client [open] opens at the
/// legacy posture, which publishes nothing, is told.
Future<Map<String, String>> _grantsOf(
  ArgResults command,
  String atSign,
  Future<AtClient> Function(PqPosture at, {required bool waitForPqStartup})
  open,
) async {
  final AtKeys keys = await CliKeys.fileFor(
    atSign,
    path: command[AuthCliArgs.argNameAtKeys],
    passPhrase: command[AuthCliArgs.argNamePassPhrase],
  ).read(atSign);
  final recorded = keys
      .enrollmentInfo(keys.enrollmentToAuthenticateAs())
      ?.namespaces;
  if (recorded != null) return recorded;
  final AtClient client = await open(PqPosture.legacy, waitForPqStartup: false);
  try {
    return (await client.ownGrants()).namespaces;
  } finally {
    await client.stop();
    try {
      auth_cli.deleteStorage();
    } catch (_) {}
  }
}

/// Whether [grants] let their holder read and write [namespace] of [atSign].
bool _readsAndWrites(
  Map<String, String> grants,
  String namespace,
  String atSign,
) {
  final access = grantCovering(grants, 'conveyor.$namespace$atSign')?.access;
  return access != null && access.contains('w');
}

/// Whether the key [atSign] publishes at [namespace] was minted at or after
/// [since], as one this client's own start-up minted is.
Future<bool> _publishedSince(
  AtClientImpl client,
  String atSign,
  String namespace,
  DateTime since,
) async {
  final published = await client.pqBootstrap!.ring.publishedAdvertisement(
    atSign,
    namespace,
  );
  return published != null && !published.createdAt.isBefore(since);
}

/// Waits until [client]'s keyfile holds the private half of the key at each
/// of [waiting], asking the Atsign's other enrollments for it now and every
/// [conveyorAskInterval]; false when [stopped] completes first, each wait
/// raced against it by [unlessStopped].
Future<bool> _untilHeld(
  AtClientImpl client,
  Set<String> waiting,
  Completer<void> stopped,
  Future<T?> Function<T>(Future<T> work) unlessStopped,
) async {
  final bootstrap = client.pqBootstrap!;
  var wake = Completer<void>();
  void wakeUp() {
    if (!wake.isCompleted) wake.complete();
  }

  final filed = bootstrap.filing?.privatesFiled.listen((_) => wakeUp());
  try {
    DateTime askAt = DateTime.now();
    while (waiting.isNotEmpty) {
      if (!DateTime.now().isBefore(askAt)) {
        for (final namespace in waiting) {
          if (stopped.isCompleted) return false;
          try {
            await unlessStopped(
              bootstrap.sharing.requestSecretsFromNamespace(
                namespace,
                namePrefix: _nskeySecretPrefix,
              ),
            );
          } catch (e) {
            stderr.writeln(
              'Could not ask for the private half of the key at'
              ' "$namespace"; asking again in'
              ' ${conveyorAskInterval.inSeconds} seconds: $e',
            );
          }
        }
        askAt = DateTime.now().add(conveyorAskInterval);
      }
      final timer = Timer(askAt.difference(DateTime.now()), wakeUp);
      await Future.any([wake.future, stopped.future]);
      timer.cancel();
      wake = Completer<void>();
      for (final namespace in [...waiting]) {
        final result = await unlessStopped(client.ensureReachable(namespace));
        if (result == null) return false;
        if (result.holdsPrivate) waiting.remove(namespace);
      }
    }
    return true;
  } finally {
    await filed?.cancel();
  }
}

/// [arguments] naming `--posture pqActive` after [command]'s name when they
/// name a command and no posture.
@visibleForTesting
List<String> withDefaultPosture(List<String> arguments, ArgResults? command) {
  if (command == null || command.wasParsed(AuthCliArgs.argNamePosture)) {
    return arguments;
  }
  final at = arguments.indexOf(command.name!);
  if (at < 0) return arguments;
  return [
    ...arguments.take(at + 1),
    '--${AuthCliArgs.argNamePosture}',
    _defaultPostureName,
    ...arguments.skip(at + 1),
  ];
}

/// The settings `onboard` and `enroll` run with for [ar], under [posture].
auth_cli.EnrollerSettings _settingsAt(
  ArgResults ar,
  PqPosture posture,
  String program,
  String programVersion,
) {
  final named = auth_cli.enrollerSettingsFrom(
    ar,
    program: program,
    programVersion: programVersion,
    announcePosture: false,
  );
  return auth_cli.EnrollerSettings(
    auth_cli.namedAs(
        program,
        programVersion,
        AtClientPreference(posture: posture),
      )
      ..rootDomain = named.preference.rootDomain
      ..rootPort = named.preference.rootPort
      ..cramSecret = named.preference.cramSecret,
    atKeysFilePath: named.atKeysFilePath,
    passPhrase: named.passPhrase,
    registrarUrl: named.registrarUrl,
    registrarApiKey: named.registrarApiKey,
  );
}

/// at_client_cli's `onboard`, under the settings [settingsFor] gives.
Future<void> _onboard(
  ArgResults ar,
  auth_cli.EnrollerSettings Function() settingsFor,
) async {
  final settings = settingsFor();
  final String atSign = AtUtils.fixAtSign(ar[AuthCliArgs.argNameAtSign]);
  stderr.writeln(
    '${chalk.blue('[Information]')} Onboarding your atSign. This may take up'
    ' to 2 minutes.',
  );
  try {
    if (ar[AuthCliArgs.argNameAllowBadRegistrarCerts]) {
      AtSignLogger(
        ' CLI ',
      ).shout('Will ignore bad (expired, invalid, etc) registrar certificates');
      OnboardingUtil.allowBadCertificates = true;
    }
    if (settings.preference.cramSecret == null) {
      OnboardingUtil.usableRegistrarApiKey(settings.registrarApiKey);
    }
    if (!ar[AuthCliArgs.argNameYes] &&
        !ar.wasParsed(AuthCliArgs.argNameCramSecret)) {
      _showPreOnboardingKeyWarning();
    }
    await auth_cli.activate(
      atSign,
      settings,
      maxRetries: int.parse(ar[AuthCliArgs.argNameMaxRetries]),
    );
  } on AtKeysUnusableException {
    rethrow;
  } catch (e) {
    throw 'Onboarding failed : $e';
  }
}

/// at_client_cli's `enroll`, under the settings [settingsFor] gives.
Future<void> _enroll(
  ArgResults ar,
  auth_cli.EnrollerSettings Function() settingsFor,
) async {
  if (!ar.wasParsed(AuthCliArgs.argNameAtKeys)) {
    throw ArgumentError(
      'The --${AuthCliArgs.argNameAtKeys} option is mandatory for the'
      ' "enroll" command',
    );
  }
  final approvalTimeout = AuthCliArgs.approvalTimeoutIn(ar);
  final settings = settingsFor();
  final namespaces = <String, String>{};
  for (final item
      in (ar[AuthCliArgs.argNameNamespaceAccessList] as String).split(',')) {
    final parts = item.split(':');
    if (parts.length < 2) {
      throw ArgumentError(
        '--${AuthCliArgs.argNameNamespaceAccessList} item "$item" names no'
        ' access level; give each item as namespace:access, such as'
        ' $item:rw',
      );
    }
    namespaces[parts[0].replaceAll('"', '').trim()] = parts[1]
        .replaceAll('"', '')
        .trim();
  }
  final client = await auth_cli.enrolDevice(
    atSign: AtUtils.fixAtSign(ar[AuthCliArgs.argNameAtSign]),
    settings: settings,
    app: ar[AuthCliArgs.argNameAppName],
    device: ar[AuthCliArgs.argNameDeviceName],
    otp: ar[AuthCliArgs.argNamePasscode],
    namespaces: namespaces,
    apkamKeysExpiry: parseExpiry(ar[AuthCliArgs.argNameExpiry] ?? '0ms'),
    maxRetries: int.parse(ar[AuthCliArgs.argNameMaxRetries]),
    approvalTimeout: approvalTimeout,
    signingAlgo: settings.preference.posture.authenticationKeyAlgorithm,
    keyExchangeMode: AuthCliArgs.keyExchangeIn(ar),
  );
  await auth_cli.awaitStartupTail(client);
  await client.stop();
}

/// The duration [value] names as `--expiry` takes it: comma-separated parts
/// such as "2d,1h,10m,20s,999ms", each a whole number and one of the units
/// w, d, h, min or m, s, ms and us, each unit at most once, the whole
/// optionally signed. Throws a [FormatException] for anything else.
@visibleForTesting
Duration parseExpiry(String value) {
  final bool negative = value.startsWith('-');
  final String unsigned = negative || value.startsWith('+')
      ? value.substring(1)
      : value;
  const Map<String, Duration> units = {
    'w': Duration(days: 7),
    'd': Duration(days: 1),
    'h': Duration(hours: 1),
    'min': Duration(minutes: 1),
    'm': Duration(minutes: 1),
    's': Duration(seconds: 1),
    'ms': Duration(milliseconds: 1),
    'us': Duration(microseconds: 1),
  };
  final Set<Duration> seen = {};
  var total = Duration.zero;
  for (final part in unsigned.split(',').map((p) => p.trim())) {
    final match = RegExp(r'^(\d+)(w|d|h|min|m|s|ms|us)$').firstMatch(part);
    if (match == null) {
      throw FormatException('Invalid duration format', value);
    }
    final Duration unit = units[match.group(2)]!;
    if (!seen.add(unit)) {
      throw FormatException('A unit is given more than once', value);
    }
    total += unit * int.parse(match.group(1)!);
  }
  return negative ? -total : total;
}

/// at_client_cli's warning before `onboard` mints an atSign's keys, which
/// asks the user to confirm and ends the program when they decline.
void _showPreOnboardingKeyWarning() {
  stdout.writeln();
  stdout.writeln(chalk.yellow('⚠️  IMPORTANT - READ CAREFULLY ⚠️'));
  stdout.writeln();
  stdout.writeln(
    chalk.bold(
      'You are about to onboard your atSign and generate a set of unique'
      ' cryptographic keys.',
    ),
  );
  stdout.writeln(
    chalk.bold(
      'It is CRITICAL that you back up these keys to more than one place'
      ' after onboarding.',
    ),
  );
  stdout.writeln();
  stdout.writeln(chalk.red('LOSING ACCESS TO THESE KEYS WILL RESULT IN:'));
  stdout.writeln(
    '• Loss of ability to authenticate into your atSign\'s atServer',
  );
  stdout.writeln(
    '• Loss of ability to decrypt any data on your atSign\'s atServer',
  );
  stdout.writeln(
    '• Loss of data access to any applications/devices that use these keys',
  );
  stdout.writeln();
  stdout.writeln(
    chalk.bold(
      'If you lose these keys, you will NOT be able to recover your atSign'
      ' or its data.',
    ),
  );
  stdout.writeln(
    chalk.bold('NOT EVEN ATSIGN INC. CAN RECOVER THESE KEYS FOR YOU!'),
  );
  stdout.writeln(
    chalk.bold(
      'You may reset your atSign\'s atServer by contacting'
      ' support@atsign.com, if a new set of keys is required, but no data'
      ' can be recovered.',
    ),
  );
  stdout.writeln();
  stdout.writeln(chalk.blue('IMPORTANT:'));
  stdout.writeln(
    '• After onboarding, you MUST back up your .atKeys file to a secure'
    ' location',
  );
  stdout.writeln(
    '• Store it in multiple secure locations (cloud storage, external'
    ' drives, etc.)',
  );
  stdout.writeln('• Keep it safe from unauthorized access');
  stdout.writeln();

  while (true) {
    stdout.write(
      chalk.blue('[Action Required] ') +
          chalk.bold(
            'Do you understand that losing these keys means losing access to'
            ' your atSign and all its data? (Y/N): ',
          ),
    );
    final String? response = stdin.readLineSync();
    if (response == null) {
      stdout.writeln();
      stdout.writeln(
        chalk.red(
          'Onboarding cancelled: the input ended before Y or N was entered.',
        ),
      );
      exit(1);
    }
    final normalized = response.trim().toLowerCase();
    if (normalized == 'y' || normalized == 'yes') {
      stdout.writeln();
      stdout.writeln(
        chalk.green(
          '✓ Acknowledged. Please remember to back up your keys securely!',
        ),
      );
      stdout.writeln();
      return;
    }
    if (normalized == 'n' || normalized == 'no') {
      stdout.writeln();
      stdout.writeln(
        chalk.red(
          'Onboarding cancelled. Please ensure you understand the importance'
          ' of key backup before proceeding.',
        ),
      );
      exit(0);
    }
    stdout.writeln(chalk.yellow('Please enter Y (yes) or N (no).'));
  }
}
