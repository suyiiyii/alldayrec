import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/home_widget.dart';
import 'package:live_record/settings.dart';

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

    test('parses server /api/conversations + /api/live newest-first with ongoing prioritized', () {
      final convJson = [
        {
          'id': 'c_old',
          'state': 'closed',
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
          'id': 'c_open',
          'state': 'open',
          'device': 'D3200-A1B2',
          'start': '2027-01-01T10:00:00Z',
          'speech_s': 300,
          'participants': ['Alice'],
          'summary': null,
        },
      ];
      final liveJson = [
        {
          'device': 'D3200-A1B2',
          'topics': [
            {'title': '小组件实时议题'},
          ],
        },
      ];

      final parsed = WidgetServerData.parse(convJson, liveJson: liveJson);
      expect(parsed.serverTodaySeconds, 1500);
      expect(parsed.conversations.length, 2);
      expect(parsed.conversations.first.id, 'c_open');
      expect(parsed.conversations.first.ongoing, isTrue);
      expect(parsed.conversations.first.title, '小组件实时议题');
      expect(parsed.conversations[1].id, 'c_old');
      expect(parsed.conversations[1].speakers, ['Bob', 'Alice']);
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

    test('preserves previous same-account conversations and original timestamp when offline', () {
      const prevTime = 1798736400000;
      const conv = WidgetConversation(
        id: 'conv_prev',
        title: '一小时前的对话',
        summary: '结束后超过 30 分钟依然保留最近一条，并标注上次更新时间。',
        updatedAtMs: prevTime,
      );
      final prev = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': false, 'todayS': 1800},
        nowMs: prevTime,
        conversations: const [conv],
      );

      final offline = WidgetSnapshot.fromStatusAndConversations(
        signedIn: true,
        source: 'mic',
        boundName: null,
        status: const {'running': false, 'todayS': 1800},
        nowMs: prevTime + 3600 * 1000,
        conversations: null, // offline
        previous: prev,
      );
      expect(offline.current?.id, 'conv_prev');
      expect(offline.current?.title, '一小时前的对话');
      expect(offline.updatedAtMs, prevTime);
    });
  });

  group('Logout and server switch immediate clear', () {
    test('clear() wipes cached snapshot immediately and invokes native clear', () async {
      final pushed = <String>[];
      var cleared = 0;
      final ctrl = HomeWidgetController(
        push: (json) async => pushed.add(json),
        clearNative: () async => cleared++,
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

      await ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': true},
        boundName: null,
        stillCurrent: () => true,
        force: true,
      );
      expect(pushed, isNotEmpty);
      expect(ctrl.lastSnapshot?.current?.title, '账号 A 私密会议');

      // Logout / switch server
      await ctrl.clear();
      expect(cleared, 1);
      expect(ctrl.lastSnapshot?.signedIn, isFalse);
      expect(ctrl.lastSnapshot?.current, isNull);
      expect(ctrl.lastSnapshot?.recent, isEmpty);
      expect(ctrl.lastSnapshot?.todaySeconds, 0);
    });

    test('drops in-flight fetch response from previous server after clear()', () async {
      final pushed = <String>[];
      var cleared = 0;
      final gate = Completer<void>();
      var currentSession = true;

      final ctrl = HomeWidgetController(
        push: (json) async => pushed.add(json),
        clearNative: () async => cleared++,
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

      final inFlight = ctrl.refreshFromServer(
        settings: settings,
        status: const {'running': false},
        boundName: null,
        stillCurrent: () => currentSession,
        force: true,
      );

      // User switches server / logs out while request is still in flight
      currentSession = false;
      await ctrl.clear();
      gate.complete();
      await inFlight;

      expect(cleared, 1);
      expect(pushed, isEmpty);
      expect(ctrl.lastSnapshot?.signedIn, isFalse);
      expect(ctrl.lastSnapshot?.current, isNull);
      expect(ctrl.lastSnapshot?.recent, isEmpty);
    });
  });

  group('SU-1709 toggle rules (disconnected bean NEVER falls back to phone mic)', () {
    test('rejects with beanNotConnected when bean is selected and disconnected', () {
      final decision = decideWidgetToggle(
        signedIn: true,
        source: 'ble',
        boundName: 'D3200-A1B2',
        connected: false,
        running: true,
        hwRecording: false,
        paused: false,
      );
      expect(decision.kind, WidgetToggleKind.reject);
      expect(decision.reasonCode, 'beanNotConnected');
      expect(decision.kind, isNot(WidgetToggleKind.startMic));
      expect(decision.fallsBackToPhoneMic, isFalse);
    });

    test('starts or stops connected bean without touching phone mic', () {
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

    test('toggles phone mic when mic is the selected source', () {
      expect(
        decideWidgetToggle(
          signedIn: true,
          source: 'mic',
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

    test('requires sign-in when signed out', () {
      expect(
        decideWidgetToggle(
          signedIn: false,
          source: 'mic',
          boundName: null,
          connected: false,
          running: false,
          hwRecording: false,
          paused: false,
        ).kind,
        WidgetToggleKind.needSignIn,
      );
    });
  });
}
