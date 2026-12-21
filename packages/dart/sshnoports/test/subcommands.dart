/// Every program atsc runs as a subcommand, each also installed under its own
/// name.
const List<String> subcommands = [
  'at_activate',
  'noports',
  'np_admin',
  'npevents',
  'npp',
  'npp_atserver',
  'npp_file',
  'npt',
  'srvd',
  'sshnp',
  'sshnpd',
];

/// Every subcommand of atsc that is not installed under a name of its own.
const List<String> atscOnlySubcommands = ['services'];
