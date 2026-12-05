// NOTE: runs at_client_cli 1.1.0's own command functions, several of which
// it marks visible for testing; a later at_client_cli may change them.
// ignore_for_file: invalid_use_of_visible_for_testing_member
library;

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
import 'package:at_utils/at_utils.dart' show AtUtils;
import 'package:chalkdart/chalk.dart';
import 'package:duration/duration.dart';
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

/// Runs at_client_cli's at_activate with [arguments] as [program] at
/// [programVersion], and answers its exit code: every command at
/// [defaultEnrollingPosture] unless `--posture` names another, and every
/// client it opens minting keys for, and sealing to, the KEMs `--kems` names.
///
/// [openClient] opens an approving command's client and [settings] may
/// replace the settings `onboard` and `enroll` run with; both are for a test.
Future<int> runAtActivate(
  List<String> arguments, {
  required String program,
  required String programVersion,
  ApproverClientOpener openClient = createAtClient,
  auth_cli.EnrollerSettings Function(auth_cli.EnrollerSettings)? settings,
}) async {
  _addKemsOption();
  final implicit = auth_cli.withImplicitOnboard(arguments);
  ArgResults? command;
  try {
    command = auth_cli.aca.parser.parse(implicit.arguments).command;
  } on FormatException {
    command = null;
  }
  final String? name = command?.name;
  if (command == null ||
      command.wasParsed(AuthCliArgs.argNameHelp) ||
      (name == 'onboard' && command.wasParsed(AuthCliArgs.argNameVersion)) ||
      !(name == 'onboard' ||
          name == 'enroll' ||
          _clientCommands.containsKey(name))) {
    final code = await auth_cli.main(
      withDefaultPosture(arguments, command),
      program: program,
      programVersion: programVersion,
    );
    if (command == null ||
        name == 'help' ||
        command.wasParsed(AuthCliArgs.argNameHelp)) {
      stderr.writeln(atActivateUsageNote);
    }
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
      final at = _settingsAt(command!, posture, program, programVersion);
      return settings?.call(at) ?? at;
    }

    switch (name) {
      case 'onboard':
        await _onboard(command, enrollerSettings);
      case 'enroll':
        await _enroll(command, enrollerSettings);
      default:
        final (run, waitsForStartUp) = _clientCommands[name]!;
        await run(
          command,
          await openClient(
            atSign: command[AuthCliArgs.argNameAtSign],
            atKeysFilePath: command[AuthCliArgs.argNameAtKeys],
            rootDomain: command[AuthCliArgs.argNameRootServer],
            passPhrase: command[AuthCliArgs.argNamePassPhrase],
            posture: posture,
            waitForPqStartup: waitsForStartUp,
            maxConnectAttempts: AuthCliArgs.maxConnectAttemptsIn(command),
            appName: program,
            appVersion: programVersion,
          ),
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
    stderr.writeln('\n\n${chalk.bold(chalk.brightRed('ERROR: $name'))} : $e');
    stderr.writeln('\nPlease try again or contact support@atsign.com');
    return 1;
  } finally {
    auth_cli.deleteStorage();
  }
  return 0;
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
  final settings = settingsFor();
  final namespaces = <String, String>{};
  for (final item
      in (ar[AuthCliArgs.argNameNamespaceAccessList] as String).split(',')) {
    final parts = item.split(':');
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
    apkamKeysExpiry: parseDuration(ar[AuthCliArgs.argNameExpiry] ?? '0ms'),
    maxRetries: int.parse(ar[AuthCliArgs.argNameMaxRetries]),
    signingAlgo: settings.preference.posture.authenticationKeyAlgorithm,
    keyExchangeMode: AuthCliArgs.keyExchangeIn(ar),
  );
  await auth_cli.awaitStartupTail(client);
  await client.stop();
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
    if (response == null) continue;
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
