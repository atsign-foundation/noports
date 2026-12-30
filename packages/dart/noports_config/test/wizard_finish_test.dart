import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noports_config/features/config/config_repository.dart';
import 'package:noports_config/features/config/cubit/config_cubit.dart';
import 'package:noports_config/features/config/model/config_schema.dart';
import 'package:noports_config/features/health/cubit/health_cubit.dart';
import 'package:noports_config/features/service/cubit/service_cubit.dart';
import 'package:noports_config/l10n/app_localizations.dart';
import 'package:noports_config/pages/home_page.dart';
import 'package:noports_config/pages/nav_cubit.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/install_hints.dart';
import 'package:noports_config/platform/service_manager.dart';
import 'package:noports_config/styles/app_theme.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// The MSI's service exists and runs, like a Windows machine after the
/// installer, but nothing in the app has asked yet.
class InstalledServiceManager extends ServiceManager {
  int stopCalls = 0;
  int startCalls = 0;
  @override
  String get serviceName => 'sshnpd';
  @override
  String get logSourceDescription => 'fake';
  @override
  Future<ServiceStatus> status() async => const ServiceStatus(
    state: ServiceState.running,
    startType: 'Automatic',
    pid: 1964,
  );
  @override
  Future<void> start({bool adoptUser = false}) async => startCalls++;
  @override
  Future<void> stop() async => stopCalls++;
  @override
  Future<String> recentLogs({int lines = 200}) async => '';
  @override
  Future<bool> isElevated() async => true;
}

void main() {
  late Directory tmp;
  late DaemonPaths paths;
  late InstalledServiceManager manager;
  final template = File('assets/sshnpd.template.yaml').readAsStringSync();

  setUp(() {
    // The app bar reads the version; there is no platform plugin in tests.
    PackageInfo.setMockInitialValues(
      appName: 'noports_config',
      packageName: 'noports_config',
      version: '0.1.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: null,
    );
    tmp = Directory.systemTemp.createTempSync('noports_config_finish');
    paths = DaemonPaths.forTest(
      configDir: Directory('${tmp.path}/etc'),
      binDir: Directory('${tmp.path}/bin'),
    );
    DaemonPaths.instance = paths;
    manager = InstalledServiceManager();
    ServiceManager.instance = manager;
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  Widget app(ConfigCubit config, ServiceCubit service) => MultiBlocProvider(
    providers: [
      BlocProvider(create: (_) => NavCubit()),
      BlocProvider.value(value: config),
      BlocProvider.value(value: service),
      BlocProvider(
        create: (_) =>
            HealthCubit(checks: const [], paths: paths, services: manager),
      ),
    ],
    child: MaterialApp(
      theme: AppTheme.light(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const HomePage(),
    ),
  );

  testWidgets(
    'finishing the wizard on a first run asks the platform for the service '
    'instead of trusting the never-filled cache',
    timeout: const Timeout(Duration(seconds: 60)),
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final config = ConfigCubit(
        ConfigRepository(paths: paths, template: () async => template),
      );
      // A ServiceCubit nobody has initialised: its cached status is null,
      // exactly the state the wizard sees when it is the first page shown.
      final service = ServiceCubit(
        manager,
        pollInterval: const Duration(hours: 1),
      );
      expect(service.state.status, isNull);

      // Real file I/O must run outside the fake-async zone of testWidgets.
      await tester.runAsync(() => config.load());
      expect(config.state.status, ConfigStatus.ready);
      await tester.pumpWidget(app(config, service));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Set up this device for NoPorts'), findsOneWidget);

      // Fill the document the steps check, including a keys file where the
      // app manages them (usable, as the Keys step now insists), then walk
      // to the finish step.
      File(paths.keysFileFor('@ssh_1').path)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '{"version":1,"atsign":"@ssh_1","keys":[],"enrollments":[],'
          '"aesPkamPublicKey":"QUFBQQ==","aesPkamPrivateKey":"QUFBQQ==",'
          '"aesEncryptPublicKey":"QUFBQQ==","aesEncryptPrivateKey":"QUFBQQ==",'
          '"selfEncryptionKey":"QUFBQQ==","apkamSymmetricKey":"QUFBQQ=="}',
        );
      config.setField(ConfigSchema.byOption(SshnpdOption.atsign), '@ssh_1');
      config.setField(ConfigSchema.byOption(SshnpdOption.device), 'tarial');
      config.setField(
        ConfigSchema.byOption(SshnpdOption.managers),
        '@cconstab',
      );
      await tester.pump();
      // Walk to the finish step; the Next button is gone once it is reached.
      final nextButton = find.widgetWithText(FilledButton, 'Next');
      for (var i = 0; i < 12 && tester.any(nextButton); i++) {
        if (tester.widget<FilledButton>(nextButton).onPressed == null) {
          await tester.pump(const Duration(milliseconds: 100));
          continue;
        }
        await tester.tap(nextButton);
        await tester.pump();
      }
      final finish = find.widgetWithText(FilledButton, 'Save and start');
      expect(finish, findsOneWidget);

      // The save writes the real file, so the finish flow runs outside the
      // fake-async zone too.
      await tester.runAsync(() async {
        await tester.tap(finish);
        for (
          var i = 0;
          i < 200 && manager.startCalls + manager.stopCalls == 0;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        // Let the health run and the done phase settle.
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();

      expect(
        manager.startCalls,
        greaterThan(0),
        reason: 'the wizard must restart the registered service',
      );
      expect(find.textContaining(InstallHints.installService), findsNothing);
      expect(
        find.widgetWithText(FilledButton, 'Open dashboard'),
        findsOneWidget,
      );
    },
  );
}
