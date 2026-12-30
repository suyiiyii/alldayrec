// Persisted client configuration and server-managed recording slice lengths.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import 'recorder.dart';

/// Standard FIPS 180-4 SHA-256 returning the first 16 lowercase hex chars (64-bit irreversible tag).
/// Used only to bind self-hosted `glance` consent to a `(server, credential)` pair without ever
/// persisting plaintext tokens in `glance_owner`.
String _shortSha256Hex(String input) {
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  final src = utf8.encode(input);
  final bitLen = src.length * 8;
  final padLen = ((src.length + 9 + 63) ~/ 64) * 64;
  final buf = Uint8List(padLen)..setRange(0, src.length, src);
  buf[src.length] = 0x80;
  final bd = ByteData.sublistView(buf);
  bd.setUint32(padLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.big);
  bd.setUint32(padLen - 4, bitLen & 0xffffffff, Endian.big);

  var h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
  var h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
  int rrot(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;
  final w = Uint32List(64);
  for (var offset = 0; offset < padLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = bd.getUint32(offset + i * 4, Endian.big);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rrot(w[i - 15], 7) ^ rrot(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rrot(w[i - 2], 17) ^ rrot(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = rrot(e, 6) ^ rrot(e, 11) ^ rrot(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final t1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rrot(a, 2) ^ rrot(a, 13) ^ rrot(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & 0xffffffff;
      h = g; g = f; f = e; e = (d + t1) & 0xffffffff;
      d = c; c = b; b = a; a = (t1 + t2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff; h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff; h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff; h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff; h7 = (h7 + h) & 0xffffffff;
  }
  final hex = h0.toRadixString(16).padLeft(8, '0') + h1.toRadixString(16).padLeft(8, '0');
  return hex;
}

/// An app-store build (`--dart-define=LR_STORE=true`, read by build.gradle.kts too): its store updates it (no
/// /app.apk offer), and pieces left over go up from 上传's button, not by themselves.
const store = bool.fromEnvironment('LR_STORE');

/// This build's App Store page (`--dart-define=LR_IOS_STORE_URL=https://apps.apple.com/app/id...`): 检查更新 links to it
/// only when it is set.
const iosStoreUrl = String.fromEnvironment('LR_IOS_STORE_URL');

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
  /// Dedicated background upload credential when supplied by a managed auth adapter.
  /// Stored only in secure storage (never in plain SharedPreferences); empty in self-hosted mode.
  String uploadToken = '';
  /// Persisted auth mode selection (`'selfHosted'` or `'managed'`); null for legacy installs.
  String? authMode;
  String device = 'phone';  // the phone's own name from the system settings, not set here (BLE audio goes up as the board's name)
  String source = 'mic';  // 'mic' or 'ble' (the BLE recorder)
  bool archive = true;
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
    s.device = (await Recorder.deviceName()).replaceAll(RegExp(r'[^\p{L}\p{N}._-]+', unicode: true), '_');
    s.archive = p.getBool('archive') ?? true;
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
    if (authMode != null) {
      if (!await p.setString('auth_mode', authMode!)) throw StateError('Could not save the mode');
    }
    await p.setBool('archive', archive);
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

  /// One switch (archive, glance) by itself.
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
    bool Function()? stillCurrent,
  }) async {
    final server = s.server, bearer = s.effectiveUploadToken;
    bool current() => (stillCurrent?.call() ?? true) && s.server == server && s.effectiveUploadToken == bearer;
    if (!s.hasUploadCredentials || !current()) return null;
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await c.getUrl(Uri.parse('$server/api/client-config'));
      if (!current()) return null;
      req.headers.set('Authorization', 'Bearer $bearer');
      final res = await req.close().timeout(const Duration(seconds: 15));
      if (!current() || res.statusCode != HttpStatus.ok) return null;
      final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      if (!current()) return null;
      final p = await SharedPreferences.getInstance();
      if (!current()) return null;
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
    } catch (_) {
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
