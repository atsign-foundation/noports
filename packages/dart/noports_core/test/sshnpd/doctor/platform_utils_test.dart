import 'dart:io';

import 'package:noports_core/src/sshnpd/doctor/utils/daemon_processes.dart';
import 'package:noports_core/src/sshnpd/doctor/utils/platform_utils.dart';
import 'package:test/test.dart';

PlatformUtils linuxListing(ListedProcess process) =>
    LinuxUtils(listProcesses: () async => [process]);

PlatformUtils macOSListing(ListedProcess process) =>
    MacOSUtils(listProcesses: () async => [process]);

PlatformUtils windowsListing(ListedProcess process) =>
    WindowsUtils(listProcesses: () async => [process]);

void main() {
  group(
    "Given a process listing whose only sshnpd process is the doctor's own",
    () {
      test(
        'when each platform checks whether sshnpd is running, then it is not',
        () async {
          for (final (listing, daemon) in [
            (linuxListing, ['sshnpd']),
            (macOSListing, ['sshnpd']),
            (windowsListing, [r'C:\NoPorts\sshnpd.exe']),
          ]) {
            final other = listing(ListedProcess(pid + 1, daemon));
            expect(
              await other.isDaemonRunning('sshnpd'),
              isTrue,
              reason: '${other.name} counts the same process under another pid',
            );
            final own = listing(ListedProcess(pid, daemon));
            expect(
              await own.isDaemonRunning('sshnpd'),
              isFalse,
              reason: '${own.name} does not count its own process',
            );
          }
        },
      );
    },
  );

  group('Given a process listing showing SSHNPD.EXE', () {
    test(
      'when each platform checks whether sshnpd is running, then only Windows counts it',
      () async {
        final process = ListedProcess(pid + 1, [r'C:\NoPorts\SSHNPD.EXE']);
        for (final (listing, counted) in [
          (linuxListing, false),
          (macOSListing, false),
          (windowsListing, true),
        ]) {
          final platform = listing(process);
          expect(
            await platform.isDaemonRunning('sshnpd'),
            counted,
            reason:
                '${platform.name} ${counted ? 'counts' : 'does not count'}'
                ' SSHNPD.EXE as sshnpd',
          );
        }
      },
    );
  });

  group('Given a process listing showing SSHNPD', () {
    test(
      'when each platform checks whether sshnpd is running, then only Windows counts it',
      () async {
        final process = ListedProcess(pid + 1, ['/opt/noports/SSHNPD']);
        for (final (listing, counted) in [
          (linuxListing, false),
          (macOSListing, false),
          (windowsListing, true),
        ]) {
          final platform = listing(process);
          expect(
            await platform.isDaemonRunning('sshnpd'),
            counted,
            reason:
                '${platform.name} ${counted ? 'counts' : 'does not count'}'
                ' SSHNPD as sshnpd',
          );
        }
      },
    );
  });

  group('Given a config naming atsigns', () {
    test('every quoting style any platform writes is read', () {
      // sshnpd.yaml as the NoPorts Configuration app writes it.
      expect(extractAtsigns('atsign:\n  atsign: "@alice"\n'), '@alice');
      // Hand-written single quotes and a bare value.
      expect(extractAtsigns("atsign: '@alice'"), '@alice');
      expect(extractAtsigns('atsign: @alice'), '@alice');
      // The macOS LaunchAgent plist.
      expect(
        extractAtsigns('<string>--atsign</string><string>@alice</string>'),
        '@alice',
      );
      // Managers come too, once each, as sshnpd.yaml nests them.
      expect(
        extractAtsigns(
          'atsign:\n  atsign: "@alice"\n'
          'access:\n  managers:\n    - "@bob"\n    - "@bob"\n',
        ),
        '@alice, @bob',
      );
      expect(extractAtsigns('nothing here'), '');
    });

    test('parsed YAML is read exactly, not scanned for tokens', () {
      // The daemon accepts an atsign written without its @.
      expect(extractAtsigns('atsign:\n  atsign: alice\n'), '@alice');
      // Template comments and the keys path hold @ tokens that name no
      // account; a parsed config keeps them out of the answer.
      expect(
        extractAtsigns(
          '# `keys: /home/frodo/.atsign/keys/@foobar_np_key.atKeys`\n'
          'atsign:\n'
          '  atsign: "@alice"\n'
          '  keys: /home/frodo/.atsign/keys/@alice_key.atKeys\n'
          'access:\n'
          // The daemon's key: access/policy. policy-manager is only the
          // command-line flag.
          '  policy: "@policy"\n',
        ),
        '@alice, @policy',
      );
      // The untouched template: a map with nothing filled in. No fallback
      // to the token scan, which would return the comments' example
      // atsigns as if they were configured.
      expect(
        extractAtsigns(
          '# Example: `atsign: "@foobar"`\n'
          '# `keys: /home/frodo/.atsign/keys/@foobar_np_key.atKeys`\n'
          'atsign:\n'
          '  atsign:\n'
          '  keys:\n'
          'access:\n'
          '  managers:\n'
          '  policy:\n',
        ),
        '',
      );
    });
  });
}
