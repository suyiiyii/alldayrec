import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'desktop_host.dart';

/// Pure, OS-independent helpers for the Windows desktop host contract.
///
/// Kept side-effect-free so registry quoting, URL allowlist enforcement,
/// `%LOCALAPPDATA%\AllDayRec` path resolution, and `tasklist`/`taskkill`
/// argument construction can be unit-tested on every OS.
class WindowsHostUtils {
  WindowsHostUtils._();

  static const String runRegistryKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String runRegistryValueName = 'AllDayRec';

  static const Set<String> _allowedLoopbackHosts = <String>{
    '127.0.0.1',
    'localhost',
    '::1',
  };

  /// Quotes an executable path for `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`
  /// so paths containing spaces cannot be split into command arguments.
  ///
  /// Throws [ArgumentError] if the path is empty, relative, or contains quotes
  /// or control characters.
  static String formatRegistryRunValue(String executablePath) {
    if (executablePath.isEmpty) {
      throw ArgumentError('Executable path must not be empty');
    }
    for (final unit in executablePath.codeUnits) {
      if (unit < 0x20 || unit == 0x7F || unit == 0x22 /* " */) {
        throw ArgumentError(
          'Executable path contains forbidden quote or control character',
        );
      }
    }
    final isDrivePath = RegExp(r'^[A-Za-z]:\\').hasMatch(executablePath);
    if (!isDrivePath) {
      throw ArgumentError(
        'Executable path must be an absolute Windows drive path',
      );
    }
    return '"$executablePath"';
  }

  /// Returns true iff [regValue] from `HKCU\...\Run` matches [executablePath]
  /// (quoted or unquoted, case-insensitive). Moved portable folders return false
  /// so the UI reflects reality and allows re-registering the new location.
  static bool isRegistryRunValueForExecutable(
    String regValue,
    String executablePath,
  ) {
    final trimmed = regValue.trim();
    if (trimmed.isEmpty || executablePath.isEmpty) return false;
    var extracted = trimmed;
    if (trimmed.length >= 2 &&
        trimmed.startsWith('"') &&
        trimmed.endsWith('"')) {
      extracted = trimmed.substring(1, trimmed.length - 1);
    }
    return extracted.toLowerCase() == executablePath.toLowerCase();
  }

  static final RegExp _forbiddenEncodedChars = RegExp(
    r'%(?:00|0a|0d|22|27|3c|3e|5c|60|7c)',
    caseSensitive: false,
  );

  /// Strict allowlist for URLs opened via Win32 `ShellExecuteW`.
  ///
  /// Permits ONLY:
  /// - `http://127.0.0.1[:port]/...`, `http://localhost[:port]/...`, `http://[::1][:port]/...`
  /// - `https://alldayrec.suyiiyii.top/...`
  /// - `https://suyiiyii.github.io/alldayrec...`
  /// - `https://github.com/suyiiyii/alldayrec...`
  ///
  /// Rejects all other schemes (`file:`, `javascript:`, `cmd:`, `ms-msdt:`, etc.),
  /// userinfo (`user:pass@host`), control chars, quotes, pipes, backticks, backslashes,
  /// and their percent-encoded forms.
  static bool isAllowedExternalUrl(Uri url) {
    final raw = url.toString();
    if (raw.isEmpty || raw.length > 2048) {
      return false;
    }
    if (url.userInfo.isNotEmpty) {
      return false;
    }
    if (_forbiddenEncodedChars.hasMatch(raw)) {
      return false;
    }
    for (final unit in raw.codeUnits) {
      if (unit <= 0x20 ||
          unit == 0x7F ||
          unit == 0x22 || // "
          unit == 0x27 || // '
          unit == 0x60 || // `
          unit == 0x3C || // <
          unit == 0x3E || // >
          unit == 0x7C || // |
          unit == 0x5C) { // \
        return false;
      }
    }

    final scheme = url.scheme.toLowerCase();
    final host = url.host.toLowerCase();
    if (host.isEmpty) {
      return false;
    }
    if (url.hasPort && (url.port < 1 || url.port > 65535)) {
      return false;
    }

    if (scheme == 'http') {
      return _allowedLoopbackHosts.contains(host);
    }

    if (scheme == 'https') {
      if (host == 'alldayrec.suyiiyii.top') {
        return true;
      }
      final path = url.path.toLowerCase();
      if (host == 'suyiiyii.github.io') {
        return path == '/alldayrec' || path.startsWith('/alldayrec/');
      }
      if (host == 'github.com') {
        return path == '/suyiiyii/alldayrec' ||
            path.startsWith('/suyiiyii/alldayrec/');
      }
      return false;
    }

    return false;
  }

  /// Resolves the default Windows data and backup root (`%LOCALAPPDATA%\AllDayRec`).
  static String resolveDefaultDataDir(Map<String, String> env) {
    final localAppData = _envIgnoreCase(env, 'LOCALAPPDATA');
    if (localAppData != null && localAppData.isNotEmpty) {
      return p.windows.join(localAppData, 'AllDayRec');
    }
    final userProfile = _envIgnoreCase(env, 'USERPROFILE');
    if (userProfile != null && userProfile.isNotEmpty) {
      return p.windows.join(userProfile, 'AppData', 'Local', 'AllDayRec');
    }
    final appData = _envIgnoreCase(env, 'APPDATA');
    if (appData != null && appData.isNotEmpty) {
      return p.windows.join(appData, 'AllDayRec');
    }
    return p.windows.join('.', 'AllDayRec');
  }

  /// Builds safe argument vector for `tasklist.exe` (no shell string concatenation).
  static List<String> buildTasklistArgs(int pid) {
    if (pid <= 0) {
      throw ArgumentError.value(pid, 'pid', 'PID must be positive');
    }
    return <String>['/FI', 'PID eq $pid', '/FO', 'CSV', '/NH'];
  }

  /// Parses CSV output from `tasklist /FI "PID eq <pid>" /FO CSV /NH`.
  static bool parseTasklistAlive(String stdout, int pid) {
    if (pid <= 0 || stdout.trim().isEmpty) return false;
    final needle = ',"$pid",';
    for (final line in stdout.split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || !trimmed.startsWith('"')) continue;
      if (trimmed.contains(needle)) {
        return true;
      }
    }
    return false;
  }

  /// Builds safe argument vector for `taskkill.exe` (no shell string concatenation).
  static List<String> buildTaskkillArgs(int pid, {bool force = false}) {
    if (pid <= 0) {
      throw ArgumentError.value(pid, 'pid', 'PID must be positive');
    }
    return <String>[
      '/PID',
      '$pid',
      '/T',
      if (force) '/F',
    ];
  }

  static String? _envIgnoreCase(Map<String, String> env, String key) {
    final direct = env[key];
    if (direct != null) return direct;
    final lower = key.toLowerCase();
    for (final entry in env.entries) {
      if (entry.key.toLowerCase() == lower) {
        return entry.value;
      }
    }
    return null;
  }
}

/// Windows desktop host implementation backed by `windows/runner/desktop_bridge.cpp`,
/// sharing the exact `com.alldayrec.launcher/desktop` MethodChannel contract as macOS.
///
/// Native Win32 capabilities:
/// - System tray icon & context menu: `Shell_NotifyIconW` + `TrackPopupMenuEx`
/// - Close-to-tray window lifecycle & clean exit: `WM_CLOSE` + `WM_ENDSESSION`
/// - Managed process tree supervision: `CreateJobObjectW` (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`)
/// - Launch at login: `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` (quoted path)
/// - Sleep inhibition: `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED)`
/// - Browser open: allowlist-checked `ShellExecuteW` (never `cmd /c start`)
/// - Pairing alerts: `Shell_NotifyIconW` (`NIF_INFO`) + non-blocking window foregrounding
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
      // Headless / test environment without Windows Runner bridge.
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
    if (!WindowsHostUtils.isAllowedExternalUrl(url)) {
      return false;
    }
    try {
      return await _channel
              .invokeMethod<bool>('openUrl', {'url': url.toString()}) ??
          false;
    } on MissingPluginException {
      // Fail closed without native ShellExecuteW bridge; never invoke `cmd /c start`.
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> revealPath(String path) async {
    if (path.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>('revealPath', {'path': path}) ??
          false;
    } on MissingPluginException {
      if (!Platform.isWindows) return false;
      final result = await Process.run('explorer.exe', <String>[path]);
      return result.exitCode == 0;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> attachManagedProcess(int pid) async {
    if (pid <= 0) return false;
    try {
      return await _channel
              .invokeMethod<bool>('assignProcessToJob', {'pid': pid}) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> isProcessAlive(int pid) async {
    if (pid <= 0) return false;
    try {
      return await _channel
              .invokeMethod<bool>('isProcessAlive', {'pid': pid}) ??
          false;
    } on MissingPluginException {
      if (!Platform.isWindows) return false;
      final result = await Process.run(
        'tasklist.exe',
        WindowsHostUtils.buildTasklistArgs(pid),
      );
      if (result.exitCode != 0) return false;
      return WindowsHostUtils.parseTasklistAlive(
        result.stdout.toString(),
        pid,
      );
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> terminateManagedProcessTree(int pid, {bool force = false}) async {
    if (pid <= 0) return false;
    try {
      return await _channel.invokeMethod<bool>('terminateProcessTree', {
            'pid': pid,
            'force': force,
          }) ??
          false;
    } on MissingPluginException {
      if (!Platform.isWindows) return false;
      final result = await Process.run(
        'taskkill.exe',
        WindowsHostUtils.buildTaskkillArgs(pid, force: force),
      );
      return result.exitCode == 0;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<DesktopRuntimeInfo> getRuntimeInfo() async {
    try {
      final raw = await _channel.invokeMethod<Map>('getRuntimeInfo');
      if (raw != null) {
        final map = raw.cast<String, dynamic>();
        return DesktopRuntimeInfo(
          platform: map['platform'] as String? ?? 'windows',
          osVersion:
              map['osVersion'] as String? ?? Platform.operatingSystemVersion,
          bundlePath: map['bundlePath'] as String? ?? '',
          bundledFfmpegPath: map['bundledFfmpegPath'] as String? ?? '',
          bundledServerPath: map['bundledServerPath'] as String? ?? '',
          defaultDataDir: map['defaultDataDir'] as String? ??
              WindowsHostUtils.resolveDefaultDataDir(Platform.environment),
        );
      }
    } on MissingPluginException {
      // Fall through to default Windows paths.
    }
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final bundledPython = p.join(exeDir, 'server', 'python', 'python.exe');
    final bundledExe = p.join(exeDir, 'server', 'alldayrec.exe');
    final bundledServer =
        File(bundledPython).existsSync() ? bundledPython : bundledExe;
    return DesktopRuntimeInfo(
      platform: 'windows',
      osVersion: Platform.operatingSystemVersion,
      bundlePath: exeDir,
      bundledFfmpegPath: p.join(exeDir, 'bin', 'ffmpeg.exe'),
      bundledServerPath: bundledServer,
      defaultDataDir:
          WindowsHostUtils.resolveDefaultDataDir(Platform.environment),
    );
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _trayController.close();
    await _notificationController.close();
  }
}
