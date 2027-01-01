// Native recorder bridge and process-wide BLE link hold.
import 'dart:io';
import 'package:flutter/services.dart';

import 'live_summary_push.dart';

bool validServer(String server) {
  final uri = Uri.tryParse(server);
  return uri != null && (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty && uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment &&
      !RegExp(r'[\s\\]').hasMatch(server) && !uri.host.contains('%') &&
      uri.port > 0 && uri.port <= 65535;
}

bool localServer(String server) {
  final host = Uri.tryParse(server)?.host.toLowerCase() ?? '';
  final ip = InternetAddress.tryParse(host);
  if (ip == null) return host.isNotEmpty && host != 'localhost' && (!host.contains('.') || host.endsWith('.local'));
  return !ip.isLoopback && localAddress(ip);
}

// Numeric endpoints eligible for direct pairing and discovery.
bool localAddress(InternetAddress ip) {
  if (ip.isLoopback) return true;
  final b = ip.rawAddress;
  if (b.length == 16) return ip.isLinkLocal || (b.first & 0xfe) == 0xfc;
  return ip.isLinkLocal || b[0] == 10 || (b[0] == 100 && b[1] >= 64 && b[1] <= 127) ||
      (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
      (b[0] == 192 && b[1] == 168);
}

class Recorder {
  static const maxBoundDevices = 3;
  static Future<bool> localNetwork() async =>
      !Platform.isAndroid || await _ch.invokeMethod<bool>('localNetwork') == true;
  static const _ch = MethodChannel('live_record/recorder');

  static Map<String, Object?> _credentialArgs({
    required String server,
    required String auth,
    String? upload,
    String? accountId,
    String? queueOwner,
    String? instanceId,
    String? serverId,
    bool? pollTalk,
  }) {
    final separated = upload?.trim() ?? '';
    final effective = separated.isNotEmpty || accountId != null ? separated : auth;
    if (!validServer(server) || effective.trim().isEmpty) {
      throw PlatformException(code: 'connectionRequired');
    }
    final selfHosted = separated.isEmpty && (accountId == null || accountId.isEmpty);
    return {
      'server': server,
      'token': effective,
      if (separated.isNotEmpty) 'uploadToken': separated,
      if (separated.isNotEmpty && auth.isNotEmpty) 'ownershipBearer': auth,
      if (accountId != null && accountId.isNotEmpty) 'accountId': accountId,
      if (selfHosted && queueOwner != null && queueOwner.isNotEmpty) 'queueOwner': queueOwner,
      if (selfHosted && instanceId != null && instanceId.isNotEmpty) 'instanceId': instanceId,
      if (selfHosted && serverId != null && serverId.isNotEmpty) 'serverId': serverId,
      if (pollTalk != null) 'pollTalk': pollTalk && selfHosted,
    };
  }

  static Future<void> startMic({
    required String server,
    required String token,
    String? uploadToken,
    String? accountId,
    String? queueOwner,
    String? instanceId,
    String? serverId,
    bool? pollTalk,
    required String device,
    required Map<String, int> slices,
  }) =>
      _ch.invokeMethod('startMic', {
        ..._credentialArgs(
          server: server, auth: token, upload: uploadToken, accountId: accountId,
          queueOwner: queueOwner, instanceId: instanceId, serverId: serverId, pollTalk: pollTalk,
        ),
        'device': device,
        ...slices,
      });

  static Future<void> stopMic() => _ch.invokeMethod('stopMic');

  static Future<void> stopDevice(String device) => _ch.invokeMethod('stopDevice', {'device': device});

  static Future<void> setDeviceEnabled(
    String device,
    bool enabled, {
    String? server,
    String? token,
    String? uploadToken,
    String? accountId,
    String? queueOwner,
    String? instanceId,
    String? serverId,
    bool? pollTalk,
    String? deviceName,
    Map<String, int>? slices,
  }) =>
      _ch.invokeMethod('setDeviceEnabled', {
        'device': device,
        'enabled': enabled,
        if (enabled && server != null && token != null)
          ..._credentialArgs(
            server: server, auth: token, upload: uploadToken, accountId: accountId,
            queueOwner: queueOwner, instanceId: instanceId, serverId: serverId, pollTalk: pollTalk,
          ),
        'deviceName': ?deviceName,
        ...?slices,
      });

  static Future<void> syncDevices({
    required String server,
    required String token,
    String? uploadToken,
    String? accountId,
    String? queueOwner,
    String? instanceId,
    String? serverId,
    bool? pollTalk,
    required String device,
    required Map<String, int> slices,
  }) =>
      _ch.invokeMethod('syncDevices', {
        ..._credentialArgs(
          server: server, auth: token, upload: uploadToken, accountId: accountId,
          queueOwner: queueOwner, instanceId: instanceId, serverId: serverId, pollTalk: pollTalk,
        ),
        'device': device,
        ...slices,
      });

  static Future<void> start({
    required String server,
    required String token,
    String? uploadToken,
    String? accountId,
    String? queueOwner,
    String? instanceId,
    String? serverId,
    bool? pollTalk,
    required String device,
    required String source,
    required Map<String, int> slices,
  }) =>
      _ch.invokeMethod('start', {
        ..._credentialArgs(
          server: server, auth: token, upload: uploadToken, accountId: accountId,
          queueOwner: queueOwner, instanceId: instanceId, serverId: serverId, pollTalk: pollTalk,
        ),
        'device': device,
        'source': source,
        ...slices,
      });
  static Future<List> discover(bool prompt) async {
    if (prompt && !await localNetwork()) return [];
    return await _ch.invokeListMethod('discoverServers') ?? [];
  }
  static Future<bool> rememberMove(String from, String to) async =>
      await _ch.invokeMethod<bool>('rememberMove', {'from': from, 'to': to}) == true;
  static Future<bool> verifyEd25519(String pub, String sig, String message) async {
    try {
      return await _ch.invokeMethod<bool>('verifyEd25519', {'pub': pub, 'sig': sig, 'message': message}) == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
  static Future<void> prepareSwitch() async {
    try {
      await _ch.invokeMethod<void>('prepareSwitch');
    } on MissingPluginException {
      // Test hosts without native switch hook.
    }
  }
  static Future<void> resumeSwitch() async {
    try {
      await _ch.invokeMethod<void>('resumeSwitch');
    } on MissingPluginException {
      // Test hosts without native switch hook.
    }
  }
  static Future<void> pauseUpload({String reason = 'identityChanged'}) async {
    try {
      await _ch.invokeMethod<void>('pauseUpload', {'reason': reason});
    } on MissingPluginException {
      // Test hosts without native pauseUpload hook.
    }
  }
  static Future<void> slices(Map<String, int> slices) => _ch.invokeMethod('slices', slices);  // a running recorder takes them at once
  /// Persists server-delivered `capture_upload` parameters in native storage (null/empty restores defaults).
  static Future<Map?> captureUpload(Map<String, dynamic>? config, {required int requestedAtMs}) async {
    try {
      return await _ch.invokeMapMethod<dynamic, dynamic>(
        'captureUpload',
        {'config': config, 'requestedAt': requestedAtMs},
      );
    } on MissingPluginException {
      return null;
    }
  }
  static Future<void> stop() => _ch.invokeMethod('stop');
  /// Explicitly retries resuming an interrupted or post-kill iOS phone-microphone recording.
  static Future<bool> resume() async {
    try {
      return (await _ch.invokeMethod<bool>('resume')) == true;
    } on MissingPluginException {
      return false;
    }
  }
  static Future<void> upload() => _ch.invokeMethod('upload');  // pieces left and not recording: send them anyway
  // Offline restore: keep an existing native uploader only for the exact same owner.
  // Older hosts also fail closed because no credentials are included in this call.
  static Future<void> verifyAccount(String server, String? accountId) =>
      _ch.invokeMethod('account', {'server': server, 'accountId': accountId, 'verifyOnly': true});

  // Stable managed identity (accountId) or self-hosted queueOwner lets the native queue isolate accounts
  // and resume the same account's queue across credential rotations without mixing managed & self-hosted semantics.
  static Future<void> account(
    String server,
    String token, {
    String? uploadToken,
    String? accountId,
    String? queueOwner,
    String? instanceId,
    String? serverId,
    bool? pollTalk,
    bool clearHalt = false,
  }) {
    final separated = uploadToken?.trim() ?? '';
    final effective = separated.isNotEmpty || accountId != null ? separated : token;
    final selfHosted = separated.isEmpty && (accountId == null || accountId.isEmpty);
    return _ch.invokeMethod('account', {
      'server': server,
      'token': effective,
      if (separated.isNotEmpty) 'uploadToken': separated,
      if (separated.isNotEmpty && token.isNotEmpty) 'ownershipBearer': token,
      if (accountId != null && accountId.isNotEmpty) 'accountId': accountId,
      if (selfHosted && queueOwner != null && queueOwner.isNotEmpty) 'queueOwner': queueOwner,
      if (selfHosted && instanceId != null && instanceId.isNotEmpty) 'instanceId': instanceId,
      if (selfHosted && serverId != null && serverId.isNotEmpty) 'serverId': serverId,
      if (pollTalk != null) 'pollTalk': pollTalk && selfHosted,
      if (clearHalt) 'clearHalt': true,
    });
  }
  static Future<void> foreground(bool on) => _ch.invokeMethod('foreground', {'on': on});
  static Future<Uint8List?> deviceCommand(String device, int op, Uint8List payload, bool expect, int timeout) =>
      _ch.invokeMethod<Uint8List>('deviceCommand', {
        'op': op, 'device': device, 'payload': payload, 'expect': expect, 'timeout': timeout,
      });
  /// [fields] of a raw command name its op, those of a semantic action only the action: the log line shows either.
  static Future<void> commandLog(Map fields) =>
      _ch.invokeMethod('commandLog', {'fields': fields, 'label': fields['op'] ?? fields['action'] ?? '-'});
  static Future<void> shareText(String text) => _ch.invokeMethod('shareText', {'text': text});
  static Future<void> notifyLocal(String title, String body, String? link, String? tag) =>
      _ch.invokeMethod('notifyLocal', {'title': title, 'body': body, 'link': link, 'tag': tag});
  static Future<Map> status() async => (await _ch.invokeMethod('status')) as Map;
  static Future<String> deviceName() async => (await _ch.invokeMethod('deviceName')) as String;
  /// In the system browser (Safari), or the app a market:// link names. False when nothing on this phone opens it.
  static Future<bool> open(String url, {String? androidPackage}) async =>
      await _ch.invokeMethod('open', {'url': url, 'package': ?androidPackage}) == true;
  static Future<String> packageName() async => (await _ch.invokeMethod('packageName')) as String;  // Android only
  static Future<String> cacheDir() async => (await _ch.invokeMethod('cacheDir')) as String;  // the app's own, shareable (share)
  /// A file of cacheDir() to the system share sheet (导出音频), answered as it opens: the file is the app's to read after.
  static Future<void> share(String path, String type) => _ch.invokeMethod('share', {'path': path, 'type': type});
  static Future<String> version() async => (await _ch.invokeMethod('version')) as String;  // this build: 1.4.9+24
  // bound BLE recorders: list + primary device metadata, what each last said, how a firmware update goes (firmware.dart)
  static Future<Map> recorder({String? device}) async =>
      (await _ch.invokeMethod('recorder', device == null ? null : {'device': device})) as Map? ?? {};
  static Future<void> localRemove(String device) async {
    await _ch.invokeMethod('local_remove', {'device': device});
  }
  /// Only a confirmed board clear removes the local selection too.
  static Future<String> unbind({String? device, String? session}) async {
    final mode = await _ch.invokeMethod('unbind', {'device': ?device, 'session': ?session});
    if (mode != 'verified' && mode != 'legacy') throw PlatformException(code: 'uncertain');
    return mode as String;
  }
  static Future<Map> permissions() async => (await _ch.invokeMethod('permissions')) as Map;
  static Future<void> askPermission(String which) => _ch.invokeMethod('askPermission', {'which': which});
  /// Android: when Xiaomi's cleanup last force-stopped the app, told once; null when it has not since.
  static Future<int?> cleaned() async => (await _ch.invokeMethod('cleaned')) as int?;
  static Future<void> scan(bool on) => _ch.invokeMethod('scan', {'on': on});  // the add-recorder page's list
  static Future<List> nearby() async => (await _ch.invokeMethod('nearby')) as List;
  /// Trigger or stop the buzzer + dual-LED Find/Identify alert on a bound or nearby recorder (0: stop, 1..60 s).
  static Future<void> find({String? address, String? name, int seconds = 5}) =>
      _ch.invokeMethod('find', {'address': address, 'name': name, 'seconds': seconds});
  static Future<void> bind(String name, String address) =>
      _ch.invokeMethod('bind', {'name': name, 'address': address, 'confirmed': true});
  static Future<void> repair(String name, String address) =>
      _ch.invokeMethod('repair', {'name': name, 'address': address});
  static Future<void> beanControl(String action, int seconds, {String? device}) =>
      _ch.invokeMethod('beanControl', {'action': action, 'seconds': seconds, 'device': ?device});
  static Future<void> pause(int s, {String? device}) =>
      _ch.invokeMethod('pause', {'s': s, 'device': ?device});  // 0: record again
  /// 设置 › 锁屏显示对话内容: the conversation on the lock screen and the notification's public version too.
  static Future<void> glance(bool on, {required bool pollTalk}) =>
      _ch.invokeMethod('glance', {'on': on, 'pollTalk': pollTalk});

  /// Immediately dismiss any active Live Activity or silent live-summary notification.
  static Future<void> clearLiveSummary() async {
    try {
      await _ch.invokeMethod<void>('clearLiveSummary');
    } on MissingPluginException {
      // Older native host without explicit live-summary dismissal.
    }
  }

  /// Persists the canonical home/lock-screen widget snapshot JSON and triggers a native widget refresh.
  static Future<void> updateWidgetSnapshot(String json) async {
    try {
      await _ch.invokeMethod<void>('widgetSnapshot', {'json': json});
    } on MissingPluginException {
      // Older native host or unit test environment without widget channel.
    }
  }

  /// Immediately clears all cached home/lock-screen widget snapshots and refreshes widgets.
  static Future<void> clearWidgetSnapshot() async {
    try {
      await _ch.invokeMethod<void>('clearWidgetSnapshot');
    } on MissingPluginException {
      // Older native host or unit test environment without widget channel.
    }
  }

  /// Explicitly unfreezes native widget writes when Flutter activates a new signed-in session.
  static Future<void> unfreezeWidgetSnapshot() async {
    try {
      await _ch.invokeMethod<void>('unfreezeWidget');
    } on MissingPluginException {
      // Older native host or unit test environment without widget channel.
    }
  }

  /// Immediately syncs the user's selected recording source (`'mic'` or `'ble'`) to native storage
  /// so widget start/stop buttons never act on a stale native source before BLE/mic starts.
  static Future<void> setSource(String source, {bool restore = false}) async {
    try {
      await _ch.invokeMethod<void>('source', {'source': source, if (restore) 'restore': true});
    } on MissingPluginException {
      // Older native host or unit test environment without explicit source sync.
    }
  }

  /// Fetch any native silent-push tokens generated before Flutter attached.
  static Future<List<Map<Object?, Object?>>> pushTokens() async {
    try {
      final raw = await _ch.invokeListMethod<dynamic>('pushTokens');
      if (raw == null) return const [];
      return raw.whereType<Map<Object?, Object?>>().toList(growable: false);
    } on MissingPluginException {
      return const [];
    }
  }

  static void Function(String link)? _onDeepLink;

  /// Listen for native-to-Flutter calls on `live_record/recorder` (`deepLink` and `pushToken`).
  static void listenLinks(void Function(String link) onLink) {
    _onDeepLink = onLink;
    _ch.setMethodCallHandler(_handleNativeCall);
  }

  static Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method == 'deepLink') {
      final raw = call.arguments is String ? call.arguments as String : null;
      String? pending;
      try {
        pending = await takeLink();
      } on Object {
        pending = null;
      }
      final link = pending != null && pending.isNotEmpty ? pending : raw;
      if (link != null && link.isNotEmpty) _onDeepLink?.call(link);
      return null;
    }
    if (call.method == 'pushToken' && call.arguments is Map) {
      await LiveSummaryPushBridge.instance.onNativeTokenEvent(
        (call.arguments as Map).cast<Object?, Object?>(),
      );
      return null;
    }
    if (call.method == 'pushTokenRevoked' && call.arguments is Map) {
      await LiveSummaryPushBridge.instance.onNativeTokenRevoked(
        (call.arguments as Map).cast<Object?, Object?>(),
      );
      return null;
    }
    return null;
  }
  /// A link that arrived before Flutter was listening (cold start); null when there is none.
  static Future<String?> takeLink() async => _ch.invokeMethod<String>('takeLink');
  /// A bean's Wi-Fi fast transfer: on still (wifi), and its syncDone / syncTotal KB, without status()'s queue listing.
  static Future<Map> progress({String? device}) async =>
      (await _ch.invokeMethod('progress', device == null ? null : {'device': device})) as Map;
  static Future<String?> beanWifi({String? device}) =>
      _ch.invokeMethod<String>('beanWifi', device == null ? null : {'device': device});  // the bean's Wi-Fi fast transfer, once (#431): recording, vpn, busy, or ok; Android also permission (asked now: tap again once allowed)
  /// Session-bound operation. Only native inspection results and validated action
  /// arguments go here, never a web request or an opaque control frame.
  static Future<Map> boardAction(String device, String action, [Map fields = const {}]) async {
    final result = await _ch.invokeMapMethod('boardAction', {...fields, 'device': device, 'action': action});
    if (result == null) throw PlatformException(code: 'io_error');
    if (result['error'] case String error) throw PlatformException(code: error);
    return result;
  }
  static Future<void> retryUpload() => _ch.invokeMethod('retryUpload');
  static Future<void> listen(bool on, {String? device}) =>
      _ch.invokeMethod('listen', {'on': on, 'device': ?device});  // the recorder's sound played on this phone
  /// A web page's <input type=file> (导入录音) on Android: the system's file picker; the chosen files' content:// URIs.
  /// Always answers: on a throw the WebView never releases the input, which stays dead until the page reloads.
  static Future<List<String>> pickFiles(bool multiple, List<String> types) async {
    try {
      return await _ch.invokeListMethod<String>('pickFiles', {'multiple': multiple, 'types': types}) ?? const [];
    } catch (_) {
      return const [];
    }
  }
  /// The debug interface's native side (debug_server.dart, SU-710): on, log, events, state, ask, stopWifi, flags.
  static Future<Object?> debug(String action, [Map<String, Object?> a = const {}]) =>
      _ch.invokeMethod('debug', {'action': action, ...a});
  static bool hold = false;  // the link is taken down on purpose (unbind, firmware update): do not bring it back meanwhile
  static final _errors = <String>{};

  /// An error nothing caught, into the device log (native DeviceLog, kind app_error): each kind and place once a run.
  static void error(Object e, StackTrace? s) {
    final (type, frames) = errorSummary(e, s);
    if (!_errors.add('$type ${frames.firstOrNull}')) return;
    _ch.invokeMethod('error', {'type': type, 'stack': frames.join(' < ')}).catchError((_) => null);
  }

  /// Takes only [device]'s BLE link down (leaving phone mic and other devices running), runs [f], and releases hold.
  static Future<void> withoutDeviceLink(String? device, Future<void> Function() f) async {
    if (device == null || device.isEmpty) return withoutLink(f);
    hold = true;
    try {
      await stopDevice(device);
      for (var i = 0; i < 20; i++) {
        final st = await status();
        final devs = st['devices'];
        if (devs is List) {
          final entry = devs.whereType<Map>().where((d) => d['name'] == device).firstOrNull;
          if (entry == null || entry['running'] != true) break;
        } else if (st['running'] != true) {
          break;
        }
        await Future.delayed(const Duration(milliseconds: 250));
      }
      await f();
    } finally {
      hold = false;
    }
  }

  /// Takes the BLE link down, runs `f`, and lets it come back (the home page's ticker restarts it).
  static Future<void> withoutLink(Future<void> Function() f) async {
    hold = true;
    try {
      await stop();
      while ((await status())['running'] == true) {
        await Future.delayed(const Duration(milliseconds: 300));
      }
      await f();
    } finally {
      hold = false;
    }
  }
}

/// An error as its type and first frames (function, file:line); no message: it may carry data.
(String, List<String>) errorSummary(Object e, StackTrace? s, {int n = 5}) => (
      '${e.runtimeType}',
      (s?.toString() ?? '').split('\n').map((l) => l.replaceFirst(RegExp(r'^#\d+\s+'), '').trim())
          .where((l) => l.isNotEmpty && l != '<asynchronous suspension>').take(n).toList(),
    );
