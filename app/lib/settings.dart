// Persisted client configuration and server-managed recording slice lengths.
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'recorder.dart';

/// An app-store build (`--dart-define=LR_STORE=true`, read by build.gradle.kts too): its store updates it (no
/// /app.apk offer), and pieces left over go up from 上传's button, not by themselves.
const store = bool.fromEnvironment('LR_STORE');

/// The Android package name (`--dart-define=LR_APPLICATION_ID=com.example.app`, build.gradle.kts): the recordings'
/// folder under Android/data is named after it.
const _applicationId = String.fromEnvironment('LR_APPLICATION_ID');
const applicationId = _applicationId == '' ? 'com.suyiiyii.live_record' : _applicationId;

/// Where the web pages' 问 AI answers can be reported (`--dart-define=LR_REPORT_EMAIL=abuse@example.com`): the pages
/// show 举报 only when it is set (they read it from the user agent, home.dart).
const reportEmail = String.fromEnvironment('LR_REPORT_EMAIL');

// piece seconds per app state; the server's /api/client-config overrides these (kept from its last answer)
const defaultSlices = {'foreground': 1, 'background': 20, 'screenOff': 60};

class Settings {
  String server = '', token = '';  // your server: typed in 设置 or scanned from the web page's 连接手机 QR
  String device = 'phone';  // the phone's own name from the system settings, not set here (BLE audio goes up as the board's name)
  String source = 'mic';  // 'mic' or 'ble' (the BLE recorder)
  bool archive = true;
  bool glance = false;  // 锁屏显示对话内容 (SU-776): the conversation on the lock screen too; off, only the recording's state
  static Future<Settings> load() async {
    final p = await SharedPreferences.getInstance(), s = Settings();
    s.server = p.getString('server') ?? s.server;
    s.token = p.getString('token') ?? '';
    s.device = (await Recorder.deviceName()).replaceAll(RegExp(r'[^\p{L}\p{N}._-]+', unicode: true), '_');
    s.archive = p.getBool('archive') ?? true;
    s.glance = p.getBool('glance') ?? false;
    s.source = p.getString('source') ?? 'mic';
    return s;
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('server', server);
    await p.setString('token', token);
    await p.setBool('archive', archive);
    await p.setBool('glance', glance);
    await Recorder.glance(glance);  // the native side shows it and asks the server for the topic
    await p.setString('source', source);
  }
}

/// Piece lengths from the server, so they change without a new build; the last answer is kept for offline starts.
class Slices {
  static Future<Map<String, int>> cached() async {
    final p = await SharedPreferences.getInstance();
    return {for (final k in defaultSlices.keys) k: p.getInt('slice_$k') ?? defaultSlices[k]!};
  }

  /// The server's lengths, stored; null when it cannot be asked (offline, an older server).
  /// Also caches the tenant's optional `client_perf` flag when present.
  static Future<Map<String, int>?> fetch(Settings s, {void Function(bool enabled)? onClientPerf}) async {
    if (s.token.isEmpty) return null;
    try {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      final req = await c.getUrl(Uri.parse('${s.server}/api/client-config'));
      req.headers.set('Authorization', 'Bearer ${s.token}');
      final res = await req.close().timeout(const Duration(seconds: 15));
      final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      c.close();
      final p = await SharedPreferences.getInstance();
      if (body['client_perf'] is bool) {
        final on = body['client_perf'] as bool;
        await p.setBool('client_perf', on);
        onClientPerf?.call(on);
      }
      final got = (body['slice'] as Map).cast<String, dynamic>();
      final out = {for (final k in defaultSlices.keys) k: (got[k] as num?)?.toInt() ?? defaultSlices[k]!};
      if (out.values.any((v) => v < 1)) return null;
      for (final e in out.entries) {
        await p.setInt('slice_${e.key}', e.value);
      }
      return out;
    } catch (_) {
      return null;
    }
  }
}

/// Local user-defined aliases for hardware recorders, keyed by permanent BLE full name (e.g. `LR-R2C-8C83`).
/// Display-only: server uploads and local mirror folders continue using the hardware name.
class RecorderAliases {
  static const _key = 'recorder_aliases';

  static Future<Map<String, String>> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_key);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.key is String && e.value is String && (e.value as String).trim().isNotEmpty)
            e.key as String: (e.value as String).trim(),
      };
    } catch (_) {
      return {};
    }
  }

  static Future<Map<String, String>> set(String name, String alias) async {
    final map = await load();
    final trimmed = alias.trim();
    if (trimmed.isEmpty) {
      map.remove(name);
    } else {
      map[name] = trimmed;
    }
    final p = await SharedPreferences.getInstance();
    await p.setString(_key, jsonEncode(map));
    return map;
  }

  static String display(Map<String, String> aliases, String name) {
    final a = aliases[name]?.trim();
    return (a != null && a.isNotEmpty) ? a : name;
  }
}

/// The server stops waiting for the older audio on a recorder's card (its hold) once this phone no longer has
/// the recorder: unbound, or another bound in its place. The backlog will not come from here; without this the server
/// waited 12 h after the phone last said the hold (10-07: LR-P3-116C, 17:47 to 05:47). Best effort.
Future<void> releaseHold(String name) async {
  try {
    final s = await Settings.load();
    if (s.token.isEmpty) return;
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    final dev = Uri.encodeQueryComponent(name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_'));  // as its audio goes up
    final req = await c.postUrl(Uri.parse('${s.server}/api/hold/release?device=$dev'));
    req.headers.set('Authorization', 'Bearer ${s.token}');
    await (await req.close().timeout(const Duration(seconds: 15))).drain<void>();
    c.close();
  } catch (_) {}
}
