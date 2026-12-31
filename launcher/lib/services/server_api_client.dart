import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../models/launcher_models.dart';

/// Reads the local tenant token from `DATA_DIR/tenants.json` for loopback API calls.
/// The token stays in memory only and is never logged or exported.
abstract interface class LocalTokenReader {
  Future<String?> readToken(String dataDir);
}

class FileLocalTokenReader implements LocalTokenReader {
  @override
  Future<String?> readToken(String dataDir) async {
    try {
      final file = File(p.join(dataDir, 'tenants.json'));
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is List && decoded.isNotEmpty) {
        final first = decoded.first;
        if (first is Map && first['token'] is String) {
          final tok = (first['token'] as String).trim();
          return tok.isEmpty ? null : tok;
        }
      }
    } catch (_) {
      // Unreadable or not yet initialized.
    }
    return null;
  }
}

class PairingFetchResult {
  const PairingFetchResult({
    required this.supported,
    required this.requests,
  });

  final bool supported;
  final List<PairingRequest> requests;
}

/// HTTP client talking exclusively to the local loopback AllDayRec server (`127.0.0.1:<port>`).
///
/// Server contract alignment:
/// - `GET /api/health` -> `{"ok": true}` (unauthenticated, existing)
/// - `GET /api/status` -> existing monitor status payload + optional `version` / `setup_required` / `lan_enabled`
/// - `GET /api/pair/pending` -> pending LAN/Tailscale pairing requests (SU-1713)
/// - `POST /api/pair/requests/{id}/approve` (fallback `POST /api/pair/{id}/approve`)
/// - `POST /api/pair/requests/{id}/reject` (fallback `POST /api/pair/{id}/reject`)
class ServerApiClient {
  ServerApiClient({
    http.Client? httpClient,
    LocalTokenReader? tokenReader,
    this.requestTimeout = const Duration(seconds: 3),
  })  : _http = httpClient ?? http.Client(),
        _tokenReader = tokenReader ?? FileLocalTokenReader();

  final http.Client _http;
  final LocalTokenReader _tokenReader;
  final Duration requestTimeout;

  Uri _uri(int port, String path) => Uri.parse('http://127.0.0.1:$port$path');

  Future<Map<String, String>> _authHeaders(String dataDir) async {
    final token = await _tokenReader.readToken(dataDir);
    if (token == null || token.isEmpty) {
      return const {'Accept': 'application/json'};
    }
    return {
      'Accept': 'application/json',
      'Authorization': 'Bearer $token',
    };
  }

  Future<bool> checkHealth(int port) async {
    try {
      final resp =
          await _http.get(_uri(port, '/api/health')).timeout(requestTimeout);
      if (resp.statusCode != 200) return false;
      final decoded = jsonDecode(resp.body);
      return decoded is Map && decoded['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<ServerStatusSnapshot?> fetchStatus({
    required int port,
    required String dataDir,
  }) async {
    try {
      final headers = await _authHeaders(dataDir);
      final resp = await _http
          .get(_uri(port, '/api/status'), headers: headers)
          .timeout(requestTimeout);
      if (resp.statusCode != 200) {
        return null;
      }
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      return parseStatusSnapshot(decoded);
    } catch (_) {
      return null;
    }
  }

  static ServerStatusSnapshot parseStatusSnapshot(Map<String, dynamic> json) {
    final queued = (json['queued'] as num?)?.toInt() ?? 0;
    final explicitPending = (json['pending_recordings'] as num?)?.toInt();
    final summariesPending = (json['summaries_pending'] as num?)?.toInt() ?? 0;

    var latePending = 0;
    DateTime? latestConnection;

    void considerDate(Object? raw) {
      final parsed = _parseTimestamp(raw);
      if (parsed != null &&
          (latestConnection == null || parsed.isAfter(latestConnection!))) {
        latestConnection = parsed;
      }
    }

    considerDate(json['phone_last_connected_at']);
    considerDate(json['last_audio']);
    considerDate(json['audio_end']);

    final devices = json['devices'];
    if (devices is List) {
      for (final item in devices) {
        if (item is Map) {
          final lp = item['late_pending'];
          if (lp is num) {
            latePending += lp.toInt();
          } else if (lp is bool && lp) {
            latePending += 1;
          }
          final hw = item['hw'];
          if (hw is Map) {
            considerDate(hw['at']);
          }
          final arrival = item['arrival'];
          if (arrival is Map) {
            considerDate(arrival['at']);
          }
          considerDate(item['received_to']);
          considerDate(item['audio_end']);
        }
      }
    }

    final recorders = json['recorders'];
    if (recorders is List) {
      for (final item in recorders) {
        if (item is Map) {
          final hw = item['hw'];
          if (hw is Map) {
            considerDate(hw['at']);
          }
          considerDate(item['audio_end']);
        }
      }
    }

    return ServerStatusSnapshot(
      serverVersion: json['version']?.toString(),
      commit: json['commit']?.toString(),
      phoneLastConnectedAt: latestConnection,
      pendingRecordings: explicitPending ?? (queued + latePending),
      summariesPending: summariesPending,
      isRecording: json['recording'] == true,
      setupRequired: json['setup_required'] == true || json['needs_setup'] == true,
      lanEnabled: json['lan_enabled'] == true,
    );
  }

  Future<PairingFetchResult> fetchPendingPairings({
    required int port,
    required String dataDir,
  }) async {
    try {
      final headers = await _authHeaders(dataDir);
      final resp = await _http
          .get(_uri(port, '/api/pair/pending'), headers: headers)
          .timeout(requestTimeout);
      if (resp.statusCode == 404 || resp.statusCode == 405) {
        return const PairingFetchResult(supported: false, requests: []);
      }
      if (resp.statusCode != 200) {
        return const PairingFetchResult(supported: true, requests: []);
      }
      final decoded = jsonDecode(resp.body);
      final rawList = decoded is List
          ? decoded
          : (decoded is Map && decoded['requests'] is List)
              ? decoded['requests'] as List
              : (decoded is Map && decoded['pending'] is List)
                  ? decoded['pending'] as List
                  : const [];
      final parsed = <PairingRequest>[];
      for (final item in rawList) {
        if (item is Map<String, dynamic>) {
          final req = PairingRequest.fromJson(item);
          if (req.id.isNotEmpty) {
            parsed.add(req);
          }
        }
      }
      return PairingFetchResult(supported: true, requests: parsed);
    } catch (_) {
      return const PairingFetchResult(supported: true, requests: []);
    }
  }

  Future<bool> approvePairing({
    required int port,
    required String dataDir,
    required String requestId,
  }) async {
    return _postPairingDecision(
      port: port,
      dataDir: dataDir,
      requestId: requestId,
      action: 'approve',
    );
  }

  Future<bool> rejectPairing({
    required int port,
    required String dataDir,
    required String requestId,
  }) async {
    return _postPairingDecision(
      port: port,
      dataDir: dataDir,
      requestId: requestId,
      action: 'reject',
    );
  }

  Future<bool> _postPairingDecision({
    required int port,
    required String dataDir,
    required String requestId,
    required String action,
  }) async {
    final headers = await _authHeaders(dataDir);
    final encodedId = Uri.encodeComponent(requestId);
    final primary = _uri(port, '/api/pair/requests/$encodedId/$action');
    final resp = await _http.post(primary, headers: headers).timeout(requestTimeout);
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      return true;
    }
    if (resp.statusCode == 404) {
      final fallback = _uri(port, '/api/pair/$encodedId/$action');
      final resp2 =
          await _http.post(fallback, headers: headers).timeout(requestTimeout);
      return resp2.statusCode >= 200 && resp2.statusCode < 300;
    }
    return false;
  }

  static DateTime? _parseTimestamp(Object? raw) {
    if (raw == null) return null;
    if (raw is int) {
      final ms = raw > 100000000000 ? raw : raw * 1000;
      return DateTime.fromMillisecondsSinceEpoch(ms);
    }
    if (raw is double) {
      final ms = raw > 100000000000 ? raw.round() : (raw * 1000).round();
      return DateTime.fromMillisecondsSinceEpoch(ms);
    }
    if (raw is String && raw.isNotEmpty) {
      return DateTime.tryParse(raw);
    }
    return null;
  }

  void dispose() {
    _http.close();
  }
}
