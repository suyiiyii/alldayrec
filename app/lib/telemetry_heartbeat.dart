// Daily anonymous diagnostic heartbeat client (Schema v1, design §2.1 & §4.4).
//
// Deduplication invariants:
//   1. `utc_date` is generated in UTC when creating the day's report and stays fixed across retries.
//   2. `report_id` (UUIDv4) is generated once per pending `utc_date` and reused verbatim on retries.
//   3. `daily_ephemeral_id` rotates daily at UTC 00:00, is destroyed when telemetry is turned off,
//      and is strictly null on the `testflight` channel.
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'telemetry_config.dart';
import 'telemetry_sanitizer.dart';

const int kHeartbeatSchemaVersion = 1;
const String kHeartbeatEventType = 'diagnostic_heartbeat';

const String _prefPendingDate = 'telemetry_hb_pending_date';
const String _prefPendingReportId = 'telemetry_hb_pending_report_id';
const String _prefSentDate = 'telemetry_hb_sent_date';
const String _prefEphemeralDate = 'telemetry_ephemeral_date';
const String _prefEphemeralId = 'telemetry_ephemeral_id';

final RegExp _uuidV4Re = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final RegExp _ephemeralRe = RegExp(r'^[0-9a-f]{16}$');
final RegExp _dateRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');
final RegExp _tokenRe = RegExp(r'^[a-z][a-z0-9_]{0,23}$');
final RegExp _appVersionRe = RegExp(r'^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z][0-9A-Za-z.-]{0,15})?$');
final RegExp _buildNumberRe = RegExp(r'^[0-9A-Za-z][0-9A-Za-z._-]{0,31}$');

String utcDateString(DateTime utcNow) {
  final u = utcNow.toUtc();
  final y = u.year.toString().padLeft(4, '0');
  final m = u.month.toString().padLeft(2, '0');
  final d = u.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

String generateUuidV4([Random? rng]) {
  final r = rng ?? Random.secure();
  final bytes = List<int>.generate(16, (_) => r.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
  bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 1
  String hex(int start, int end) =>
      bytes.sublist(start, end).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

String generateDailyEphemeralId([Random? rng]) {
  final r = rng ?? Random.secure();
  return List<int>.generate(8, (_) => r.nextInt(256))
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

bool _withinWindowDays(String utcDate, DateTime nowUtc, {int maxDays = 2}) {
  if (!_dateRe.hasMatch(utcDate)) return false;
  final parts = utcDate.split('-').map(int.parse).toList();
  final dt = DateTime.utc(parts[0], parts[1], parts[2]);
  if (dt.year != parts[0] || dt.month != parts[1] || dt.day != parts[2]) return false;
  final today = DateTime.utc(nowUtc.year, nowUtc.month, nowUtc.day);
  return dt.difference(today).inDays.abs() <= maxDays;
}

class HeartbeatDeviceContext {
  final String appVersion;
  final String buildNumber;
  final String platform;
  final int osMajor;
  final String deviceRamTier;
  final int cpuCoresBucket;
  final bool hasHardwareBean;
  final int? memPeakMbBucket;
  final int? thermalPeak;
  final Map<String, int>? exitReasonCounts;

  const HeartbeatDeviceContext({
    required this.appVersion,
    required this.buildNumber,
    required this.platform,
    required this.osMajor,
    required this.deviceRamTier,
    required this.cpuCoresBucket,
    this.hasHardwareBean = false,
    this.memPeakMbBucket,
    this.thermalPeak,
    this.exitReasonCounts,
  });
}

class TelemetryHeartbeatClient {
  final TelemetryConfig config;
  final http.Client Function() _httpClientFactory;
  final DateTime Function() _nowUtc;
  final Random _rng;

  TelemetryHeartbeatClient({
    required this.config,
    http.Client Function()? httpClientFactory,
    DateTime Function()? nowUtc,
    Random? rng,
  })  : _httpClientFactory = httpClientFactory ?? http.Client.new,
        _nowUtc = nowUtc ?? (() => DateTime.now().toUtc()),
        _rng = rng ?? Random.secure();

  /// Returns today's daily ephemeral ID for non-TestFlight channels, rotating at UTC 00:00.
  /// Always returns null on `testflight` or when [isEnabled] returns false, without writing storage.
  Future<String?> getOrRotateDailyEphemeralId({
    SharedPreferences? prefs,
    bool Function()? isEnabled,
  }) async {
    if (config.isTestFlight) return null;
    if (isEnabled != null && !isEnabled()) return null;
    final p = prefs ?? await SharedPreferences.getInstance();
    if (isEnabled != null && !isEnabled()) return null;
    final today = utcDateString(_nowUtc());
    final storedDate = p.getString(_prefEphemeralDate);
    final storedId = p.getString(_prefEphemeralId);
    if (storedDate == today && storedId != null && _ephemeralRe.hasMatch(storedId)) {
      return storedId;
    }
    final fresh = generateDailyEphemeralId(_rng);
    if (isEnabled != null && !isEnabled()) return null;
    await p.setString(_prefEphemeralDate, today);
    await p.setString(_prefEphemeralId, fresh);
    return fresh;
  }

  /// Destroy stored daily ephemeral ID (called when telemetry is turned off).
  Future<void> clearEphemeralId({SharedPreferences? prefs}) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    await p.remove(_prefEphemeralDate);
    await p.remove(_prefEphemeralId);
  }

  /// Last UTC date on which a heartbeat was accepted by the receiver, or null.
  Future<String?> lastSentDate({SharedPreferences? prefs}) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    return p.getString(_prefSentDate);
  }

  /// Return the active `(utcDate, reportId)` pair for today or a pending retry within ±2 days,
  /// persisting it so retries always reuse the exact same `(utc_date, report_id)`.
  /// Re-checks [isEnabled] before writing storage to avoid racing with `disable()`.
  Future<(String, String)?> _getOrCreatePendingIdentity(
    SharedPreferences p, {
    required bool Function() isEnabled,
  }) async {
    if (!isEnabled()) return null;
    final now = _nowUtc();
    final today = utcDateString(now);
    final pendingDate = p.getString(_prefPendingDate);
    final pendingId = p.getString(_prefPendingReportId);
    if (pendingDate != null &&
        pendingId != null &&
        _uuidV4Re.hasMatch(pendingId) &&
        _withinWindowDays(pendingDate, now)) {
      return (pendingDate, pendingId);
    }
    final reportId = generateUuidV4(_rng);
    if (!isEnabled()) return null;
    await p.setString(_prefPendingDate, today);
    await p.setString(_prefPendingReportId, reportId);
    return (today, reportId);
  }

  /// Build a Schema v1 heartbeat payload matching the receiver's strict whitelist.
  Map<String, Object?> buildPayload({
    required String utcDate,
    required String reportId,
    required String? dailyEphemeralId,
    required HeartbeatDeviceContext device,
  }) {
    final safeVersion = _appVersionRe.hasMatch(device.appVersion) ? device.appVersion : '0.0.0';
    final safeBuild = _buildNumberRe.hasMatch(device.buildNumber) ? device.buildNumber : '0';
    final safePlatform = device.platform == 'ios' ? 'ios' : 'android';
    final safeOsMajor = device.osMajor.clamp(1, 99);
    final safeRamTier = kAllowedRamTiers.contains(device.deviceRamTier) ? device.deviceRamTier : 'le_4g';
    final safeCores = device.cpuCoresBucket.clamp(0, 256);

    final out = <String, Object?>{
      'schema_version': kHeartbeatSchemaVersion,
      'event_type': kHeartbeatEventType,
      'utc_date': utcDate,
      'report_id': reportId,
      'daily_ephemeral_id': config.isTestFlight
          ? null
          : (dailyEphemeralId != null && _ephemeralRe.hasMatch(dailyEphemeralId) ? dailyEphemeralId : null),
      'app_version': safeVersion,
      'build_number': safeBuild,
      'platform': safePlatform,
      'os_major': safeOsMajor,
      'channel': config.channel,
      'device_ram_tier': safeRamTier,
      'cpu_cores_bucket': safeCores,
      'run_mode': 'self_hosted',
      'has_hardware_bean': device.hasHardwareBean,
    };

    if (device.memPeakMbBucket != null) {
      out['mem_peak_mb_bucket'] = device.memPeakMbBucket!.clamp(0, 1048576);
    }
    if (device.thermalPeak != null) {
      out['thermal_peak'] = device.thermalPeak!.clamp(0, 10);
    }
    if (device.exitReasonCounts != null && device.exitReasonCounts!.isNotEmpty) {
      final cleanCounts = <String, int>{};
      for (final e in device.exitReasonCounts!.entries) {
        if (cleanCounts.length >= 16) break;
        if (_tokenRe.hasMatch(e.key) && e.value >= 0) {
          cleanCounts[e.key] = e.value.clamp(0, 1000000);
        }
      }
      if (cleanCounts.isNotEmpty) out['exit_reason_counts'] = cleanCounts;
    }
    return out;
  }

  /// Build a live preview of the exact heartbeat JSON that will be sent (does not transmit).
  Future<Map<String, Object?>> buildPreview(
    HeartbeatDeviceContext device, {
    SharedPreferences? prefs,
  }) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    final today = utcDateString(_nowUtc());
    final pendingDate = p.getString(_prefPendingDate);
    final pendingId = p.getString(_prefPendingReportId);
    final utcDate = (pendingDate != null && _dateRe.hasMatch(pendingDate)) ? pendingDate : today;
    final reportId = (pendingId != null && _uuidV4Re.hasMatch(pendingId)) ? pendingId : generateUuidV4(_rng);
    final ephemeralId = config.isTestFlight
        ? null
        : (p.getString(_prefEphemeralDate) == today ? p.getString(_prefEphemeralId) : null) ??
            generateDailyEphemeralId(_rng);
    return buildPayload(
      utcDate: utcDate,
      reportId: reportId,
      dailyEphemeralId: ephemeralId,
      device: device,
    );
  }

  /// Send today's heartbeat at most once per UTC day, reusing `(utc_date, report_id)` on retries.
  /// Returns true if accepted (HTTP 200/204), false if skipped or failed.
  Future<bool> sendIfDue({
    required bool Function() isEnabled,
    required HeartbeatDeviceContext device,
    SharedPreferences? prefs,
    bool force = false,
  }) async {
    if (!isEnabled() || !config.hasHeartbeat) return false;
    final p = prefs ?? await SharedPreferences.getInstance();
    if (!isEnabled()) return false;
    final today = utcDateString(_nowUtc());
    final hasPending = p.getString(_prefPendingReportId) != null;
    if (!force && !hasPending && p.getString(_prefSentDate) == today) {
      return false;
    }

    final identity = await _getOrCreatePendingIdentity(p, isEnabled: isEnabled);
    if (identity == null) return false;
    final (utcDate, reportId) = identity;
    final ephemeralId = await getOrRotateDailyEphemeralId(prefs: p, isEnabled: isEnabled);
    if (!isEnabled()) return false;
    final payload = buildPayload(
      utcDate: utcDate,
      reportId: reportId,
      dailyEphemeralId: ephemeralId,
      device: device,
    );

    if (!isEnabled()) return false; // re-check right before network I/O
    final uri = Uri.tryParse(config.heartbeatUrl);
    if (uri == null || !(uri.scheme == 'https' || uri.scheme == 'http')) return false;

    final client = _httpClientFactory();
    try {
      final resp = await client
          .post(
            uri,
            headers: const {'Content-Type': 'application/json; charset=utf-8'},
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode == 204 || resp.statusCode == 200) {
        if (isEnabled()) {
          await p.setString(_prefSentDate, utcDate);
        }
        await p.remove(_prefPendingDate);
        await p.remove(_prefPendingReportId);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }
}

/// Client-side mirror of the Worker Schema v1 validator (`additionalProperties: false`),
/// used by automated L1 assertions.
List<String> validateHeartbeatSchemaV1(Map<String, Object?> payload) {
  const allowedKeys = {
    'schema_version',
    'event_type',
    'utc_date',
    'report_id',
    'daily_ephemeral_id',
    'app_version',
    'build_number',
    'platform',
    'os_major',
    'channel',
    'device_ram_tier',
    'cpu_cores_bucket',
    'run_mode',
    'asr_mode',
    'asr_preset_type',
    'llm_enabled',
    'llm_preset_type',
    'llm_feature_mask',
    'has_hardware_bean',
    'model_load_ms_p50',
    'model_load_ms_p95',
    'asr_local_rtf_p50',
    'asr_local_rtf_p95',
    'asr_local_segments_bucket',
    'asr_external_err_counts',
    'diarization_counts',
    'queue_backlog_max_bucket',
    'mem_peak_mb_bucket',
    'thermal_peak',
    'battery_drain_pct_hr_bucket',
    'rec_interrupt_counts',
    'exit_reason_counts',
  };
  final errors = <String>[];
  for (final k in payload.keys) {
    if (!allowedKeys.contains(k)) errors.add('unknown_property:$k');
  }
  if (payload['schema_version'] != kHeartbeatSchemaVersion) errors.add('invalid:schema_version');
  if (payload['event_type'] != kHeartbeatEventType) errors.add('invalid:event_type');
  if (payload['utc_date'] is! String || !_dateRe.hasMatch(payload['utc_date'] as String)) {
    errors.add('invalid:utc_date');
  }
  if (payload['report_id'] is! String || !_uuidV4Re.hasMatch(payload['report_id'] as String)) {
    errors.add('invalid:report_id');
  }
  final channel = payload['channel'];
  if (channel is! String || !kAllowedTelemetryChannels.contains(channel)) {
    errors.add('invalid:channel');
  } else {
    final eph = payload['daily_ephemeral_id'];
    if (channel == 'testflight') {
      if (eph != null) errors.add('invalid:daily_ephemeral_id');
    } else {
      if (eph is! String || !_ephemeralRe.hasMatch(eph)) errors.add('invalid:daily_ephemeral_id');
    }
  }
  if (payload['app_version'] is! String || !_appVersionRe.hasMatch(payload['app_version'] as String)) {
    errors.add('invalid:app_version');
  }
  if (payload['build_number'] is! String || !_buildNumberRe.hasMatch(payload['build_number'] as String)) {
    errors.add('invalid:build_number');
  }
  final platform = payload['platform'];
  if (platform != 'ios' && platform != 'android') errors.add('invalid:platform');
  final osMajor = payload['os_major'];
  if (osMajor is! int || osMajor < 1 || osMajor > 99) errors.add('invalid:os_major');
  if (payload['device_ram_tier'] is! String || !kAllowedRamTiers.contains(payload['device_ram_tier'])) {
    errors.add('invalid:device_ram_tier');
  }
  final cores = payload['cpu_cores_bucket'];
  if (cores is! int || cores < 0 || cores > 256) errors.add('invalid:cpu_cores_bucket');
  return errors;
}
