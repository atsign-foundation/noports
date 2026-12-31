/// The production atDirectory, which no program under test is ever given.
const String productionAtDirectory = 'root.atsign.org';

final RegExp _shellToken = RegExp(r"'([^']*)'|(\S+)");

final RegExp _atSign = RegExp(r'(?<![\w.])@[a-z0-9_-]+', caseSensitive: false);

/// Whether the atDirectory [rootDomain] (`host[:port]`) is the production one.
bool isProductionAtDirectory(String rootDomain) =>
    rootDomain.split(':').first.trim().toLowerCase() == productionAtDirectory;

/// The words of [command], with each shell script in it split as the shell
/// would split its single-quoted and bare words.
List<String> commandTokens(List<String> command) => [
  for (final String part in command)
    for (final RegExpMatch m in _shellToken.allMatches(part))
      m.group(1) ?? m.group(2)!,
];

/// What gives a container started with [command] anything outside the run:
/// the production atDirectory, an atDirectory other than [rootDomain], or an
/// atSign not among [runAtsigns]. Empty when nothing does.
List<String> isolationViolations(
  List<String> command, {
  required String rootDomain,
  required Set<String> runAtsigns,
}) {
  final List<String> tokens = commandTokens(command);
  final Set<String> allowed = {for (final a in runAtsigns) a.toLowerCase()};
  return [
    if (isProductionAtDirectory(rootDomain))
      'the run\'s atDirectory is the production one',
    for (final String token in tokens)
      if (token.toLowerCase().contains(productionAtDirectory))
        'it is given $productionAtDirectory',
    for (int i = 0; i < tokens.length - 1; i++)
      if (tokens[i] == '--root-domain' && tokens[i + 1] != rootDomain)
        'it is given the atDirectory ${tokens[i + 1]}, not $rootDomain',
    for (final String token in tokens)
      if (token.startsWith('--root-domain=') &&
          token.substring('--root-domain='.length) != rootDomain)
        'it is given the atDirectory '
            '${token.substring('--root-domain='.length)}, not $rootDomain',
    for (final List<String> run in _programRuns(tokens))
      if (!run.any(
        (t) => t == '--root-domain' || t.startsWith('--root-domain='),
      ))
        'it runs ${run.first} with no --root-domain',
    for (final String token in tokens)
      for (final RegExpMatch m in _atSign.allMatches(token))
        if (!allowed.contains(m.group(0)!.toLowerCase()))
          'it is given ${m.group(0)}, which is not one of the run\'s atSigns',
  ];
}

const Set<String> _noPortsPrograms = {'npt', 'sshnp', 'sshnpd', 'srvd'};

String _programName(String token) => token.replaceAll("'", '').split('/').last;

/// The words of each NoPorts program [tokens] runs, from its name to the next
/// program's; when it names none, as a production relay's flags-only command
/// does, `its entrypoint` and all of [tokens].
List<List<String>> _programRuns(List<String> tokens) {
  final List<int> starts = [
    for (int i = 0; i < tokens.length; i++)
      if (_noPortsPrograms.contains(_programName(tokens[i]))) i,
  ];
  if (starts.isEmpty)
    return [
      ['its entrypoint', ...tokens],
    ];
  return [
    for (int k = 0; k < starts.length; k++)
      [
        _programName(tokens[starts[k]]),
        ...tokens.sublist(
          starts[k] + 1,
          k + 1 < starts.length ? starts[k + 1] : tokens.length,
        ),
      ],
  ];
}

/// What is missing from a production relay's [command] for it to run as
/// [relayAtsign] on [rootDomain] with the keyfile [keyfileName] enrolled for
/// this run. Empty when nothing is.
List<String> productionRelayViolations(
  List<String> command, {
  required String rootDomain,
  required String relayAtsign,
  required String keyfileName,
}) {
  final List<String> tokens = commandTokens(command);
  String? after(String flag) {
    final int i = tokens.indexOf(flag);
    return i < 0 || i + 1 >= tokens.length ? null : tokens[i + 1];
  }

  final String? root = after('--root-domain');
  final String? atSign = after('-a');
  final String? keys = after('-k');
  return [
    if (root != rootDomain)
      'it is not given --root-domain $rootDomain (given ${root ?? 'none'})',
    if (atSign != relayAtsign)
      'it is not given -a $relayAtsign (given ${atSign ?? 'none'})',
    if (keys == null || !keys.endsWith('/$keyfileName'))
      'it is not given -k with the keyfile $keyfileName enrolled for this run '
          '(given ${keys ?? 'none'})',
  ];
}
