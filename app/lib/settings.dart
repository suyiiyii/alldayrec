// Persisted client configuration and server-managed recording slice lengths.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'client_extensions.dart' show strictOrigin;
import 'pairing.dart';
import 'recorder.dart';

String _shortSha256Hex(String input) => sha256.convert(utf8.encode(input)).toString().substring(0, 16);

/// An app-store build (`--dart-define=LR_STORE=true`, read by build.gradle.kts too): its store updates it (no
/// /app.apk offer), and pieces left over go up from 上传's button, not by themselves.
const store = bool.fromEnvironment('LR_STORE');

/// This build's App Store page (`--dart-define=LR_IOS_STORE_URL=https://apps.apple.com/app/id...`): 检查更新 links to it
/// only when it is set.
const iosStoreUrl = String.fromEnvironment('LR_IOS_STORE_URL');

/// The Android package name (`--dart-define=LR_APPLICATION_ID=com.example.app`, build.gradle.kts): the recordings'
/// folder under Android/data is named after it.
const _applicationId = String.fromEnvironment('LR_APPLICATION_ID');
const applicationId = _applicationId == '' ? 'com.suyiiyii.alldayrec' : _applicationId;

/// Where the web pages' 问 AI answers can be reported (`--dart-define=LR_REPORT_EMAIL=abuse@example.com`): the pages
/// show 举报 only when it is set (they read it from the user agent, home.dart).
const reportEmail = String.fromEnvironment('LR_REPORT_EMAIL');

// piece seconds per app state; the server's /api/client-config overrides these (kept from its last answer)
const defaultSlices = {'foreground': 1, 'background': 20, 'screenOff': 60};

class Settings {
  String server = '', token = '';  // your server: typed in 设置 or scanned from the web page's 连接手机 QR
  String? serverId;
  /// Dedicated background upload credential when supplied by a managed auth adapter.
  /// Stored only in secure storage (never in plain SharedPreferences); empty in self-hosted mode.
  String uploadToken = '';
  /// Persisted auth mode selection (`'selfHosted'` or `'managed'`); null for legacy installs.
  String? authMode;
  String device = 'phone';  // the phone's own name from the system settings, not set here (BLE audio goes up as the board's name)
  String source = 'mic';  // 'mic' or 'ble' (the BLE recorder)
  bool glance = false;  // 锁屏显示对话内容: on-demand silent finalized summary; always scoped to glanceOwner
  String? glanceOwner;

  /// Only self-hosted servers use their interactive token for background uploads.
  String get effectiveUploadToken => authMode == 'managed' || uploadToken.trim().isNotEmpty ? uploadToken.trim() : token.trim();

  bool get hasUploadCredentials => validServer(server) && effectiveUploadToken.isNotEmpty;

  /// Stable owner key scoping persisted `glance` consent to a single server/account.
  /// Self-hosted accounts bind `(server, irreversible hash of token)` so switching accounts on the
  /// same host never inherits prior consent and never stores plaintext tokens.
  /// Returns null when the account owner is unknown (fail-closed to `glance = false`).
  static String? glanceOwnerKey({required String server, String? accountId, String? token, String? authMode}) {
    final normServer = server.trim().replaceFirst(RegExp(r'/+$'), '');
    if (normServer.isEmpty) return null;
    final id = accountId?.trim() ?? '';
    if (id.isNotEmpty) return 'managed|$normServer|$id';
    if (authMode == 'managed') return null;
    final cred = token?.trim() ?? '';
    if (cred.isEmpty) return null;
    return 'self|$normServer|${_shortSha256Hex('$normServer\u0000$cred')}';
  }

  static String importScope(String owner) => _shortSha256Hex(owner);
  static String ownerTag(String owner) => _shortSha256Hex(owner);

  /// Resolves persisted `glance` strictly for [ownerKey]; unknown or mismatched owners default to `false`.
  static Future<bool> resolveGlanceForOwner(String? ownerKey) async {
    if (ownerKey == null || ownerKey.isEmpty) return false;
    final p = await SharedPreferences.getInstance();
    if (p.getString('glance_owner') != ownerKey) return false;
    return p.getBool('glance') ?? false;
  }

  static Future<Settings> load() async {
    final p = await SharedPreferences.getInstance(), s = Settings();
    s.server = p.getString('server') ?? s.server;
    s.authMode = p.getString('auth_mode');
    s.token = s.authMode == 'managed' ? '' : p.getString('token') ?? '';
    final id = p.getString('server_id');
    if (s.authMode != 'managed' && s.token.isNotEmpty && validServerId(id)) s.serverId = id;
    s.device = (await Recorder.deviceName()).replaceAll(RegExp(r'[^\p{L}\p{N}._-]+', unicode: true), '_');
    s.glanceOwner = p.getString('glance_owner');
    final inferredOwner = glanceOwnerKey(server: s.server, token: s.token, authMode: s.authMode);
    s.glance = inferredOwner != null && s.glanceOwner == inferredOwner ? (p.getBool('glance') ?? false) : false;
    s.source = p.getString('source') ?? 'mic';
    return s;
  }

  Future<void> save({bool persistToken = true, String? glanceOwner}) async {
    final p = await SharedPreferences.getInstance();
    if (glanceOwner != null) this.glanceOwner = glanceOwner;
    final prevServer = p.getString('server') ?? '';
    final prevToken = p.getString('token') ?? '';
    final prevOwner = p.getString('glance_owner') ?? '';
    final owner = this.glanceOwner?.trim() ?? '';
    final credsChanged = prevServer != server ||
        (persistToken && authMode != 'managed' && prevToken != token) ||
        prevOwner != owner;
    // Fail-closed crash window guard: before mutating credentials, persist glance=false and clear
    // the previous glance_owner, verifying disk writes succeed so a mid-save crash never inherits
    // the former account's lock-screen consent.
    if (credsChanged || owner.isEmpty || !glance) {
      if (!await p.setBool('glance', false)) {
        throw StateError('Could not reset lock-screen summary consent before credential update');
      }
      if (p.containsKey('glance_owner') && !await p.remove('glance_owner')) {
        throw StateError('Could not clear previous lock-screen summary owner');
      }
    }
    if (!persistToken || authMode == 'managed' || token.isEmpty) serverId = null;
    if ((prevServer != server || prevToken != token || serverId == null) &&
        p.containsKey('server_id') && !await p.remove('server_id')) {
      throw StateError('Could not clear previous server identity');
    }
    // Never pair the former server's secret with another host after a partial save.
    if (prevServer != server && p.containsKey('token')) {
      if (!await p.remove('token')) throw StateError('Could not clear previous credentials');
    }
    if (!await p.setString('server', server)) throw StateError('Could not save server');
    if (persistToken && authMode != 'managed') {
      if (!await p.setString('token', token)) throw StateError('Could not save credentials');
    } else if (!await p.remove('token')) {
      throw StateError('Could not clear credentials');
    }
    if (validServerId(serverId) && !await p.setString('server_id', serverId!)) {
      throw StateError('Could not save server identity');
    }
    if (authMode != null) {
      if (!await p.setString('auth_mode', authMode!)) throw StateError('Could not save the mode');
    }
    if (owner.isEmpty) {
      glance = false;
      if (!await p.setBool('glance', false)) throw StateError('Could not save lock-screen summary consent');
      if (p.containsKey('glance_owner')) await p.remove('glance_owner');
    } else {
      if (!await p.setBool('glance', glance)) throw StateError('Could not save lock-screen summary consent');
      if (!await p.setString('glance_owner', owner)) throw StateError('Could not save lock-screen summary owner');
    }
    await p.setString('source', source);
  }

  /// One switch by itself.
  static Future<void> keep(String key, bool on) async {
    if (!await (await SharedPreferences.getInstance()).setBool(key, on)) throw StateError('Could not save $key');
  }

  /// Persists the lock-screen summary switch bound to [ownerKey]; unknown owners fail closed to `false`
  /// and reject attempts to enable `glance=true` so UI, storage, native, and push bridge stay consistent.
  static Future<void> keepGlance(bool on, {String? ownerKey}) async {
    final p = await SharedPreferences.getInstance();
    final owner = ownerKey?.trim() ?? '';
    if (owner.isEmpty) {
      if (!await p.setBool('glance', false)) throw StateError('Could not save glance');
      if (p.containsKey('glance_owner') && !await p.remove('glance_owner')) {
        throw StateError('Could not clear glance_owner');
      }
      if (on) throw StateError('Cannot enable glance without an account owner');
      return;
    }
    if (!await p.setBool('glance', on)) throw StateError('Could not save glance');
    if (!await p.setString('glance_owner', owner)) throw StateError('Could not save glance_owner');
  }
}

/// Piece lengths from the server, so they change without a new build; the last answer is kept for offline starts.
class Slices {
  static Future<Map<String, int>> cached() async {
    final p = await SharedPreferences.getInstance();
    return {for (final k in defaultSlices.keys) k: p.getInt('slice_$k') ?? defaultSlices[k]!};
  }

  /// The server's lengths, stored; null when it cannot be asked (offline, an older server).
  /// Also caches the tenant's optional `client_perf` flag when present, and tells the views of /me the server's pages
  /// know (none from an older server).
  static Future<Map<String, int>?> fetch(Settings s, {
    void Function(bool enabled)? onClientPerf,
    void Function(Set<String> views)? onWebViews,
    void Function()? onUnreachable,
    void Function(Map body)? onExtensions,
    bool Function()? stillCurrent,
  }) async {
    final server = s.server, bearer = s.effectiveUploadToken;
    bool current() => (stillCurrent?.call() ?? true) && s.server == server && s.effectiveUploadToken == bearer;
    if (!s.hasUploadCredentials || !current()) return null;
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await c.getUrl(Uri.parse('$server/api/client-config'));
      if (!current()) return null;
      req.followRedirects = false;
      req.headers.set('Authorization', 'Bearer $bearer');
      var res = await req.close().timeout(const Duration(seconds: 15));
      if (res.isRedirect) {
        final location = res.headers.value(HttpHeaders.locationHeader);
        if (location == null || !current()) return null;
        final target = req.uri.resolve(location);
        if (req.uri.scheme != 'http' || target.scheme != 'https' || !strictOrigin(target.toString(), server)) return null;
        await res.drain<void>().timeout(const Duration(seconds: 15));
        final secure = await c.getUrl(target);
        if (!current()) return null;
        secure.followRedirects = false;
        secure.headers.set('Authorization', 'Bearer $bearer');
        res = await secure.close().timeout(const Duration(seconds: 15));
      }
      if (!current() || res.statusCode != HttpStatus.ok) return null;
      final body = jsonDecode(await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 15))) as Map;
      if (!current()) return null;
      final p = await SharedPreferences.getInstance();
      if (!current()) return null;
      final id = body['server_id'];
      if (s.authMode != 'managed' && s.serverId == null && validServerId(id)) {
        s.serverId = id as String;
        await p.setString('server_id', id);
        if (!current()) return null;
      }
      onExtensions?.call(body);
      final views = body['web_views'];
      onWebViews?.call({if (views is List) ...views.whereType<String>()});
      if (body['client_perf'] is bool) {
        final on = body['client_perf'] as bool;
        await p.setBool('client_perf', on);
        if (!current()) return null;
        onClientPerf?.call(on);
      }
      final got = (body['slice'] as Map).cast<String, dynamic>();
      final out = {for (final k in defaultSlices.keys) k: (got[k] as num?)?.toInt() ?? defaultSlices[k]!};
      if (out.values.any((v) => v < 1)) return null;
      for (final e in out.entries) {
        if (!current()) return null;
        await p.setInt('slice_${e.key}', e.value);
      }
      return current() ? out : null;
    } catch (error) {
      if (current() && (error is SocketException || error is TimeoutException)) onUnreachable?.call();
      return null;
    } finally {
      c.close(force: true);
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
Future<void> releaseHold(String name, {Settings? settings}) async {
  try {
    final s = settings ?? await Settings.load();
    final bearer = s.effectiveUploadToken;
    if (s.server.trim().isEmpty || bearer.isEmpty) return;
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    final dev = Uri.encodeQueryComponent(name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_'));  // as its audio goes up
    final req = await c.postUrl(Uri.parse('${s.server}/api/hold/release?device=$dev'));
    req.headers.set('Authorization', 'Bearer $bearer');
    await (await req.close().timeout(const Duration(seconds: 15))).drain<void>();
    c.close();
  } catch (_) {}
}
