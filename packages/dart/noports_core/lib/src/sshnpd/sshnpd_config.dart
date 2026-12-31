import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:config/config.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/src/common/unix_socket.dart';
import 'package:noports_core/src/sshnpd/sshnpd_params.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:yaml/yaml.dart';

const OptionGroup mainGroup = OptionGroup("atSign Options");
const OptionGroup deviceConfigGroup = OptionGroup(
  "Device Configuration Options",
);
const OptionGroup accessControlGroup = OptionGroup("Access Control Options");
const OptionGroup sshGroup = OptionGroup("Sshd Configuration Options");
const OptionGroup runtimeGroup = OptionGroup("Runtime Options");

File _defaultConfigFilePath() {
  switch (Platform.operatingSystem) {
    case "windows":
      final programData = Platform.environment['ProgramData'];
      return File("$programData/NoPorts/sshnpd.yaml");
    case "macos":
      return File("/Library/Application Support/NoPorts/sshnpd.yaml");
    default:
      return File("/etc/noports/sshnpd.yaml");
  }
}

enum SshnpdOption<V> implements OptionDefinition<V> {
  // Config must be the first option otherwise this errors
  configFile(
    FileOption(
      argName: "config",
      helpText: "The path to a config file",
      fromDefault: _defaultConfigFilePath,
      mandatory: false,
      mode: PathExistMode.mayExist,
      group: runtimeGroup,
    ),
  ),

  // atSign Options Group
  keyfile(
    StringOption(
      argName: 'key-file',
      configKey: '/atsign/keys',
      argAliases: ['keyFile'],
      argAbbrev: 'k',
      mandatory: false,
      helpText:
          'Sending atSign\'s keyFile if not in ~/.atsign/keys/'
          '  Alias: --keyFile',
      group: mainGroup,
    ),
  ),

  passPhrase(
    StringOption(
      argName: 'pass-phrase',
      configKey: '/atsign/passphrase',
      argAliases: ['passPhrase'],
      argAbbrev: 'P',
      mandatory: false,
      defaultsTo: '',
      helpText:
          'Pass phrase to encrypt/decrypt the password protected atKeys file',
      hide: true,
    ),
  ),

  atsign(
    StringOption(
      argName: 'atsign',
      configKey: '/atsign/atsign',
      argAbbrev: 'a',
      mandatory: true,
      helpText: 'atSign of this device',
      group: mainGroup,
    ),
  ),

  rootServer(
    StringOption(
      argName: 'root-server',
      configKey: '/atsign/root',
      argAliases: ['root-domain'],
      mandatory: false,
      defaultsTo: 'root.atsign.org',
      helpText:
          'atDirectory domain.'
          ' Alias (for backwards compatibility): --root-domain',
      group: mainGroup,
    ),
  ),

  // Access Control Group
  managers(
    MultiStringOption(
      argName: 'managers',
      configKey: '/access/managers',
      argAliases: ['manager'],
      argAbbrev: 'm',
      mandatory: false,
      helpText:
          'atSign or list of atSigns (comma separated)'
          ' that this device will accept requests from.'
          ' At least one of --managers and --policy-manager must be supplied.'
          ' If both --managers and --policy-manager are supplied then '
          ' the daemon will check with the --policy-manager atSign re '
          ' requests which come from atSigns not in the --managers list.',
      group: accessControlGroup,
    ),
  ),

  policyManager(
    StringOption(
      argName: 'policy-manager',
      configKey: '/access/policy',
      argAbbrev: 'p',
      mandatory: false,
      helpText:
          'The atSign which this device will use to decide whether or not to '
          ' accept requests from some client atSign. '
          ' At least one of --managers and --policy-manager must be supplied.'
          ' If both --managers and --policy-manager are supplied then '
          ' the daemon will check with the --policy-manager atSign re '
          ' requests which come from atSigns not in the --managers list.',
      group: accessControlGroup,
    ),
  ),

  permitOpen(
    MultiStringOption(
      argName: 'permit-open',
      configKey: '/access/permitopen',
      argAliases: ['po'],
      mandatory: false,
      helpText:
          'Comma separated-list of host:port to which the daemon will permit'
          ' a connection from an authorized client. Hosts may be dns names or'
          ' ip addresses.'
          ' A unix socket (Linux and macOS only) is permitted by listing it'
          ' as unix:<path>, where <path> is its exact, absolute path with'
          ' no symlinks in it; wildcards never match a unix socket.'
          ' Alias: --po',
      group: accessControlGroup,
    ),
  ),

  unixSockets(
    FlagOption(
      argName: 'unix-sockets',
      configKey: '/access/unix-sockets',
      helpText:
          '(Experimental; Linux and macOS only) Permit connections to the'
          ' unix sockets listed in --permit-open as unix:<path>. Without'
          ' this flag every request for a unix socket is refused.',
      hide: false,
      defaultsTo: false,
      group: accessControlGroup,
    ),
  ),

  // Device Configuration Group
  device(
    StringOption(
      argName: 'device',
      configKey: '/device/name',
      argAbbrev: 'd',
      mandatory: false,
      defaultsTo: "default",
      helpText:
          'This daemon will operate with this device name;'
          ' allows multiple devices to share an atSign.',
      group: deviceConfigGroup,
    ),
  ),

  deviceGroup(
    StringOption(
      argName: 'device-group',
      configKey: '/device/group',
      argAliases: ['dg'],
      mandatory: false,
      defaultsTo: DefaultSshnpdArgs.deviceGroupName,
      helpText:
          'The name of this device\'s group. When delegated authorization'
          ' is being used then the group name is sent to the authorizer'
          ' service as well as the device name, this daemon\'s atSign, '
          ' and the client atSign which is requesting a connection.'
          ' Alias: --dg',
      group: deviceConfigGroup,
    ),
  ),

  hide(
    FlagOption(
      argName: 'hide',
      configKey: '/device/hide',
      argAbbrev: 'h',
      defaultsTo: false,
      helpText:
          'Hides the device from advertising its information to the manager'
          ' atSign. Even with this enabled, sshnpd will still respond to ping'
          ' requests from the manager. (This takes priority over -u / --un-hide)',
      group: deviceConfigGroup,
    ),
  ),

  unHide(
    FlagOption(
      argName: 'un-hide',
      argAbbrev: 'u',
      argAliases: ['username'],
      defaultsTo: true,
      hide: true,
      group: deviceConfigGroup,
    ),
  ),

  // Sshd Configuration Group
  addSshPublicKey(
    FlagOption(
      argName: 'sshpublickey',
      configKey: '/ssh/add-publickeys',
      argAbbrev: 's',
      defaultsTo: false,
      helpText:
          'When set, adds the ssh public key an authorized Atsign sends to'
          ' authorized_keys, on a line allowing logins only from loopback',
      group: sshGroup,
    ),
  ),

  sshClient(
    EnumOption(
      enumParser: EnumParser(SupportedSshClient.values),
      argName: 'ssh-client',
      configKey: '/ssh/ssh-client',
      mandatory: false,
      defaultsTo: DefaultSshnpdArgs.sshClient,
      helpText:
          'Accepted so that existing command lines still start; sshnpd'
          ' only logs it.',
      group: sshGroup,
    ),
  ),

  localSshdPort(
    IntOption(
      argName: 'local-sshd-port',
      configKey: '/ssh/sshd-port',
      mandatory: false,
      defaultsTo: DefaultSshnpdArgs.localSshdPort,
      helpText: 'port on which sshd is listening locally on localhost',
      min: 1,
      max: 65535,
      group: sshGroup,
    ),
  ),

  sshPublicKeyPermissions(
    MultiStringOption(
      argName: 'sshpublickey-permissions',
      configKey: '/ssh/publickey-permissions',
      argAbbrev: 'S',
      defaultsTo: [],
      helpText:
          'When --sshpublickey is enabled, adds these authorized_keys options'
          ' after the from="127.0.0.1,::1" option on each key\'s line;'
          ' a from option is left out, with a warning',
      group: sshGroup,
    ),
  ),

  sshEphemeralPermissions(
    MultiStringOption(
      argName: 'ephemeral-permissions',
      configKey: '/ssh/ephemeral-permissions',
      mandatory: false,
      defaultsTo: [],
      helpText:
          'The permissions which will be added to the authorized_keys file'
          ' for the ephemeral public keys which are generated when a client'
          ' is connecting via forward ssh'
          ' e.g. PermitOpen="host-1:3389",PermitOpen="localhost:80"',
      group: sshGroup,
    ),
  ),

  sshAlgorithm(
    EnumOption(
      enumParser: EnumParser(SupportedSshAlgorithm.values),
      argName: 'ssh-algorithm',
      configKey: '/ssh/algorithm',
      defaultsTo: DefaultArgs.sshAlgorithm,
      helpText: 'Use RSA 4096 keys rather than the default ED25519 keys',
      group: sshGroup,
    ),
  ),

  // Runtime Options
  storagePath(
    DirOption(
      argName: 'storage-path',
      configKey: '/runtime/storage-path',
      mandatory: false,
      helpText:
          'Directory for local storage.'
          r' Defaults to $HOME/.atsign/storage/$atSign/.npd/$deviceName/',
      group: runtimeGroup,
    ),
  ),

  clearCachedPks(
    FlagOption(
      argName: 'clear-cached-pks',
      configKey: '/runtime/clear-cached-pks',
      helpText: 'Clear cached public keys',
      hide: true,
      defaultsTo: false,
      group: runtimeGroup,
    ),
  ),

  clientKeyCheckSecs(
    IntOption(
      argName: 'client-key-check-secs',
      configKey: '/runtime/client-key-check-secs',
      mandatory: false,
      defaultsTo: DefaultSshnpdArgs.clientKeyCheckSecs,
      helpText:
          'How often (seconds) to check that the enrollment each'
          ' client signed its session request with is still valid. A session'
          ' is ended once that enrollment is revoked, superseded, deleted or'
          ' expires. Only signed requests are checked (see'
          ' --require-enrollment-signature), and only while this daemon'
          ' runs. 0 turns the check off.',
      min: 0,
      max: 86400,
      group: runtimeGroup,
    ),
  ),

  requireEnrollmentSignature(
    FlagOption(
      argName: 'require-enrollment-signature',
      configKey: '/runtime/require-enrollment-signature',
      helpText:
          'Refuse session requests that aren\'t signed with the client\'s'
          ' enrollment key, or whose signature can\'t be checked because the'
          ' client\'s atServer can\'t be reached. Older clients, and clients'
          ' whose enrollment holds no signing key, don\'t sign them.',
      hide: false,
      defaultsTo: false,
      group: runtimeGroup,
    ),
  ),

  allowLegacyEncryption(
    FlagOption(
      argName: PostQuantumOptions.allowLegacyEncryptionOption,
      configKey: '/runtime/allow-legacy-encryption',
      helpText: PostQuantumOptions.allowLegacyEncryptionHelp,
      defaultsTo: PostQuantumOptions.defaultAllowLegacyEncryption,
      group: runtimeGroup,
    ),
  ),

  kems(
    StringOption(
      argName: PostQuantumOptions.kemsOption,
      configKey: '/runtime/kems',
      mandatory: false,
      defaultsTo: PostQuantumOptions.defaultKemsValue,
      helpText: PostQuantumOptions.kemsHelp,
      group: runtimeGroup,
    ),
  ),

  strict(
    FlagOption(
      argName: 'strict',
      configKey: '/runtime/strict',
      helpText:
          'Explicitly set strict request verification. By default,'
          ' strict mode is only enabled when using a policy service. NOTE: If'
          ' strict mode is enabled when you are not using a policy service'
          ' then, if a requesting atSign\'s public key has changed since a'
          ' previous request was handled, the request will be rejected.',
      hide: false,
      defaultsTo: null,
      group: runtimeGroup,
    ),
  ),

  verbose(
    FlagOption(
      argName: 'verbose',
      configKey: '/runtime/verbose',
      argAbbrev: 'v',
      defaultsTo: false,
      helpText: 'More logging (INFO and above)',
      group: runtimeGroup,
    ),
  ),

  debug(
    FlagOption(
      argName: 'debug',
      configKey: '/runtime/debug',
      defaultsTo: false,
      helpText: 'All logging (FINEST and above)',
      group: runtimeGroup,
    ),
  ),

  help(
    FlagOption(
      argName: 'help',
      defaultsTo: false,
      helpText: 'Show usage',
      group: runtimeGroup,
    ),
  ),

  version(
    FlagOption(
      argName: 'version',
      defaultsTo: false,
      helpText: 'Show version',
      group: runtimeGroup,
    ),
  ),
  doctor(
    FlagOption(
      argName: 'doctor',
      defaultsTo: false,
      helpText: 'Run the doctor',
      group: runtimeGroup,
    ),
  ),
  output(
    FlagOption(
      argName: 'output',
      argAbbrev: 'o',
      defaultsTo: false,
      helpText:
          'Save doctor report to a file. Only valid when used with --doctor.'
          ' Defaults to sshnpd_doctor_log.txt.'
          ' A custom filename can be provided as an additional argument.',
      group: runtimeGroup,
    ),
  );

  const SshnpdOption(this.option);

  @override
  final ConfigOptionBase<V> option;

  static ArgParser get argParser {
    final receiver = _ArgParserReceiver(
      ArgParser(
        usageLineLength: stdout.hasTerminal ? stdout.terminalColumns : null,
      ),
    );
    addOptionsToReceiver(values, receiver);
    return receiver.parser;
  }

  static String get usage => argParser.usage;

  /// Parses [args] as sshnpd's command line.
  ///
  /// Throws [FormatException] when [args] names an unknown option or leaves
  /// one without its value.
  static ParsedArgs parseArgs(Iterable<String> args) =>
      legacyParsedArgs(values, args, allowTrailingOptions: true);
}

class _ArgParserReceiver implements OptionReceiver {
  final ArgParser parser;

  _ArgParserReceiver(this.parser);

  @override
  void addSeparator(String separator) => parser.addSeparator(separator);

  @override
  void addOption(OptionDefinition definition) {
    final ConfigOptionBase option = definition.option;
    final String name = option.argName!;
    switch (option) {
      case FlagOption():
        parser.addFlag(
          name,
          abbr: option.argAbbrev,
          help: option.helpText,
          defaultsTo: option.defaultValue(),
          negatable: option.negatable,
          hideNegatedUsage: option.hideNegatedUsage,
          hide: option.hide,
          aliases: option.argAliases ?? const [],
        );
      case MultiOption():
        parser.addMultiOption(
          name,
          abbr: option.argAbbrev,
          help: option.helpText,
          valueHelp: option.valueHelpString(),
          allowed: option.allowedElementValues?.map(
            option.multiParser.elementParser.format,
          ),
          allowedHelp: option.allowedHelp,
          defaultsTo: option.defaultValue()?.map(
            option.multiParser.elementParser.format,
          ),
          hide: option.hide,
          splitCommas: option.multiParser.separator == ',',
          aliases: option.argAliases ?? const [],
        );
      default:
        parser.addOption(
          name,
          abbr: option.argAbbrev,
          help: option.helpText,
          valueHelp: option.valueHelpString(),
          allowed: option.allowedValues?.map(option.valueParser.format),
          allowedHelp: option.allowedHelp,
          defaultsTo: option.defaultValueString(),
          mandatory: option.mandatory,
          hide: option.hide,
          aliases: option.argAliases ?? const [],
        );
    }
  }
}

/// The settings file could not be read; [message] quotes nothing from it.
class _SettingsFileException implements Exception {
  final String message;

  _SettingsFileException(this.message);

  @override
  String toString() => message;
}

/// The first quoted text in [node] that does not end on the line it starts on.
YamlScalar? _overLineEnd(Object? node) => switch (node) {
  YamlMap(:final nodes) =>
    nodes.entries
        .expand((e) => [e.key, e.value])
        .map(_overLineEnd)
        .nonNulls
        .firstOrNull,
  YamlList(:final nodes) => nodes.map(_overLineEnd).nonNulls.firstOrNull,
  YamlScalar(
    style: ScalarStyle.SINGLE_QUOTED || ScalarStyle.DOUBLE_QUOTED,
    :final span,
  )
      when span.start.line != span.end.line =>
    node,
  _ => null,
};

/// What [option] allows, in words that hold no value.
String _allowed(SshnpdOption option) => switch (option) {
  SshnpdOption.rootServer => 'a host, host:port or proxy:host:port',
  SshnpdOption.permitOpen =>
    'host:port or unix:<path> entries, <path> being the exact absolute path'
        ' of a socket',
  SshnpdOption.kems =>
    'one comma-separated text holding ml-kem-1024 and, optionally, x-wing'
        ' (or xwing)',
  _ => switch (option.option) {
    FlagOption() => 'true or false',
    IntOption(:final min, :final max) => 'a whole number from $min to $max',
    EnumOption() => 'one of ${option.option.valueHelpString()}',
    MultiOption() => 'a list of text, or comma-separated text',
    DirOption() => 'a directory',
    _ => 'text in quotes',
  },
};

/// Gives options their values from sshnpd's settings file, read once.
class SshnpdConfigBroker implements ConfigurationBroker {
  String? _path;
  ConfigurationSource? _source;
  _SettingsFileException? _failure;

  /// Throws an [Exception] naming the file, on every lookup, when the file
  /// could not be read, or holds quoted text that does not end on the line it
  /// starts on.
  @override
  Object? valueOrNull(String key, Configuration<OptionDefinition> cfg) {
    if (_path == null) _read(cfg.value(SshnpdOption.configFile));
    if (_failure case final failure?) throw failure;
    var value = _source?.valueOrNull(key);
    switch (key) {
      case '/access/managers':
      case '/access/permitopen':
      case '/ssh/publickey-permissions':
      case '/ssh/ephemeral-permissions':
        if (value is List && value.every((element) => element is String)) {
          value = List<String>.from(value);
        }
    }
    return value;
  }

  /// sshnpd's settings from [args] and the settings file, each value checked.
  ///
  /// Throws a [SshnpdConfigurationError] which repeats no value read from the
  /// file. Whether a manager or a policy Atsign is named is not checked.
  Configuration<SshnpdOption> resolve(ParsedArgs args) {
    final Configuration<SshnpdOption> c =
        Configuration<SshnpdOption>.resolveNoExcept(
          options: SshnpdOption.values,
          parsedArgs: args,
          configBroker: this,
        );
    if (_problem(c, args) case final problem?) {
      throw SshnpdConfigurationError(problem);
    }

    // NOTE a rule whose message quotes the value, or names a flag, sets
    // quotesValue, so that a value from the file is named by its key.
    void check<V>(
      SshnpdOption<V> option,
      void Function(V value, String name) rule, {
      bool quotesValue = false,
    }) {
      final V? value = c.optionalValue(option);
      if (value == null) return;
      final bool flag = args.wasParsed(option.option);
      final String name = flag
          ? '--${option.option.argName}'
          : '$_path: ${option.option.configKey}';
      String? refusal;
      try {
        rule(value, name);
      } on AtException catch (e) {
        refusal = '$name: ${e.message}';
      } on ArgumentError catch (e) {
        refusal = '${e.message}';
      }
      if (refusal == null) return;
      throw SshnpdConfigurationError(
        quotesValue && !flag ? '$name must be ${_allowed(option)}' : refusal,
      );
    }

    check(SshnpdOption.atsign, (v, _) => v.toAtsign());
    check(SshnpdOption.device, (v, name) {
      if (invalidDeviceName(snakifyDeviceName(v))) {
        throw ArgumentError('$name: $invalidDeviceNameMsg');
      }
    });
    for (final SshnpdOption<List<String>> option in [
      SshnpdOption.sshPublicKeyPermissions,
      SshnpdOption.sshEphemeralPermissions,
    ]) {
      check(option, (v, name) {
        // NOTE each entry is written into a single authorized_keys line.
        if (v.any((e) => e.trim().contains(RegExp(r'[\r\n]')))) {
          throw ArgumentError('$name: $invalidSshKeyPermissionsMsg');
        }
      });
    }
    check(SshnpdOption.permitOpen, (v, name) {
      for (final String entry in v.join(',').split(',')) {
        final String? problem = UnixSocket.ruleProblem(entry.trim());
        if (problem != null) {
          throw ArgumentError('Invalid --permit-open entry $problem');
        }
      }
    }, quotesValue: true);
    check(
      SshnpdOption.rootServer,
      (v, _) => AtRootDomain.parse(v.trim()),
      quotesValue: true,
    );
    check(SshnpdOption.managers, (v, name) {
      for (final (int i, String manager) in v.indexed) {
        try {
          manager.trim().toAtsign();
        } on AtException catch (e) {
          throw ArgumentError('$name: entry ${i + 1}: ${e.message}');
        }
      }
    });
    check(SshnpdOption.policyManager, (v, _) => v.toAtsign());
    check(
      SshnpdOption.kems,
      (v, _) => PostQuantumOptions.parseKems(v),
      quotesValue: true,
    );
    return c;
  }

  /// What stops [c] from resolving, or null when nothing does.
  String? _problem(Configuration<SshnpdOption> c, ParsedArgs args) {
    // NOTE a --config that does not resolve marks every other option errored.
    final String? configFileError = c.error(SshnpdOption.configFile);
    if (configFileError != null) return configFileError;
    // NOTE no option has asked for the file when the command line gives all.
    final File file = c.value(SshnpdOption.configFile);
    if (_path == null) _read(file);
    if (_failure case final failure?) return failure.message;
    // NOTE only the default path may name no file.
    if (args.wasParsed(SshnpdOption.configFile.option) && _source == null) {
      return '--config: there is no file at ${file.path}';
    }
    final List<String> fromFile = [];
    final List<String> others = [];
    for (final SshnpdOption o in SshnpdOption.values) {
      final String? error = c.error(o);
      if (error == null) continue;
      if (_source == null || args.wasParsed(o.option)) {
        others.add(error);
      } else {
        final String key = o.option.configKey!;
        fromFile.add(
          _source!.valueOrNull(key) == null
              ? '$key must be set'
              : '$key must be ${_allowed(o)}',
        );
      }
    }
    final List<String> bad = [
      if (fromFile.isNotEmpty) '$_path: ${fromFile.join('; ')}',
      ...others,
    ];
    return bad.isEmpty ? c.errors.firstOrNull : bad.join('; ');
  }

  void _read(File file) {
    final String path = _path = file.path;
    try {
      if (file.existsSync()) {
        // NOTE a YAML warning is printed with the line it is about.
        final ConfigurationSource source = runZoned(
          () => ConfigurationParser.fromFile(path),
          zoneSpecification: ZoneSpecification(
            print: (self, parent, zone, line) {},
          ),
        );
        _source = source;
        if (_overLineEnd(source.valueOrNull('')) case final YamlScalar text?) {
          _failure = _SettingsFileException(
            '$path: text in quotes must end on the line it starts on'
            ' (line ${text.span.start.line + 1})',
          );
        }
      }
    } on YamlException catch (e) {
      final span = e.span!;
      _failure = _SettingsFileException(
        '$path is not valid YAML at line ${span.start.line + 1},'
        ' column ${span.start.column + 1}',
      );
    } on FormatException catch (e) {
      _failure = _SettingsFileException(
        '$path is not valid at character ${e.offset! + 1}',
      );
    } on UnsupportedError {
      _failure = _SettingsFileException(
        '$path must end in .yaml, .yml or .json',
      );
    } on FileSystemException catch (e) {
      _failure = _SettingsFileException(
        '$path could not be read: ${e.osError?.message ?? e.message}',
      );
    } catch (e) {
      _failure = _SettingsFileException(
        '$path could not be read (${e.runtimeType})',
      );
    }
  }
}
