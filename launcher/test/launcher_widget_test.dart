import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:alldayrec_launcher/main.dart';
import 'package:alldayrec_launcher/models/launcher_models.dart';
import 'package:alldayrec_launcher/platform/desktop_host.dart';
import 'package:alldayrec_launcher/platform/desktop_host_factory.dart';
import 'package:alldayrec_launcher/services/launcher_controller.dart';
import 'package:alldayrec_launcher/services/pairing_controller.dart';
import 'package:alldayrec_launcher/services/port_probe.dart';
import 'package:alldayrec_launcher/services/server_api_client.dart';
import 'package:alldayrec_launcher/services/server_supervisor.dart';
import 'package:alldayrec_launcher/services/update_manager.dart';
import 'package:alldayrec_launcher/ui/update_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _StubPortProbe implements PortProbe {
  _StubPortProbe(this.result);
  PortProbeResult result;

  @override
  Future<PortProbeResult> check(int port) async => result;
}

class _StubProcess implements ManagedProcess {
  final StreamController<String> _out = StreamController<String>.broadcast();
  final StreamController<String> _err = StreamController<String>.broadcast();
  final Completer<int> _exit = Completer<int>();

  void emitStdout(String line) => _out.add(line);

  @override
  int get pid => 9001;

  @override
  Stream<String> get stdoutLines => _out.stream;

  @override
  Stream<String> get stderrLines => _err.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(0);
    unawaited(_out.close());
    unawaited(_err.close());
    return true;
  }
}

class _StubLauncher implements ProcessLauncher {
  _StubProcess? last;

  @override
  Future<ManagedProcess> start(ProcessLaunchSpec spec) async {
    final p = _StubProcess();
    last = p;
    return p;
  }
}

class _NoTokenReader implements LocalTokenReader {
  @override
  Future<String?> readToken(String dataDir) async => null;
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('alldayrec_widget_test_');
  });

  tearDown(() async {
    for (var attempt = 0; attempt < 5; attempt++) {
      if (!await tempDir.exists()) break;
      try {
        await tempDir.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 4) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  testWidgets('displays telemetry, actions, settings, pairing card and handles tray quit',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    var approved = false;
    final mockHttp = MockClient((req) async {
      if (req.url.path == '/api/health') {
        return http.Response('{"ok": true}', 200);
      }
      if (req.url.path == '/api/status') {
        return http.Response(
          jsonEncode({
            'version': '0.4.0',
            'commit': 'a07d3d6',
            'queued': 3,
            'summaries_pending': 1,
            'recording': true,
            'lan_enabled': true,
            'last_audio': DateTime.now().toIso8601String(),
          }),
          200,
        );
      }
      if (req.url.path == '/api/pair/requests') {
        return http.Response(
          jsonEncode({
            'enabled': true,
            'requests': approved
                ? []
                : [
                    {
                      'request_id': 'req-1',
                      'device_name': 'Demo Phone',
                      'code': '482915',
                      'remote_ip': 'fd00::55',
                      'created_at': DateTime.now().toIso8601String(),
                      'expires_at': DateTime.now()
                          .add(const Duration(minutes: 2))
                          .toIso8601String(),
                    },
                  ],
          }),
          200,
        );
      }
      if (req.method == 'POST' &&
          req.url.path == '/api/pair/requests/req-1/approve') {
        approved = true;
        return http.Response('{"ok": true, "status": "approved"}', 200);
      }
      return http.Response('not found', 404);
    });

    final host = HeadlessDesktopHost(
      runtimeInfo: DesktopRuntimeInfo(
        platform: 'macos',
        osVersion: 'macOS 15',
        bundlePath: '',
        bundledFfmpegPath: '',
        bundledServerPath: '',
        defaultDataDir: tempDir.path,
      ),
      notificationsEnabled: false,
    );
    final apiClient = ServerApiClient(
      httpClient: mockHttp,
      tokenReader: _NoTokenReader(),
    );
    final supervisor = ServerSupervisor(
      portProbe: _StubPortProbe(PortProbeResult.free),
      processLauncher: _StubLauncher(),
      commandResolver: ServerCommandResolver(),
      healthProbe: apiClient.probeHealth,
      dataDir: tempDir.path,
    );
    final pairing = PairingController(apiClient: apiClient, host: host);
    final updater = UpdateManager(httpClient: mockHttp, platformHint: 'macos');
    final controller = LauncherController(
      host: host,
      supervisor: supervisor,
      apiClient: apiClient,
      pairingController: pairing,
      updateManager: updater,
      settingsStore: LauncherSettingsStore.inDataDir(tempDir.path),
      statusPollInterval: const Duration(hours: 1),
      autoStartServerOnInit: true,
    );
    addTearDown(() async {
      controller.dispose();
      pairing.dispose();
      supervisor.dispose();
      await host.dispose();
    });

    await tester.runAsync(() => controller.initialize());
    await tester.pumpWidget(AllDayRecLauncherApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('AllDayRec'), findsOneWidget);
    expect(find.text('运行中'), findsWidgets);
    expect(find.text('0.4.0'), findsOneWidget);
    expect(find.text('3 条 · 录音中'), findsOneWidget);
    expect(find.text('打开网页'), findsOneWidget);
    expect(find.text('连接手机'), findsOneWidget);
    expect(find.text('停止服务'), findsOneWidget);
    expect(find.text('查看日志'), findsOneWidget);
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('开机启动'), findsOneWidget);
    expect(find.text('运行时防止电脑休眠'), findsOneWidget);

    expect(host.preventSleepEnabled, isTrue);

    expect(find.byKey(const Key('pairing-card-req-1')), findsOneWidget);
    expect(find.text('482 915'), findsOneWidget);
    expect(find.textContaining('系统通知当前未开启'), findsOneWidget);

    await tester.tap(find.byKey(const Key('pairing-allow-req-1')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 50));
    expect(approved, isTrue);
    expect(find.byKey(const Key('pairing-card-req-1')), findsNothing);

    await tester.tap(find.byKey(const Key('btn-open-web')));
    await tester.tap(find.byKey(const Key('btn-connect-phone')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      host.openedUrls.map((u) => u.toString()),
      containsAll(['http://127.0.0.1:8770/', 'http://127.0.0.1:8770/connect']),
    );

    await tester.ensureVisible(find.byKey(const Key('switch-auto-start')));
    await tester.tap(find.byKey(const Key('switch-auto-start')));
    for (var i = 0; i < 40 && !host.trayHistory.last.autoStartEnabled; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(host.autoStartEnabled, isTrue);

    host.emitTrayAction(TrayAction.quit);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 50));
    expect(supervisor.state, ServerRunState.stopped);
    expect(host.preventSleepEnabled, isFalse);
    expect(host.didQuit, isTrue);
  });

  testWidgets('surfaces setup wizard mode (setup: true) and opens /setup#<session>',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final mockHttp = MockClient((req) async {
      if (req.url.path == '/api/health') {
        return http.Response('{"ok": true, "setup": true}', 200);
      }
      return http.Response('', 404);
    });
    final host = HeadlessDesktopHost(
      runtimeInfo: DesktopRuntimeInfo(
        platform: 'macos',
        osVersion: 'macOS 15',
        bundlePath: '',
        bundledFfmpegPath: '',
        bundledServerPath: '',
        defaultDataDir: tempDir.path,
      ),
    );
    final apiClient = ServerApiClient(
      httpClient: mockHttp,
      tokenReader: _NoTokenReader(),
    );
    final launcher = _StubLauncher();
    final supervisor = ServerSupervisor(
      portProbe: _StubPortProbe(PortProbeResult.free),
      processLauncher: launcher,
      commandResolver: ServerCommandResolver(),
      healthProbe: apiClient.probeHealth,
      dataDir: tempDir.path,
    );
    final pairing = PairingController(apiClient: apiClient, host: host);
    final controller = LauncherController(
      host: host,
      supervisor: supervisor,
      apiClient: apiClient,
      pairingController: pairing,
      updateManager: UpdateManager(httpClient: mockHttp, platformHint: 'macos'),
      settingsStore: LauncherSettingsStore.inDataDir(tempDir.path),
      statusPollInterval: const Duration(hours: 1),
      autoStartServerOnInit: true,
    );
    addTearDown(() async {
      controller.dispose();
      pairing.dispose();
      supervisor.dispose();
      await host.dispose();
    });

    final fakeSession = ['WIZARD', 'DEMO', 'SESS01'].join();
    await tester.runAsync(() async {
      await controller.initialize();
      launcher.last!.emitStdout('AllDayRec  http://127.0.0.1:8770/setup#$fakeSession');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    await tester.pumpWidget(AllDayRecLauncherApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('等待首次配置'), findsWidgets);
    expect(find.byKey(const Key('open-setup-wizard-button')), findsOneWidget);
    // When status is unavailable in setup mode, never show fake "0 条".
    expect(find.text('0 条'), findsNothing);

    await tester.tap(find.byKey(const Key('open-setup-wizard-button')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      host.openedUrls.map((u) => u.toString()),
      contains('http://127.0.0.1:8770/setup#$fakeSession'),
    );
  });

  testWidgets('shows port 8770 conflict banner and copies allowlisted diagnostics to clipboard',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    String? clipboardText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardText = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });

    final mockHttp = MockClient((_) async => http.Response('err', 500));
    final host = HeadlessDesktopHost(
      runtimeInfo: DesktopRuntimeInfo(
        platform: 'macos',
        osVersion: 'macOS 15',
        bundlePath: '',
        bundledFfmpegPath: '',
        bundledServerPath: '',
        defaultDataDir: tempDir.path,
      ),
    );
    final apiClient = ServerApiClient(
      httpClient: mockHttp,
      tokenReader: _NoTokenReader(),
    );
    final supervisor = ServerSupervisor(
      portProbe: _StubPortProbe(PortProbeResult.occupiedByOther),
      processLauncher: _StubLauncher(),
      commandResolver: ServerCommandResolver(),
      healthCheck: (_) async => false,
      dataDir: tempDir.path,
    );
    final pairing = PairingController(apiClient: apiClient, host: host);
    final updater = UpdateManager(httpClient: mockHttp, platformHint: 'macos');
    final controller = LauncherController(
      host: host,
      supervisor: supervisor,
      apiClient: apiClient,
      pairingController: pairing,
      updateManager: updater,
      settingsStore: LauncherSettingsStore.inDataDir(tempDir.path),
      statusPollInterval: const Duration(hours: 1),
      autoStartServerOnInit: true,
    );
    addTearDown(() async {
      controller.dispose();
      pairing.dispose();
      supervisor.dispose();
      await host.dispose();
    });

    await tester.runAsync(() => controller.initialize());
    await tester.pumpWidget(AllDayRecLauncherApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const Key('alert-banner')), findsOneWidget);
    expect(find.textContaining('端口 8770 被其他程序占用'), findsOneWidget);
    expect(find.byKey(const Key('copy-to-ai-button')), findsOneWidget);

    await tester.tap(find.byKey(const Key('copy-to-ai-button')));
    await tester.pump(const Duration(milliseconds: 50));

    expect(clipboardText, isNotNull);
    expect(clipboardText, contains('8770'));
    expect(clipboardText, contains('alldayrec diagnose'));
  });

  testWidgets('handles Windows tray actions: restartService, copyDiagnostics, toggleAutoStart',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    String? copiedText;
    final mockHttp = MockClient((req) async {
      if (req.url.path == '/api/health') {
        return http.Response('{"ok": true}', 200);
      }
      if (req.url.path == '/api/status') {
        return http.Response('{"version": "0.4.0"}', 200);
      }
      if (req.url.path == '/api/pair/requests') {
        return http.Response('{"enabled": true, "requests": []}', 200);
      }
      return http.Response('', 404);
    });

    final host = HeadlessDesktopHost(
      runtimeInfo: DesktopRuntimeInfo(
        platform: 'windows',
        osVersion: 'Windows 11',
        bundlePath: r'C:\Program Files\AllDayRec',
        bundledFfmpegPath: '',
        bundledServerPath: '',
        defaultDataDir: tempDir.path,
      ),
    );
    final apiClient = ServerApiClient(
      httpClient: mockHttp,
      tokenReader: _NoTokenReader(),
    );
    var launchCount = 0;
    final supervisor = ServerSupervisor(
      portProbe: _StubPortProbe(PortProbeResult.free),
      processLauncher: _CountingLauncher(() => launchCount += 1),
      commandResolver: ServerCommandResolver(),
      healthProbe: apiClient.probeHealth,
      dataDir: tempDir.path,
    );
    final pairing = PairingController(apiClient: apiClient, host: host);
    final controller = LauncherController(
      host: host,
      supervisor: supervisor,
      apiClient: apiClient,
      pairingController: pairing,
      updateManager: UpdateManager(httpClient: mockHttp, platformHint: 'windows'),
      settingsStore: LauncherSettingsStore.inDataDir(tempDir.path),
      statusPollInterval: const Duration(hours: 1),
      autoStartServerOnInit: true,
      copyToClipboard: (text) async => copiedText = text,
    );
    addTearDown(() async {
      controller.dispose();
      pairing.dispose();
      supervisor.dispose();
      await host.dispose();
    });

    await tester.runAsync(() => controller.initialize());
    await tester.pumpWidget(AllDayRecLauncherApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.textContaining('缩到系统托盘'), findsOneWidget);
    expect(launchCount, 1);

    await tester.runAsync(() async {
      host.emitTrayAction(TrayAction.restartService);
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pump();
    expect(launchCount, 2);
    expect(supervisor.state, ServerRunState.running);

    await tester.runAsync(() async {
      host.emitTrayAction(TrayAction.copyDiagnostics);
      await Future<void>.delayed(const Duration(milliseconds: 40));
    });
    await tester.pump();
    expect(copiedText, isNotNull);
    expect(copiedText, contains('windows'));

    host.emitTrayAction(TrayAction.toggleAutoStart);
    for (var i = 0; i < 40 && !host.trayHistory.last.autoStartEnabled; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(host.autoStartEnabled, isTrue);
    expect(host.trayHistory.last.autoStartEnabled, isTrue);
  });

  testWidgets('Windows UpdateDialog hides auto-apply button and links GitHub Release without stopping server (P1-4)',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(640, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final mockHttp = MockClient((req) async {
      if (req.url.path == '/api/health') return http.Response('{"ok": true}', 200);
      if (req.url.path == '/api/status') return http.Response('{}', 200);
      return http.Response('', 404);
    });
    final host = HeadlessDesktopHost(
      runtimeInfo: DesktopRuntimeInfo(
        platform: 'windows',
        osVersion: 'Windows 11',
        bundlePath: r'C:\Program Files\AllDayRec',
        bundledFfmpegPath: '',
        bundledServerPath: '',
        defaultDataDir: tempDir.path,
      ),
    );
    final apiClient = ServerApiClient(
      httpClient: mockHttp,
      tokenReader: _NoTokenReader(),
    );
    final supervisor = ServerSupervisor(
      portProbe: _StubPortProbe(PortProbeResult.free),
      processLauncher: _StubLauncher(),
      commandResolver: ServerCommandResolver(),
      healthProbe: apiClient.probeHealth,
      dataDir: tempDir.path,
    );
    final pairing = PairingController(apiClient: apiClient, host: host);
    final controller = LauncherController(
      host: host,
      supervisor: supervisor,
      apiClient: apiClient,
      pairingController: pairing,
      updateManager: UpdateManager(
        httpClient: mockHttp,
        installer: null,
        platformHint: 'windows',
      ),
      settingsStore: LauncherSettingsStore.inDataDir(tempDir.path),
      statusPollInterval: const Duration(hours: 1),
      autoStartServerOnInit: true,
    );
    addTearDown(() async {
      controller.dispose();
      pairing.dispose();
      supervisor.dispose();
      await host.dispose();
    });

    await tester.runAsync(() => controller.initialize());
    const releaseUrl =
        'https://github.com/suyiiyii/alldayrec/releases/tag/launcher-v0.2.0';
    final initial = UpdateResult(
      outcome: UpdateOutcome.updateAvailable,
      currentVersion: '0.1.0',
      targetVersion: '0.2.0',
      release: const ReleaseInfo(
        tagName: 'launcher-v0.2.0',
        version: '0.2.0',
        notes: 'Windows support',
        htmlUrl: releaseUrl,
      ),
      message: '发现启动器新版本 0.2.0（当前 0.1.0）',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: UpdateDialog(
            controller: controller,
            initialResult: initial,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('btn-apply-update')), findsNothing);
    expect(find.text('备份并更新'), findsNothing);
    expect(find.byKey(const Key('btn-open-release')), findsOneWidget);
    expect(find.textContaining('手动升级说明'), findsOneWidget);

    await tester.tap(find.byKey(const Key('btn-open-release')));
    await tester.pump();
    expect(host.openedUrls.map((u) => u.toString()), [releaseUrl]);
    expect(supervisor.state, ServerRunState.running);
  });
}

class _CountingLauncher implements ProcessLauncher {
  _CountingLauncher(this.onStart);
  final VoidCallback onStart;

  @override
  Future<ManagedProcess> start(ProcessLaunchSpec spec) async {
    onStart();
    return _StubProcess();
  }
}
