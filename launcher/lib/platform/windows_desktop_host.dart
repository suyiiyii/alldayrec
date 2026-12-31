import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'desktop_host.dart';

/// Windows desktop host implementation sharing the exact same MethodChannel contract
/// as macOS (`com.alldayrec.launcher/desktop`), ready for the Wave 2 Win32 Runner bridge:
/// - Tray: `Shell_NotifyIconW`
/// - Prevent Sleep: `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED)`
/// - Launch at Login: `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`
/// - Notifications: Windows Toast Notification (`ToastNotificationManager`)
///
/// Until the native Windows Runner plugin is attached, shell helpers fall back cleanly
/// to `cmd /c start` and `explorer`.
class WindowsDesktopHost extends DesktopHost {
  WindowsDesktopHost({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(channelName) {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  static const String channelName = 'com.alldayrec.launcher/desktop';

  final MethodChannel _channel;
  final StreamController<TrayAction> _trayController =
      StreamController<TrayAction>.broadcast();
  final StreamController<PairingNotificationEvent> _notificationController =
      StreamController<PairingNotificationEvent>.broadcast();

  @override
  Stream<TrayAction> get trayActions => _trayController.stream;

  @override
  Stream<PairingNotificationEvent> get notificationEvents =>
      _notificationController.stream;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
    if (call.method == 'onTrayAction') {
      final raw = args['action'] as String?;
      for (final candidate in TrayAction.values) {
        if (candidate.name == raw && !_trayController.isClosed) {
          _trayController.add(candidate);
          break;
        }
      }
    } else if (call.method == 'onPairingNotificationAction') {
      final requestId = args['requestId'] as String? ?? '';
      final raw = args['action'] as String?;
      for (final candidate in PairingNotificationAction.values) {
        if (candidate.name == raw &&
            requestId.isNotEmpty &&
            !_notificationController.isClosed) {
          _notificationController.add(
            PairingNotificationEvent(requestId: requestId, action: candidate),
          );
          break;
        }
      }
    }
    return null;
  }

  @override
  Future<void> updateTray(TraySnapshot snapshot) async {
    try {
      await _channel.invokeMethod<void>('updateTray', snapshot.toMap());
    } on MissingPluginException {
      // Pending Wave 2 Windows native Runner plugin.
    }
  }

  @override
  Future<void> showWindow() async {
    try {
      await _channel.invokeMethod<void>('showWindow');
    } on MissingPluginException {
      // No-op without native plugin.
    }
  }

  @override
  Future<void> hideWindow() async {
    try {
      await _channel.invokeMethod<void>('hideWindow');
    } on MissingPluginException {
      // No-op without native plugin.
    }
  }

  @override
  Future<void> setCloseToTray(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setCloseToTray', {'enabled': enabled});
    } on MissingPluginException {
      // No-op without native plugin.
    }
  }

  @override
  Future<void> quitApp() async {
    try {
      await _channel.invokeMethod<void>('quitApp');
    } on MissingPluginException {
      exit(0);
    }
  }

  @override
  Future<bool> isAutoStartEnabled() async {
    try {
      return await _channel.invokeMethod<bool>('isAutoStartEnabled') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> setAutoStart(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setAutoStart', {'enabled': enabled});
    } on MissingPluginException {
      // Pending Wave 2 Windows native Runner plugin.
    }
  }

  @override
  Future<void> setPreventSleep(
    bool enabled, {
    String reason = 'AllDayRec server is running',
  }) async {
    try {
      await _channel.invokeMethod<void>('setPreventSleep', {
        'enabled': enabled,
        'reason': reason,
      });
    } on MissingPluginException {
      // Pending Wave 2 Windows native Runner plugin.
    }
  }

  @override
  Future<bool> requestNotificationPermission() async {
    try {
      return await _channel
              .invokeMethod<bool>('requestNotificationPermission') ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<bool> showPairingNotification({
    required String requestId,
    required String deviceName,
    required String verificationCode,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('showPairingNotification', {
            'requestId': requestId,
            'deviceName': deviceName,
            'verificationCode': verificationCode,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> clearPairingNotification(String requestId) async {
    try {
      await _channel.invokeMethod<void>('clearPairingNotification', {
        'requestId': requestId,
      });
    } on MissingPluginException {
      // Ignore without native plugin.
    }
  }

  @override
  Future<bool> openUrl(Uri url) async {
    try {
      return await _channel
              .invokeMethod<bool>('openUrl', {'url': url.toString()}) ??
          false;
    } on MissingPluginException {
      final result =
          await Process.run('cmd', ['/c', 'start', '', url.toString()]);
      return result.exitCode == 0;
    }
  }

  @override
  Future<bool> revealPath(String path) async {
    try {
      return await _channel.invokeMethod<bool>('revealPath', {'path': path}) ??
          false;
    } on MissingPluginException {
      final result = await Process.run('explorer', [path]);
      return result.exitCode == 0;
    }
  }

  @override
  Future<DesktopRuntimeInfo> getRuntimeInfo() async {
    final appData = Platform.environment['APPDATA'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    final exeDir = p.dirname(Platform.resolvedExecutable);
    return DesktopRuntimeInfo(
      platform: 'windows',
      osVersion: Platform.operatingSystemVersion,
      bundlePath: exeDir,
      bundledFfmpegPath: p.join(exeDir, 'bin', 'ffmpeg.exe'),
      bundledServerPath: p.join(exeDir, 'server', 'alldayrec.exe'),
      defaultDataDir: p.join(appData, 'alldayrec'),
    );
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _trayController.close();
    await _notificationController.close();
  }
}
