// Given the regexes test_monitor_filter --print gives for device iot, policy
// mode first: which notification keys the atServer keeps under each. The
// atServer matches a monitor regex with Dart's RegExp against
// @<to>:<key>@<from>, as here.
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

  final cases = [
    _Case('policy mode keeps a session request to iot', policy, '@device:npt_request.iot.sshnp@client', true),
    _Case('policy mode keeps a ping to iot', policy, '@device:ping.iot.sshnp@client', true),
    _Case('policy mode keeps an auth-check answer with the namespace', policy,
        '@device:success.7.auth_checks.__rpcs.sshnp@policy', true),
    _Case('policy mode keeps an auth-check answer without the namespace', policy,
        '@device:success.7.auth_checks.__rpcs@policy', true),
    _Case('policy mode drops a request to iot_device01', policy, '@device:npt_request.iot_device01.sshnp@client',
        false),
    _Case('policy mode drops a request to my_iot', policy, '@device:npt_request.my_iot.sshnp@client', false),
    _Case("policy mode drops another app's key", policy, '@device:message.other_app@client', false),
    _Case('manager mode keeps a session request to iot', manager, '@device:npt_request.iot.sshnp@client', true),
    _Case('manager mode drops a request to iot_device01', manager, '@device:npt_request.iot_device01.sshnp@client',
        false),
    _Case('manager mode drops an auth-check answer', manager, '@device:success.7.auth_checks.__rpcs.sshnp@policy',
        false),
  ];

  var failures = 0;
  for (final c in cases) {
    final kept = c.key.contains(c.regex);
    if (kept == c.keeps) {
      print('ok: ${c.what}');
    } else {
      print('FAIL: ${c.what} (${c.key} ${kept ? 'kept' : 'dropped'})');
      failures++;
    }
  }
  if (failures > 0) {
    print('$failures check(s) failed');
    exit(1);
  }
}
