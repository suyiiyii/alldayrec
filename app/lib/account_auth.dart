// Pluggable account auth registry and generic server privacy/retention API client.
import 'dart:convert';

import 'package:alldayrec_auth_contract/alldayrec_auth_contract.dart';
import 'package:alldayrec_auth_provider/alldayrec_auth_provider.dart';
import 'package:http/http.dart' as http;

import 'settings.dart';

export 'package:alldayrec_auth_contract/alldayrec_auth_contract.dart';

/// Process-wide registry for the active [AccountAuthAdapter].
///
/// Defaults to the open-source [SelfHostedAuthAdapter] via `alldayrec_auth_provider`,
/// and can be replaced at build time via `pubspec_overrides.yaml` or in tests via [setForTest].
class AccountAuthRegistry {
  static AccountAuthAdapter _instance = createAccountAuthAdapter();

  static AccountAuthAdapter get instance => _instance;

  static void setForTest(AccountAuthAdapter adapter) {
    _instance = adapter;
  }

  static void reset() {
    _instance = createAccountAuthAdapter();
  }
}

/// Server-reported original audio retention configuration (`GET/PUT /api/audio-retention`).
class AudioRetentionState {
  /// `null` means forever; otherwise 0, 30, or 90 days.
  final int? audioRetentionDays;
  final List<int?> allowed;

  const AudioRetentionState({
    required this.audioRetentionDays,
    this.allowed = const [null, 90, 30, 0],
  });

  factory AudioRetentionState.fromJson(Map<String, dynamic> json) {
    final rawDays = json['audio_retention_days'];
    final days = rawDays is num ? rawDays.toInt() : null;
    final rawAllowed = json['allowed'];
    final parsedAllowed = <int?>[];
    if (rawAllowed is List) {
      for (final item in rawAllowed) {
        if (item == null || item == 'forever') {
          parsedAllowed.add(null);
        } else if (item is num) {
          parsedAllowed.add(item.toInt());
        }
      }
    }
    return AudioRetentionState(
      audioRetentionDays: days,
      allowed: parsedAllowed.isEmpty ? const [null, 90, 30, 0] : parsedAllowed,
    );
  }
}

/// HTTP client for account data and preferences.
class AccountPrivacyApi {
  final http.Client? client;
  const AccountPrivacyApi({this.client});

  String _base(Settings s) => s.server.trim().replaceFirst(RegExp(r'/+$'), '');

  Future<http.Response> _sendWithRefresh(
    Settings settings,
    Future<http.Response> Function(http.Client c, String bearer) send, {
    AccountAuthAdapter? adapter,
  }) async {
    final owned = client == null;
    final c = client ?? http.Client();
    try {
      final bearer = settings.token.trim();
      final base = _base(settings);
      final initial = adapter?.currentSession;
      final mode = settings.authMode;
      bool sameAccount(AccountSession? session) =>
          initial != null && session != null && session.isSignedIn &&
          _base(settings) == base && settings.authMode == mode &&
          initial.server == session.server && initial.accountId == session.accountId &&
          initial.uploadToken == session.uploadToken &&
          initial.server.trim().replaceFirst(RegExp(r'/+$'), '') == base &&
          (settings.token == bearer || settings.token == session.accessToken);
      final managed = adapter?.mode == AuthMode.managed;
      if (managed && (initial?.accessToken != bearer || !sameAccount(initial))) {
        throw StateError('Session changed');
      }
      var res = await send(c, bearer);
      if (res.statusCode == 401 && adapter?.mode == AuthMode.managed &&
          sameAccount(adapter?.currentSession)) {
        final current = adapter!.currentSession!;
        final refreshed = current.accessToken != bearer ? current : await adapter.refreshSession();
        if (sameAccount(refreshed) && adapter.currentSession?.accessToken == refreshed!.accessToken) {
          settings.token = refreshed.accessToken;
          res = await send(c, refreshed.accessToken.trim());
        }
      }
      if (managed ? !sameAccount(adapter?.currentSession) : settings.token.trim() != bearer || _base(settings) != base) {
        throw StateError('Session changed');
      }
      return res;
    } finally {
      if (owned) c.close();
    }
  }

  /// Read the web and summary language, or save it and return the confirmed selection.
  Future<String> language(Settings settings, {required AccountAuthAdapter adapter, String? save}) async {
    final uri = Uri.parse('${_base(settings)}/api/lang');
    final res = await _sendWithRefresh(settings, (client, bearer) {
      final headers = {'Authorization': 'Bearer $bearer', 'Content-Type': 'application/json'};
      return (save == null
          ? client.get(uri, headers: headers)
          : client.put(uri, headers: headers, body: jsonEncode({'lang': save})))
          .timeout(const Duration(seconds: 10));
    }, adapter: adapter);
    if (res.statusCode != 200) throw StateError('HTTP ${res.statusCode}');
    final lang = jsonDecode(res.body)['lang'];
    if ((lang != 'zh' && lang != 'en') || (save != null && lang != save)) {
      throw const FormatException('Invalid language response');
    }
    return lang as String;
  }

  /// Fetch current audio retention policy; returns null if unsupported (e.g. older server / 404) or offline.
  Future<AudioRetentionState?> fetchAudioRetention(
    Settings settings, {
    AccountAuthAdapter? adapter,
  }) async {
    final base = _base(settings);
    if (base.isEmpty || settings.token.trim().isEmpty) return null;
    try {
      final res = await _sendWithRefresh(
        settings,
        (c, bearer) => c
            .get(Uri.parse('$base/api/audio-retention'), headers: {'Authorization': 'Bearer $bearer'})
            .timeout(const Duration(seconds: 10)),
        adapter: adapter,
      );
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body);
      if (body is! Map<String, dynamic>) return null;
      return AudioRetentionState.fromJson(body);
    } catch (_) {
      return null;
    }
  }

  /// Update original audio retention policy (`null` = forever, `0`, `30`, or `90`).
  Future<AudioRetentionState> updateAudioRetention(
    Settings settings,
    int? days, {
    AccountAuthAdapter? adapter,
  }) async {
    final base = _base(settings);
    final res = await _sendWithRefresh(
      settings,
      (c, bearer) => c
          .put(
            Uri.parse('$base/api/audio-retention'),
            headers: {
              'Authorization': 'Bearer $bearer',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'audio_retention_days': days}),
          )
          .timeout(const Duration(seconds: 15)),
      adapter: adapter,
    );
    if (res.statusCode != 200) {
      throw StateError('HTTP ${res.statusCode}');
    }
    final body = jsonDecode(res.body);
    if (body is! Map<String, dynamic>) {
      throw const FormatException('invalid audio retention response');
    }
    return AudioRetentionState.fromJson(body);
  }

  /// Probe whether the server exposes `GET /api/voiceprints/state` and `DELETE /api/voiceprints`.
  Future<bool> supportsVoiceprintClear(
    Settings settings, {
    AccountAuthAdapter? adapter,
  }) async {
    final base = _base(settings);
    if (base.isEmpty || settings.token.trim().isEmpty) return false;
    try {
      final res = await _sendWithRefresh(
        settings,
        (c, bearer) => c
            .get(Uri.parse('$base/api/voiceprints/state'), headers: {'Authorization': 'Bearer $bearer'})
            .timeout(const Duration(seconds: 10)),
        adapter: adapter,
      );
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Clear all biometric voiceprints via `DELETE /api/voiceprints` while preserving contacts and transcripts.
  Future<Map<String, dynamic>> clearVoiceprints(
    Settings settings, {
    AccountAuthAdapter? adapter,
  }) async {
    final base = _base(settings);
    final res = await _sendWithRefresh(
      settings,
      (c, bearer) => c
          .delete(Uri.parse('$base/api/voiceprints'), headers: {'Authorization': 'Bearer $bearer'})
          .timeout(const Duration(seconds: 15)),
      adapter: adapter,
    );
    if (res.statusCode != 200) {
      throw StateError('HTTP ${res.statusCode}');
    }
    final body = jsonDecode(res.body);
    return body is Map<String, dynamic> ? body : <String, dynamic>{};
  }
}
