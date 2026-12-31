import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:noports_config/features/config/cubit/config_cubit.dart';
import 'package:noports_config/features/config/model/config_schema.dart';
import 'package:noports_config/features/config/view/save_recovery.dart';
import 'package:noports_config/features/config/widgets/config_field_widget.dart';
import 'package:noports_config/features/health/cubit/health_cubit.dart';
import 'package:noports_config/features/health/view/health_view.dart';
import 'package:noports_config/features/keys/keys_actions.dart';
import 'package:noports_config/features/keys/keys_repository.dart';
import 'package:noports_config/features/service/cubit/service_cubit.dart';
import 'package:noports_config/features/service/view/adopt_user_dialog.dart';
import 'package:noports_config/l10n/app_localizations.dart';
import 'package:noports_config/platform/linux_service_manager.dart';
import 'package:noports_config/pages/nav_cubit.dart';
import 'package:noports_config/styles/app_color.dart';
import 'package:noports_config/styles/sizes.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/device_names.dart';
import 'package:noports_config/platform/install_hints.dart';
import 'package:noports_config/widgets/hostname_button.dart';
import 'package:noports_config/widgets/section_card.dart';
import 'package:noports_core/sshnpd.dart';

/// First-run flow shown when sshnpd.yaml has no device atsign yet.
/// Device -> Keys -> Access -> Finish (save, start, check).
class SetupWizardView extends StatefulWidget {
  const SetupWizardView({super.key});

  @override
  State<SetupWizardView> createState() => _SetupWizardViewState();
}

enum _Phase { idle, saving, starting, checking, done }

class _SetupWizardViewState extends State<SetupWizardView> {
  int _step = 0;
  _Phase _phase = _Phase.idle;
  String? _failure;
  bool _startedOk = false;
  String? _adoptedUser;
  bool _prefilled = false;

  /// A fresh configuration starts with this computer's name as the device
  /// name; the field stays editable.
  void _prefillDeviceName(ConfigCubit cubit) {
    if (_prefilled) return;
    _prefilled = true;
    final doc = cubit.state.doc;
    if (doc == null || doc.deviceName != null) return;
    final field = ConfigSchema.byOption(SshnpdOption.device);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => cubit.setField(field, DeviceNames.fromHostname()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final config = context.watch<ConfigCubit>().state;
    final doc = config.doc;
    if (doc == null) {
      return const Center(child: CircularProgressIndicator.adaptive());
    }
    _prefillDeviceName(context.read<ConfigCubit>());

    // Usable keys, not any file: the husk a cancelled or denied enrollment
    // leaves is not "enrolled", and the step must offer Enroll again.
    final keysFile = KeysRepository().resolve(doc.atsign, doc.keysFile);
    final keysReady =
        doc.atsign != null &&
        keysFile != null &&
        KeysRepository.looksLikeAtKeys(keysFile);
    final accessReady = doc.managers.isNotEmpty || doc.policyManager != null;
    final deviceReady = doc.validate().every(
      (p) =>
          p.option != SshnpdOption.device &&
          !(p.option == SshnpdOption.atsign && doc.atsign != null),
    );

    final steps = [
      strings.stepDevice,
      strings.stepKeys,
      strings.stepAccess,
      strings.stepFinish,
    ];
    final canNext = switch (_step) {
      0 => deviceReady && doc.atsign != null,
      1 => keysReady,
      2 => accessReady,
      _ => false,
    };

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: Sizes.p960),
        child: Padding(
          padding: const EdgeInsets.all(Sizes.p32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                strings.wizardTitle,
                style: Theme.of(
                  context,
                ).textTheme.headlineMedium?.copyWith(color: Colors.black87),
              ),
              gapH8,
              Text(
                strings.wizardIntro,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              gapH24,
              _StepHeader(steps: steps, current: _step),
              gapH16,
              Expanded(
                child: SingleChildScrollView(
                  child: switch (_step) {
                    0 => _DeviceStep(),
                    1 => _KeysStep(keysReady: keysReady),
                    2 => _AccessStep(),
                    _ => _FinishStep(
                      phase: _phase,
                      failure: _failure,
                      startedOk: _startedOk,
                      adoptedUser: _adoptedUser,
                    ),
                  },
                ),
              ),
              gapH16,
              Row(
                children: [
                  TextButton(
                    onPressed: _phase == _Phase.idle || _phase == _Phase.done
                        ? () => context.read<NavCubit>().dismissWizard()
                        : null,
                    child: Text(strings.skipSetup),
                  ),
                  const Spacer(),
                  if (_step > 0 && _phase == _Phase.idle)
                    OutlinedButton(
                      onPressed: () => setState(() => _step--),
                      child: Text(strings.back),
                    ),
                  gapW8,
                  if (_step < 3)
                    FilledButton(
                      onPressed: canNext ? () => setState(() => _step++) : null,
                      child: Text(strings.next),
                    )
                  else if (_phase == _Phase.done)
                    FilledButton(
                      onPressed: () => context.read<NavCubit>().dismissWizard(
                        goTo: _startedOk ? HomeTab.status : HomeTab.diagnostics,
                      ),
                      child: Text(strings.openDashboard),
                    )
                  else
                    FilledButton(
                      onPressed: _phase == _Phase.idle ? _finish : null,
                      child: Text(strings.finishAndStart),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _finish() async {
    final config = context.read<ConfigCubit>();
    final service = context.read<ServiceCubit>();
    final health = context.read<HealthCubit>();
    // Finishing starts or restarts the unit, which could change the
    // daemon's account (Linux User=); that is the user's call, so ask
    // first and stay on this step if they back out.
    final adopt = await confirmAdoptUser(context, service.manager);
    if (adopt == null || !mounted) return;
    setState(() {
      _failure = null;
      _phase = _Phase.saving;
    });
    // The cubit's cached status is null until some page queries it, which
    // on a first run (wizard shown straight away) has not happened yet.
    await service.refresh();
    if (!mounted) return;
    var installed = service.state.status?.isInstalled ?? false;
    final legacy = service.state.status?.warning != null;
    // One administrator prompt for the save and the start together, where
    // the platform needs a prompt for each (Linux) and the unit exists.
    final combined = installed && !legacy
        ? service.manager.privilegedRestartScript(adoptUser: adopt)
        : null;
    _adoptedUser = adopt ? service.manager.adoptedUser : null;
    // The config must be readable through the group of the account the
    // daemon runs as: after an adoption in this same call, this user's.
    final outcome = await saveWithRecovery(
      context,
      config,
      andThen: combined,
      ownerGroup: _adoptedUser == null
          ? null
          : LinuxServiceManager.currentUser().group,
    );
    if (!mounted) return;
    if (outcome == SaveRecovery.answered) {
      // The user settled it through the dialog; the wizard just steps back.
      setState(() => _phase = _Phase.idle);
      return;
    }
    if (outcome == SaveRecovery.failed) {
      setState(() {
        _failure = config.state.error ?? config.state.problems.join('\n');
        _phase = _Phase.idle;
      });
      return;
    }
    // Saved, but the restart riding in the same privileged call failed:
    // the daemon that may still be running runs on the old configuration,
    // so this is not a success even if the unit looks alive.
    final postSave = config.state.error;
    if (!mounted) return;
    setState(() => _phase = _Phase.starting);
    if ((!installed || legacy) && service.manager.canInstall) {
      installed = await service.install();
      if (!installed) _failure = service.state.error;
    }
    if (combined != null) {
      // The adoption riding in the same privileged call may have succeeded
      // even when the restart after it failed, and settleAfterRestart is
      // skipped then: re-read the daemon's account for the health run.
      DaemonPaths.refresh();
      _startedOk = postSave == null && await service.settleAfterRestart();
      if (!_startedOk) _failure = postSave ?? service.state.error;
    } else if (installed) {
      final running = service.state.status?.isRunning ?? false;
      _startedOk = running
          ? await service.restart(adoptUser: adopt)
          : await service.start(adoptUser: adopt);
      if (!_startedOk) _failure = service.state.error;
    } else {
      _startedOk = false;
      _failure = InstallHints.installService;
    }
    if (!mounted) return;
    setState(() => _phase = _Phase.checking);
    await health.run();
    if (!mounted) return;
    setState(() => _phase = _Phase.done);
  }
}

class _StepHeader extends StatelessWidget {
  const _StepHeader({required this.steps, required this.current});
  final List<String> steps;
  final int current;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (var i = 0; i < steps.length; i++) ...[
          if (i > 0)
            Expanded(
              child: Container(
                height: 2,
                color: i <= current
                    ? AppColor.primaryColor
                    : AppColor.dividerColor,
              ),
            ),
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: i <= current ? AppColor.primaryColor : Colors.white,
                  border: Border.all(
                    color: i <= current
                        ? AppColor.primaryColor
                        : AppColor.dividerColor,
                    width: 2,
                  ),
                ),
                child: i < current
                    ? const Icon(Icons.check, size: 16, color: Colors.white)
                    : Text(
                        '${i + 1}',
                        style: TextStyle(
                          color: i <= current
                              ? Colors.white
                              : AppColor.onSurfaceColor,
                          fontWeight: FontWeight.w600,
                          fontSize: 12,
                        ),
                      ),
              ),
              gapW8,
              Text(
                steps[i],
                style: TextStyle(
                  fontWeight: i == current
                      ? FontWeight.w600
                      : FontWeight.normal,
                  color: i <= current
                      ? Colors.black87
                      : AppColor.onSurfaceColor,
                ),
              ),
              gapW8,
            ],
          ),
        ],
      ],
    );
  }
}

class _KeysStep extends StatelessWidget {
  const _KeysStep({required this.keysReady});
  final bool keysReady;

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final doc = context.watch<ConfigCubit>().state.doc!;
    if (keysReady) {
      return SectionCard(
        title: strings.enrollCardTitle,
        subtitle: strings.wizardKeysBody,
        trailing: StatusPill.success(
          label: strings.wizardKeysReady(doc.atsign!),
        ),
        child: Container(
          key: const Key('wizard-keys-ready'),
          width: double.infinity,
          padding: const EdgeInsets.all(Sizes.p16),
          decoration: BoxDecoration(
            color: AppColor.successColorAlt,
            borderRadius: BorderRadius.circular(Sizes.p10),
          ),
          child: Row(
            children: [
              const Icon(
                Icons.check_circle,
                color: Color(0xFF3E7D1F),
                size: 32,
              ),
              gapW16,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      strings.wizardKeysDoneTitle(doc.atsign!),
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: const Color(0xFF3E7D1F),
                      ),
                    ),
                    gapH4,
                    Text(
                      strings.wizardKeysDoneBody,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    return SectionCard(
      title: strings.enrollCardTitle,
      subtitle: strings.wizardKeysBody,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InsetPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  strings.enrollHowTitle,
                  style: Theme.of(
                    context,
                  ).textTheme.titleSmall?.copyWith(color: Colors.black87),
                ),
                gapH4,
                Text(
                  strings.enrollHowStep1,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                Text(
                  strings.enrollHowStep2,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                Text(
                  strings.enrollHowStep3,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          gapH16,
          Row(
            children: [
              FilledButton.icon(
                onPressed: () => KeysActions.enroll(context),
                icon: const Icon(Icons.verified_user_outlined),
                label: Text(strings.enrollTitle),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () => KeysActions.importKeys(context),
                icon: const Icon(Icons.file_upload_outlined, size: 16),
                label: Text(strings.importKeys),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AccessStep extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final cubit = context.read<ConfigCubit>();
    final doc = context.watch<ConfigCubit>().state.doc!;
    final problems = doc.validate();
    return SectionCard(
      title: strings.stepAccess,
      subtitle: strings.wizardAccessBody,
      child: Column(
        children: [
          for (final o in [SshnpdOption.managers, SshnpdOption.policyManager])
            ConfigFieldWidget(
              field: ConfigSchema.byOption(o),
              value: doc.get(ConfigSchema.byOption(o).path),
              problem: problems
                  .where(
                    (p) =>
                        p.option == o && !p.message.startsWith('Add at least'),
                  )
                  .map((p) => p.message)
                  .join('\n')
                  .let((s) => s.isEmpty ? null : s),
              onChanged: (v) => cubit.setField(ConfigSchema.byOption(o), v),
            ),
        ],
      ),
    );
  }
}

class _DeviceStep extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final cubit = context.read<ConfigCubit>();
    final doc = context.watch<ConfigCubit>().state.doc!;
    final field = ConfigSchema.byOption(SshnpdOption.device);
    final problems = doc.validate();
    final atsignField = ConfigSchema.byOption(SshnpdOption.atsign);
    return SectionCard(
      title: strings.stepDevice,
      subtitle: strings.wizardDeviceBody,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConfigFieldWidget(
            field: atsignField,
            value: doc.get(atsignField.path),
            problem: problems
                .where((p) => p.option == SshnpdOption.atsign)
                .map((p) => p.message)
                .join('\n')
                .let((s) => s.isEmpty ? null : s),
            onChanged: (v) => cubit.setField(atsignField, v),
          ),
          ConfigFieldWidget(
            field: field,
            value: doc.get(field.path),
            problem: problems
                .where((p) => p.option == SshnpdOption.device)
                .map((p) => p.message)
                .join('\n')
                .let((s) => s.isEmpty ? null : s),
            onChanged: (v) => cubit.setField(field, v),
          ),
          HostnameButton(onPick: (name) => cubit.setField(field, name)),
        ],
      ),
    );
  }
}

class _FinishStep extends StatelessWidget {
  const _FinishStep({
    required this.phase,
    required this.failure,
    required this.startedOk,
    this.adoptedUser,
  });
  final _Phase phase;
  final String? failure;
  final bool startedOk;
  final String? adoptedUser;

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final doc = context.watch<ConfigCubit>().state.doc!;
    final health = context.watch<HealthCubit>().state;
    return SectionCard(
      title: strings.stepFinish,
      subtitle: strings.wizardFinishBody,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InsetPanel(
            child: Column(
              children: [
                KeyValueRow(
                  label: strings.stepKeys,
                  value: Text(doc.atsign ?? '-'),
                ),
                KeyValueRow(
                  label: strings.stepAccess,
                  value: Text(
                    [
                      ...doc.managers,
                      if (doc.policyManager != null)
                        'policy ${doc.policyManager}',
                    ].join(', '),
                  ),
                ),
                KeyValueRow(
                  label: strings.stepDevice,
                  value: Text(doc.deviceName ?? 'default'),
                ),
              ],
            ),
          ),
          if (phase != _Phase.idle) ...[
            gapH16,
            _PhaseRow(
              label: strings.wizardSaving,
              active: phase == _Phase.saving,
              done: phase.index > _Phase.saving.index,
            ),
            _PhaseRow(
              label: strings.wizardStarting,
              active: phase == _Phase.starting,
              done: phase.index > _Phase.starting.index,
              failed: phase.index > _Phase.starting.index && !startedOk,
            ),
            _PhaseRow(
              label: strings.wizardChecking,
              active: phase == _Phase.checking,
              done: phase == _Phase.done,
            ),
          ],
          if (failure != null) ...[
            gapH12,
            Text(
              failure!,
              style: const TextStyle(color: AppColor.errorColor, fontSize: 12),
            ),
          ],
          if (phase == _Phase.done) ...[
            gapH16,
            Text(
              health.allPassed && startedOk
                  ? strings.wizardComplete
                  : strings.wizardCompleteWithIssues,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: Colors.black87),
            ),
            if (adoptedUser != null && startedOk) ...[
              gapH8,
              Text(
                strings.serviceRunsAsNote(adoptedUser!),
                key: const Key('wizard-runs-as'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            gapH12,
            HealthResultsList(results: health.results),
          ],
        ],
      ),
    );
  }
}

class _PhaseRow extends StatelessWidget {
  const _PhaseRow({
    required this.label,
    required this.active,
    required this.done,
    this.failed = false,
  });
  final String label;
  final bool active;
  final bool done;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Sizes.p4),
      child: Row(
        children: [
          if (active)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else if (failed)
            const Icon(Icons.error, size: 18, color: AppColor.errorColor)
          else if (done)
            const Icon(Icons.check_circle, size: 18, color: Color(0xFF3E7D1F))
          else
            const Icon(
              Icons.circle_outlined,
              size: 18,
              color: AppColor.dividerColor,
            ),
          gapW8,
          Text(label),
        ],
      ),
    );
  }
}

extension<T> on T {
  R let<R>(R Function(T) f) => f(this);
}
