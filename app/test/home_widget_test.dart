import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/home_widget.dart';
import 'package:live_record/settings.dart';

class _MemoryWidgetCache implements WidgetLocalCache {
  String? owner;
  WidgetSnapshot? snapshot;
  int clearCalls = 0;

  @override
  Future<WidgetSnapshot?> loadForOwner(String ownerKey) async {
    if (owner != ownerKey) return null;
    return snapshot;
  }

  @override
  Future<void> saveForOwner(String ownerKey, WidgetSnapshot snap) async {
    owner = ownerKey;
    snapshot = snap;
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    owner = null;
    snapshot = null;
  }
}

void main() {
  group('WidgetSnapshot serialization & default content', () {
    test('round-trips full snapshot including conversations, speakers, and timestamps', () {
      const nowMs = 1798740000000;
      const conv1 = WidgetConversation(
        id: 'conv_20270101_01',
        title: '周会同步',
        summary: '确定了小组件四形态与切服即清的方案。',
        speakers: ['Alice', 'Bob'],
        speakerCount: 2,
        updatedAtMs: 1798739700000,
        ongoing: false,
      );
      const conv2 = WidgetConversation(
        id: 'conv_20270101_02',
        title: '午间沟通',
        summary: '讨论下周里程碑安排。',
        speakers: ['Alice'],
        speakerCount: 1,
        updatedAtMs: 1798732000000,
      );
      const snap = WidgetSnapshot(
        signedIn: true,
        updatedAtMs: nowMs,
        recordingState: WidgetRecordingState.recording,
        source: 'ble',
        deviceKind: 'bean',
        deviceName: 'D3200-A1B2',
        connected: true,
        todaySeconds: 5400,
        lowBattery: false,
        backlogSevere: false,
        current: conv1,
        recent: [conv1, conv2],
      );

      final decoded = WidgetSnapshot.decode(snap.encode());
      expect(decoded, isNotNull);
      expect(decoded!.signedIn, isTrue);
      expect(decoded.updatedAtMs, nowMs);
      expect(decoded.recordingState, WidgetRecordingState.recording);
      expect(decoded.source, 'ble');
      expect(decoded.deviceKind, 'bean');
      expect(decoded.deviceName, 'D3200-A1B2');
      expect(decoded.connected, isTrue);
      expect(decoded.todaySeconds, 5400);
      expect(decoded.hasAnomaly, isFalse);
      expect(decoded.current?.id, 'conv_20270101_01');
      expect(decoded.current?.title, '周会同步');
      expect(decoded.current?.summary, '确定了小组件四形态与切服即清的方案。');
      expect(decoded.current?.speakers, ['Alice', 'Bob']);
      expect(decoded.current?.deepLink, 'alldayrec://conversation/conv_20270101_01');
      expect(decoded.recent.length, 2);
      expect(decoded.recent[1].deepLink, 'alldayrec://conversation/conv_20270101_02');
    });

    test('signed-out JSON strips any stale conversation fields', () {
      final raw = jsonEncode({
        'v': 1,
        'signedIn': false,
        'updatedAtMs': 1798740000000,
        'current': {'id': 'conv1', 'title': 'Secret title', 'summary': 'Secret summary'},
        'recent': [
          {'id': 'conv1', 'title': 'Secret title', 'summary': 'Secret summary'},
        ],
      });
      final decoded = WidgetSnapshot.decode(raw)!;
      expect(decoded.signedIn, isFalse);
      expect(decoded.recordingState, WidgetRecordingState.signedOut);
      expect(decoded.current, isNull);
      expect(decoded.recent, isEmpty);
      expect(decoded.todaySeconds, 0);
      expect(decoded.hasAnomaly, isFalse);
    });

    test('handles malformed JSON and placeholder shell text cleanly', () {
      expect(WidgetSnapshot.decode('not-json'), isNull);
      expect(WidgetSnapshot.decode(''), isNull);
      expect(cleanWidgetText('暂无'), isNull);
      expect(cleanWidgetText('none'), isNull);
      expect(cleanWidgetText('  ...  '), isNull);
      expect(cleanWidgetText('  项目   同步  '), '项目 同步');
    });

    test('parses server /api/conversations + /api/live strictly matching same device (P2-4)', () {
      final convJson = [
        {
          'id': 'c_old',
          'state': 'closed',
          'device': 'D3200-A1B2',
          'start': '2027-01-01T08:00:00Z',
          'end': '2027-01-01T08:30:00Z',
          'speech_s': 1200,
          'participants': ['Alice', 'S?'],
          'summary': {
            'status': 'done',
            'title': '晨会',
            'summary': '确认今日排期。',
            'people': [
              {'who': 'Bob'},
              {'who': 'Alice'},
            ],
            'created_at': '2027-01-01T08:31:00Z',
          },
        },
        {
          'id': 'c_open_bean',
          'state': 'open',
          'device': 'D3200-A1B2',
          'start': '2027-01-01T10:00:00Z',
          'speech_s': 300,
          'participants': ['Alice'],
          'summary': null,
        },
        {
          'id': 'c_open_phone',
          'state': 'open',
          'device': 'phone_dev',
          'start': '2027-01-01T09:50:00Z',
          'speech_s': 60,
          'participants': [],
          'summary': null,
        },
      ];
      final liveJson = [
        {
          'device': 'D3200-A1B2',
          'topics': [
            {'title': '豆子实时议题'},
          ],
        },
      ];

      final parsed = WidgetServerData.parse(convJson, liveJson: liveJson);
      expect(parsed.serverTodaySeconds, 1560);
      expect(parsed.conversations.length, 3);
      final beanOpen = parsed.conversations.firstWhere((c) => c.id == 'c_open_bean');
      final phoneOpen = parsed.conversations.firstWhere((c) => c.id == 'c_open_phone');
      expect(beanOpen.title, '豆子实时议题');
      // Device B must NOT borrow Device A's live topic
      expect(phoneOpen.title, isEmpty);
      expect(phoneOpen.ongoing, isTrue);
    });
  });

  group('Anomaly-only visibility (hidden when normal, highlighted when abnormal)', () {
    const nowMs = 1798740000000;

    test('hides battery and backlog when both are normal', () {
      final snap = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        status: {
          'running': true,
          'connected': true,
          'tag': 'D3200-A1B2',
          'hw': {'name': 'D3200-A1B2', 'battery': 78, 'charge': 'battery', 'recording': true},
          'pending': 1,
          'oldestQueued': nowMs - 20000,
          'sync': {'phase': 'catching', 'owed_s': 600, 'held': null},
        },
        nowMs: nowMs,
        conversations: const [],
      );
      expect(snap.lowBattery, isFalse);
      expect(snap.batteryPercent, isNull);
      expect(snap.chargeAnomaly, isFalse);
      expect(snap.backlogSevere, isFalse);
      expect(snap.hasAnomaly, isFalse);
    });

    test('hides deferred recorder backlog even when owed_s >= 30 min', () {
      final snap = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        status: {
          'running': true,
          'connected': true,
          'hw': {'name': 'D3200-A1B2', 'battery': 65, 'charge': 'battery', 'recording': true},
          'sync': {'phase': 'catching', 'owed_s': 3600, 'held': 'recording'},
        },
        nowMs: nowMs,
        conversations: const [],
      );
      expect(snap.backlogSevere, isFalse);
      expect(snap.hasAnomaly, isFalse);
    });

    test('surfaces low battery (<= 20%) and charging anomaly only when abnormal', () {
      final low = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        status: {
          'running': true,
          'connected': true,
          'hw': {'name': 'D3200-A1B2', 'battery': 15, 'charge': 'battery', 'recording': true},
        },
        nowMs: nowMs,
        conversations: const [],
      );
      expect(low.lowBattery, isTrue);
      expect(low.batteryPercent, 15);
      expect(low.hasAnomaly, isTrue);

      final chargeBad = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'ble',
        boundName: 'LR-P3-0001',
        status: {
          'running': true,
          'connected': true,
          'hw': {'name': 'LR-P3-0001', 'battery': 45, 'charge': 'usb_idle'},
        },
        nowMs: nowMs,
        conversations: const [],
      );
      expect(chargeBad.lowBattery, isFalse);
      expect(chargeBad.chargeAnomaly, isTrue);
      expect(chargeBad.hasAnomaly, isTrue);
    });

    test('surfaces severe recorder backlog (>= 30 min), phone queue (>= 10 min), and upload failures', () {
      final recBacklog = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        status: {
          'running': true,
          'connected': true,
          'hw': {'name': 'D3200-A1B2', 'battery': 80, 'charge': 'battery', 'recording': false},
          'sync': {'phase': 'catching', 'owed_s': 2400, 'held': null},
        },
        nowMs: nowMs,
        conversations: const [],
      );
      expect(recBacklog.backlogSevere, isTrue);
      expect(recBacklog.backlogCode, 'recorderBacklog');
      expect(recBacklog.backlogMinutes, 40);

      final phoneBacklog = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: {
          'running': true,
          'pending': 8,
          'oldestQueued': nowMs - 15 * 60 * 1000,
        },
        nowMs: nowMs,
        conversations: const [],
      );
      expect(phoneBacklog.backlogSevere, isTrue);
      expect(phoneBacklog.backlogCode, 'phoneBacklog');
      expect(phoneBacklog.backlogPieces, 8);

      final blocked = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: {
          'running': true,
          'note': {'code': 'uploadUnauthorized'},
        },
        nowMs: nowMs,
        conversations: const [],
      );
      expect(blocked.backlogSevere, isTrue);
      expect(blocked.backlogCode, 'uploadBlocked');
    });
  });

  group('Offline 31-min timestamp freeze, offline cold start, and day rollover (P1-3, P1-4)', () {
    test('offline for 31+ minutes preserves cached conversation and NEVER advances updatedAtMs', () async {
      final cache = _MemoryWidgetCache();
      final pushed = <WidgetSnapshot>[];
      var clockMs = DateTime(2027, 1, 1, 10, 0).millisecondsSinceEpoch;
      var online = true;

      final ctrl = HomeWidgetController(
        push: (json) async => pushed.add(WidgetSnapshot.decode(json)!),
        clearNative: () async {},
        cache: cache,
        nowMs: () => clockMs,
        clientFactory: () => MockClient((req) async {
          if (!online) throw const SocketException('offline');
          if (req.url.path == '/api/conversations') {
            return http.Response(
              jsonEncode([
                {
                  'id': 'conv_1000',
                  'state': 'closed',
                  'start': '2027-01-01T09:30:00Z',
                  'end': '2027-01-01T09:50:00Z',
                  'speech_s': 900,
                  'participants': ['Alice'],
                  'summary': {'status': 'done', 'title': '早会总结', 'summary': '确认接口方案。'},
                },
              ]),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('[]', 200);
        }),
      );

      final settings = Settings()
        ..server = 'https://server-a.example'
        ..token = 'tok-a'
        ..source = 'mic';

      await ctrl.activateSession('owner-a');
      await ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': true, 'todayS': 1200},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );
      final initialUpdatedAt = DateTime(2027, 1, 1, 10, 0).millisecondsSinceEpoch;
      expect(ctrl.lastSnapshot?.updatedAtMs, initialUpdatedAt);
      expect(ctrl.lastSnapshot?.current?.title, '早会总结');
      expect(ctrl.lastSnapshot?.todaySeconds, 1200); // local silent+speech recording kept

      // Go offline and advance 31 minutes; recording stops
      online = false;
      clockMs = DateTime(2027, 1, 1, 10, 31).millisecondsSinceEpoch;
      await ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': false, 'todayS': 1500},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );

      expect(ctrl.lastSnapshot?.current?.title, '早会总结');
      expect(ctrl.lastSnapshot?.updatedAtMs, initialUpdatedAt); // HH:mm MUST NOT advance to 10:31
      expect(ctrl.lastSnapshot?.todaySeconds, 1500);
    });

    test('offline cold start restores persisted cache and NEVER pushes empty list when unhydrated', () async {
      final cache = _MemoryWidgetCache();
      final t0 = DateTime(2027, 1, 1, 10, 0).millisecondsSinceEpoch;
      await cache.saveForOwner(
        'owner-a',
        WidgetSnapshot(
          signedIn: true,
          updatedAtMs: t0,
          recordingState: WidgetRecordingState.stopped,
          source: 'mic',
          deviceKind: 'mic',
          todaySeconds: 1800,
          current: const WidgetConversation(id: 'c1', title: '缓存对话', summary: '缓存摘要'),
          recent: const [WidgetConversation(id: 'c1', title: '缓存对话', summary: '缓存摘要')],
        ),
      );

      final pushedWithCache = <WidgetSnapshot>[];
      final ctrlWithCache = HomeWidgetController(
        push: (j) async => pushedWithCache.add(WidgetSnapshot.decode(j)!),
        clearNative: () async {},
        cache: cache,
        nowMs: () => DateTime(2027, 1, 1, 11, 0).millisecondsSinceEpoch,
        clientFactory: () => MockClient((_) async => throw const SocketException('offline')),
      );
      final settings = Settings()
        ..server = 'https://server-a.example'
        ..token = 'tok-a'
        ..source = 'mic';

      await ctrlWithCache.activateSession('owner-a');
      await ctrlWithCache.refreshFromServer(
        settings: settings,
        status: const {'running': true, 'todayS': 2000},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );
      expect(ctrlWithCache.lastSnapshot?.current?.title, '缓存对话');
      expect(ctrlWithCache.lastSnapshot?.updatedAtMs, t0);

      // Cold start with NO persisted cache and offline: must NOT push empty list overwriting native
      final emptyCache = _MemoryWidgetCache();
      final pushedUnhydrated = <String>[];
      final ctrlUnhydrated = HomeWidgetController(
        push: (j) async => pushedUnhydrated.add(j),
        clearNative: () async {},
        cache: emptyCache,
        nowMs: () => DateTime(2027, 1, 1, 11, 0).millisecondsSinceEpoch,
        clientFactory: () => MockClient((_) async => throw const SocketException('offline')),
      );
      await ctrlUnhydrated.activateSession('owner-a');
      await ctrlUnhydrated.refreshFromServer(
        settings: settings,
        status: const {'running': false, 'todayS': 0},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );
      await ctrlUnhydrated.syncStatus(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': false, 'todayS': 0},
        stillCurrent: () => true,
      );
      expect(pushedUnhydrated, isEmpty);
    });

    test('midnight day rollover drops stale yesterday serverTodaySeconds', () async {
      final cache = _MemoryWidgetCache();
      var clockMs = DateTime(2027, 1, 1, 23, 55).millisecondsSinceEpoch;
      final ctrl = HomeWidgetController(
        push: (_) async {},
        clearNative: () async {},
        cache: cache,
        nowMs: () => clockMs,
        clientFactory: () => MockClient((req) async {
          if (req.url.path == '/api/conversations') {
            return http.Response(
              jsonEncode([
                {
                  'id': 'c_yday',
                  'state': 'closed',
                  'start': '2027-01-01T20:00:00Z',
                  'end': '2027-01-01T20:30:00Z',
                  'speech_s': 1800,
                  'summary': {'status': 'done', 'title': '昨晚对话', 'summary': '摘要'},
                },
              ]),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('[]', 200);
        }),
      );
      final settings = Settings()
        ..server = 'https://server-a.example'
        ..token = 'tok-a'
        ..source = 'mic';

      await ctrl.activateSession('owner-a');
      await ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': true, 'todayS': 1800},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );
      expect(ctrl.lastSnapshot?.todaySeconds, 1800);

      // Cross midnight: native todayS resets to 60s -> must NOT keep yesterday's 1800s
      clockMs = DateTime(2027, 1, 2, 0, 1).millisecondsSinceEpoch;
      await ctrl.syncStatus(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': true, 'todayS': 60},
        stillCurrent: () => true,
      );
      expect(ctrl.lastSnapshot?.todaySeconds, 60);
    });
  });

  group('Logout and server switch immediate freeze & clear (P1-1)', () {
    test('freezeAndClear() blocks ticker/status writes during slow stop until new session activates', () async {
      final cache = _MemoryWidgetCache();
      final pushed = <String>[];
      var cleared = 0;
      final ctrl = HomeWidgetController(
        push: (json) async => pushed.add(json),
        clearNative: () async => cleared++,
        cache: cache,
        clientFactory: () => MockClient((req) async {
          if (req.url.path == '/api/conversations') {
            return http.Response(
              jsonEncode([
                {
                  'id': 'acct_a_conv',
                  'state': 'closed',
                  'start': '2027-01-01T09:00:00Z',
                  'end': '2027-01-01T09:10:00Z',
                  'speech_s': 600,
                  'participants': ['Alice'],
                  'summary': {'status': 'done', 'title': '账号 A 私密会议', 'summary': '仅账号 A 可见'},
                },
              ]),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('[]', 200);
        }),
        nowMs: () => 1798740000000,
      );
      final settings = Settings()
        ..server = 'https://server-a.example'
        ..token = 'tok-a'
        ..source = 'mic';

      await ctrl.activateSession('owner-a');
      await ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': true, 'todayS': 600},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );
      final pushCountBeforeLogout = pushed.length;
      expect(ctrl.lastSnapshot?.current?.title, '账号 A 私密会议');

      // User confirms logout: freezeAndClear runs immediately BEFORE slow 10s _stop()
      await ctrl.freezeAndClear();
      expect(cleared, 1);
      expect(ctrl.isFrozen, isTrue);
      expect(cache.owner, isNull);
      expect(ctrl.lastSnapshot?.signedIn, isFalse);
      expect(ctrl.lastSnapshot?.current, isNull);

      // Simulate 2s ticker firing while slow _stop() is still running
      await ctrl.syncStatus(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': true, 'todayS': 610},
        stillCurrent: () => true,
        forcePush: true,
      );
      await ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': true, 'todayS': 610},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );
      expect(pushed.length, pushCountBeforeLogout);
      expect(ctrl.lastSnapshot?.signedIn, isFalse);
      expect(ctrl.lastSnapshot?.current, isNull);
    });

    test('drops in-flight fetch response from previous server after freezeAndClear()', () async {
      final cache = _MemoryWidgetCache();
      final pushed = <String>[];
      var cleared = 0;
      final gate = Completer<void>();
      var currentSession = true;

      final ctrl = HomeWidgetController(
        push: (json) async => pushed.add(json),
        clearNative: () async => cleared++,
        cache: cache,
        clientFactory: () => MockClient((req) async {
          await gate.future;
          return http.Response(
            jsonEncode([
              {
                'id': 'leaked_conv',
                'state': 'closed',
                'start': '2027-01-01T09:00:00Z',
                'end': '2027-01-01T09:10:00Z',
                'speech_s': 600,
                'participants': ['Alice'],
                'summary': {'status': 'done', 'title': '旧服务器泄露标题', 'summary': '旧服务器摘要'},
              },
            ]),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
        nowMs: () => 1798740000000,
      );
      final settings = Settings()
        ..server = 'https://server-a.example'
        ..token = 'tok-a'
        ..source = 'mic';

      await ctrl.activateSession('owner-a');
      final inFlight = ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': false},
        boundName: null,
        stillCurrent: () => currentSession,
        force: true,
      );

      currentSession = false;
      await ctrl.freezeAndClear();
      gate.complete();
      await inFlight;

      expect(cleared, 1);
      expect(pushed, isEmpty);
      expect(ctrl.lastSnapshot?.signedIn, isFalse);
      expect(ctrl.lastSnapshot?.current, isNull);
    });
  });

  group('widget toggle rules (source fail-closed & paused bean Resume)', () {
    test('P0: explicit source conflict (disconnected OR connected bean) rejects with sourceUnknown (never startMic or beanStart)', () {
      // Disconnected: stale prefs say 'mic' while snapshot says 'ble'
      final disconnectedConflict = decideWidgetToggle(
        signedIn: true,
        source: 'mic',
        snapshotSource: 'ble',
        activeSource: null,
        boundName: 'D3200-A1B2',
        connected: false,
        running: false,
        hwRecording: false,
        paused: false,
      );
      expect(disconnectedConflict.kind, WidgetToggleKind.reject);
      expect(disconnectedConflict.reasonCode, 'sourceUnknown');
      expect(disconnectedConflict.kind, isNot(WidgetToggleKind.startMic));

      // Connected: stale prefs say 'mic' while snapshot says 'ble' -> NEVER beanStart
      final connectedConflictA = decideWidgetToggle(
        signedIn: true,
        source: 'mic',
        snapshotSource: 'ble',
        activeSource: null,
        boundName: 'D3200-A1B2',
        connected: true,
        running: true,
        hwRecording: false,
        paused: false,
      );
      expect(connectedConflictA.kind, WidgetToggleKind.reject);
      expect(connectedConflictA.reasonCode, 'sourceUnknown');
      expect(connectedConflictA.kind, isNot(WidgetToggleKind.beanStart));

      // Connected: prefs switched to 'ble' while snapshot still says 'mic' -> NEVER beanStart or startMic
      final connectedConflictB = decideWidgetToggle(
        signedIn: true,
        source: 'ble',
        snapshotSource: 'mic',
        activeSource: null,
        boundName: 'D3200-A1B2',
        connected: true,
        running: true,
        hwRecording: false,
        paused: false,
      );
      expect(connectedConflictB.kind, WidgetToggleKind.reject);
      expect(connectedConflictB.reasonCode, 'sourceUnknown');
      expect(connectedConflictB.kind, isNot(WidgetToggleKind.beanStart));
    });

    test('P0: missing/unknown source or snapshot-only mic fails closed without starting phone mic', () {
      final decision = decideWidgetToggle(
        signedIn: true,
        source: null,
        snapshotSource: null,
        activeSource: null,
        boundName: null,
        connected: false,
        running: false,
        hwRecording: false,
        paused: false,
      );
      expect(decision.kind, WidgetToggleKind.reject);
      expect(decision.reasonCode, 'sourceUnknown');
      expect(decision.kind, isNot(WidgetToggleKind.startMic));

      final staleSnapMicOnly = decideWidgetToggle(
        signedIn: true,
        source: null,
        snapshotSource: 'mic',
        activeSource: null,
        boundName: null,
        connected: false,
        running: false,
        hwRecording: false,
        paused: false,
      );
      expect(staleSnapMicOnly.kind, WidgetToggleKind.reject);
      expect(staleSnapMicOnly.reasonCode, 'sourceUnknown');
    });

    test('P1-4: native todayS (even 0) is used directly instead of taking max with server speech_s', () {
      const nowMs = 1798740000000;
      final zeroNative = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': false, 'todayS': 0},
        nowMs: nowMs,
        conversations: const [],
        contentUpdatedAtMs: nowMs,
        serverTodaySeconds: 420,
      );
      expect(zeroNative.todaySeconds, 0);

      final nonZeroNative = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': true, 'todayS': 60},
        nowMs: nowMs,
        conversations: const [],
        contentUpdatedAtMs: nowMs,
        serverTodaySeconds: 420,
      );
      expect(nonZeroNative.todaySeconds, 60);

      final noNativeFallback = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': false},
        nowMs: nowMs,
        conversations: const [],
        contentUpdatedAtMs: nowMs,
        serverTodaySeconds: 420,
      );
      expect(noNativeFallback.todaySeconds, 420);
    });

    test('P1-2: connected paused bean sends beanResume (NOT beanStop)', () {
      final resume = decideWidgetToggle(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        connected: true,
        running: true,
        hwRecording: false,
        paused: true,
      );
      expect(resume.kind, WidgetToggleKind.beanResume);
      expect(resume.kind, isNot(WidgetToggleKind.beanStop));

      final stop = decideWidgetToggle(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        connected: true,
        running: true,
        hwRecording: true,
        paused: false,
      );
      expect(stop.kind, WidgetToggleKind.beanStop);

      final start = decideWidgetToggle(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        connected: true,
        running: true,
        hwRecording: false,
        paused: false,
      );
      expect(start.kind, WidgetToggleKind.beanStart);
    });

    test('rejects disconnected or unbound LR board without falling back to phone mic', () {
      final unbound = decideWidgetToggle(
        signedIn: true,
        source: 'ble',
        boundName: null,
        connected: false,
        running: false,
        hwRecording: false,
        paused: false,
      );
      expect(unbound.kind, WidgetToggleKind.reject);
      expect(unbound.reasonCode, 'noRecorderBound');

      final away = decideWidgetToggle(
        signedIn: true,
        source: 'ble',
        boundName: 'LR-N6-2022-A1B2',
        connected: false,
        running: true,
        hwRecording: false,
        paused: false,
      );
      expect(away.kind, WidgetToggleKind.reject);
      expect(away.reasonCode, 'recorderNotConnected');
    });

    test('toggles phone mic when mic is explicitly selected on all sides', () {
      expect(
        decideWidgetToggle(
          signedIn: true,
          source: 'mic',
          snapshotSource: 'mic',
          boundName: 'D3200-A1B2',
          connected: false,
          running: false,
          hwRecording: false,
          paused: false,
        ).kind,
        WidgetToggleKind.startMic,
      );
      expect(
        decideWidgetToggle(
          signedIn: true,
          source: 'mic',
          boundName: null,
          connected: false,
          running: true,
          hwRecording: false,
          paused: false,
        ).kind,
        WidgetToggleKind.stopMic,
      );
    });
  });
}
