import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path/path.dart' as p;

import 'models/launcher_models.dart';
import 'platform/desktop_host.dart';
import 'platform/desktop_host_factory.dart';
import 'services/launcher_controller.dart';
import 'services/pairing_controller.dart';
import 'services/port_probe.dart';
import 'services/server_api_client.dart';
import 'services/server_supervisor.dart';
import 'services/update_manager.dart';
import 'ui/launcher_home_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final DesktopHost host = createDesktopHost();
  final runtime = await host.getRuntimeInfo();
  final settingsStore = LauncherSettingsStore.inDataDir(runtime.defaultDataDir);
  final apiClient = ServerApiClient();
  final portProbe = LocalPortProbe();
  final bundledPythonPath = Platform.isWindows && runtime.bundlePath.isNotEmpty
      ? p.join(runtime.bundlePath, 'server', 'python', 'python.exe')
      : '';
  final resolver = ServerCommandResolver(
    bundledServerPath: runtime.bundledServerPath,
    bundledPythonPath: bundledPythonPath,
    bundledFfmpegPath: runtime.bundledFfmpegPath,
  );
  final supervisor = ServerSupervisor(
    portProbe: portProbe,
    processLauncher: IoProcessLauncher(),
    commandResolver: resolver,
    healthProbe: apiClient.probeHealth,
    dataDir: runtime.defaultDataDir,
    onProcessStarted: Platform.isWindows ? host.attachManagedProcess : null,
    requireProcessAttachment: Platform.isWindows,
    terminateProcessTree:
        Platform.isWindows ? host.terminateManagedProcessTree : null,
  );
  final pairingController = PairingController(
    apiClient: apiClient,
    host: host,
  );
  UpdateInstaller? installer;
  if (Platform.isMacOS) {
    final bundleSwapper =
        MacOsBundleSwapper(currentBundlePath: runtime.bundlePath);
    installer = GitHubAssetUpdateInstaller(
      applyStagedArtifact: bundleSwapper.apply,
      rollbackArtifact: bundleSwapper.rollback,
    );
  }
  final updateManager = UpdateManager(
    installer: installer,
    platformHint: runtime.platform,
  );
  final controller = LauncherController(
    host: host,
    supervisor: supervisor,
    apiClient: apiClient,
    pairingController: pairingController,
    updateManager: updateManager,
    settingsStore: settingsStore,
    autoStartServerOnInit: true,
  );

  unawaited(controller.initialize());
  runApp(AllDayRecLauncherApp(controller: controller));
}

class AllDayRecLauncherApp extends StatelessWidget {
  const AllDayRecLauncherApp({super.key, required this.controller});

  final LauncherController controller;

  @override
  Widget build(BuildContext context) {
    final seed = const Color(0xFF0F766E);
    return MaterialApp(
      title: 'AllDayRec',
      debugShowCheckedModeBanner: false,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [
        Locale('zh'),
        Locale('en'),
      ],
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.light,
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
      ),
      themeMode: ThemeMode.system,
      home: LauncherHomePage(controller: controller),
    );
  }
}
