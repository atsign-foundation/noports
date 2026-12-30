import 'package:config/config.dart' show IntOption;
import 'package:noports_core/sshnpd.dart';

/// Which part of the form a field belongs to. Order here is display order.
enum ConfigSection {
  atsign('Device atsign'),
  access('Access control'),
  device('Device'),
  ssh('SSH'),
  runtime('Runtime');

  const ConfigSection(this.title);
  final String title;
}

enum FieldKind {
  text,
  atsign,
  password,
  filePath,
  dirPath,
  integer,
  boolean,

  /// A flag whose absence means "let the daemon decide". Rendered as a
  /// three-way choice: Default / On / Off.
  triStateBoolean,
  stringList,
  atsignList,
  choice,
}

/// One editable setting in sshnpd.yaml.
///
/// The YAML path and daemon-side semantics come from [option], the matching
/// entry of [SshnpdOption] in noports_core, so help text and defaults stay
/// in sync with the daemon automatically. Only presentation (label, kind,
/// section, advanced) is decided here.
class ConfigField {
  const ConfigField({
    required this.option,
    required this.label,
    required this.kind,
    required this.section,
    this.description,
    this.required = false,
    this.advanced = false,
    this.choices = const [],
    this.placeholder,
  });

  final SshnpdOption option;
  final String label;
  final FieldKind kind;
  final ConfigSection section;

  /// Overrides the daemon's help text when that reads badly in a form.
  final String? description;
  final bool required;

  /// Hidden until the user asks for advanced settings.
  final bool advanced;
  final List<String> choices;
  final String? placeholder;

  /// Path inside the YAML document, e.g. `['atsign', 'atsign']`.
  List<String> get path {
    final key = option.option.configKey;
    if (key == null) {
      throw StateError('${option.name} has no configKey');
    }
    return key.split('/').where((s) => s.isNotEmpty).toList();
  }

  String get help => description ?? option.option.helpText ?? '';

  Object? get defaultValue => option.option.defaultsTo;

  /// The daemon's own bounds, straight from its option definition: what
  /// its config parser refuses at startup, the form refuses here.
  int? get min => switch (option.option) {
    IntOption(:final min) => min,
    _ => null,
  };
  int? get max => switch (option.option) {
    IntOption(:final max) => max,
    _ => null,
  };
}

/// The whole form, in display order. Add a row here to expose a new daemon
/// option; nothing else needs to change.
class ConfigSchema {
  ConfigSchema._();

  static const List<ConfigField> fields = [
    // Device atsign
    ConfigField(
      option: SshnpdOption.atsign,
      label: 'Device atsign',
      kind: FieldKind.atsign,
      section: ConfigSection.atsign,
      description:
          'The atsign this device runs as. Its keys must be present '
          'on this machine (see the Keys tab).',
      required: true,
      placeholder: '@mydevice_np',
    ),
    ConfigField(
      option: SshnpdOption.keyfile,
      label: 'Keys file',
      kind: FieldKind.filePath,
      section: ConfigSection.atsign,
      description:
          'Path to the .atKeys file for the device atsign. Leave '
          'empty to use the service account\'s ~/.atsign/keys directory. '
          'Importing keys on the Keys tab fills this in for you.',
    ),
    ConfigField(
      option: SshnpdOption.passPhrase,
      label: 'Keys passphrase',
      kind: FieldKind.password,
      section: ConfigSection.atsign,
      description: 'Only needed if the .atKeys file is passphrase protected.',
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.rootServer,
      label: 'atDirectory (root server)',
      kind: FieldKind.text,
      section: ConfigSection.atsign,
      description:
          'Leave as root.atsign.org unless you host your own '
          'atsigns. Use proxy:host:port to go through a proxy.',
      advanced: true,
      placeholder: 'root.atsign.org',
    ),

    // Access control
    ConfigField(
      option: SshnpdOption.managers,
      label: 'Manager atsigns',
      kind: FieldKind.atsignList,
      section: ConfigSection.access,
      description:
          'Client atsigns allowed to connect to this device. At '
          'least one manager or a policy atsign is required.',
      placeholder: '@myclient',
    ),
    ConfigField(
      option: SshnpdOption.policyManager,
      label: 'Policy atsign',
      kind: FieldKind.atsign,
      section: ConfigSection.access,
      description:
          'Optional. An atsign running a NoPorts policy service '
          'that decides who may connect. Managers above bypass policy.',
      placeholder: '@mypolicy',
    ),
    ConfigField(
      option: SshnpdOption.permitOpen,
      label: 'Permitted destinations',
      kind: FieldKind.stringList,
      section: ConfigSection.access,
      description:
          'host:port pairs clients may reach through this device. '
          'Empty means localhost:22 and localhost:3389, or *:* when a policy '
          'atsign is set. A unix socket (Linux and macOS) is listed as '
          'unix:<absolute path>; wildcards never match one.',
      placeholder: 'localhost:3389',
    ),
    ConfigField(
      option: SshnpdOption.unixSockets,
      label: 'Permit unix sockets',
      kind: FieldKind.boolean,
      section: ConfigSection.access,
      description:
          'Experimental; Linux and macOS only. Allow connections to the '
          'unix sockets listed above as unix:<path>. Off refuses every '
          'unix socket request.',
      advanced: true,
    ),

    // Device
    ConfigField(
      option: SshnpdOption.device,
      label: 'Device name',
      kind: FieldKind.text,
      section: ConfigSection.device,
      description:
          'Name clients use to pick this device when several share '
          'one atsign. 2-36 lowercase letters, digits, "_" or "-", not '
          'starting with "-".',
      placeholder: 'default',
    ),
    ConfigField(
      option: SshnpdOption.deviceGroup,
      label: 'Device group',
      kind: FieldKind.text,
      section: ConfigSection.device,
      description:
          'Optional group name used by policy services for fleet '
          'management.',
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.hide,
      label: 'Hide from managers',
      kind: FieldKind.boolean,
      section: ConfigSection.device,
      description:
          'Do not advertise this device\'s details to manager '
          'atsigns. It still answers pings.',
      advanced: true,
    ),

    // SSH
    ConfigField(
      option: SshnpdOption.localSshdPort,
      label: 'Local sshd port',
      kind: FieldKind.integer,
      section: ConfigSection.ssh,
      description: 'Port the SSH server on this machine listens on.',
    ),
    ConfigField(
      option: SshnpdOption.addSshPublicKey,
      label: 'Add client public keys to authorized_keys',
      kind: FieldKind.boolean,
      section: ConfigSection.ssh,
      description:
          'Convenience for single-user devices. Not recommended in '
          'shared or enterprise settings.',
    ),
    ConfigField(
      option: SshnpdOption.sshAlgorithm,
      label: 'SSH key algorithm',
      kind: FieldKind.choice,
      section: ConfigSection.ssh,
      choices: ['ed25519', 'rsa'],
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.sshPublicKeyPermissions,
      label: 'authorized_keys options for client keys',
      kind: FieldKind.stringList,
      section: ConfigSection.ssh,
      advanced: true,
      placeholder: 'no-agent-forwarding',
    ),
    ConfigField(
      option: SshnpdOption.sshEphemeralPermissions,
      label: 'authorized_keys options for ephemeral keys',
      kind: FieldKind.stringList,
      section: ConfigSection.ssh,
      advanced: true,
      placeholder: 'PermitOpen="localhost:80"',
    ),

    // Runtime
    ConfigField(
      option: SshnpdOption.verbose,
      label: 'Verbose logging',
      kind: FieldKind.boolean,
      section: ConfigSection.runtime,
      description: 'Recommended. Logs INFO and above to the service log.',
    ),
    ConfigField(
      option: SshnpdOption.debug,
      label: 'Debug logging',
      kind: FieldKind.boolean,
      section: ConfigSection.runtime,
      description: 'Very noisy. Turn on only while troubleshooting.',
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.strict,
      label: 'Strict request verification',
      kind: FieldKind.triStateBoolean,
      section: ConfigSection.runtime,
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.allowLegacyEncryption,
      label: 'Allow legacy encryption',
      kind: FieldKind.boolean,
      section: ConfigSection.runtime,
      description:
          'Also answer clients that have no post-quantum key, with the '
          'encryption earlier releases use. Turn off to refuse them and '
          'run post-quantum only.',
    ),
    ConfigField(
      option: SshnpdOption.kems,
      label: 'Post-quantum KEMs',
      kind: FieldKind.text,
      section: ConfigSection.runtime,
      description:
          'The key-establishment algorithms this daemon mints keys for and '
          'seals to, preferred first: a comma-separated list of ml-kem-1024 '
          'and x-wing, which must hold ml-kem-1024. Give every program on '
          'one atsign the same list.',
      advanced: true,
      placeholder: 'ml-kem-1024,x-wing',
    ),
    ConfigField(
      option: SshnpdOption.requireEnrollmentSignature,
      label: 'Require enrollment signature',
      kind: FieldKind.boolean,
      section: ConfigSection.runtime,
      description:
          'Refuse session requests not signed with the client\'s enrollment '
          'key. Older clients, and enrollments without a signing key, do '
          'not sign them.',
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.clientKeyCheckSecs,
      label: 'Client enrollment re-check (seconds)',
      kind: FieldKind.integer,
      section: ConfigSection.runtime,
      description:
          'How often a running session\'s client enrollment is checked; a '
          'session ends once its enrollment is revoked. Only signed '
          'requests are checked. 0 turns the check off.',
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.storagePath,
      label: 'Local storage directory',
      kind: FieldKind.dirPath,
      section: ConfigSection.runtime,
      advanced: true,
    ),
    ConfigField(
      option: SshnpdOption.clearCachedPks,
      label: 'Clear cached public keys on start',
      kind: FieldKind.boolean,
      section: ConfigSection.runtime,
      description:
          'Set after resetting one of your atsigns so the daemon '
          'picks up its new public key. Turn off again afterwards.',
      advanced: true,
    ),
  ];

  static ConfigField byOption(SshnpdOption option) =>
      fields.firstWhere((f) => f.option == option);

  static Iterable<ConfigField> inSection(ConfigSection s) =>
      fields.where((f) => f.section == s);
}
