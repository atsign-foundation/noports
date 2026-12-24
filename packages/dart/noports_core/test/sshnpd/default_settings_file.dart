import 'dart:async';
import 'dart:io';

import 'package:noports_core/sshnpd.dart';

/// The path sshnpd reads its settings file from when no `--config` is given.
final String defaultSettingsPath = SshnpdOption.configFile.option
    .defaultValue()!
    .path;

/// Runs [body] with [standIn] in place of the default settings file, so that
/// the machine's own is not read.
T withDefaultSettingsFile<T>(String standIn, T Function() body) {
  final String real = defaultSettingsPath;
  return IOOverrides.runZoned(
    body,
    createFile: (String path) =>
        Zone.root.run(() => File(path == real ? standIn : path)),
  );
}

/// A path at which there is no file, to stand for an absent default settings
/// file.
final String noSettingsFile =
    '${Directory.systemTemp.path}/sshnpd-no-settings/absent.yaml';
