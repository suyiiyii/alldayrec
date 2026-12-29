// Pluggable client bridge for silent live-summary push tokens and lifecycle hooks.
import 'dart:async';

import 'recorder.dart';

/// Unified native push token event emitted by iOS ActivityKit or Android FCM adapters.
///
/// Field names match the cross-repo contract:
/// `platform`, `kind`, `token`, `activity_id`, `device_id`, `app_version`.
class PushTokenEvent {
  static const validPlatforms = {'ios', 'android'};
  static const validKinds = {'apns_live_start', 'apns_live_update', 'fcm'};

  final String platform;
  final String kind;
  final String token;
  final String? activityId;
  final String? deviceId;
  final String? appVersion;

  const PushTokenEvent({
    required this.platform,
    required this.kind,
    required this.token,
    this.activityId,
    this.deviceId,
    this.appVersion,
  });

  String get cacheKey =>
      kind == 'apns_live_update' && activityId != null && activityId!.isNotEmpty
          ? '$platform:$kind:$activityId'
          : '$platform:$kind';

  bool get isActivityScoped => kind == 'apns_live_update';

  static String? _nonEmptyString(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static PushTokenEvent? fromMap(
    Map<Object?, Object?> raw, {
    String? defaultDeviceId,
    String? defaultAppVersion,
  }) {
    final platform = _nonEmptyString(raw['platform'])?.toLowerCase();
    final kind = _nonEmptyString(raw['kind']);
    final value = _nonEmptyString(raw['token']);
    if (platform == null || !validPlatforms.contains(platform)) return null;
    if (kind == null || !validKinds.contains(kind)) return null;
    if (value == null) return null;
    return PushTokenEvent(
      platform: platform,
      kind: kind,
      token: value,
      activityId: _nonEmptyString(raw['activity_id']),
      deviceId: _nonEmptyString(raw['device_id']) ?? _nonEmptyString(defaultDeviceId),
      appVersion: _nonEmptyString(raw['app_version']) ?? _nonEmptyString(defaultAppVersion),
    );
  }

  Map<String, Object?> toJson() => {
        'platform': platform,
        'kind': kind,
        'token': token,
        if (activityId != null) 'activity_id': activityId,
        if (deviceId != null) 'device_id': deviceId,
        if (appVersion != null) 'app_version': appVersion,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PushTokenEvent &&
          platform == other.platform &&
          kind == other.kind &&
          token == other.token &&
          activityId == other.activityId &&
          deviceId == other.deviceId &&
          appVersion == other.appVersion;

  @override
  int get hashCode => Object.hash(platform, kind, token, activityId, deviceId, appVersion);

  @override
  String toString() =>
      'PushTokenEvent(platform: $platform, kind: $kind, tokenLen: ${token.length}, activityId: $activityId)';
}

typedef PushTokenListener = FutureOr<void> Function(PushTokenEvent event);
typedef PushTokenRevokedListener = FutureOr<void> Function(PushTokenEvent event);
typedef PushGlanceListener = FutureOr<void> Function(bool enabled);
typedef PushAccountClearListener = FutureOr<void> Function();

/// Process-wide pluggable registry bridging native silent-push token updates to optional
/// distribution plugins without coupling any push backend or credentials into the open-source app.
class LiveSummaryPushBridge {
  static final LiveSummaryPushBridge instance = LiveSummaryPushBridge._();

  LiveSummaryPushBridge._();

  /// Isolated instance for unit tests.
  LiveSummaryPushBridge.forTest();

  final Set<PushTokenListener> _tokenListeners = <PushTokenListener>{};
  final Set<PushTokenRevokedListener> _tokenRevokedListeners = <PushTokenRevokedListener>{};
  final Set<PushGlanceListener> _glanceListeners = <PushGlanceListener>{};
  final Set<PushAccountClearListener> _accountClearListeners = <PushAccountClearListener>{};
  final Map<String, PushTokenEvent> _cachedTokens = <String, PushTokenEvent>{};
  bool _glanceEnabled = false;

  bool get glanceEnabled => _glanceEnabled;

  Map<String, PushTokenEvent> get cachedTokens => Map<String, PushTokenEvent>.unmodifiable(_cachedTokens);

  void addTokenListener(PushTokenListener listener, {bool replayCached = false}) {
    _tokenListeners.add(listener);
    if (replayCached) {
      for (final event in _cachedTokens.values.toList(growable: false)) {
        _invokeSafe(() => listener(event));
      }
    }
  }

  void removeTokenListener(PushTokenListener listener) => _tokenListeners.remove(listener);

  void addTokenRevokedListener(PushTokenRevokedListener listener) => _tokenRevokedListeners.add(listener);

  void removeTokenRevokedListener(PushTokenRevokedListener listener) => _tokenRevokedListeners.remove(listener);

  void addGlanceListener(PushGlanceListener listener) => _glanceListeners.add(listener);

  void removeGlanceListener(PushGlanceListener listener) => _glanceListeners.remove(listener);

  void addAccountClearListener(PushAccountClearListener listener) => _accountClearListeners.add(listener);

  void removeAccountClearListener(PushAccountClearListener listener) => _accountClearListeners.remove(listener);

  Future<PushTokenEvent?> onNativeTokenEvent(
    Map<Object?, Object?> raw, {
    String? defaultDeviceId,
    String? defaultAppVersion,
  }) async {
    final event = PushTokenEvent.fromMap(
      raw,
      defaultDeviceId: defaultDeviceId,
      defaultAppVersion: defaultAppVersion,
    );
    if (event == null) return null;
    _cachedTokens[event.cacheKey] = event;
    for (final listener in List<PushTokenListener>.of(_tokenListeners)) {
      await _invokeSafe(() => listener(event));
    }
    return event;
  }

  /// Handles native notification that an activity-scoped `apns_live_update` token ended.
  /// Device-level tokens (`apns_live_start`, `fcm`) are preserved.
  Future<List<PushTokenEvent>> onNativeTokenRevoked(Map<Object?, Object?> raw) async {
    final actId = PushTokenEvent._nonEmptyString(raw['activity_id']);
    final tok = PushTokenEvent._nonEmptyString(raw['token']);
    final removed = <PushTokenEvent>[];
    final keysToRemove = <String>[];
    _cachedTokens.forEach((key, ev) {
      if (!ev.isActivityScoped) return;
      final matchByActivity = actId != null && ev.activityId == actId;
      final matchByToken = tok != null && ev.token == tok;
      if (matchByActivity || matchByToken || (actId == null && tok == null)) {
        keysToRemove.add(key);
        removed.add(ev);
      }
    });
    for (final k in keysToRemove) {
      _cachedTokens.remove(k);
    }
    if (removed.isEmpty && actId != null) {
      final synthetic = PushTokenEvent(
        platform: PushTokenEvent._nonEmptyString(raw['platform'])?.toLowerCase() ?? 'ios',
        kind: 'apns_live_update',
        token: tok ?? '',
        activityId: actId,
      );
      removed.add(synthetic);
    }
    for (final ev in removed) {
      for (final listener in List<PushTokenRevokedListener>.of(_tokenRevokedListeners)) {
        await _invokeSafe(() => listener(ev));
      }
    }
    return removed;
  }

  /// Removes all activity-scoped `apns_live_update` tokens while preserving device-level
  /// `apns_live_start` and `fcm` tokens.
  Future<List<PushTokenEvent>> clearActivityUpdateTokens() async {
    final removed = <PushTokenEvent>[];
    final keys = _cachedTokens.entries
        .where((e) => e.value.isActivityScoped)
        .map((e) => e.key)
        .toList(growable: false);
    for (final key in keys) {
      final ev = _cachedTokens.remove(key);
      if (ev != null) removed.add(ev);
    }
    for (final ev in removed) {
      for (final listener in List<PushTokenRevokedListener>.of(_tokenRevokedListeners)) {
        await _invokeSafe(() => listener(ev));
      }
    }
    return removed;
  }

  /// Pull any native push tokens generated before Flutter attached (e.g. cold-start APNs/FCM tokens).
  /// Drops stale results immediately when [stillCurrent] turns false across async gaps (account switch/logout).
  Future<List<PushTokenEvent>> syncFromNative({
    String? deviceId,
    String? appVersion,
    bool Function()? stillCurrent,
  }) async {
    if (stillCurrent?.call() == false) return const [];
    final rawList = await Recorder.pushTokens();
    if (stillCurrent?.call() == false) return const [];
    final events = <PushTokenEvent>[];
    for (final raw in rawList) {
      if (stillCurrent?.call() == false) return const [];
      final parsed = await onNativeTokenEvent(
        raw,
        defaultDeviceId: deviceId,
        defaultAppVersion: appVersion,
      );
      if (parsed != null) events.add(parsed);
    }
    return events;
  }

  Future<void> notifyGlanceChanged(bool enabled) async {
    _glanceEnabled = enabled;
    if (!enabled) {
      await clearActivityUpdateTokens();
    }
    for (final listener in List<PushGlanceListener>.of(_glanceListeners)) {
      await _invokeSafe(() => listener(enabled));
    }
  }

  Future<void> notifyAccountCleared() async {
    _glanceEnabled = false;
    await clearActivityUpdateTokens();
    for (final listener in List<PushAccountClearListener>.of(_accountClearListeners)) {
      await _invokeSafe(listener);
    }
  }

  void resetForTest() {
    _tokenListeners.clear();
    _tokenRevokedListeners.clear();
    _glanceListeners.clear();
    _accountClearListeners.clear();
    _cachedTokens.clear();
    _glanceEnabled = false;
  }

  static Future<void> _invokeSafe(FutureOr<void> Function() fn) async {
    try {
      await fn();
    } catch (_) {
      // Push plugins must never crash or block the open-source recorder UI.
    }
  }
}
