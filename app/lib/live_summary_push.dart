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
  final StreamController<PushTokenEvent> _tokenRevokedController = StreamController<PushTokenEvent>.broadcast();
  final Set<PushGlanceListener> _glanceListeners = <PushGlanceListener>{};
  final Set<PushAccountClearListener> _accountClearListeners = <PushAccountClearListener>{};
  final Map<String, PushTokenEvent> _cachedTokens = <String, PushTokenEvent>{};
  final Set<String> _revokedActivityIds = <String>{};
  int _activityClearEpoch = 0;
  int _glanceEpoch = 0;
  bool _glanceEnabled = false;

  bool get glanceEnabled => _glanceEnabled;

  /// Broadcast stream of revoked activity-scoped `apns_live_update` token events for downstream plugins.
  Stream<PushTokenEvent> get onTokenRevoked => _tokenRevokedController.stream;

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

  void _markActivityRevoked(String? activityId) {
    final id = activityId?.trim() ?? '';
    if (id.isEmpty) return;
    _revokedActivityIds.remove(id);
    _revokedActivityIds.add(id);
    while (_revokedActivityIds.length > 128) {
      _revokedActivityIds.remove(_revokedActivityIds.first);
    }
  }

  bool _isRevokedActivity(PushTokenEvent event) {
    if (!event.isActivityScoped) return false;
    final id = event.activityId;
    return id != null && _revokedActivityIds.contains(id);
  }

  Future<PushTokenEvent?> onNativeTokenEvent(
    Map<Object?, Object?> raw, {
    String? defaultDeviceId,
    String? defaultAppVersion,
    bool Function()? stillCurrent,
    int? expectedActivityEpoch,
  }) async {
    if (stillCurrent?.call() == false) return null;
    final event = PushTokenEvent.fromMap(
      raw,
      defaultDeviceId: defaultDeviceId,
      defaultAppVersion: defaultAppVersion,
    );
    if (event == null) return null;
    bool invalidNow() =>
        stillCurrent?.call() == false ||
        _isRevokedActivity(event) ||
        (event.isActivityScoped &&
            expectedActivityEpoch != null &&
            _activityClearEpoch != expectedActivityEpoch);
    if (invalidNow()) return null;
    _cachedTokens[event.cacheKey] = event;
    for (final listener in List<PushTokenListener>.of(_tokenListeners)) {
      if (invalidNow()) return null;
      await _invokeSafe(() => listener(event));
      if (invalidNow()) return null;
    }
    return invalidNow() ? null : event;
  }

  /// Handles native notification that an activity-scoped `apns_live_update` token ended.
  /// Marks the `activity_id` revoked so concurrent snapshot pulls or late deliveries cannot resurrect it,
  /// while keeping device-level tokens (`apns_live_start`, `fcm`) intact.
  Future<List<PushTokenEvent>> onNativeTokenRevoked(Map<Object?, Object?> raw) async {
    final actId = PushTokenEvent._nonEmptyString(raw['activity_id']);
    final tok = PushTokenEvent._nonEmptyString(raw['token']);
    _markActivityRevoked(actId);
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
      final ev = _cachedTokens.remove(k);
      _markActivityRevoked(ev?.activityId);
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
      if (_tokenRevokedController.hasListener) {
        _tokenRevokedController.add(ev);
      }
      for (final listener in List<PushTokenRevokedListener>.of(_tokenRevokedListeners)) {
        await _invokeSafe(() => listener(ev));
      }
    }
    return removed;
  }

  /// Removes all activity-scoped `apns_live_update` tokens while preserving device-level
  /// `apns_live_start` and `fcm` tokens.
  Future<List<PushTokenEvent>> clearActivityUpdateTokens() async {
    _activityClearEpoch++;
    final removed = <PushTokenEvent>[];
    final keys = _cachedTokens.entries
        .where((e) => e.value.isActivityScoped)
        .map((e) => e.key)
        .toList(growable: false);
    for (final key in keys) {
      final ev = _cachedTokens.remove(key);
      if (ev != null) {
        _markActivityRevoked(ev.activityId);
        removed.add(ev);
      }
    }
    for (final ev in removed) {
      if (_tokenRevokedController.hasListener) {
        _tokenRevokedController.add(ev);
      }
      for (final listener in List<PushTokenRevokedListener>.of(_tokenRevokedListeners)) {
        await _invokeSafe(() => listener(ev));
      }
    }
    return removed;
  }

  /// Pull any native push tokens generated before Flutter attached (e.g. cold-start APNs/FCM tokens).
  /// Drops stale results immediately when [stillCurrent] turns false or an activity token is revoked
  /// while the snapshot is being fetched or iterated.
  Future<List<PushTokenEvent>> syncFromNative({
    String? deviceId,
    String? appVersion,
    bool Function()? stillCurrent,
  }) async {
    if (stillCurrent?.call() == false) return const [];
    final snapshotEpoch = _activityClearEpoch;
    final rawList = await Recorder.pushTokens();
    if (stillCurrent?.call() == false) return const [];
    final events = <PushTokenEvent>[];
    for (final raw in rawList) {
      if (stillCurrent?.call() == false) return const [];
      final candidate = PushTokenEvent.fromMap(
        raw,
        defaultDeviceId: deviceId,
        defaultAppVersion: appVersion,
      );
      if (candidate == null) continue;
      if (candidate.isActivityScoped &&
          (_activityClearEpoch != snapshotEpoch || _isRevokedActivity(candidate))) {
        continue;
      }
      final parsed = await onNativeTokenEvent(
        raw,
        defaultDeviceId: deviceId,
        defaultAppVersion: appVersion,
        stillCurrent: stillCurrent,
        expectedActivityEpoch: snapshotEpoch,
      );
      if (stillCurrent?.call() == false) return const [];
      if (parsed == null) continue;
      if (parsed.isActivityScoped &&
          (_activityClearEpoch != snapshotEpoch || _isRevokedActivity(parsed))) {
        continue;
      }
      events.add(parsed);
    }
    if (stillCurrent?.call() == false) return const [];
    events.removeWhere(
      (e) => e.isActivityScoped && (_activityClearEpoch != snapshotEpoch || _isRevokedActivity(e)),
    );
    return events;
  }

  Future<void> notifyGlanceChanged(bool enabled, {bool Function()? stillCurrent}) async {
    if (stillCurrent?.call() == false) return;
    final epoch = ++_glanceEpoch;
    _glanceEnabled = enabled;
    if (!enabled) {
      await clearActivityUpdateTokens();
      if (stillCurrent?.call() == false || _glanceEpoch != epoch) return;
    }
    for (final listener in List<PushGlanceListener>.of(_glanceListeners)) {
      if (stillCurrent?.call() == false || _glanceEpoch != epoch) return;
      await _invokeSafe(() => listener(enabled));
      if (stillCurrent?.call() == false || _glanceEpoch != epoch) return;
    }
  }

  Future<void> notifyAccountCleared() async {
    _glanceEpoch++;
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
    _revokedActivityIds.clear();
    _activityClearEpoch = 0;
    _glanceEpoch = 0;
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
