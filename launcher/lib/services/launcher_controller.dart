import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/launcher_models.dart';
import '../platform/desktop_host.dart';
import 'diagnostic_redactor.dart';
import 'pairing_controller.dart';
import 'server_api_client.dart';
import 'server_supervisor.dart';
import 'update_manager.dart';

/// Top-level cross-platform state coordinator connecting UI, tray, process supervisor,
/// status polling, pairing requests, and manual updates.
class LauncherController extends ChangeNotifier {
  LauncherController({
    required this.host,
    required this.supervisor,
    required this.apiClient,
    required this.pairingController,
    required this.updateManager,
    required this.settingsStore,
    this.launcherVersion = '0.1.0',
    this.statusPollInterval = const Duration(seconds: 2),
    this.autoStartServerOnInit = false,
    this.copyToClipboard,
  }) {
    supervisor.addListener(_onChildChanged);
    pairingController.addListener(_onChildChanged);
    _traySub = host.trayActions.listen(_onTrayAction);
  }

  final DesktopHost host;
  final ServerSupervisor supervisor;
  final ServerApiClient apiClient;
  final PairingController pairingController;
  final UpdateManager updateManager;
  final LauncherSettingsStore settingsStore;
  final String launcherVersion;
  final Duration statusPollInterval;
  final bool autoStartServerOnInit;
  final Future<void> Function(String text)? copyToClipboard;

  LauncherSettings _settings = const LauncherSettings();
  DesktopRuntimeInfo? _runtimeInfo;
  ServerStatusSnapshot _status = const ServerStatusSnapshot();
  bool _initialized = false;
  bool _checkingUpdate = false;
  bool _applyingUpdate = false;
  UpdateResult? _lastUpdateResult;
  String? _bannerNotice;

  Timer? _tickTimer;
  Timer? _pollTimer;
  StreamSubscription<TrayAction>? _traySub;
  bool _disposed = false;
  bool _isQuitting = false;

  /// Callback hook for UI to open the logs panel or update dialog when triggered from tray.
  VoidCallback? onRequestOpenLogs;
  VoidCallback? onRequestCheckUpdates;

  LauncherSettings get settings => _settings;
  DesktopRuntimeInfo? get runtimeInfo => _runtimeInfo;
  ServerStatusSnapshot get statusSnapshot => _status;
  bool get initialized => _initialized;
  bool get checkingUpdate => _checkingUpdate;
  bool get applyingUpdate => _applyingUpdate;
  bool get supportsAutoUpdate => updateManager.supportsAutoInstall;
  UpdateResult? get lastUpdateResult => _lastUpdateResult;
  String? get bannerNotice => _bannerNotice;

  String get effectiveDataDir =>
      (_settings.dataDir != null && _settings.dataDir!.isNotEmpty)
          ? _settings.dataDir!
          : (_runtimeInfo?.defaultDataDir ?? supervisor.dataDir);

  Future<void> initialize() async {
    if (_initialized) return;
    _runtimeInfo = await host.getRuntimeInfo();
    _settings = await settingsStore.load();
    final osAutoStart = await host.isAutoStartEnabled();
    if (osAutoStart != _settings.autoStart) {
      _settings = _settings.copyWith(autoStart: osAutoStart);
    }

    supervisor.configure(
      port: _settings.port,
      dataDir: effectiveDataDir,
      customServerCommand: _settings.serverCommand,
    );

    await host.setCloseToTray(true);
    // Request OS notification permission asynchronously so a pending macOS system
    // prompt never delays server startup or status polling.
    unawaited(pairingController.initNotificationPermission());

    _initialized = true;
    notifyListeners();
    await _syncPlatformState();

    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed) return;
      unawaited(pairingController.pruneExpired());
      if (supervisor.state.isServiceReachable ||
          supervisor.state == ServerRunState.restarting) {
        notifyListeners();
        unawaited(_syncTrayOnly());
      }
    });

    _pollTimer = Timer.periodic(statusPollInterval, (_) {
      if (_disposed) return;
      unawaited(refreshServerTelemetry());
    });

    if (autoStartServerOnInit) {
      await startServer();
    } else {
      await refreshServerTelemetry();
    }
  }

  Future<void> startServer() async {
    if (_applyingUpdate) return;
    _bannerNotice = null;
    await supervisor.start();
    await _syncPlatformState();
    await refreshServerTelemetry();
  }

  Future<void> stopServer() async {
    if (_applyingUpdate) return;
    _bannerNotice = null;
    if (supervisor.state == ServerRunState.externalRunning) {
      // Re-probe first in case the external server already exited.
      await supervisor.recheckExternalServer();
      if (supervisor.state == ServerRunState.externalRunning) {
        _bannerNotice =
            '当前 ${_settings.port} 端口上的服务不是由本启动器启动，为避免误伤，请从其原启动方式停止。';
        notifyListeners();
        return;
      }
    }
    await supervisor.stop();
    await pairingController.clearAll();
    _status = const ServerStatusSnapshot();
    await _syncPlatformState();
    notifyListeners();
  }

  Future<void> restartServer() async {
    if (_applyingUpdate || supervisor.state == ServerRunState.updating) {
      return;
    }
    _bannerNotice = null;
    if (supervisor.state == ServerRunState.externalRunning) {
      await supervisor.recheckExternalServer();
      if (supervisor.state == ServerRunState.externalRunning) {
        _bannerNotice =
            '当前 ${_settings.port} 端口上的服务不是由本启动器启动，无法由启动器重启，请从其原启动方式重启。';
        notifyListeners();
        return;
      }
    }
    if (supervisor.state.isManagedActive) {
      await supervisor.stop();
      if (supervisor.hasStuckProcess) {
        _bannerNotice = supervisor.failureReason;
        await _syncPlatformState();
        notifyListeners();
        return;
      }
      await pairingController.clearAll();
      _status = const ServerStatusSnapshot();
    }
    await startServer();
  }

  Future<void> copyDiagnosticsToClipboard() async {
    final prompt = buildDiagnosticPrompt();
    final writer = copyToClipboard ??
        ((String text) => Clipboard.setData(ClipboardData(text: text)));
    await writer(prompt);
    _bannerNotice = '已复制脱敏诊断摘要，可直接粘贴给 AI Agent。';
    notifyListeners();
  }

  Future<void> toggleServer() async {
    if (_applyingUpdate || supervisor.state == ServerRunState.updating) {
      return;
    }
    if (supervisor.state == ServerRunState.externalRunning) {
      await supervisor.recheckExternalServer();
      if (supervisor.state.canStart) {
        await startServer();
        return;
      }
      await stopServer();
      return;
    }
    if (supervisor.state.canStart) {
      await startServer();
    } else if (supervisor.state.isManagedActive) {
      await stopServer();
    }
  }

  Future<void> openWebConsole() async {
    if (supervisor.state == ServerRunState.setupRequired) {
      final setupUrl = supervisor.bootstrapLoginUrl ??
          Uri.parse('http://127.0.0.1:${_settings.port}/setup');
      await host.openUrl(setupUrl);
      return;
    }
    final target = supervisor.bootstrapLoginUrl ??
        Uri.parse('http://127.0.0.1:${_settings.port}/');
    await host.openUrl(target);
  }

  Future<void> openConnectPhone() async {
    final target = Uri.parse('http://127.0.0.1:${_settings.port}/connect');
    await host.openUrl(target);
  }

  Future<void> openLogsDirectory() async {
    final logFile = File(supervisor.logFilePath);
    if (await logFile.exists()) {
      await host.revealPath(logFile.path);
    } else {
      final dir = Directory(p.join(effectiveDataDir, 'logs'));
      await dir.create(recursive: true);
      await host.revealPath(dir.path);
    }
  }

  Future<void> setAutoStart(bool enabled) async {
    try {
      await host.setAutoStart(enabled);
      _settings = _settings.copyWith(autoStart: enabled);
      await settingsStore.save(_settings);
      _bannerNotice = null;
      await _syncTrayOnly();
    } catch (e) {
      _bannerNotice = '更新开机启动设置失败：$e';
    }
    notifyListeners();
  }

  Future<void> setPreventSleep(bool enabled) async {
    _settings = _settings.copyWith(preventSleep: enabled);
    await settingsStore.save(_settings);
    await _syncPlatformState();
    notifyListeners();
  }

  Future<void> refreshServerTelemetry() async {
    if (_disposed) return;

    // P1-8: Periodically verify whether an externally-run 8770 server is still alive.
    if (supervisor.state == ServerRunState.externalRunning) {
      await supervisor.recheckExternalServer();
      if (supervisor.state != ServerRunState.externalRunning) {
        _status = const ServerStatusSnapshot();
        await pairingController.clearAll();
        await _syncPlatformState();
        notifyListeners();
        return;
      }
    }

    if (!supervisor.state.isServiceReachable ||
        supervisor.state == ServerRunState.setupRequired) {
      return;
    }

    final snap = await apiClient.fetchStatus(
      port: _settings.port,
      dataDir: effectiveDataDir,
    );
    if (snap != null) {
      _status = snap;
    } else {
      _status = const ServerStatusSnapshot(available: false);
    }

    await pairingController.poll(
      port: _settings.port,
      dataDir: effectiveDataDir,
    );
    await _syncTrayOnly();
    notifyListeners();
  }

  /// Manual update check only triggered when user clicks "检查更新".
  /// Always compares `launcherVersion` against `launcher-v*` releases.
  Future<UpdateResult> checkForUpdates() async {
    _checkingUpdate = true;
    _bannerNotice = null;
    notifyListeners();
    try {
      final res = await updateManager.checkForUpdate(
        currentVersion: launcherVersion,
        githubRepo: _settings.githubRepo,
      );
      _lastUpdateResult = res;
      return res;
    } finally {
      _checkingUpdate = false;
      notifyListeners();
    }
  }

  /// Executes update ONLY after user explicitly confirms in the dialog.
  /// - Refuses before stopping the server when the platform has no auto-installer (P1-4).
  /// - Refuses hot-copying DB when an external 8770 server is running (P1-3).
  /// - Guarantees supervisor NEVER remains trapped in `updating` on failure (P1-1).
  Future<UpdateResult> applyConfirmedUpdate(ReleaseInfo release) async {
    if (!updateManager.supportsAutoInstall) {
      final unsupported = UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: launcherVersion,
        targetVersion: release.version,
        release: release,
        message: '当前平台暂不支持应用内自动更新，请点击「打开 GitHub Release」手动下载安装（当前服务未中断）。',
      );
      _lastUpdateResult = unsupported;
      _bannerNotice = unsupported.message;
      notifyListeners();
      return unsupported;
    }

    if (supervisor.state == ServerRunState.externalRunning) {
      final blocked = UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: launcherVersion,
        targetVersion: release.version,
        release: release,
        message: '检测到 ${_settings.port} 端口运行着外部启动的服务，为防止数据库热拷贝损坏，请先停止外部服务后再更新。',
      );
      _lastUpdateResult = blocked;
      _bannerNotice = blocked.message;
      notifyListeners();
      return blocked;
    }

    final wasManagedActive = supervisor.state.isManagedActive;
    _applyingUpdate = true;
    _bannerNotice = null;
    notifyListeners();

    try {
      await supervisor.enterUpdateMode();
      await _syncPlatformState();
      final res = await updateManager.performConfirmedUpdate(
        release: release,
        currentVersion: launcherVersion,
        dataDir: effectiveDataDir,
        stopServer: supervisor.stop,
        startServer: () => supervisor.start(resetFailures: true),
        verifyHealth: () => apiClient.checkHealth(_settings.port),
        isProcessExited: () =>
            supervisor.state == ServerRunState.failed ||
            supervisor.state == ServerRunState.restarting ||
            supervisor.state == ServerRunState.portConflict,
      );
      _lastUpdateResult = res;
      _bannerNotice = res.message;

      // Never leave the launcher stuck in `updating`.
      if (supervisor.state == ServerRunState.updating) {
        supervisor.exitUpdateMode();
        if (wasManagedActive) {
          await supervisor.start(resetFailures: true);
        }
      }
      await refreshServerTelemetry();
      await _syncPlatformState();
      return res;
    } catch (e) {
      supervisor.exitUpdateMode();
      if (wasManagedActive) {
        await supervisor.start(resetFailures: true);
      }
      final failed = UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: launcherVersion,
        targetVersion: release.version,
        release: release,
        message: '更新过程发生异常：$e',
      );
      _lastUpdateResult = failed;
      _bannerNotice = failed.message;
      await _syncPlatformState();
      return failed;
    } finally {
      _applyingUpdate = false;
      notifyListeners();
    }
  }

  String buildDiagnosticPrompt() {
    final runtime = _runtimeInfo;
    return DiagnosticBuilder.buildAgentPrompt(
      DiagnosticSummaryInput(
        platform: runtime?.platform ?? Platform.operatingSystem,
        osVersion: runtime?.osVersion ?? Platform.operatingSystemVersion,
        launcherVersion: launcherVersion,
        serverVersion: _status.displayVersion,
        stateLabel: supervisor.state.labelZh,
        port: _settings.port,
        ffmpegStatus: supervisor.ffmpegResolution.displayStatus,
        consecutiveFailures: supervisor.consecutiveFailures,
        lastExitCode: supervisor.lastExitCode,
        failureReason: supervisor.failureReason ?? supervisor.conflictMessage,
        uptime: formatDuration(supervisor.uptime),
        recentLogs: supervisor.sanitizedLogs,
      ),
    );
  }

  /// Explicit tray/menu Quit: gracefully stops backend service, releases sleep lock, exits app.
  Future<void> quitLauncher() async {
    if (_isQuitting) return;
    _isQuitting = true;
    _tickTimer?.cancel();
    _pollTimer?.cancel();
    await host.setPreventSleep(false);
    await pairingController.clearAll();
    if (supervisor.state.isManagedActive) {
      await supervisor.stop();
    }
    await host.quitApp();
  }

  void _onTrayAction(TrayAction action) {
    switch (action) {
      case TrayAction.openWindow:
        unawaited(host.showWindow());
        break;
      case TrayAction.openWeb:
        unawaited(openWebConsole());
        break;
      case TrayAction.connectPhone:
        unawaited(openConnectPhone());
        break;
      case TrayAction.toggleService:
        unawaited(toggleServer());
        break;
      case TrayAction.restartService:
        unawaited(restartServer());
        break;
      case TrayAction.openLogs:
        onRequestOpenLogs?.call();
        break;
      case TrayAction.copyDiagnostics:
        unawaited(copyDiagnosticsToClipboard());
        break;
      case TrayAction.checkUpdates:
        onRequestCheckUpdates?.call();
        break;
      case TrayAction.toggleAutoStart:
        unawaited(setAutoStart(!_settings.autoStart));
        break;
      case TrayAction.quit:
        unawaited(quitLauncher());
        break;
    }
  }

  void _onChildChanged() {
    if (_disposed) return;
    unawaited(_syncPlatformState());
    notifyListeners();
  }

  Future<void> _syncPlatformState() async {
    final shouldPreventSleep =
        _settings.preventSleep && supervisor.state.isServiceReachable;
    await host.setPreventSleep(
      shouldPreventSleep,
      reason: 'AllDayRec local server is running',
    );
    await _syncTrayOnly();
  }

  Future<void> _syncTrayOnly() async {
    await host.updateTray(
      TraySnapshot(
        statusKey: supervisor.state.key,
        statusLabel: supervisor.state.labelZh,
        uptime: supervisor.state.isServiceReachable
            ? formatDuration(supervisor.uptime)
            : '',
        pendingRecordings: _status.pendingRecordings ?? 0,
        pendingPairings: pairingController.requests.length,
        canStart: supervisor.state.canStart,
        autoStartEnabled: _settings.autoStart,
      ),
    );
  }

  static String formatDuration(Duration d) {
    if (d <= Duration.zero) return '';
    final hours = d.inHours.toString().padLeft(2, '0');
    final mins = (d.inMinutes % 60).toString().padLeft(2, '0');
    final secs = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$hours:$mins:$secs';
  }

  @override
  void dispose() {
    _disposed = true;
    _tickTimer?.cancel();
    _pollTimer?.cancel();
    unawaited(_traySub?.cancel());
    supervisor.removeListener(_onChildChanged);
    pairingController.removeListener(_onChildChanged);
    super.dispose();
  }
}
