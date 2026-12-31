import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:noports_config/features/config/cubit/config_cubit.dart';
import 'package:noports_config/features/config/model/config_schema.dart';
import 'package:noports_config/features/config/widgets/config_field_widget.dart';
import 'package:noports_config/features/service/cubit/service_cubit.dart';
import 'package:noports_config/features/service/view/adopt_user_dialog.dart';
import 'package:noports_config/l10n/app_localizations.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/linux_service_manager.dart';
import 'package:noports_config/styles/app_color.dart';
import 'package:noports_config/styles/sizes.dart';
import 'package:noports_config/widgets/custom_snack_bar.dart';
import 'package:noports_config/widgets/hostname_button.dart';
import 'package:noports_config/widgets/section_card.dart';
import 'package:noports_core/sshnpd.dart';

/// The Configuration tab: a form generated from [ConfigSchema] and a raw
/// YAML editor over the same document.
class ConfigView extends StatefulWidget {
  const ConfigView({super.key});

  @override
  State<ConfigView> createState() => _ConfigViewState();
}

class _ConfigViewState extends State<ConfigView> {
  bool _yamlMode = false;

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    return BlocBuilder<ConfigCubit, ConfigState>(
      builder: (context, state) {
        if (state.status == ConfigStatus.loading ||
            state.status == ConfigStatus.initial) {
          return const Center(child: CircularProgressIndicator.adaptive());
        }
        if (state.status == ConfigStatus.error) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(strings.configLoadFailed(state.error ?? '')),
                gapH16,
                OutlinedButton(
                  onPressed: () => context.read<ConfigCubit>().load(),
                  child: Text(strings.retry),
                ),
              ],
            ),
          );
        }
        final cubit = context.read<ConfigCubit>();
        final problems = state.problems;
        final path = cubit.repository.file.path;
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Sizes.p32,
                Sizes.p24,
                Sizes.p32,
                Sizes.p12,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              strings.configTitle,
                              style: Theme.of(context).textTheme.headlineSmall
                                  ?.copyWith(color: Colors.black87),
                            ),
                            gapW12,
                            if (state.isDirty)
                              StatusPill.warning(label: strings.unsavedChanges),
                          ],
                        ),
                        gapH4,
                        Text(
                          strings.configFile(path),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: AppColor.onSurfaceColor),
                        ),
                        if (!state.existed)
                          Text(
                            strings.configMissingNote,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: AppColor.warningColor),
                          ),
                      ],
                    ),
                  ),
                  if (!_yamlMode) ...[
                    Text(
                      strings.showAdvanced,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    Switch(
                      value: state.showAdvanced,
                      onChanged: cubit.toggleAdvanced,
                    ),
                    gapW16,
                  ],
                  SegmentedButton<bool>(
                    showSelectedIcon: false,
                    segments: [
                      ButtonSegment(value: false, label: Text(strings.formTab)),
                      ButtonSegment(value: true, label: Text(strings.yamlTab)),
                    ],
                    selected: {_yamlMode},
                    onSelectionChanged: (s) =>
                        setState(() => _yamlMode = s.first),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _yamlMode
                  ? _YamlEditor(state: state)
                  : _FormEditor(state: state, problems: problems),
            ),
            _ActionBar(state: state, problems: problems),
          ],
        );
      },
    );
  }
}

class _FormEditor extends StatelessWidget {
  const _FormEditor({required this.state, required this.problems});
  final ConfigState state;
  final List problems;

  @override
  Widget build(BuildContext context) {
    final cubit = context.read<ConfigCubit>();
    final doc = state.doc!;
    return ListView(
      padding: const EdgeInsets.symmetric(
        horizontal: Sizes.p32,
        vertical: Sizes.p12,
      ),
      children: [
        for (final section in ConfigSection.values)
          if (ConfigSchema.inSection(
            section,
          ).any((f) => !f.advanced || state.showAdvanced)) ...[
            SectionCard(
              title: section.title,
              child: Column(
                children: [
                  for (final field in ConfigSchema.inSection(section))
                    if (!field.advanced || state.showAdvanced)
                      ConfigFieldWidget(
                        key: ValueKey(field.option),
                        field: field,
                        value: doc.get(field.path),
                        problem: problems
                            .where((p) => p.option == field.option)
                            .map((p) => p.message as String)
                            .join('\n')
                            .let((s) => s.isEmpty ? null : s),
                        onChanged: (v) => cubit.setField(field, v),
                        action: field.option == SshnpdOption.device
                            ? HostnameButton(
                                onPick: (name) => cubit.setField(field, name),
                              )
                            : null,
                      ),
                ],
              ),
            ),
            gapH16,
          ],
      ],
    );
  }
}

extension<T> on T {
  R let<R>(R Function(T) f) => f(this);
}

class _YamlEditor extends StatefulWidget {
  const _YamlEditor({required this.state});
  final ConfigState state;

  @override
  State<_YamlEditor> createState() => _YamlEditorState();
}

class _YamlEditorState extends State<_YamlEditor> {
  late final TextEditingController _c = TextEditingController(
    text: widget.state.source,
  );

  @override
  void didUpdateWidget(covariant _YamlEditor old) {
    super.didUpdateWidget(old);
    // Follow external changes (revert, import) but never clobber text the
    // user is in the middle of fixing.
    if (widget.state.yamlError == null && widget.state.source != _c.text) {
      _c.text = widget.state.source;
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Sizes.p32,
        vertical: Sizes.p12,
      ),
      child: Column(
        children: [
          if (widget.state.yamlError != null)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: Sizes.p8),
              padding: const EdgeInsets.all(Sizes.p12),
              decoration: BoxDecoration(
                color: AppColor.errorColorAlt,
                borderRadius: BorderRadius.circular(Sizes.p10),
              ),
              child: Text(
                strings.yamlInvalid(widget.state.yamlError!),
                style: const TextStyle(
                  color: AppColor.errorColor,
                  fontSize: 12,
                ),
              ),
            ),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(Sizes.p16),
              ),
              padding: const EdgeInsets.all(Sizes.p16),
              child: TextField(
                controller: _c,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13,
                  height: 1.4,
                ),
                decoration: const InputDecoration(
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  filled: false,
                ),
                onChanged: context.read<ConfigCubit>().replaceYaml,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ActionBar extends StatelessWidget {
  const _ActionBar({required this.state, required this.problems});
  final ConfigState state;
  final List problems;

  Future<void> _save(BuildContext context, {bool restart = false}) async {
    final strings = AppLocalizations.of(context);
    final cubit = context.read<ConfigCubit>();
    if (problems.isNotEmpty) {
      CustomSnackBar.error(context, strings.fixProblemsBeforeSaving);
      return;
    }
    final service = context.read<ServiceCubit>();
    // A restart may change the daemon's account (Linux User=); that is the
    // user's call, so ask first and stop here if they back out.
    var adopt = false;
    if (restart) {
      final answer = await confirmAdoptUser(context, service.manager);
      if (answer == null || !context.mounted) return;
      adopt = answer;
    }
    // Where both the write and the restart need an administrator prompt
    // (Linux), do them in one privileged call so there is a single prompt.
    final combined = restart
        ? service.manager.privilegedRestartScript(adoptUser: adopt)
        : null;
    final adopted = adopt ? service.manager.adoptedUser : null;
    // The config must be readable through the group of the account the
    // daemon runs as: after an adoption in this same call, this user's.
    final ownerGroup = adopted == null
        ? null
        : LinuxServiceManager.currentUser().group;
    var ok = await cubit.save(andThen: combined, ownerGroup: ownerGroup);

    // The file changed on disk behind the app (an editor, a package
    // upgrade): the user chooses. Asked after the save's own refusals, so
    // unparseable YAML is reported before this question.
    if (!ok &&
        (cubit.state.error?.contains(ConfigCubit.changedOnDiskError) ??
            false)) {
      if (!context.mounted) return;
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
      if (!context.mounted) return;
      if (choice == 'reload') {
        await cubit.load();
        return;
      }
      if (choice != 'overwrite') return;
      ok = await cubit.save(
        overwrite: true,
        andThen: combined,
        ownerGroup: ownerGroup,
      );
    }

    // sshnpd's own resolution refused the staged text. The installed
    // daemon may be older or newer than this app's bundled rules, so the
    // user may overrule — with the daemon's message in front of them.
    if (!ok &&
        (cubit.state.error?.startsWith(ConfigCubit.daemonRefusalPrefix) ??
            false)) {
      if (!context.mounted) return;
      final anyway = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(cubit.state.error ?? ''),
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
      if (!context.mounted) return;
      if (anyway != true) return;
      ok = await cubit.save(
        force: true,
        andThen: combined,
        ownerGroup: ownerGroup,
      );
    }

    if (!context.mounted) return;
    if (!ok) {
      CustomSnackBar.error(
        context,
        strings.configSaveFailed(cubit.state.error ?? ''),
      );
      return;
    }
    // Saved, but what ran after the write in the same privileged call (the
    // restart) failed: that is a service problem, not a failed save.
    final postSaveError = cubit.state.error;
    if (postSaveError != null) {
      CustomSnackBar.error(context, strings.serviceActionFailed(postSaveError));
      // An adoption in the same call may have gone through before the
      // restart failed: re-read the daemon's account too.
      DaemonPaths.refresh();
      unawaited(service.refresh());
      return;
    }
    if (!restart) {
      CustomSnackBar.success(context, strings.configSaved);
      return;
    }
    final bool restarted;
    if (combined != null) {
      restarted = await service.settleAfterRestart();
    } else {
      final running = service.state.status?.isRunning ?? false;
      restarted = running
          ? await service.restart(adoptUser: adopt)
          : await service.start(adoptUser: adopt);
    }
    if (!context.mounted) return;
    if (restarted) {
      CustomSnackBar.success(
        context,
        adopted == null
            ? strings.serviceRestarted
            : '${strings.serviceRestarted}. '
                  '${strings.serviceRunsAsNote(adopted)}',
      );
    } else {
      CustomSnackBar.error(
        context,
        strings.serviceActionFailed(service.state.error ?? ''),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final cubit = context.read<ConfigCubit>();
    final serviceState = context.watch<ServiceCubit>().state;
    final canControl =
        serviceState.elevated != false &&
        (serviceState.status?.isInstalled ?? false);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Sizes.p32,
        vertical: Sizes.p16,
      ),
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: AppColor.dividerColorAlt)),
      ),
      child: Row(
        children: [
          Expanded(
            child: problems.isEmpty
                ? Text(
                    strings.restartNeededNote,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: AppColor.onSurfaceColor,
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final p in problems)
                        Text(
                          '• ${p.message}',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: AppColor.errorColor),
                        ),
                    ],
                  ),
          ),
          gapW16,
          OutlinedButton(
            onPressed: state.isDirty ? cubit.revert : null,
            child: Text(strings.revert),
          ),
          gapW8,
          OutlinedButton(
            onPressed:
                state.saving ||
                    serviceState.elevated == false ||
                    (!state.isDirty && state.existed)
                ? null
                : () => _save(context),
            child: Text(strings.save),
          ),
          gapW8,
          FilledButton(
            onPressed: state.saving || !canControl || serviceState.isBusy
                ? null
                : () => _save(context, restart: true),
            child: Text(strings.saveAndRestart),
          ),
        ],
      ),
    );
  }
}
