import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/launcher_models.dart';
import '../platform/desktop_host.dart';
import 'server_api_client.dart';

typedef PairingNowFn = DateTime Function();

/// Manages pending phone pairing requests:
/// - Keeps an active list in the launcher window (works even if OS notifications are disabled)
/// - Emits one macOS/desktop notification per new pairing request
/// - Handles Allow / Reject from either the in-window card or the OS notification action
/// - Automatically expires stale requests after their 2-minute TTL
class PairingController extends ChangeNotifier {
  PairingController({
    required this.apiClient,
    required this.host,
    PairingNowFn? now,
  }) : _now = now ?? DateTime.now {
    _notifSub = host.notificationEvents.listen(_onNotificationEvent);
  }

  final ServerApiClient apiClient;
  final DesktopHost host;
  final PairingNowFn _now;

  StreamSubscription<PairingNotificationEvent>? _notifSub;

  List<PairingRequest> _requests = <PairingRequest>[];
  final Set<String> _notifiedIds = <String>{};
  final Set<String> _busyIds = <String>{};
  bool _endpointSupported = true;
  bool _notificationsGranted = true;
  String? _lastFeedback;
  int _lastPort = 8770;
  String _lastDataDir = '';

  List<PairingRequest> get requests => List<PairingRequest>.unmodifiable(_requests);
  bool get endpointSupported => _endpointSupported;
  bool get notificationsGranted => _notificationsGranted;
  String? get lastFeedback => _lastFeedback;
  bool isBusy(String requestId) => _busyIds.contains(requestId);

  Future<void> initNotificationPermission() async {
    _notificationsGranted = await host.requestNotificationPermission();
    notifyListeners();
  }

  Future<void> poll({
    required int port,
    required String dataDir,
  }) async {
    _lastPort = port;
    _lastDataDir = dataDir;
    final res = await apiClient.fetchPendingPairings(
      port: port,
      dataDir: dataDir,
    );
    _endpointSupported = res.supported;
    await reconcileRequests(res.requests);
  }

  /// Updates the active pairing list, sends OS notifications for newly seen requests,
  /// and removes expired or disappeared requests.
  Future<void> reconcileRequests(List<PairingRequest> incoming) async {
    final now = _now();
    final active = incoming.where((r) => !r.isExpired(now)).toList();
    final activeIds = active.map((r) => r.id).toSet();

    // Clear notifications for requests that expired or were handled elsewhere.
    final removed = _notifiedIds.difference(activeIds).toList();
    for (final id in removed) {
      _notifiedIds.remove(id);
      await host.clearPairingNotification(id);
    }

    // Notify OS once per newly arrived pairing request (graceful if OS notifications are off).
    for (final req in active) {
      if (_notifiedIds.add(req.id)) {
        final delivered = await host.showPairingNotification(
          requestId: req.id,
          deviceName: req.deviceName,
          verificationCode: req.formattedCode,
        );
        if (!delivered) {
          _notificationsGranted = false;
        }
      }
    }

    _requests = active;
    notifyListeners();
  }

  /// Prunes expired requests locally between HTTP polls so countdown stays accurate.
  Future<void> pruneExpired() async {
    if (_requests.isEmpty) return;
    final now = _now();
    final remaining = <PairingRequest>[];
    var changed = false;
    for (final req in _requests) {
      if (req.isExpired(now)) {
        changed = true;
        _notifiedIds.remove(req.id);
        await host.clearPairingNotification(req.id);
      } else {
        remaining.add(req);
      }
    }
    if (changed) {
      _requests = remaining;
      notifyListeners();
    }
  }

  Future<bool> approve(
    String requestId, {
    int? port,
    String? dataDir,
  }) async {
    return _decide(
      requestId: requestId,
      allow: true,
      port: port ?? _lastPort,
      dataDir: dataDir ?? _lastDataDir,
    );
  }

  Future<bool> reject(
    String requestId, {
    int? port,
    String? dataDir,
  }) async {
    return _decide(
      requestId: requestId,
      allow: false,
      port: port ?? _lastPort,
      dataDir: dataDir ?? _lastDataDir,
    );
  }

  Future<bool> _decide({
    required String requestId,
    required bool allow,
    required int port,
    required String dataDir,
  }) async {
    if (_busyIds.contains(requestId)) return false;
    _busyIds.add(requestId);
    _lastFeedback = null;
    notifyListeners();

    try {
      PairingRequest? matching;
      for (final req in _requests) {
        if (req.id == requestId) {
          matching = req;
          break;
        }
      }
      final ok = allow
          ? await apiClient.approvePairing(
              port: port,
              dataDir: dataDir,
              requestId: requestId,
              verificationCode: matching?.verificationCode,
            )
          : await apiClient.rejectPairing(
              port: port,
              dataDir: dataDir,
              requestId: requestId,
            );
      if (ok) {
        _requests = _requests.where((r) => r.id != requestId).toList();
        _notifiedIds.remove(requestId);
        await host.clearPairingNotification(requestId);
        _lastFeedback = allow ? '已允许手机连接并下发凭证' : '已拒绝该手机连接请求';
      } else {
        _lastFeedback = '处理配对请求失败，可能已超时失效';
      }
      return ok;
    } catch (_) {
      _lastFeedback = '无法联系本地服务端处理配对请求';
      return false;
    } finally {
      _busyIds.remove(requestId);
      notifyListeners();
    }
  }

  void clearFeedback() {
    if (_lastFeedback != null) {
      _lastFeedback = null;
      notifyListeners();
    }
  }

  Future<void> clearAll() async {
    for (final id in _notifiedIds.toList()) {
      await host.clearPairingNotification(id);
    }
    _notifiedIds.clear();
    _requests = <PairingRequest>[];
    notifyListeners();
  }

  void _onNotificationEvent(PairingNotificationEvent event) {
    switch (event.action) {
      case PairingNotificationAction.allow:
        unawaited(approve(event.requestId));
        break;
      case PairingNotificationAction.reject:
        unawaited(reject(event.requestId));
        break;
      case PairingNotificationAction.open:
        unawaited(host.showWindow());
        break;
    }
  }

  @override
  void dispose() {
    unawaited(_notifSub?.cancel());
    super.dispose();
  }
}
