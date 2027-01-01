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

/// An F-Droid build (`--dart-define=LR_FDROID=true`, read by build.gradle.kts too): F-Droid updates it. Everything else
/// (uploads by itself, the battery exemption) is as in the GitHub APK, unlike [store].
const fdroid = bool.fromEnvironment('LR_FDROID');

/// Whether this build offers and installs the server's /app.apk: the GitHub APK only.
const selfUpdate = !store && !fdroid;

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
  /// Stable self-hosted upload queue owner returned by `/api/client-config` (NEVER reused as managed `accountId`).
  String? queueOwner;
  /// Stable self-hosted server installation ID returned by `/api/client-config` / LAN pairing.
  String? instanceId;
  /// Pinned Ed25519 verification public key for trusted LAN address changes.
  String? serverVerifyPub;
  /// Dedicated background upload credential when supplied by a managed auth adapter.
  /// Stored only in secure storage (never in plain SharedPreferences); empty in self-hosted mode.
  String uploadToken = '';
  /// Persisted auth mode selection (`'selfHosted'` or `'managed'`); null for legacy installs.
  String? authMode;
  String device = 'phone';  // the phone's own name from the system settings, not set here (BLE audio goes up as the board's name)
  String source = 'mic';  // 'mic' or 'ble' (the BLE recorder)
  bool glance = false;  // Notifications and lock-screen live summaries: enabled by default while signed in
  String? glanceOwner;

  /// Only self-hosted servers use their interactive token for background uploads.
  String get effectiveUploadToken => authMode == 'managed' || uploadToken.trim().isNotEmpty ? uploadToken.trim() : token.trim();

  bool get hasUploadCredentials => validServer(server) && effectiveUploadToken.isNotEmpty;

  /// Stable owner key scoping active notification/lock-screen summary ownership to a single server/account.
  /// Self-hosted accounts bind `(server, irreversible hash of token)` so switching accounts on the
  /// same host immediately clears the prior account's content and never stores plaintext tokens.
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

  /// Live conversation summaries are enabled by default for every identified signed-in account,
  /// including upgrades from earlier versions where the old toggle was off; unknown owners fail closed.
  static Future<bool> resolveGlanceForOwner(String? ownerKey) async =>
      ownerKey != null && ownerKey.trim().isNotEmpty;

  static Future<Settings> load() async {
    final p = await SharedPreferences.getInstance(), s = Settings();
    s.server = p.getString('server') ?? s.server;
    s.authMode = p.getString('auth_mode');
    s.token = s.authMode == 'managed' ? '' : p.getString('token') ?? '';
    final id = p.getString('server_id');
    if (s.authMode != 'managed' && s.token.isNotEmpty && validServerId(id)) s.serverId = id;
    if (s.authMode != 'managed' && s.token.isNotEmpty) {
      final qo = p.getString('queue_owner');
      if (validIdentityId(qo)) s.queueOwner = qo;
      final inst = p.getString('instance_id');
      if (validIdentityId(inst)) s.instanceId = inst;
      final pub = p.getString('server_verify_pub');
      if (validVerifyPub(pub)) s.serverVerifyPub = pub;
    }
    s.device = (await Recorder.deviceName()).replaceAll(RegExp(r'[^\p{L}\p{N}._-]+', unicode: true), '_');
    final inferredOwner = glanceOwnerKey(server: s.server, token: s.token, authMode: s.authMode);
    s.glanceOwner = inferredOwner ?? p.getString('glance_owner');
    s.glance = inferredOwner != null;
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
    // Fail-closed crash window guard: before mutating credentials, reset glance and clear
    // the previous glance_owner, verifying disk writes succeed so a mid-save crash never inherits
    // the former account's state.
    if (credsChanged || owner.isEmpty || !glance) {
      if (!await p.setBool('glance', false)) {
        throw StateError('Could not reset lock-screen summary state before credential update');
      }
      if (p.containsKey('glance_owner') && !await p.remove('glance_owner')) {
        throw StateError('Could not clear previous lock-screen summary owner');
      }
    }
    if (!persistToken || authMode == 'managed' || token.isEmpty) {
      serverId = null;
      queueOwner = null;
      instanceId = null;
      serverVerifyPub = null;
    }
    final serverChanged = prevServer != server;
    if ((serverChanged || serverId == null) &&
        p.containsKey('server_id') && !await p.remove('server_id')) {
      throw StateError('Could not clear previous server identity');
    }
    for (final (key, value) in [
      ('queue_owner', queueOwner),
      ('instance_id', instanceId),
      ('server_verify_pub', serverVerifyPub),
    ]) {
      if ((serverChanged || value == null) &&
          p.containsKey(key) && !await p.remove(key)) {
        throw StateError('Could not clear previous $key');
      }
    }
    // Never pair the former server's secret with another host after a partial save.
    if (serverChanged && p.containsKey('token')) {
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
    if (validIdentityId(queueOwner) && !await p.setString('queue_owner', queueOwner!)) {
      throw StateError('Could not save queue owner');
    }
    if (validIdentityId(instanceId) && !await p.setString('instance_id', instanceId!)) {
      throw StateError('Could not save instance identity');
    }
    if (validVerifyPub(serverVerifyPub) && !await p.setString('server_verify_pub', serverVerifyPub!)) {
      throw StateError('Could not save server verification key');
    }
    if (authMode != null) {
      if (!await p.setString('auth_mode', authMode!)) throw StateError('Could not save the mode');
    }
    if (owner.isEmpty) {
      glance = false;
      if (!await p.setBool('glance', false)) throw StateError('Could not save lock-screen summary state');
      if (p.containsKey('glance_owner')) await p.remove('glance_owner');
    } else {
      glance = true;
      if (!await p.setBool('glance', true)) throw StateError('Could not save lock-screen summary state');
      if (!await p.setString('glance_owner', owner)) throw StateError('Could not save lock-screen summary owner');
    }
    await p.setString('source', source);
  }

  /// One switch by itself.
  static Future<void> keep(String key, bool on) async {
    if (!await (await SharedPreferences.getInstance()).setBool(key, on)) throw StateError('Could not save $key');
  }
}

/// Non-secret server identity metadata returned by `/api/client-config`.
class ServerIdentityInfo {
  final String? serverId;
  final String? instanceId;
  final String? queueOwner;
  final String? serverVerifyPub;

  const ServerIdentityInfo({
    this.serverId,
    this.instanceId,
    this.queueOwner,
    this.serverVerifyPub,
  });

  static ServerIdentityInfo parse(Map body) {
    final srv = validServerId(body['server_id']) ? body['server_id'] as String : null;
    final inst = validIdentityId(body['instance_id']) ? body['instance_id'] as String : null;
    final rawOwner = body['queue_owner'] ?? body['account_uid'];
    final qo = validIdentityId(rawOwner) ? rawOwner as String : null;
    final pub = validVerifyPub(body['server_verify_pub']) ? body['server_verify_pub'] as String : null;
    return ServerIdentityInfo(serverId: srv, instanceId: inst, queueOwner: qo, serverVerifyPub: pub);
  }
}

enum ServerProbeStatus { ok, legacyNotFound, unauthorized, forbidden, serverError, unreachable }

class ServerProbeResult {
  final ServerProbeStatus status;
  final ServerIdentityInfo? identity;
  const ServerProbeResult(this.status, [this.identity]);
}

enum PendingSwitchOutcome { restoredPrevious, restoredTarget, missingToken, mismatched, unchanged }

/// Durable journal for an in-flight self-hosted credential switch (stores only SHA-256 digests, never plaintext tokens).
/// Allows deterministic cold-start recovery to either the complete previous state or the complete target state.
class PendingCredentialSwitch {
  static const _key = 'pending_credential_switch';
  final String prevServer;
  final String prevTokenHash;
  final String? prevQueueOwner;
  final String? prevInstanceId;
  final String? prevServerId;
  final String? prevServerVerifyPub;
  final String targetServer;
  final String targetTokenHash;
  final String? queueOwner;
  final String? instanceId;
  final String? serverId;
  final String? serverVerifyPub;
  final int startedAtMs;

  const PendingCredentialSwitch({
    this.prevServer = '',
    this.prevTokenHash = '',
    this.prevQueueOwner,
    this.prevInstanceId,
    this.prevServerId,
    this.prevServerVerifyPub,
    required this.targetServer,
    this.targetTokenHash = '',
    this.queueOwner,
    this.instanceId,
    this.serverId,
    this.serverVerifyPub,
    required this.startedAtMs,
  });

  static String tokenDigest(String token) =>
      token.trim().isEmpty ? '' : sha256.convert(utf8.encode(token.trim())).toString();

  static Future<void> write(PendingCredentialSwitch record) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_key, jsonEncode({
      'prevServer': record.prevServer,
      if (record.prevTokenHash.isNotEmpty) 'prevTokenHash': record.prevTokenHash,
      if (record.prevQueueOwner != null) 'prevQueueOwner': record.prevQueueOwner,
      if (record.prevInstanceId != null) 'prevInstanceId': record.prevInstanceId,
      if (record.prevServerId != null) 'prevServerId': record.prevServerId,
      if (record.prevServerVerifyPub != null) 'prevServerVerifyPub': record.prevServerVerifyPub,
      'server': record.targetServer,
      if (record.targetTokenHash.isNotEmpty) 'targetTokenHash': record.targetTokenHash,
      if (record.queueOwner != null) 'queueOwner': record.queueOwner,
      if (record.instanceId != null) 'instanceId': record.instanceId,
      if (record.serverId != null) 'serverId': record.serverId,
      if (record.serverVerifyPub != null) 'serverVerifyPub': record.serverVerifyPub,
      'startedAtMs': record.startedAtMs,
    }));
  }

  static Future<PendingCredentialSwitch?> read() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw);
      if (map is! Map || map['server'] is! String) return null;
      return PendingCredentialSwitch(
        prevServer: map['prevServer'] as String? ?? '',
        prevTokenHash: map['prevTokenHash'] as String? ?? '',
        prevQueueOwner: map['prevQueueOwner'] as String?,
        prevInstanceId: map['prevInstanceId'] as String?,
        prevServerId: map['prevServerId'] as String?,
        prevServerVerifyPub: map['prevServerVerifyPub'] as String?,
        targetServer: map['server'] as String,
        targetTokenHash: map['targetTokenHash'] as String? ?? '',
        queueOwner: map['queueOwner'] as String?,
        instanceId: map['instanceId'] as String?,
        serverId: map['serverId'] as String?,
        serverVerifyPub: map['serverVerifyPub'] as String?,
        startedAtMs: (map['startedAtMs'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> clear() async {
    final p = await SharedPreferences.getInstance();
    if (p.containsKey(_key)) await p.remove(_key);
  }

  static Future<void> _persistIdentity(
    SharedPreferences p, {
    required String server,
    required String? serverId,
    required String? instanceId,
    required String? queueOwner,
    required String? serverVerifyPub,
  }) async {
    if (server.isNotEmpty) await p.setString('server', server);
    await p.setString('auth_mode', 'selfHosted');
    if (validServerId(serverId)) {
      await p.setString('server_id', serverId!);
    } else if (p.containsKey('server_id')) {
      await p.remove('server_id');
    }
    if (validIdentityId(instanceId)) {
      await p.setString('instance_id', instanceId!);
    } else if (p.containsKey('instance_id')) {
      await p.remove('instance_id');
    }
    if (validIdentityId(queueOwner)) {
      await p.setString('queue_owner', queueOwner!);
    } else if (p.containsKey('queue_owner')) {
      await p.remove('queue_owner');
    }
    if (validVerifyPub(serverVerifyPub)) {
      await p.setString('server_verify_pub', serverVerifyPub!);
    } else if (p.containsKey('server_verify_pub')) {
      await p.remove('server_verify_pub');
    }
  }

  /// Reconciles an interrupted multi-step credential save to either the complete target state or the complete
  /// previous state before native queue binding runs.
  Future<PendingSwitchOutcome> reconcile(Settings s, SharedPreferences p) async {
    final curToken = s.token.trim();
    final curHash = tokenDigest(curToken);
    if (curToken.isEmpty) {
      // Interrupted after clearing the previous token during a server change: restore previous server metadata
      // without fabricating a token so native queues stay preserved and the UI asks to sign in again.
      if (prevServer.isNotEmpty) {
        s.server = prevServer;
        s.serverId = prevServerId;
        s.instanceId = prevInstanceId;
        s.queueOwner = prevQueueOwner;
        s.serverVerifyPub = prevServerVerifyPub;
        s.authMode = 'selfHosted';
        await _persistIdentity(
          p,
          server: prevServer,
          serverId: prevServerId,
          instanceId: prevInstanceId,
          queueOwner: prevQueueOwner,
          serverVerifyPub: prevServerVerifyPub,
        );
      }
      return PendingSwitchOutcome.missingToken;
    }
    final hasHashes = targetTokenHash.isNotEmpty || prevTokenHash.isNotEmpty;
    final matchesTarget = hasHashes
        ? (targetTokenHash.isNotEmpty && curHash == targetTokenHash)
        : s.server == targetServer;
    if (matchesTarget) {
      s.server = targetServer;
      s.serverId = serverId;
      s.instanceId = instanceId;
      s.queueOwner = queueOwner;
      s.serverVerifyPub = serverVerifyPub;
      s.authMode = 'selfHosted';
      await _persistIdentity(
        p,
        server: targetServer,
        serverId: serverId,
        instanceId: instanceId,
        queueOwner: queueOwner,
        serverVerifyPub: serverVerifyPub,
      );
      return PendingSwitchOutcome.restoredTarget;
    }
    final matchesPrevious = hasHashes
        ? (prevTokenHash.isNotEmpty && curHash == prevTokenHash)
        : (prevServer.isNotEmpty && s.server == prevServer);
    if (matchesPrevious && prevServer.isNotEmpty) {
      s.server = prevServer;
      s.serverId = prevServerId;
      s.instanceId = prevInstanceId;
      s.queueOwner = prevQueueOwner;
      s.serverVerifyPub = prevServerVerifyPub;
      s.authMode = 'selfHosted';
      await _persistIdentity(
        p,
        server: prevServer,
        serverId: prevServerId,
        instanceId: prevInstanceId,
        queueOwner: prevQueueOwner,
        serverVerifyPub: prevServerVerifyPub,
      );
      return PendingSwitchOutcome.restoredPrevious;
    }
    return PendingSwitchOutcome.mismatched;
  }
}

/// Isolated pre-commit credential probe against `GET /api/client-config`.
/// Never mutates Settings, native queues, cookies, or ambient state.
Future<ServerProbeResult> probeServerIdentity(String server, String token) async {
  final normServer = server.trim().replaceFirst(RegExp(r'/+$'), '');
  final bearer = token.trim();
  if (!validServer(normServer) || bearer.isEmpty) {
    return const ServerProbeResult(ServerProbeStatus.unreachable);
  }
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await c.getUrl(Uri.parse('$normServer/api/client-config'));
    req.followRedirects = false;
    req.headers.set('Authorization', 'Bearer $bearer');
    var res = await req.close().timeout(const Duration(seconds: 10));
    if (res.isRedirect) {
      final location = res.headers.value(HttpHeaders.locationHeader);
      if (location == null) return const ServerProbeResult(ServerProbeStatus.unreachable);
      final target = req.uri.resolve(location);
      if (req.uri.scheme != 'http' || target.scheme != 'https' || !strictOrigin(target.toString(), normServer)) {
        return const ServerProbeResult(ServerProbeStatus.unreachable);
      }
      await res.drain<void>().timeout(const Duration(seconds: 10));
      final secure = await c.getUrl(target);
      secure.followRedirects = false;
      secure.headers.set('Authorization', 'Bearer $bearer');
      res = await secure.close().timeout(const Duration(seconds: 10));
    }
    if (res.statusCode == HttpStatus.unauthorized) {
      await res.drain<void>().timeout(const Duration(seconds: 5));
      return const ServerProbeResult(ServerProbeStatus.unauthorized);
    }
    if (res.statusCode == HttpStatus.forbidden) {
      await res.drain<void>().timeout(const Duration(seconds: 5));
      return const ServerProbeResult(ServerProbeStatus.forbidden);
    }
    if (res.statusCode == HttpStatus.notFound) {
      await res.drain<void>().timeout(const Duration(seconds: 5));
      return const ServerProbeResult(ServerProbeStatus.legacyNotFound);
    }
    if (res.statusCode != HttpStatus.ok) {
      await res.drain<void>().timeout(const Duration(seconds: 5));
      return const ServerProbeResult(ServerProbeStatus.serverError);
    }
    final raw = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const ServerProbeResult(ServerProbeStatus.serverError);
      return ServerProbeResult(ServerProbeStatus.ok, ServerIdentityInfo.parse(decoded));
    } on FormatException {
      return const ServerProbeResult(ServerProbeStatus.serverError);
    }
  } catch (_) {
    return const ServerProbeResult(ServerProbeStatus.unreachable);
  } finally {
    c.close(force: true);
  }
}

/// Piece lengths from the server, so they change without a new build; the last answer is kept for offline starts.
class Slices {
  static Future<Map<String, int>> cached() async {
    final p = await SharedPreferences.getInstance();
    return {for (final k in defaultSlices.keys) k: p.getInt('slice_$k') ?? defaultSlices[k]!};
  }

  /// The server's lengths, stored; null when it cannot be asked (offline, an older server).
  /// Also caches the tenant's optional `client_perf` flag when present, tells the views of /me the server's pages
  /// know (none from an older server), and learns stable self-hosted identity (`queue_owner`, `instance_id`,
  /// `server_verify_pub`) with mismatch protection.
  static Future<Map<String, int>?> fetch(Settings s, {
    void Function(bool enabled)? onClientPerf,
    void Function(Set<String> views)? onWebViews,
    void Function()? onUnreachable,
    void Function()? onUnauthorized,
    void Function(ServerIdentityInfo info)? onIdentity,
    void Function()? onIdentityMismatch,
    void Function(Map body)? onExtensions,
    void Function(Map<String, dynamic>? raw, int requestedAtMs)? onCaptureUpload,
    bool Function()? stillCurrent,
  }) async {
    final server = s.server, bearer = s.effectiveUploadToken;
    bool current() => (stillCurrent?.call() ?? true) && s.server == server && s.effectiveUploadToken == bearer;
    if (!s.hasUploadCredentials || !current()) return null;
    // Built-in independent timeouts (never reads server-delivered upload timeout/retry params).
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    final requestedAtMs = DateTime.now().millisecondsSinceEpoch;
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
      if (!current()) return null;
      if (res.statusCode == HttpStatus.unauthorized) {
        await res.drain<void>().timeout(const Duration(seconds: 5));
        if (current()) onUnauthorized?.call();
        return null;
      }
      if (res.statusCode != HttpStatus.ok) return null;
      final body = jsonDecode(await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 15))) as Map;
      if (!current()) return null;
      final p = await SharedPreferences.getInstance();
      if (!current()) return null;
      final info = ServerIdentityInfo.parse(body);
      if (s.authMode != 'managed') {
        final instMismatch = s.instanceId != null && info.instanceId != null && s.instanceId != info.instanceId;
        final ownerMismatch = s.queueOwner != null && info.queueOwner != null && s.queueOwner != info.queueOwner;
        final pubMismatch = s.serverVerifyPub != null && info.serverVerifyPub != null && s.serverVerifyPub != info.serverVerifyPub;
        if (instMismatch || ownerMismatch || pubMismatch) {
          onIdentityMismatch?.call();
          return null;
        }
        var learned = false;
        if (s.serverId == null && info.serverId != null) {
          s.serverId = info.serverId;
          await p.setString('server_id', info.serverId!);
          if (!current()) return null;
          learned = true;
        }
        if (s.instanceId == null && info.instanceId != null) {
          s.instanceId = info.instanceId;
          await p.setString('instance_id', info.instanceId!);
          if (!current()) return null;
          learned = true;
        }
        if (s.queueOwner == null && info.queueOwner != null) {
          s.queueOwner = info.queueOwner;
          await p.setString('queue_owner', info.queueOwner!);
          if (!current()) return null;
          learned = true;
        }
        if (s.serverVerifyPub == null && info.serverVerifyPub != null) {
          s.serverVerifyPub = info.serverVerifyPub;
          await p.setString('server_verify_pub', info.serverVerifyPub!);
          if (!current()) return null;
          learned = true;
        }
        if (learned) onIdentity?.call(info);
      }
      onExtensions?.call(body);
      final rawCaptureUpload = body['capture_upload'];
      onCaptureUpload?.call(
        rawCaptureUpload is Map ? rawCaptureUpload.cast<String, dynamic>() : null,
        requestedAtMs,
      );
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
