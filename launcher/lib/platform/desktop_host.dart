import 'dart:async';

/// Actions triggered by the user from the native OS system tray / menu bar.
enum TrayAction {
  openWindow,
  openWeb,
  connectPhone,
  toggleService,
  restartService,
  openLogs,
  copyDiagnostics,
  checkUpdates,
  toggleAutoStart,
  quit,
}

/// User interactions from a native OS pairing notification.
enum PairingNotificationAction {
  allow,
  reject,
  open,
}

class PairingNotificationEvent {
  const PairingNotificationEvent({
    required this.requestId,
    required this.action,
  });

  final String requestId;
  final PairingNotificationAction action;
}

class TraySnapshot {
  const TraySnapshot({
    required this.statusKey,
    required this.statusLabel,
    required this.uptime,
    required this.pendingRecordings,
    required this.pendingPairings,
    required this.canStart,
    this.autoStartEnabled = false,
  });

  /// Machine-readable status key: stopped | starting | running | externalRunning
  /// | restarting | portConflict | error | updating
  final String statusKey;
  final String statusLabel;
  final String uptime;
  final int pendingRecordings;
  final int pendingPairings;
  final bool canStart;
  final bool autoStartEnabled;

  Map<String, Object> toMap() => {
        'status': statusKey,
        'statusLabel': statusLabel,
        'uptime': uptime,
        'pendingRecordings': pendingRecordings,
        'pendingPairings': pendingPairings,
        'canStart': canStart,
        'autoStartEnabled': autoStartEnabled,
      };
}

class DesktopRuntimeInfo {
  const DesktopRuntimeInfo({
    required this.platform,
    required this.osVersion,
    required this.bundlePath,
    required this.bundledFfmpegPath,
    required this.bundledServerPath,
    required this.defaultDataDir,
  });

  final String platform;
  final String osVersion;
  final String bundlePath;
  final String bundledFfmpegPath;
  final String bundledServerPath;
  final String defaultDataDir;
}

/// System tray / menu bar abstraction (implemented per desktop OS).
abstract interface class TrayHost {
  Stream<TrayAction> get trayActions;
  Future<void> updateTray(TraySnapshot snapshot);
}

/// Desktop window lifecycle abstraction (close-to-tray vs explicit quit).
abstract interface class WindowHost {
  Future<void> showWindow();
  Future<void> hideWindow();
  Future<void> setCloseToTray(bool enabled);
  Future<void> quitApp();
}

/// Login auto-start abstraction (macOS SMAppService/LaunchAgent, Windows Registry/Task).
abstract interface class AutoStartHost {
  Future<bool> isAutoStartEnabled();
  Future<void> setAutoStart(bool enabled);
}

/// Idle sleep prevention abstraction (macOS IOPMAssertion, Windows SetThreadExecutionState).
abstract interface class SleepInhibitorHost {
  Future<void> setPreventSleep(bool enabled, {String reason});
}

/// Native desktop notification abstraction with pairing allow/reject callbacks.
abstract interface class NotificationHost {
  Stream<PairingNotificationEvent> get notificationEvents;
  Future<bool> requestNotificationPermission();
  Future<bool> showPairingNotification({
    required String requestId,
    required String deviceName,
    required String verificationCode,
  });
  Future<void> clearPairingNotification(String requestId);
}

/// Default browser and file explorer integration (no embedded WebView).
abstract interface class SystemShellHost {
  Future<bool> openUrl(Uri url);
  Future<bool> revealPath(String path);
}

/// Combined platform host interface consumed by the cross-platform launcher UI & controller.
abstract class DesktopHost
    implements
        TrayHost,
        WindowHost,
        AutoStartHost,
        SleepInhibitorHost,
        NotificationHost,
        SystemShellHost {
  /// Optional OS-level process supervision hook (e.g. Windows Job Object
  /// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) to prevent orphan server processes.
  Future<bool> attachManagedProcess(int pid) async => false;

  /// Optional OS-level alive check (e.g. Win32 `OpenProcess` / `tasklist`).
  Future<bool> isProcessAlive(int pid) async => false;

  /// Optional OS-level process tree termination (e.g. Win32 Job Object / `taskkill /T`).
  Future<bool> terminateManagedProcessTree(int pid, {bool force = false}) async =>
      false;

  Future<DesktopRuntimeInfo> getRuntimeInfo();
  Future<void> dispose();
}
