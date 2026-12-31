import 'package:material_ui/material_ui.dart';

import 'package:noports_config/features/config/cubit/config_cubit.dart';
import 'package:noports_config/l10n/app_localizations.dart';

/// [ConfigCubit.save] with the user answering its refusals, wherever a
/// save starts (the Configuration tab, the Keys tab's auto-save, the
/// wizard's finish): an outside change on disk gets Cancel / Reload /
/// Overwrite, and the daemon's own refusal gets Cancel / Save anyway,
/// with the daemon's message in front of the user (the installed daemon
/// may be older or newer than this app's bundled rules). A loop, because
/// the two refusals can stack: a forced save can still find the file
/// changed on disk.
///
/// Returns true when the save went through. False means the user backed
/// out, chose Reload, or the save failed for a reason with no dialog;
/// the cubit's error says which.
Future<bool> saveWithRecovery(
  BuildContext context,
  ConfigCubit cubit, {
  String? andThen,
  String? ownerGroup,
}) async {
  var overwrite = false;
  var force = false;
  // One attempt plus one retry per answered dialog.
  for (var attempt = 0; attempt < 3; attempt++) {
    final ok = await cubit.save(
      overwrite: overwrite,
      force: force,
      andThen: andThen,
      ownerGroup: ownerGroup,
    );
    if (ok) return true;
    if (!context.mounted) return false;
    final strings = AppLocalizations.of(context);
    final error = cubit.state.error ?? '';
    if (!overwrite && error.contains(ConfigCubit.changedOnDiskError)) {
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(strings.configChangedOnDisk),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('cancel'),
              child: Text(strings.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('reload'),
              child: Text(strings.reloadFromDisk),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop('overwrite'),
              child: Text(strings.overwriteOnDisk),
            ),
          ],
        ),
      );
      if (!context.mounted) return false;
      if (choice == 'reload') {
        await cubit.load();
        return false;
      }
      if (choice != 'overwrite') return false;
      overwrite = true;
      continue;
    }
    if (!force && error.startsWith(ConfigCubit.daemonRefusalPrefix)) {
      final anyway = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(error),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(strings.saveAnyway),
            ),
          ],
        ),
      );
      if (!context.mounted) return false;
      if (anyway != true) return false;
      force = true;
      continue;
    }
    return false;
  }
  return false;
}
