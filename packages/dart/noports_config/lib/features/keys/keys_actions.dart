import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:noports_config/features/config/cubit/config_cubit.dart';
import 'package:noports_config/features/keys/keys_repository.dart';
import 'package:noports_config/features/keys/view/enrollment_dialog.dart';
import 'package:noports_config/l10n/app_localizations.dart';
import 'package:noports_config/widgets/custom_snack_bar.dart';

/// The ways of getting device keys onto this machine, shared by the Keys
/// tab and the setup wizard. Both update the working configuration
/// (atsign, device name and keys path); saving is left to the caller.
class KeysActions {
  KeysActions._();

  /// APKAM enrollment approved from NoPorts Desktop. The normal path.
  static Future<String?> enroll(BuildContext context) async {
    final strings = AppLocalizations.of(context);
    final config = context.read<ConfigCubit>();
    final doc = config.state.doc;
    final outcome = await EnrollmentDialog.show(
      context,
      rootDomain: doc?.rootDomain ?? 'root.atsign.org',
      initialAtsign: doc?.atsign,
      initialDeviceName: doc?.deviceName ?? 'default',
    );
    if (outcome == null || !context.mounted) return null;
    config.update((d) {
      d.atsign = outcome.atsign;
      d.deviceName = outcome.deviceName;
      d.keysFile = outcome.keysFile.path;
    });
    // The success message stands either way; a warning rides along with
    // it rather than replacing it.
    if (outcome.warning != null) {
      CustomSnackBar.info(
        context,
        '${strings.enrollSuccess(outcome.atsign)} ${outcome.warning!}',
      );
    } else {
      CustomSnackBar.success(context, strings.enrollSuccess(outcome.atsign));
    }
    return outcome.atsign;
  }

  /// Save a copy of the device's keys file where the user chooses, e.g. a
  /// USB stick or a password manager's attachment folder.
  static Future<bool> backupKeys(BuildContext context, File keysFile) async {
    final strings = AppLocalizations.of(context);
    final name = keysFile.uri.pathSegments.last;
    final path = await FilePicker.saveFile(
      dialogTitle: strings.backupKeys,
      fileName: name,
      type: FileType.custom,
      allowedExtensions: ['atKeys'],
    );
    if (path == null || !context.mounted) return false;
    try {
      final dest = await keysFile.copy(path);
      await KeysRepository.restrictPermissions(dest);
      if (context.mounted) {
        CustomSnackBar.success(context, strings.keysBackedUp(dest.path));
      }
      return true;
    } catch (e) {
      if (context.mounted) {
        CustomSnackBar.error(context, strings.keysBackupFailed(e.toString()));
      }
      return false;
    }
  }

  /// Pick an existing .atKeys file, copy it into the managed directory and
  /// point the config at it. For fleet deployments and recovery.
  static Future<String?> importKeys(BuildContext context) async {
    final strings = AppLocalizations.of(context);
    final config = context.read<ConfigCubit>();
    final picked = await FilePicker.pickFiles(
      dialogTitle: strings.importKeys,
      type: FileType.custom,
      allowedExtensions: ['atKeys'],
    );
    final path = picked?.files.single.path;
    if (path == null || !context.mounted) return null;
    final source = File(path);

    final seen = KeysRepository.inspectSync(source);
    if (seen.status == KeysFileStatus.invalid) {
      CustomSnackBar.error(
        context,
        strings.keysImportFailed(
          '${source.path} is not an .atKeys file at_auth can read.',
        ),
      );
      return null;
    }
    // A protected file names no atsign until decrypted: take it from the
    // file name, or the atsign already configured.
    final atsign = KeysRepository.atsignOf(source) ?? config.state.doc?.atsign;
    if (atsign == null) {
      CustomSnackBar.error(
        context,
        strings.keysImportFailed(
          'Could not tell which atsign this file is for. Name it '
          '@<atsign>_key.atKeys, or set the device atsign first.',
        ),
      );
      return null;
    }
    final configured = config.state.doc?.atsign;
    if (configured != null && configured != atsign) {
      final useAnyway = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(strings.keysAtsignMismatch(atsign, configured)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(strings.useAnyway),
            ),
          ],
        ),
      );
      if (useAnyway != true || !context.mounted) return null;
    }
    try {
      String? warning;
      final dest = await KeysRepository().import(
        source,
        atsign,
        onWarning: (w) => warning = w,
      );
      config.update((doc) {
        doc.atsign = atsign;
        doc.keysFile = dest.path;
      });
      if (context.mounted) {
        // keysImportedProtected carries the passphrase instruction: it
        // must survive a permissions warning, which rides along instead
        // of replacing it.
        final imported = seen.status == KeysFileStatus.passphraseNeeded
            ? strings.keysImportedProtected(atsign)
            : strings.keysImported(atsign);
        if (warning != null) {
          CustomSnackBar.info(context, '$imported $warning');
        } else {
          CustomSnackBar.success(context, imported);
        }
      }
      return atsign;
    } catch (e) {
      if (context.mounted) {
        CustomSnackBar.error(context, strings.keysImportFailed(e.toString()));
      }
      return null;
    }
  }
}
