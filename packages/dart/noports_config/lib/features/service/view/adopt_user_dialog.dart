import 'package:material_ui/material_ui.dart';
import 'package:noports_config/l10n/app_localizations.dart';
import 'package:noports_config/platform/service_manager.dart';

/// Asks, where the service runs as another account (Linux `User=`),
/// whether the next start or restart should switch it to this user.
///
/// Returns false at once when there is nothing to change, so every start
/// or restart can go through here. Otherwise the user decides: true to
/// switch, false to leave the account alone (the action still runs), and
/// null when they dismissed the dialog, which the caller must treat as
/// "do nothing at all".
Future<bool?> confirmAdoptUser(
  BuildContext context,
  ServiceManager manager,
) async {
  final me = manager.adoptedUser;
  if (me == null) return false;
  final strings = AppLocalizations.of(context);
  final current = manager.serviceAccountName ?? 'another account';
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(strings.adoptAskTitle),
      content: SizedBox(
        width: 520,
        child: Text(strings.adoptAskBody(manager.serviceName, current, me)),
      ),
      actions: [
        TextButton(
          key: const Key('adopt-keep'),
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(strings.adoptKeep(current)),
        ),
        FilledButton(
          key: const Key('adopt-switch'),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(strings.adoptSwitch(me)),
        ),
      ],
    ),
  );
}
