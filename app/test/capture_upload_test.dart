import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/home_widget.dart';
import 'package:live_record/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final previous = HttpOverrides.current;

  setUp(() {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() => HttpOverrides.global = previous);

  group('Slices.fetch capture_upload delivery', () {
    test('delivers capture_upload snapshot and requestedAtMs from /api/client-config', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final settings = Settings()
        ..server = 'http://${server.address.address}:${server.port}'
        ..token = 'tok';

      Map<String, dynamic>? received;
      int? receivedAt;
      final before = DateTime.now().millisecondsSinceEpoch;
      final reqFuture = server.first;
      final fetchFuture = Slices.fetch(
        settings,
        onCaptureUpload: (raw, reqAt) {
          received = raw;
          receivedAt = reqAt;
        },
      );
      final req = await reqFuture.timeout(const Duration(seconds: 5));
      req.response.write(jsonEncode({
        'slice': {'foreground': 2, 'background': 20, 'screenOff': 60},
        'capture_upload': {'batch_max': 12, 'pause_s': 600, 'read_timeout_s': 180},
      }));
      await req.response.close();
      final slices = await fetchFuture;
      final after = DateTime.now().millisecondsSinceEpoch;

      expect(slices, {'foreground': 2, 'background': 20, 'screenOff': 60});
      expect(received, {'batch_max': 12, 'pause_s': 600, 'read_timeout_s': 180});
      expect(receivedAt, isNotNull);
      expect(receivedAt! >= before && receivedAt! <= after, isTrue);
    });

    test('delivers null when old server omits capture_upload so native restores defaults', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final settings = Settings()
        ..server = 'http://${server.address.address}:${server.port}'
        ..token = 'tok';

      var called = false;
      Map<String, dynamic>? received = {'stale': 1};
      final reqFuture = server.first;
      final fetchFuture = Slices.fetch(
        settings,
        onCaptureUpload: (raw, _) {
          called = true;
          received = raw;
        },
      );
      final req = await reqFuture.timeout(const Duration(seconds: 5));
      req.response.write(jsonEncode({
        'slice': {'foreground': 1, 'background': 20, 'screenOff': 60},
      }));
      await req.response.close();
      await fetchFuture;

      expect(called, isTrue);
      expect(received, isNull);
    });

    test('delivers capture_upload independently even when slice is malformed', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final settings = Settings()
        ..server = 'http://${server.address.address}:${server.port}'
        ..token = 'tok';

      Map<String, dynamic>? received;
      final reqFuture = server.first;
      final fetchFuture = Slices.fetch(
        settings,
        onCaptureUpload: (raw, _) => received = raw,
      );
      final req = await reqFuture.timeout(const Duration(seconds: 5));
      req.response.write(jsonEncode({
        'slice': {'foreground': 0, 'background': 0, 'screenOff': 0},
        'capture_upload': {'batch_max': 8},
      }));
      await req.response.close();
      final slices = await fetchFuture;

      expect(slices, isNull);
      expect(received, {'batch_max': 8});
    });

    test('drops capture_upload if session changes before response arrives', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final settings = Settings()
        ..server = 'http://${server.address.address}:${server.port}'
        ..token = 'tok';

      var called = false;
      var current = true;
      final reqFuture = server.first;
      final fetchFuture = Slices.fetch(
        settings,
        stillCurrent: () => current,
        onCaptureUpload: (_, _) => called = true,
      );
      final req = await reqFuture.timeout(const Duration(seconds: 5));
      current = false;
      req.response.write(jsonEncode({
        'slice': {'foreground': 1, 'background': 20, 'screenOff': 60},
        'capture_upload': {'batch_max': 8},
      }));
      await req.response.close();
      await fetchFuture;

      expect(called, isFalse);
    });
  });

  group('WidgetSnapshot capture_upload alert thresholds', () {
    const nowMs = 1_800_000_000_000;

    test('uses custom low_battery_pct, recorder_backlog_s, and widget_pending_age_s from status', () {
      // Custom low_battery_pct=30 flags 25% battery as low
      final lowSnap = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        nowMs: nowMs,
        status: {
          'running': true,
          'connected': true,
          'hw': {'battery': 25, 'recording': true},
          'captureUpload': {
            'effective': {
              'low_battery_pct': 30,
              'recorder_backlog_s': 600,
              'pending_age_s': 120,
              'widget_pending_age_s': 180,
            },
            'fallback': false,
          },
        },
      );
      expect(lowSnap.lowBattery, isTrue);
      expect(lowSnap.batteryPercent, 25);

      // Custom widget_pending_age_s=180 triggers phoneBacklog at 180 s (not at 150 s)
      final calmQueue = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        nowMs: nowMs,
        status: {
          'running': true,
          'pending': 2,
          'oldestQueued': nowMs - 150 * 1000,
          'captureUpload': {
            'effective': {'pending_age_s': 120, 'widget_pending_age_s': 180},
            'fallback': false,
          },
        },
      );
      expect(calmQueue.backlogSevere, isFalse);

      final warnQueue = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        nowMs: nowMs,
        status: {
          'running': true,
          'pending': 2,
          'oldestQueued': nowMs - 180 * 1000,
          'captureUpload': {
            'effective': {'pending_age_s': 120, 'widget_pending_age_s': 180},
            'fallback': false,
          },
        },
      );
      expect(warnQueue.backlogSevere, isTrue);
      expect(warnQueue.backlogCode, 'phoneBacklog');

      // Custom recorder_backlog_s=600 triggers recorderBacklog at 600 s (would be calm at default 1800 s)
      final recBacklog = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        nowMs: nowMs,
        status: {
          'running': true,
          'connected': true,
          'hw': {'battery': 90, 'recording': true},
          'sync': {'phase': 'catching', 'owed_s': 600},
          'captureUpload': {
            'effective': {'recorder_backlog_s': 600},
            'fallback': false,
          },
        },
      );
      expect(recBacklog.backlogSevere, isTrue);
      expect(recBacklog.backlogCode, 'recorderBacklog');
    });

    test('preserves Android unset pending_age_s distinction via widget_pending_age_s=600', () {
      // Android reports pending_age_s=120 (notification) and widget_pending_age_s=600 (widget) when unset
      final snap = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        nowMs: nowMs,
        status: {
          'running': true,
          'pending': 3,
          'oldestQueued': nowMs - 300 * 1000, // 5 min: >120 s notification, <600 s widget
          'captureUpload': {
            'effective': {'pending_age_s': 120, 'widget_pending_age_s': 600},
            'fallback': false,
          },
        },
      );
      expect(snap.backlogSevere, isFalse);
    });
  });
}
