import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'desktop_host.dart';
import 'macos_desktop_host.dart';
import 'windows_desktop_host.dart';

/// Factory selecting the active desktop platform implementation.
DesktopHost createDesktopHost() {
  if (Platform.isMacOS) {
    return MacOsDesktopHost();
  }
  if (Platform.isWindows) {
    return WindowsDesktopHost();
  }
  return HeadlessDesktopHost();
}

/// Fallback / test host implementation with no native OS channel dependencies.
class HeadlessDesktopHost extends DesktopHost {
  HeadlessDesktopHost({
    this.runtimeInfo,
    this.notificationsEnabled = true,
  });

  final DesktopRuntimeInfo? runtimeInfo;
  bool notificationsEnabled;

  final StreamController<TrayAction> _trayController =
      StreamController<TrayAction>.broadcast();
  final StreamController<PairingNotificationEvent> _notificationController =
      StreamController<PairingNotificationEvent>.broadcast();

  final List<TraySnapshot> trayHistory = <TraySnapshot>[];
  final List<Uri> openedUrls = <Uri>[];
  final List<String> revealedPaths = <String>[];
  final List<Map<String, String>> shownNotifications = <Map<String, String>>[];
  final List<String> clearedNotifications = <String>[];
  final List<int> attachedPids = <int>[];
  final List<({int pid, bool force})> terminatedProcessTrees =
      <({int pid, bool force})>[];

  bool autoStartEnabled = false;
  bool preventSleepEnabled = false;
  bool closeToTrayEnabled = true;
  bool windowVisible = true;
  bool didQuit = false;

  void emitTrayAction(TrayAction action) {
    if (!_trayController.isClosed) {
      _trayController.add(action);
    }
  }

  void emitNotificationEvent(PairingNotificationEvent event) {
    if (!_notificationController.isClosed) {
      _notificationController.add(event);
    }
  }

  @override
  Stream<TrayAction> get trayActions => _trayController.stream;

  @override
  Stream<PairingNotificationEvent> get notificationEvents =>
      _notificationController.stream;

  @override
  Future<void> updateTray(TraySnapshot snapshot) async {
    trayHistory.add(snapshot);
  }

  @override
  Future<void> showWindow() async {
    windowVisible = true;
  }

  @override
  Future<void> hideWindow() async {
    windowVisible = false;
  }

  @override
  Future<void> setCloseToTray(bool enabled) async {
    closeToTrayEnabled = enabled;
  }

  @override
  Future<void> quitApp() async {
    didQuit = true;
  }

  @override
  Future<bool> isAutoStartEnabled() async => autoStartEnabled;

  @override
  Future<void> setAutoStart(bool enabled) async {
    autoStartEnabled = enabled;
  }

  @override
  Future<void> setPreventSleep(
    bool enabled, {
    String reason = 'AllDayRec server is running',
  }) async {
    preventSleepEnabled = enabled;
  }

  @override
  Future<bool> requestNotificationPermission() async => notificationsEnabled;

  @override
  Future<bool> showPairingNotification({
    required String requestId,
    required String deviceName,
    required String verificationCode,
  }) async {
    if (!notificationsEnabled) {
      return false;
    }
    shownNotifications.add({
      'requestId': requestId,
      'deviceName': deviceName,
      'verificationCode': verificationCode,
    });
    return true;
  }

  @override
  Future<void> clearPairingNotification(String requestId) async {
    clearedNotifications.add(requestId);
  }

  @override
  Future<bool> openUrl(Uri url) async {
    openedUrls.add(url);
    return true;
  }

  @override
  Future<bool> revealPath(String path) async {
    revealedPaths.add(path);
    return true;
  }

  @override
  Future<bool> attachManagedProcess(int pid) async {
    attachedPids.add(pid);
    return true;
  }

  @override
  Future<bool> terminateManagedProcessTree(int pid, {bool force = false}) async {
    terminatedProcessTrees.add((pid: pid, force: force));
    return force;
  }

  @override
  Future<DesktopRuntimeInfo> getRuntimeInfo() async {
    if (runtimeInfo != null) {
      return runtimeInfo!;
    }
    final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
    return DesktopRuntimeInfo(
      platform: Platform.operatingSystem,
      osVersion: Platform.operatingSystemVersion,
      bundlePath: '',
      bundledFfmpegPath: '',
      bundledServerPath: '',
      defaultDataDir: p.join(home, '.local', 'share', 'alldayrec'),
    );
  }

  @override
  Future<void> dispose() async {
    await _trayController.close();
    await _notificationController.close();
  }
}
