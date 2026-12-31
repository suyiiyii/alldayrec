import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'desktop_host.dart';

/// macOS implementation backed by `macos/Runner/DesktopBridge.swift`.
class MacOsDesktopHost extends DesktopHost {
  MacOsDesktopHost({MethodChannel? channel})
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
    switch (call.method) {
      case 'onTrayAction':
        final action = _parseTrayAction(args['action'] as String?);
        if (action != null && !_trayController.isClosed) {
          _trayController.add(action);
        }
        return null;
      case 'onPairingNotificationAction':
        final requestId = args['requestId'] as String? ?? '';
        final action = _parseNotificationAction(args['action'] as String?);
        if (requestId.isNotEmpty &&
            action != null &&
            !_notificationController.isClosed) {
          _notificationController.add(
            PairingNotificationEvent(requestId: requestId, action: action),
          );
        }
        return null;
      default:
        return null;
    }
  }

  TrayAction? _parseTrayAction(String? value) {
    switch (value) {
      case 'openWindow':
        return TrayAction.openWindow;
      case 'openWeb':
        return TrayAction.openWeb;
      case 'connectPhone':
        return TrayAction.connectPhone;
      case 'toggleService':
        return TrayAction.toggleService;
      case 'openLogs':
        return TrayAction.openLogs;
      case 'checkUpdates':
        return TrayAction.checkUpdates;
      case 'quit':
        return TrayAction.quit;
      default:
        return null;
    }
  }

  PairingNotificationAction? _parseNotificationAction(String? value) {
    switch (value) {
      case 'allow':
        return PairingNotificationAction.allow;
      case 'reject':
        return PairingNotificationAction.reject;
      case 'open':
        return PairingNotificationAction.open;
      default:
        return null;
    }
  }

  @override
  Future<void> updateTray(TraySnapshot snapshot) async {
    try {
      await _channel.invokeMethod<void>('updateTray', snapshot.toMap());
    } on MissingPluginException {
      // Headless / test environment without macOS Runner bridge.
    }
  }

  @override
  Future<void> showWindow() async {
    try {
      await _channel.invokeMethod<void>('showWindow');
    } on MissingPluginException {
      // Ignore in headless tests.
    }
  }

  @override
  Future<void> hideWindow() async {
    try {
      await _channel.invokeMethod<void>('hideWindow');
    } on MissingPluginException {
      // Ignore in headless tests.
    }
  }

  @override
  Future<void> setCloseToTray(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setCloseToTray', {'enabled': enabled});
    } on MissingPluginException {
      // Ignore in headless tests.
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
      // Ignore in headless tests.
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
      // Ignore in headless tests.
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
    } on PlatformException {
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
    } on PlatformException {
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
      // Ignore in headless tests.
    }
  }

  @override
  Future<bool> openUrl(Uri url) async {
    try {
      return await _channel
              .invokeMethod<bool>('openUrl', {'url': url.toString()}) ??
          false;
    } on MissingPluginException {
      final result = await Process.run('open', [url.toString()]);
      return result.exitCode == 0;
    }
  }

  @override
  Future<bool> revealPath(String path) async {
    try {
      return await _channel.invokeMethod<bool>('revealPath', {'path': path}) ??
          false;
    } on MissingPluginException {
      final result = await Process.run('open', [path]);
      return result.exitCode == 0;
    }
  }

  @override
  Future<DesktopRuntimeInfo> getRuntimeInfo() async {
    try {
      final raw = await _channel.invokeMethod<Map>('getRuntimeInfo');
      if (raw != null) {
        final map = raw.cast<String, dynamic>();
        return DesktopRuntimeInfo(
          platform: map['platform'] as String? ?? 'macos',
          osVersion: map['osVersion'] as String? ?? Platform.operatingSystemVersion,
          bundlePath: map['bundlePath'] as String? ?? '',
          bundledFfmpegPath: map['bundledFfmpegPath'] as String? ?? '',
          bundledServerPath: map['bundledServerPath'] as String? ?? '',
          defaultDataDir: map['defaultDataDir'] as String? ?? _fallbackDataDir(),
        );
      }
    } on MissingPluginException {
      // Fall through to default macOS paths.
    }
    return DesktopRuntimeInfo(
      platform: 'macos',
      osVersion: Platform.operatingSystemVersion,
      bundlePath: '',
      bundledFfmpegPath: '',
      bundledServerPath: '',
      defaultDataDir: _fallbackDataDir(),
    );
  }

  String _fallbackDataDir() {
    final home = Platform.environment['HOME'] ?? '.';
    return p.join(home, 'Library', 'Application Support', 'alldayrec');
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _trayController.close();
    await _notificationController.close();
  }
}
