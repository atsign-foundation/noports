// Given the regexes test_monitor_filter --print gives for device iot, policy
// mode first: which notifications the atServer keeps under each. The atServer
// keeps a notification when Dart's RegExp finds the monitor regex in its
// @<to>:<key>@<from> string, and these checks are on that string.
import 'dart:io';

class _Case {
  final String what;
  final RegExp regex;
  final String key;
  final bool keeps;

  _Case(this.what, this.regex, this.key, this.keeps);
}

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('usage: monitor_filter_regexp_check.dart <test_monitor_filter binary>');
    exit(2);
  }
  final printed = Process.runSync(args.single, ['--print']);
  final lines = (printed.stdout as String).trim().split('\n');
  if (printed.exitCode != 0 || lines.length != 2) {
    stderr.writeln('test_monitor_filter --print gave exit ${printed.exitCode} and ${lines.length} line(s)');
    exit(1);
  }
  final policy = RegExp(lines[0]);
  final manager = RegExp(lines[1]);

  const inPolicyMode = 'given a daemon for iot with a policy Atsign, when the atServer applies its filter, then it';
  const inManagerMode = 'given a daemon for iot with no policy Atsign, when the atServer applies its filter, then it';
  final cases = [
    _Case('$inPolicyMode keeps @device:npt_request.iot.sshnp@client', policy,
        '@device:npt_request.iot.sshnp@client', true),
    _Case('$inPolicyMode keeps @device:ping.iot.sshnp@client', policy, '@device:ping.iot.sshnp@client', true),
    _Case('$inPolicyMode keeps @device:success.7.auth_checks.__rpcs.sshnp@policy', policy,
        '@device:success.7.auth_checks.__rpcs.sshnp@policy', true),
    _Case('$inPolicyMode keeps @device:success.7.auth_checks.__rpcs@policy', policy,
        '@device:success.7.auth_checks.__rpcs@policy', true),
    _Case('$inPolicyMode keeps @device:success.7.auth_checks.__rpcs.iot.sshnp@policy', policy,
        '@device:success.7.auth_checks.__rpcs.iot.sshnp@policy', true),
    _Case('$inPolicyMode keeps @device:nack.8.auth_checks.__rpcs.iot.sshnp@policy', policy,
        '@device:nack.8.auth_checks.__rpcs.iot.sshnp@policy', true),
    _Case('$inPolicyMode drops @device:npt_request.iot_device01.sshnp@client', policy,
        '@device:npt_request.iot_device01.sshnp@client', false),
    _Case('$inPolicyMode drops @device:npt_request.my_iot.sshnp@client', policy,
        '@device:npt_request.my_iot.sshnp@client', false),
    _Case('$inPolicyMode drops @device:message.other_app@client', policy, '@device:message.other_app@client',
        false),
    _Case('$inPolicyMode drops an answer in another AtRpc domain', policy,
        '@device:success.7.other_checks.__rpcs.sshnp@policy', false),
    _Case('$inPolicyMode drops a request to iot under another namespace', policy,
        '@device:npt_request.iot.other_ns@client', false),
    _Case('$inManagerMode keeps @device:npt_request.iot.sshnp@client', manager,
        '@device:npt_request.iot.sshnp@client', true),
    _Case('$inManagerMode drops @device:npt_request.iot_device01.sshnp@client', manager,
        '@device:npt_request.iot_device01.sshnp@client', false),
    _Case('$inManagerMode drops @device:success.7.auth_checks.__rpcs.sshnp@policy', manager,
        '@device:success.7.auth_checks.__rpcs.sshnp@policy', false),
  ];

  var failures = 0;
  for (final c in cases) {
    final kept = c.key.contains(c.regex);
    if (kept == c.keeps) {
      print('ok: ${c.what}');
    } else {
      print('FAIL: ${c.what} (it ${kept ? 'kept' : 'dropped'} it)');
      failures++;
    }
  }
  if (failures > 0) {
    print('$failures check(s) failed');
    exit(1);
  }
}
