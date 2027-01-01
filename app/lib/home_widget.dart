// Home & lock-screen widget snapshot model, server conversation fetcher, and toggle rules.
// Widgets always display conversation content by default (no privacy toggle); lock-screen widgets on
// iOS render only recording status and today's duration. Logout or server switch freezes writes and
// clears the snapshot immediately, dropping any in-flight responses from the previous session.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'recorder.dart';
import 'recorder_status.dart';
import 'settings.dart';

/// Current recording state rendered by Small / Medium / Large and iOS Lock Screen widgets.
enum WidgetRecordingState {
  recording,
  paused,
  idle,
  disconnected,
  stopped,
  signedOut;

  static WidgetRecordingState parse(Object? raw) => switch (raw) {
        'recording' => WidgetRecordingState.recording,
        'paused' => WidgetRecordingState.paused,
        'idle' => WidgetRecordingState.idle,
        'disconnected' => WidgetRecordingState.disconnected,
        'stopped' => WidgetRecordingState.stopped,
        _ => WidgetRecordingState.signedOut,
      };
}

/// Action decided when the user taps the widget's Start/Stop/Resume button.
enum WidgetToggleKind {
  startMic,
  stopMic,
  beanStart,
  beanStop,
  beanResume,
  bleStartLink,
  blePause,
  bleResume,
  needSignIn,
  reject,
}

/// Pure result of evaluating a widget Start/Stop/Resume tap against the current source and link state.
/// Fail-closed toggle rules: when the selected source is a recorder bean (or LR board) and it is not
/// connected — or when the source is unknown/conflicting — this NEVER falls back to the phone mic.
class WidgetToggleDecision {
  final WidgetToggleKind kind;
  final String? reasonCode;

  const WidgetToggleDecision(this.kind, {this.reasonCode});

  bool get fallsBackToPhoneMic => false;

  @override
  bool operator ==(Object other) =>
      other is WidgetToggleDecision && kind == other.kind && reasonCode == other.reasonCode;

  @override
  int get hashCode => Object.hash(kind, reasonCode);

  @override
  String toString() => 'WidgetToggleDecision($kind, reasonCode: $reasonCode)';
}

/// Resolves the effective recording source fail-closed across native prefs, widget snapshot, and
/// active producer state. Never defaults an unknown or conflicting source to `'mic'` or `'ble'`:
/// - Any explicit conflict among configured, snapshot, and active sources returns `null` so callers
///   reject safely (never starting phone mic or sending `beanStart` on stale/conflicting state).
/// - Returns `'mic'` only when configured source is explicitly `'mic'` and nothing disagrees.
/// - Returns `'ble'` only when at least one side says `'ble'` and no side says `'mic'`.
String? resolveWidgetSource({
  required String? configuredSource,
  String? snapshotSource,
  String? activeSource,
}) {
  String? norm(String? raw) {
    final s = raw?.trim();
    return (s == 'mic' || s == 'ble' || s == 'both') ? s : null;
  }

  final cfg = norm(configuredSource);
  final snap = norm(snapshotSource);
  final act = norm(activeSource);
  // Multi-source active ('both': phone mic + hardware running together) is compatible with either target;
  // prefer the configured/snapshot target (defaulting to 'mic' when toggling phone mic).
  final effAct = act == 'both' ? (cfg ?? snap ?? 'mic') : act;
  final effSnap = snap == 'both' ? (cfg ?? effAct ?? 'mic') : snap;
  final effCfg = cfg == 'both' ? (effSnap ?? effAct ?? 'mic') : cfg;
  final present = <String>{};
  if (effCfg != null) present.add(effCfg);
  if (effSnap != null) present.add(effSnap);
  if (effAct != null) present.add(effAct);
  if (present.length != 1) return null;
  final only = present.first;
  if (only == 'mic' && effCfg != 'mic') return null;
  return only;
}

/// Evaluates what tapping the widget's Start/Stop/Resume control must do.
/// Never switches a BLE/bean or unknown source back to `'mic'`.
WidgetToggleDecision decideWidgetToggle({
  required bool signedIn,
  required String? source,
  required String? boundName,
  required bool connected,
  required bool running,
  required bool hwRecording,
  required bool paused,
  String? snapshotSource,
  String? activeSource,
}) {
  if (!signedIn) {
    return const WidgetToggleDecision(WidgetToggleKind.needSignIn, reasonCode: 'notSignedIn');
  }
  final effectiveSource = resolveWidgetSource(
    configuredSource: source,
    snapshotSource: snapshotSource,
    activeSource: activeSource,
  );
  if (effectiveSource == null) {
    return const WidgetToggleDecision(WidgetToggleKind.reject, reasonCode: 'sourceUnknown');
  }
  if (effectiveSource != 'ble') {
    return WidgetToggleDecision(running ? WidgetToggleKind.stopMic : WidgetToggleKind.startMic);
  }
  final name = boundName?.trim() ?? '';
  if (name.isEmpty) {
    return const WidgetToggleDecision(WidgetToggleKind.reject, reasonCode: 'noRecorderBound');
  }
  final isBean = name.startsWith('D3200-');
  if (isBean) {
    if (!connected) {
      return const WidgetToggleDecision(WidgetToggleKind.reject, reasonCode: 'beanNotConnected');
    }
    if (paused) {
      return const WidgetToggleDecision(WidgetToggleKind.beanResume);
    }
    return WidgetToggleDecision(
      hwRecording ? WidgetToggleKind.beanStop : WidgetToggleKind.beanStart,
    );
  }
  if (!running) {
    return const WidgetToggleDecision(WidgetToggleKind.bleStartLink);
  }
  if (!connected) {
    return const WidgetToggleDecision(WidgetToggleKind.reject, reasonCode: 'recorderNotConnected');
  }
  return WidgetToggleDecision(paused ? WidgetToggleKind.bleResume : WidgetToggleKind.blePause);
}

const _widgetShellTexts = <String>{
  '无',
  '暂无',
  '无内容',
  '无摘要',
  'none',
  'n/a',
  'null',
  'empty',
};

final _safeWidgetConvId = RegExp(r'^[A-Za-z0-9._-]+$');

/// Strips whitespace and rejects placeholder shells (aligned with Server, iOS, and Android).
String? cleanWidgetText(Object? raw) {
  if (raw is! String) return null;
  final collapsed = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (collapsed.isEmpty) return null;
  if (_widgetShellTexts.contains(collapsed.toLowerCase())) return null;
  if (!RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(collapsed)) return null;
  return collapsed;
}

String? _validConvId(Object? raw) {
  if (raw is! String) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') return null;
  return _safeWidgetConvId.hasMatch(trimmed) ? trimmed : null;
}

int _parseIsoMs(Object? raw) {
  if (raw is num) {
    final v = raw.toInt();
    if (v <= 0) return 0;
    return v > 100000000000 ? v : v * 1000;
  }
  if (raw is String && raw.trim().isNotEmpty) {
    final dt = DateTime.tryParse(raw.trim());
    if (dt != null) return dt.millisecondsSinceEpoch;
  }
  return 0;
}

List<String> _cleanSpeakers(Iterable<Object?> raw) {
  final out = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item is! String) continue;
    final cleaned = item.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (cleaned.isEmpty || cleaned == 'S?' || !seen.add(cleaned)) continue;
    out.add(cleaned);
    if (out.length >= 6) break;
  }
  return out;
}

/// Local calendar date key (`YYYY-MM-DD`) for day-rollover detection.
String widgetLocalDayKey(int epochMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// One conversation item stored in the widget snapshot (used by Small, Medium, and Large widgets).
class WidgetConversation {
  final String id;
  final String title;
  final String summary;
  final List<String> speakers;
  final int speakerCount;
  final int updatedAtMs;
  final bool ongoing;

  const WidgetConversation({
    required this.id,
    required this.title,
    this.summary = '',
    this.speakers = const [],
    this.speakerCount = 0,
    this.updatedAtMs = 0,
    this.ongoing = false,
  });

  String get deepLink => id.isNotEmpty ? 'alldayrec://conversation/$id' : 'alldayrec://live';

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'summary': summary,
        'speakers': speakers,
        'speakerCount': speakerCount > speakers.length ? speakerCount : speakers.length,
        'updatedAtMs': updatedAtMs,
        'ongoing': ongoing,
      };

  static WidgetConversation? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final title = cleanWidgetText(raw['title']) ?? '';
    final summary = cleanWidgetText(raw['summary']) ?? '';
    final ongoing = raw['ongoing'] == true;
    if (title.isEmpty && summary.isEmpty && !ongoing) return null;
    final id = _validConvId(raw['id']) ?? '';
    final speakers = raw['speakers'] is List ? _cleanSpeakers(raw['speakers'] as List) : const <String>[];
    final count = (raw['speakerCount'] as num?)?.toInt() ?? speakers.length;
    return WidgetConversation(
      id: id,
      title: title,
      summary: summary,
      speakers: speakers,
      speakerCount: count > speakers.length ? count : speakers.length,
      updatedAtMs: (raw['updatedAtMs'] as num?)?.toInt() ?? 0,
      ongoing: ongoing,
    );
  }

  /// Parses one conversation object returned by `GET /api/conversations`.
  static WidgetConversation? fromServerConversation(Object? raw, {String? fallbackTopic}) {
    if (raw is! Map) return null;
    final id = _validConvId(raw['id']) ?? '';
    final summaryMap = raw['summary'] is Map ? raw['summary'] as Map : const {};
    final state = raw['state'] as String?;
    final ongoing = state == 'open';

    final rawSpeakers = <Object?>[];
    if (summaryMap['people'] is List) {
      for (final p in summaryMap['people'] as List) {
        if (p is Map) rawSpeakers.add(p['who']);
      }
    }
    if (raw['participants'] is List) {
      rawSpeakers.addAll(raw['participants'] as List);
    }
    final speakers = _cleanSpeakers(rawSpeakers);
    final peopleCount = (raw['people'] as num?)?.toInt() ?? speakers.length;

    String title = cleanWidgetText(summaryMap['title']) ?? '';
    if (title.isEmpty && summaryMap['topics'] is List && (summaryMap['topics'] as List).isNotEmpty) {
      final firstTopic = (summaryMap['topics'] as List).first;
      if (firstTopic is Map) title = cleanWidgetText(firstTopic['title']) ?? '';
    }
    if (title.isEmpty && ongoing) {
      title = cleanWidgetText(fallbackTopic) ?? '';
    }
    final summary = cleanWidgetText(summaryMap['summary']) ?? '';
    if (title.isEmpty && summary.isEmpty && !ongoing) return null;

    final updatedAtMs = _parseIsoMs(summaryMap['created_at']) > 0
        ? _parseIsoMs(summaryMap['created_at'])
        : (_parseIsoMs(raw['end']) > 0 ? _parseIsoMs(raw['end']) : _parseIsoMs(raw['start']));

    return WidgetConversation(
      id: id,
      title: title,
      summary: summary,
      speakers: speakers,
      speakerCount: peopleCount > speakers.length ? peopleCount : speakers.length,
      updatedAtMs: updatedAtMs,
      ongoing: ongoing,
    );
  }
}

/// Canonical `v: 1` snapshot shared identically with iOS WidgetKit and Android AppWidget.
class WidgetSnapshot {
  static const int schemaVersion = 1;
  static const int lowBatteryThreshold = 20;
  static const int severeRecorderBacklogS = 30 * 60; // 30 min (aligned with GlanceModel)
  static const int severePhoneBacklogAgeS = 10 * 60; // 10 min (aligned with GlanceModel)
  static const int uploadFailThreshold = 2;
  static const int maxRecentConversations = 5;

  final int v;
  final bool signedIn;
  final int updatedAtMs;
  final WidgetRecordingState recordingState;
  final String source; // 'mic' | 'ble'
  final String deviceKind; // 'mic' | 'lr' | 'bean'
  final String? deviceName;
  final bool connected;
  final int todaySeconds;
  final bool lowBattery;
  final int? batteryPercent;
  final bool chargeAnomaly;
  final bool backlogSevere;
  final String? backlogCode;
  final int backlogMinutes;
  final int backlogPieces;
  final String? actionFeedback;
  final int actionFeedbackAtMs;
  final WidgetConversation? current;
  final List<WidgetConversation> recent;

  const WidgetSnapshot({
    this.v = schemaVersion,
    required this.signedIn,
    required this.updatedAtMs,
    required this.recordingState,
    required this.source,
    required this.deviceKind,
    this.deviceName,
    this.connected = false,
    this.todaySeconds = 0,
    this.lowBattery = false,
    this.batteryPercent,
    this.chargeAnomaly = false,
    this.backlogSevere = false,
    this.backlogCode,
    this.backlogMinutes = 0,
    this.backlogPieces = 0,
    this.actionFeedback,
    this.actionFeedbackAtMs = 0,
    this.current,
    this.recent = const [],
  });

  /// Empty signed-out snapshot with zero residual account or conversation fields.
  factory WidgetSnapshot.signedOut({int? updatedAtMs}) => WidgetSnapshot(
        signedIn: false,
        updatedAtMs: updatedAtMs ?? DateTime.now().millisecondsSinceEpoch,
        recordingState: WidgetRecordingState.signedOut,
        source: 'mic',
        deviceKind: 'mic',
        deviceName: null,
        connected: false,
        todaySeconds: 0,
        lowBattery: false,
        batteryPercent: null,
        chargeAnomaly: false,
        backlogSevere: false,
        backlogCode: null,
        backlogMinutes: 0,
        backlogPieces: 0,
        actionFeedback: null,
        actionFeedbackAtMs: 0,
        current: null,
        recent: const [],
      );

  /// Whether any abnormal alert should be highlighted on the widget (hidden when normal).
  bool get hasAnomaly => lowBattery || chargeAnomaly || backlogSevere;

  /// Builds a snapshot from native [status], configured [source]/[boundName], and today's [conversations].
  /// Always includes conversation content by default (no privacy toggle).
  /// When [conversations] is null (offline), preserves [previous] same-account conversations AND
  /// keeps [contentUpdatedAtMs] / [previous.updatedAtMs] frozen (never advancing `HH:mm` while offline).
  factory WidgetSnapshot.fromStatusAndConversations({
    required bool signedIn,
    required String source,
    required String? boundName,
    required Map status,
    required int nowMs,
    List<WidgetConversation>? conversations,
    int? contentUpdatedAtMs,
    int? serverTodaySeconds,
    WidgetSnapshot? previous,
    String? actionFeedback,
    int actionFeedbackAtMs = 0,
  }) {
    if (!signedIn) {
      return WidgetSnapshot.signedOut(updatedAtMs: nowMs);
    }

    final hw = status['hw'] is Map ? status['hw'] as Map : const {};
    final ble = source == 'ble';
    final effectiveName =
        (status['tag'] as String?)?.trim().isNotEmpty == true
            ? (status['tag'] as String).trim()
            : ((hw['name'] as String?)?.trim().isNotEmpty == true
                ? (hw['name'] as String).trim()
                : boundName?.trim());
    final isBean = ble && (effectiveName?.startsWith('D3200-') == true);
    final deviceKind = !ble ? 'mic' : (isBean ? 'bean' : 'lr');
    final running = status['running'] == true;
    final connected = ble && status['connected'] == true;
    final pausedUntil = (status['pausedUntil'] as num?)?.toInt() ?? 0;
    final paused = connected && pausedUntil > nowMs;
    final hwRecording = hw['recording'];

    final WidgetRecordingState recordingState;
    if (!ble) {
      recordingState = running ? WidgetRecordingState.recording : WidgetRecordingState.stopped;
    } else if (!connected) {
      recordingState = WidgetRecordingState.disconnected;
    } else if (paused) {
      recordingState = WidgetRecordingState.paused;
    } else if (hwRecording == false) {
      recordingState = WidgetRecordingState.idle;
    } else if (running) {
      recordingState = WidgetRecordingState.recording;
    } else {
      recordingState = WidgetRecordingState.disconnected;
    }

    final cu = status['captureUpload'] is Map ? status['captureUpload'] as Map : null;
    final cuEffective = cu?['effective'] is Map ? cu!['effective'] as Map : null;
    final lowBattThreshold = (cuEffective?['low_battery_pct'] as num?)?.toInt() ?? lowBatteryThreshold;
    final recorderBacklogThreshold = (cuEffective?['recorder_backlog_s'] as num?)?.toInt() ?? severeRecorderBacklogS;
    final phoneBacklogAgeThreshold = (cuEffective?['widget_pending_age_s'] as num?)?.toInt() ??
        (cuEffective?['pending_age_s'] as num?)?.toInt() ??
        severePhoneBacklogAgeS;

    // Anomaly-only battery evaluation: hidden when battery > threshold and charging normally.
    final rawBattery = connected ? (hw['battery'] as num?)?.toInt() : null;
    final rawMv = connected ? (hw['mv'] as num?)?.toInt() : null;
    final chargeAnom = connected && isChargeAnomaly(charge: hw['charge'], battery: rawBattery, mv: rawMv);
    final lowBatt = rawBattery != null && rawBattery <= lowBattThreshold;

    // Anomaly-only backlog / upload evaluation (aligned with GlanceModel thresholds).
    final note = status['note'] is Map ? status['note'] as Map : null;
    final noteCode = note?['code'] as String?;
    final uploadHaltedAt = (status['uploadHaltedAt'] as num?)?.toInt() ?? 0;
    final uploadFails = (status['uploadFails'] as num?)?.toInt() ?? 0;
    final pending = (status['pending'] as num?)?.toInt() ?? 0;
    final oldestMs = (status['oldestQueued'] as num?)?.toInt() ?? (status['oldest'] as num?)?.toInt() ?? 0;
    final pendingAgeS = pending > 0 && oldestMs > 0 ? ((nowMs - oldestMs) ~/ 1000).clamp(0, 1 << 30) : 0;

    final y = syncSpec(status);
    final deferred = y.held != null || y.phase == 'stuck';
    int behindS = 0;
    if (y.owedS > 0) {
      behindS = y.owedS.toInt();
    } else if (y.totalKb > y.doneKb) {
      final leftKb = (y.totalKb - y.doneKb).toInt();
      final eta = y.etaS?.toInt() ?? 0;
      behindS = eta > 0 ? eta : (leftKb * 2 ~/ 5);
    }

    bool backlogSevere = false;
    String? backlogCode;
    int backlogMinutes = 0;
    int backlogPieces = 0;

    const blockedCodes = {'uploadUnauthorized', 'uploadRefused', 'endFailed', 'archiveFailed', 'rejected'};
    if (uploadHaltedAt > 0 || (noteCode != null && blockedCodes.contains(noteCode))) {
      backlogSevere = true;
      backlogCode = 'uploadBlocked';
    } else if (uploadFails >= uploadFailThreshold) {
      backlogSevere = true;
      backlogCode = 'uploadFailing';
    } else if (!deferred && behindS >= recorderBacklogThreshold) {
      backlogSevere = true;
      backlogCode = 'recorderBacklog';
      backlogMinutes = (behindS + 30) ~/ 60;
    } else if (pending > 0 && pendingAgeS >= phoneBacklogAgeThreshold) {
      backlogSevere = true;
      backlogCode = 'phoneBacklog';
      backlogMinutes = (pendingAgeS + 30) ~/ 60;
      backlogPieces = pending;
    }

    // Today's recorded seconds: whenever native supplies `todayS` (even 0, e.g. right after
    // midnight rollover or before recording), use native's true recorded duration directly rather
    // than taking max with server `speech_s`.
    final hasLocalToday = status['todayS'] is num;
    final int todaySeconds;
    if (hasLocalToday) {
      todaySeconds = (status['todayS'] as num).toInt();
    } else {
      final prevSameDay = previous != null &&
          previous.signedIn &&
          previous.updatedAtMs > 0 &&
          widgetLocalDayKey(previous.updatedAtMs) == widgetLocalDayKey(nowMs);
      todaySeconds = serverTodaySeconds ?? (prevSameDay ? previous.todaySeconds : 0);
    }

    // Conversations and content update timestamp:
    // ONLY advance `updatedAtMs` when fresh data was actually fetched (`contentUpdatedAtMs`);
    // while offline (`conversations == null`), preserve previous same-account content and timestamp.
    final List<WidgetConversation> recent;
    final WidgetConversation? current;
    final int effectiveUpdatedAtMs;
    if (conversations != null) {
      recent = conversations.take(maxRecentConversations).toList(growable: false);
      current = recent.isNotEmpty ? recent.first : null;
      effectiveUpdatedAtMs = (contentUpdatedAtMs != null && contentUpdatedAtMs > 0) ? contentUpdatedAtMs : nowMs;
    } else if (previous != null && previous.signedIn) {
      recent = previous.recent;
      current = previous.current;
      effectiveUpdatedAtMs = (contentUpdatedAtMs != null && contentUpdatedAtMs > 0)
          ? contentUpdatedAtMs
          : previous.updatedAtMs;
    } else {
      recent = const [];
      current = null;
      effectiveUpdatedAtMs = (contentUpdatedAtMs != null && contentUpdatedAtMs > 0) ? contentUpdatedAtMs : 0;
    }

    // Keep feedback briefly (30 s) so user sees why a toggle was rejected (e.g. bean disconnected).
    String? feedback = actionFeedback;
    int feedbackAt = actionFeedbackAtMs;
    if (feedback == null && previous != null && previous.signedIn && previous.actionFeedback != null) {
      if (nowMs - previous.actionFeedbackAtMs < 30000) {
        feedback = previous.actionFeedback;
        feedbackAt = previous.actionFeedbackAtMs;
      }
    }

    return WidgetSnapshot(
      signedIn: true,
      updatedAtMs: effectiveUpdatedAtMs,
      recordingState: recordingState,
      source: ble ? 'ble' : 'mic',
      deviceKind: deviceKind,
      deviceName: effectiveName?.isNotEmpty == true ? effectiveName : null,
      connected: connected,
      todaySeconds: todaySeconds < 0 ? 0 : todaySeconds,
      lowBattery: lowBatt,
      batteryPercent: (lowBatt || chargeAnom) ? rawBattery : null,
      chargeAnomaly: chargeAnom,
      backlogSevere: backlogSevere,
      backlogCode: backlogCode,
      backlogMinutes: backlogMinutes,
      backlogPieces: backlogPieces,
      actionFeedback: feedback,
      actionFeedbackAtMs: feedback != null ? (feedbackAt > 0 ? feedbackAt : nowMs) : 0,
      current: current,
      recent: recent,
    );
  }

  Map<String, Object?> toJson() => {
        'v': v,
        'signedIn': signedIn,
        'updatedAtMs': updatedAtMs,
        'recordingState': recordingState.name,
        'source': source,
        'deviceKind': deviceKind,
        'deviceName': deviceName,
        'connected': connected,
        'todaySeconds': todaySeconds,
        'lowBattery': lowBattery,
        'batteryPercent': batteryPercent,
        'chargeAnomaly': chargeAnomaly,
        'backlogSevere': backlogSevere,
        'backlogCode': backlogCode,
        'backlogMinutes': backlogMinutes,
        'backlogPieces': backlogPieces,
        'actionFeedback': actionFeedback,
        'actionFeedbackAtMs': actionFeedbackAtMs,
        'current': current?.toJson(),
        'recent': [for (final item in recent) item.toJson()],
      };

  String encode() => jsonEncode(toJson());

  static WidgetSnapshot? decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final map = jsonDecode(raw);
      return fromJson(map);
    } catch (_) {
      return null;
    }
  }

  static WidgetSnapshot? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final signedIn = raw['signedIn'] == true;
    final updatedAtMs = (raw['updatedAtMs'] as num?)?.toInt() ?? 0;
    if (!signedIn) {
      return WidgetSnapshot.signedOut(updatedAtMs: updatedAtMs);
    }
    final recent = <WidgetConversation>[];
    if (raw['recent'] is List) {
      for (final item in raw['recent'] as List) {
        final parsed = WidgetConversation.fromJson(item);
        if (parsed != null) recent.add(parsed);
        if (recent.length >= maxRecentConversations) break;
      }
    }
    final current = WidgetConversation.fromJson(raw['current']) ?? (recent.isNotEmpty ? recent.first : null);
    final source = raw['source'] == 'ble' ? 'ble' : 'mic';
    final deviceKind = switch (raw['deviceKind']) {
      'bean' => 'bean',
      'lr' => 'lr',
      _ => source == 'ble' ? 'lr' : 'mic',
    };
    return WidgetSnapshot(
      v: (raw['v'] as num?)?.toInt() ?? schemaVersion,
      signedIn: true,
      updatedAtMs: updatedAtMs,
      recordingState: WidgetRecordingState.parse(raw['recordingState']),
      source: source,
      deviceKind: deviceKind,
      deviceName: (raw['deviceName'] as String?)?.trim().isNotEmpty == true ? (raw['deviceName'] as String).trim() : null,
      connected: raw['connected'] == true,
      todaySeconds: ((raw['todaySeconds'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30),
      lowBattery: raw['lowBattery'] == true,
      batteryPercent: (raw['batteryPercent'] as num?)?.toInt(),
      chargeAnomaly: raw['chargeAnomaly'] == true,
      backlogSevere: raw['backlogSevere'] == true,
      backlogCode: raw['backlogCode'] as String?,
      backlogMinutes: ((raw['backlogMinutes'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30),
      backlogPieces: ((raw['backlogPieces'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30),
      actionFeedback: cleanWidgetText(raw['actionFeedback']),
      actionFeedbackAtMs: (raw['actionFeedbackAtMs'] as num?)?.toInt() ?? 0,
      current: current,
      recent: recent,
    );
  }
}

/// Fetches today's conversations and active live topics from existing read-only server endpoints
/// (`GET /api/conversations` and `GET /api/live`), with no extra server endpoints required.
class WidgetServerData {
  final List<WidgetConversation> conversations;
  final int serverTodaySeconds;

  const WidgetServerData({
    required this.conversations,
    required this.serverTodaySeconds,
  });

  /// Parses raw JSON bodies of `GET /api/conversations` and optional `GET /api/live`.
  /// In multi-device setups, an ongoing conversation ONLY matches a `/api/live` topic from the
  /// exact same `device` — never borrowing another device's topic.
  static WidgetServerData parse(Object? conversationsJson, {Object? liveJson}) {
    final liveTopicByDevice = <String, String>{};
    if (liveJson is List) {
      for (final item in liveJson) {
        if (item is! Map) continue;
        final dev = (item['device'] as String?)?.trim() ?? '';
        if (dev.isEmpty) continue;
        final topics = item['topics'];
        if (topics is List && topics.isNotEmpty && topics.last is Map) {
          final topic = cleanWidgetText((topics.last as Map)['title']);
          if (topic != null) {
            liveTopicByDevice[dev] = topic;
          }
        }
      }
    }

    final parsed = <WidgetConversation>[];
    var totalSpeechS = 0.0;
    if (conversationsJson is List) {
      for (final raw in conversationsJson) {
        if (raw is! Map) continue;
        final speech = (raw['speech_s'] as num?)?.toDouble() ?? 0.0;
        if (speech > 0) totalSpeechS += speech;
        final dev = (raw['device'] as String?)?.trim() ?? '';
        final fallbackTopic = dev.isNotEmpty ? liveTopicByDevice[dev] : null;
        final item = WidgetConversation.fromServerConversation(raw, fallbackTopic: fallbackTopic);
        if (item != null) parsed.add(item);
      }
    }

    // Newest first (ongoing conversations prioritized, then by updatedAtMs descending).
    parsed.sort((a, b) {
      if (a.ongoing != b.ongoing) return a.ongoing ? -1 : 1;
      return b.updatedAtMs.compareTo(a.updatedAtMs);
    });

    return WidgetServerData(
      conversations: parsed.take(WidgetSnapshot.maxRecentConversations).toList(growable: false),
      serverTodaySeconds: totalSpeechS.round(),
    );
  }
}

/// Account-scoped persistent cache for the last successfully fetched widget snapshot so offline
/// cold starts never overwrite a same-account native snapshot with an empty list.
abstract class WidgetLocalCache {
  Future<WidgetSnapshot?> loadForOwner(String ownerKey);
  Future<void> saveForOwner(String ownerKey, WidgetSnapshot snapshot);
  Future<void> clear();
}

class PrefsWidgetLocalCache implements WidgetLocalCache {
  static const _ownerKeyPref = 'widget_cache_owner_v1';
  static const _snapshotPref = 'widget_cache_snapshot_v1';

  @override
  Future<WidgetSnapshot?> loadForOwner(String ownerKey) async {
    if (ownerKey.trim().isEmpty) return null;
    try {
      final p = await SharedPreferences.getInstance();
      final savedOwner = p.getString(_ownerKeyPref);
      if (savedOwner != ownerKey) {
        if (savedOwner != null) await clear();
        return null;
      }
      final parsed = WidgetSnapshot.decode(p.getString(_snapshotPref));
      return parsed?.signedIn == true ? parsed : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> saveForOwner(String ownerKey, WidgetSnapshot snapshot) async {
    if (ownerKey.trim().isEmpty || !snapshot.signedIn) return;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_ownerKeyPref, ownerKey);
      await p.setString(_snapshotPref, snapshot.encode());
    } catch (_) {}
  }

  @override
  Future<void> clear() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove(_ownerKeyPref);
      await p.remove(_snapshotPref);
    } catch (_) {}
  }
}

typedef WidgetSnapshotPush = Future<void> Function(String json);
typedef WidgetSnapshotClear = Future<void> Function();

/// Coordinates fetching today's conversations, merging with native recording status, pushing snapshots
/// to iOS WidgetKit / Android AppWidget, preserving offline cache per-account, and immediately
/// freezing & clearing on logout or server switch.
class HomeWidgetController {
  final WidgetSnapshotPush _push;
  final WidgetSnapshotClear _clearNative;
  final WidgetSnapshotClear _unfreezeNative;
  final http.Client Function() _clientFactory;
  final int Function() _nowMs;
  final WidgetLocalCache _cache;

  WidgetSnapshot? _lastSnapshot;
  String? _lastEncoded;
  List<WidgetConversation>? _cachedConversations;
  int? _cachedServerTodaySeconds;
  String? _cachedServerDayKey;
  int _lastContentUpdatedAtMs = 0;
  int _lastFetchMs = 0;
  int _epoch = 0;
  bool _frozen = false;
  String? _activeOwnerKey;
  bool _hasServerHydrated = false;

  HomeWidgetController({
    WidgetSnapshotPush? push,
    WidgetSnapshotClear? clearNative,
    WidgetSnapshotClear? unfreezeNative,
    http.Client Function()? clientFactory,
    int Function()? nowMs,
    WidgetLocalCache? cache,
  })  : _push = push ?? Recorder.updateWidgetSnapshot,
        _clearNative = clearNative ?? Recorder.clearWidgetSnapshot,
        _unfreezeNative = unfreezeNative ?? (clearNative != null ? _noopClear : Recorder.unfreezeWidgetSnapshot),
        _clientFactory = clientFactory ?? http.Client.new,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
        _cache = cache ?? PrefsWidgetLocalCache();

  static Future<void> _noopClear() async {}

  WidgetSnapshot? get lastSnapshot => _lastSnapshot;
  bool get isFrozen => _frozen;

  /// Binds this controller to [ownerKey], unfreezes writes, and restores any persisted same-account
  /// snapshot so offline cold starts retain prior conversations and their original timestamp.
  Future<void> activateSession(String? ownerKey) async {
    final normalized = ownerKey?.trim() ?? '';
    _epoch++;
    final epoch = _epoch;
    _frozen = false;
    if (normalized.isEmpty) {
      await clear();
      return;
    }
    await _unfreezeNative();
    if (epoch != _epoch || _frozen) return;
    if (_activeOwnerKey != normalized) {
      _activeOwnerKey = normalized;
      _cachedConversations = null;
      _cachedServerTodaySeconds = null;
      _cachedServerDayKey = null;
      _lastContentUpdatedAtMs = 0;
      _lastFetchMs = 0;
      _lastSnapshot = null;
      _lastEncoded = null;
      _hasServerHydrated = false;
    }
    final restored = await _cache.loadForOwner(normalized);
    if (epoch != _epoch || _frozen || _activeOwnerKey != normalized) return;
    if (restored != null && restored.signedIn) {
      _lastSnapshot = restored;
      _cachedConversations = restored.recent;
      _lastContentUpdatedAtMs = restored.updatedAtMs;
      _hasServerHydrated = true;
      if (restored.updatedAtMs > 0 &&
          widgetLocalDayKey(restored.updatedAtMs) == widgetLocalDayKey(_nowMs())) {
        _cachedServerTodaySeconds = restored.todaySeconds;
        _cachedServerDayKey = widgetLocalDayKey(restored.updatedAtMs);
      }
    }
  }

  /// Immediately freezes all further widget writes, bumps epoch to drop in-flight fetches, deletes
  /// persisted account cache, and clears native shared storage before awaiting slow stop/signOut.
  Future<void> freezeAndClear() async {
    _frozen = true;
    await _clearInternal();
  }

  /// Immediately clears in-memory caches, persisted cache, and native shared widget storage
  /// and invalidates any in-flight fetches so old account data can never reappear.
  Future<void> clear() async {
    await _clearInternal();
  }

  Future<void> _clearInternal() async {
    _epoch++;
    _activeOwnerKey = null;
    _cachedConversations = null;
    _cachedServerTodaySeconds = null;
    _cachedServerDayKey = null;
    _lastContentUpdatedAtMs = 0;
    _lastFetchMs = 0;
    _hasServerHydrated = false;
    final empty = WidgetSnapshot.signedOut(updatedAtMs: _nowMs());
    _lastSnapshot = empty;
    _lastEncoded = empty.encode();
    await _cache.clear();
    await _clearNative();
  }

  /// Fetches today's conversations from `GET /api/conversations` (+ optional `GET /api/live`),
  /// then pushes the updated snapshot. Drops the result if [stillCurrent] turns false, frozen, or cleared.
  Future<void> refreshFromServer({
    required Settings settings,
    required Map status,
    required String? boundName,
    required bool Function() stillCurrent,
    bool force = false,
    Duration minInterval = const Duration(seconds: 45),
  }) async {
    if (_frozen || !stillCurrent() || !validServer(settings.server) || settings.token.trim().isEmpty) return;
    final now = _nowMs();
    if (!force && _lastFetchMs > 0 && now - _lastFetchMs < minInterval.inMilliseconds) return;
    final epoch = _epoch;
    final owner = _activeOwnerKey;
    final server = settings.server.trim().replaceFirst(RegExp(r'/+$'), '');
    final bearer = settings.token.trim();
    _lastFetchMs = now;

    final client = _clientFactory();
    try {
      final headers = {'Authorization': 'Bearer $bearer'};
      final convRes = await client
          .get(Uri.parse('$server/api/conversations'), headers: headers)
          .timeout(const Duration(seconds: 10));
      if (_frozen || !stillCurrent() || epoch != _epoch) return;
      if (convRes.statusCode != HttpStatus.ok) {
        // Offline / server error: never overwrite an unhydrated native snapshot with an empty list,
        // and never advance updatedAtMs when no fresh content arrived.
        if (_hasServerHydrated) {
          await syncStatus(
            signedIn: true,
            source: settings.source,
            boundName: boundName,
            status: status,
            stillCurrent: stillCurrent,
          );
        }
        return;
      }
      final convJson = jsonDecode(utf8.decode(convRes.bodyBytes));
      Object? liveJson;
      try {
        final liveRes = await client
            .get(Uri.parse('$server/api/live'), headers: headers)
            .timeout(const Duration(seconds: 5));
        if (liveRes.statusCode == HttpStatus.ok) {
          liveJson = jsonDecode(utf8.decode(liveRes.bodyBytes));
        }
      } catch (_) {
        // /api/live is best-effort for same-device ongoing topic enrichment.
      }
      if (_frozen || !stillCurrent() || epoch != _epoch) return;
      final parsed = WidgetServerData.parse(convJson, liveJson: liveJson);
      final fetchedAt = _nowMs();
      _cachedConversations = parsed.conversations;
      _cachedServerTodaySeconds = parsed.serverTodaySeconds;
      _cachedServerDayKey = widgetLocalDayKey(fetchedAt);
      _lastContentUpdatedAtMs = fetchedAt;
      _hasServerHydrated = true;
      await syncStatus(
        signedIn: true,
        source: settings.source,
        boundName: boundName,
        status: status,
        stillCurrent: stillCurrent,
        forcePush: true,
      );
      if (!_frozen && epoch == _epoch && owner != null && owner.isNotEmpty && _lastSnapshot != null) {
        await _cache.saveForOwner(owner, _lastSnapshot!);
      }
    } catch (_) {
      if (_frozen || !stillCurrent() || epoch != _epoch) return;
      // Offline cold start with no cached data yet: keep existing same-account native snapshot intact.
      if (_hasServerHydrated) {
        await syncStatus(
          signedIn: true,
          source: settings.source,
          boundName: boundName,
          status: status,
          stillCurrent: stillCurrent,
        );
      }
    } finally {
      client.close();
    }
  }

  /// Recomputes and pushes the widget snapshot from current native [status] and cached server conversations.
  Future<void> syncStatus({
    required bool signedIn,
    required String source,
    required String? boundName,
    required Map status,
    required bool Function() stillCurrent,
    String? actionFeedback,
    bool forcePush = false,
  }) async {
    if (_frozen || !stillCurrent()) return;
    if (!signedIn) {
      await clear();
      return;
    }
    // On an offline cold start before any cache or server fetch succeeded, avoid clobbering native's
    // existing same-account conversation cache with an empty list unless explicit feedback/force is set.
    if (!_hasServerHydrated && actionFeedback == null && !forcePush) return;

    final epoch = _epoch;
    final now = _nowMs();
    final todayKey = widgetLocalDayKey(now);
    final effectiveServerToday = (_cachedServerDayKey == todayKey) ? _cachedServerTodaySeconds : 0;

    final snapshot = WidgetSnapshot.fromStatusAndConversations(
      signedIn: true,
      source: source,
      boundName: boundName,
      status: status,
      nowMs: now,
      conversations: _hasServerHydrated ? _cachedConversations : null,
      contentUpdatedAtMs: _lastContentUpdatedAtMs,
      serverTodaySeconds: effectiveServerToday,
      previous: _lastSnapshot,
      actionFeedback: actionFeedback,
      actionFeedbackAtMs: actionFeedback != null ? now : 0,
    );
    if (_frozen || !stillCurrent() || epoch != _epoch) return;
    final encoded = snapshot.encode();
    if (!forcePush && _sameVisiblePayload(_lastSnapshot, snapshot)) return;
    _lastSnapshot = snapshot;
    _lastEncoded = encoded;
    await _push(encoded);
  }

  static bool _sameVisiblePayload(WidgetSnapshot? a, WidgetSnapshot b) {
    if (a == null) return false;
    return jsonEncode(a.toJson()) == jsonEncode(b.toJson());
  }

  String? get lastEncoded => _lastEncoded;
}
