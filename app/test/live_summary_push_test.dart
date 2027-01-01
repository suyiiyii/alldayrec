import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/live_summary_push.dart';
import 'package:live_record/recorder.dart';
import 'package:live_record/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ManagedTestAdapter extends SelfHostedAuthAdapter {
  _ManagedTestAdapter(String? id)
      : currentSession = AccountSession(
          server: 'https://data.example.invalid',
          accessToken: 'sample',
          uploadToken: 'bg-up',
          accountId: id,
        );
  @override
  AuthMode get mode => AuthMode.managed;
  @override
  final AccountSession currentSession;
  @override
  Future<AccountSession?> restoreSession({
    required String savedServer,
    required String savedToken,
    required String deviceName,
  }) async =>
      currentSession;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    LiveSummaryPushBridge.instance.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null);
  });

  test('PushTokenEvent validates contract fields and redacts token in toString', () {
    const hex1 = 'deadbeef0123456789';
    final event = PushTokenEvent.fromMap({
      'platform': 'ios',
      'kind': 'apns_live_start',
      'token': hex1,
      'activity_id': 'act-1',
      'device_id': 'dev-1',
      'app_version': '1.8.0+137',
    });
    expect(event, isNotNull);
    expect(event!.toJson(), {
      'platform': 'ios',
      'kind': 'apns_live_start',
      'token': hex1,
      'activity_id': 'act-1',
      'device_id': 'dev-1',
      'app_version': '1.8.0+137',
    });
    expect(event.toString(), isNot(contains(hex1)));

    expect(PushTokenEvent.fromMap({'platform': 'web', 'kind': 'fcm', 'token': 'abc'}), isNull);
    expect(PushTokenEvent.fromMap({'platform': 'android', 'kind': 'unknown', 'token': 'abc'}), isNull);
    expect(PushTokenEvent.fromMap({'platform': 'android', 'kind': 'fcm', 'token': '   '}), isNull);
  });

  test('LiveSummaryPushBridge dispatches pushToken events, replays cached tokens, and isolates listener errors',
      () async {
    final received = <PushTokenEvent>[];
    final bridge = LiveSummaryPushBridge.forTest();
    bridge.addTokenListener((_) => throw StateError('boom'));
    bridge.addTokenListener((event) => received.add(event));

    const fcm1 = 'fcm-sample-value';
    final parsed = await bridge.onNativeTokenEvent({
      'platform': 'android',
      'kind': 'fcm',
      'token': fcm1,
    }, defaultDeviceId: 'phone-1', defaultAppVersion: '1.8.0');

    expect(parsed, isNotNull);
    expect(received, hasLength(1));
    expect(received.single.deviceId, 'phone-1');
    expect(received.single.appVersion, '1.8.0');

    final replayed = <PushTokenEvent>[];
    bridge.addTokenListener((e) => replayed.add(e), replayCached: true);
    expect(replayed, [parsed]);
  });

  test('Recorder channel delivers pushToken alongside deepLink and syncs cold-start tokens', () async {
    final links = <String>[];
    final tokens = <PushTokenEvent>[];
    LiveSummaryPushBridge.instance.addTokenListener((e) => tokens.add(e));
    const hexA = '001122334455';
    const hexB = 'aabbccddeeff';

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'takeLink') return null;
      if (call.method == 'pushTokens') {
        return [
          {
            'platform': 'ios',
            'kind': 'apns_live_start',
            'token': hexA,
            'device_id': 'phone-a',
            'app_version': '1.8.0',
          },
        ];
      }
      return null;
    });

    Recorder.listenLinks(links.add);
    final synced = await LiveSummaryPushBridge.instance.syncFromNative();
    expect(synced, hasLength(1));
    expect(tokens.last.kind, 'apns_live_start');

    const codec = StandardMethodCodec();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      'live_record/recorder',
      codec.encodeMethodCall(const MethodCall('pushToken', {
        'platform': 'ios',
        'kind': 'apns_live_update',
        'token': hexB,
        'activity_id': 'act-9',
      })),
      (_) {},
    );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      'live_record/recorder',
      codec.encodeMethodCall(const MethodCall('deepLink', 'alldayrec://conversation/c2026123001')),
      (_) {},
    );

    expect(tokens.map((e) => e.kind), ['apns_live_start', 'apns_live_update']);
    expect(tokens.last.activityId, 'act-9');
    expect(links, ['alldayrec://conversation/c2026123001']);

    // P1-6: revoking / signing out purges apns_live_update and never replays dead activity_id,
    // while retaining device-level apns_live_start.
    final revoked = <PushTokenEvent>[];
    LiveSummaryPushBridge.instance.addTokenRevokedListener(revoked.add);
    await LiveSummaryPushBridge.instance.notifyAccountCleared();
    expect(revoked.map((e) => e.activityId), ['act-9']);

    final replayedAfterLogout = <PushTokenEvent>[];
    LiveSummaryPushBridge.instance.addTokenListener(replayedAfterLogout.add, replayCached: true);
    expect(replayedAfterLogout.map((e) => e.kind), ['apns_live_start']);
  });

  test('syncFromNative discards stale tokens if account generation changed mid-flight', () async {
    final completer = Completer<List<Object?>>();
    final tokens = <PushTokenEvent>[];
    final bridge = LiveSummaryPushBridge.forTest();
    bridge.addTokenListener(tokens.add);
    var gen = 1;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) {
      if (call.method == 'pushTokens') return completer.future;
      return null;
    });

    final pending = bridge.syncFromNative(stillCurrent: () => gen == 1);
    gen = 2; // account switched before native returned
    const hexS = '112233445566';
    completer.complete([
      {'platform': 'ios', 'kind': 'apns_live_start', 'token': hexS},
    ]);
    final result = await pending;
    expect(result, isEmpty);
    expect(tokens, isEmpty);
    expect(bridge.cachedTokens, isEmpty);
  });

  testWidgets('Cold start enables glance(true) by default even when upgraded from off, and clears old summaries before pushTokens', (tester) async {
    // Even if an older version persisted glance=false, upgrading enables it by default while still clearing
    // any stale live summary strictly before syncing push tokens.
    SharedPreferences.setMockInitialValues({
      'server': 'https://self.example.invalid',
      'token': 'tok-1',
      'auth_mode': 'selfHosted',
      'glance': false,
    });
    final sequence = <String>[];
    bool? glanceArg;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.10.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'glance') {
        glanceArg = (call.arguments as Map)['on'] as bool?;
        sequence.add('glance:$glanceArg');
      } else if (call.method == 'clearLiveSummary') {
        sequence.add('clearLiveSummary');
      } else if (call.method == 'pushTokens') {
        sequence.add('pushTokens');
        return const <Object>[];
      }
      return null;
    });

    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: SelfHostedAuthAdapter()),
    ));
    await tester.pumpAndSettle();

    expect(glanceArg, isTrue);
    final idxGlance = sequence.indexOf('glance:true');
    final idxClear = sequence.indexOf('clearLiveSummary');
    final idxTokens = sequence.indexOf('pushTokens');
    expect(idxGlance, greaterThanOrEqualTo(0), reason: 'sequence=$sequence');
    expect(idxClear, greaterThan(idxGlance), reason: 'sequence=$sequence');
    expect(idxTokens, greaterThan(idxClear), reason: 'sequence=$sequence');

    // Verify account-scoped owner keys remain distinct (including same-server different tokens).
    final ownerA = Settings.glanceOwnerKey(
      server: 'https://self.example.invalid',
      token: 'tok-1',
      authMode: 'selfHosted',
    );
    final ownerB = Settings.glanceOwnerKey(
      server: 'https://self.example.invalid',
      token: 'tok-2',
      authMode: 'selfHosted',
    );
    expect(ownerA, isNotNull);
    expect(ownerB, isNotNull);
    expect(ownerA, isNot(equals(ownerB)));
    expect(ownerA, isNot(contains('tok-1')));
    expect(await Settings.resolveGlanceForOwner(ownerA), isTrue);
    expect(await Settings.resolveGlanceForOwner(ownerB), isTrue);
    expect(await Settings.resolveGlanceForOwner(null), isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('Same-server self-hosted account switch clears previous live summary before enabling new owner', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const host = 'https://same.example.invalid';
    final ownerA = Settings.glanceOwnerKey(server: host, token: 'tokA', authMode: 'selfHosted')!;
    final sA = Settings()
      ..server = host
      ..token = 'tokA'
      ..authMode = 'selfHosted'
      ..glance = true;
    await sA.save(glanceOwner: ownerA);

    // Switch persisted token to Account B on the same host: rebuild MUST clear old live summary first.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('token', 'tokB');

    final sequence = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.10.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'glance') {
        sequence.add('glance:${(call.arguments as Map)['on']}');
      } else if (call.method == 'clearLiveSummary') {
        sequence.add('clearLiveSummary');
      } else if (call.method == 'pushTokens') {
        sequence.add('pushTokens');
        return const <Object>[];
      }
      return null;
    });

    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: SelfHostedAuthAdapter()),
    ));
    await tester.pumpAndSettle();

    expect(sequence, containsAllInOrder(['glance:true', 'clearLiveSummary', 'pushTokens']));

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('Slow or hanging push-token plugin listener never blocks Home first-frame rendering', (tester) async {
    SharedPreferences.setMockInitialValues({
      'server': 'https://self.example.invalid',
      'token': 'tok-1',
      'auth_mode': 'selfHosted',
      'glance': false,
    });
    final hangGlance = Completer<void>();
    final slowPushGate = Completer<void>();
    final sequence = <String>[];

    LiveSummaryPushBridge.instance.addGlanceListener((_) => hangGlance.future);
    LiveSummaryPushBridge.instance.addTokenListener((_) => slowPushGate.future);

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.10.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'glance') {
        sequence.add('glance:${(call.arguments as Map)['on']}');
      } else if (call.method == 'clearLiveSummary') {
        sequence.add('clearLiveSummary');
      } else if (call.method == 'pushTokens') {
        sequence.add('pushTokens');
        return const [
          {'platform': 'ios', 'kind': 'apns_live_start', 'token': 'a1b2c3'},
        ];
      }
      return null;
    });

    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: SelfHostedAuthAdapter()),
    ));
    // Pump briefly (far less than 10s): Home must render its AppBar/NavigationBar immediately
    // even though plugin listeners have NOT completed.
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(AppBar), findsOneWidget);
    expect(sequence, containsAllInOrder(['glance:true', 'clearLiveSummary']));
    expect(hangGlance.isCompleted, isFalse);

    // Release hanging listeners cleanly before disposing widget tree.
    hangGlance.complete();
    slowPushGate.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  test('syncFromNative snapshot race drops revoked activity_id and emits onTokenRevoked stream', () async {
    final bridge = LiveSummaryPushBridge.forTest();
    final received = <PushTokenEvent>[];
    final streamRevoked = <PushTokenEvent>[];
    final sub = bridge.onTokenRevoked.listen(streamRevoked.add);
    addTearDown(sub.cancel);

    final firstListenerGate = Completer<void>();
    final firstListenerEntered = Completer<void>();
    bridge.addTokenListener((ev) async {
      received.add(ev);
      if (ev.kind == 'apns_live_start' && !firstListenerEntered.isCompleted) {
        firstListenerEntered.complete();
        await firstListenerGate.future;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'pushTokens') {
        return const [
          {'platform': 'ios', 'kind': 'apns_live_start', 'token': 'start1'},
          {'platform': 'ios', 'kind': 'apns_live_update', 'token': 'upd1', 'activity_id': 'act-race'},
        ];
      }
      return null;
    });

    final syncing = bridge.syncFromNative();
    await firstListenerEntered.future;
    // Activity ends and revokes while syncFromNative is paused mid-snapshot iteration.
    await bridge.onNativeTokenRevoked({'platform': 'ios', 'kind': 'apns_live_update', 'activity_id': 'act-race'});
    firstListenerGate.complete();
    final result = await syncing;

    expect(result.map((e) => e.kind), ['apns_live_start']);
    expect(received.map((e) => e.kind), ['apns_live_start']);
    expect(bridge.cachedTokens.values.any((e) => e.activityId == 'act-race'), isFalse);
    expect(streamRevoked.map((e) => e.activityId), ['act-race']);

    // Late duplicate native delivery for the revoked activity_id is also dropped.
    final late = await bridge.onNativeTokenEvent({
      'platform': 'ios',
      'kind': 'apns_live_update',
      'token': 'upd1',
      'activity_id': 'act-race',
    });
    expect(late, isNull);
    expect(bridge.cachedTokens.values.any((e) => e.activityId == 'act-race'), isFalse);
  });

  test('syncFromNative stops dispatching to subsequent listeners on mid-delivery generation change', () async {
    final bridge = LiveSummaryPushBridge.forTest();
    final entered = Completer<void>();
    final gate = Completer<void>();
    final listener2Seen = <String>[];
    var generation = 1;

    bridge.addTokenListener((_) async {
      entered.complete();
      await gate.future;
    });
    bridge.addTokenListener((e) => listener2Seen.add('${e.kind}@$generation'));

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'pushTokens') {
        return const [
          {'platform': 'ios', 'kind': 'apns_live_start', 'token': 'start1'},
        ];
      }
      return null;
    });

    final syncing = bridge.syncFromNative(stillCurrent: () => generation == 1);
    await entered.future;
    generation = 2;
    await bridge.notifyAccountCleared();
    gate.complete();
    final result = await syncing;

    expect(listener2Seen, isEmpty);
    expect(result, isEmpty);
  });

  test('syncFromNative returns empty when activity_id is revoked during final listener', () async {
    final bridge = LiveSummaryPushBridge.forTest();
    final entered = Completer<void>();
    final gate = Completer<void>();

    bridge.addTokenListener((_) async {
      entered.complete();
      await gate.future;
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'pushTokens') {
        return const [
          {'platform': 'ios', 'kind': 'apns_live_update', 'activity_id': 'act-end', 'token': 'upd1'},
        ];
      }
      return null;
    });

    final syncing = bridge.syncFromNative();
    await entered.future;
    await bridge.onNativeTokenRevoked({'activity_id': 'act-end'});
    gate.complete();
    final result = await syncing;

    expect(bridge.cachedTokens, isEmpty);
    expect(result, isEmpty);
  });

  testWidgets('Disposed Home A slow glance listener never delivers stale true after Home B mounts', (tester) async {
    const host = 'https://switch.example.invalid';
    final ownerA = Settings.glanceOwnerKey(server: host, token: 'accA', authMode: 'selfHosted')!;
    SharedPreferences.setMockInitialValues({});
    await (Settings()
          ..server = host
          ..token = 'accA'
          ..authMode = 'selfHosted'
          ..glance = true
          ..glanceOwner = ownerA)
        .save();

    final gate = Completer<void>();
    var blocked = false;
    final secondSeen = <bool>[];
    LiveSummaryPushBridge.instance.addGlanceListener((enabled) async {
      if (enabled) {
        blocked = true;
        await gate.future;
      }
    });
    LiveSummaryPushBridge.instance.addGlanceListener(secondSeen.add);

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'UnitPhone';
      if (call.method == 'version') return '1.8.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'pushTokens') return const <Object>[];
      return null;
    });

    Widget app() => MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: Home(authAdapter: SelfHostedAuthAdapter()),
        );

    await tester.pumpWidget(app());
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(blocked, isTrue);

    // Dispose Home A, sign out (clear credentials), mount Home B.
    await tester.pumpWidget(const SizedBox());
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(app());
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    // Release Home A's blocked listener: listener #2 must never receive stale `true` after sign-out.
    gate.complete();
    await tester.pump();
    expect(secondSeen, isEmpty);
    expect(LiveSummaryPushBridge.instance.glanceEnabled, isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('Settings shows read-only lock-screen info (no toggle) and defaults on for self-hosted', (tester) async {
    const host = 'https://data.example.invalid';
    SharedPreferences.setMockInitialValues({
      'server': host,
      'token': 'tokD',
      'auth_mode': 'selfHosted',
      'glance': false,
    });

    final nativeCalls = <String>[];
    final bridgeGlance = <bool>[];
    LiveSummaryPushBridge.instance.addGlanceListener(bridgeGlance.add);

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'UnitPhone';
      if (call.method == 'version') return '1.10.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'glance') {
        expect((call.arguments as Map)['pollTalk'], isTrue);
        nativeCalls.add('glance:${(call.arguments as Map)['on']}');
      } else if (call.method == 'clearLiveSummary') {
        nativeCalls.add('clear');
      } else if (call.method == 'pushTokens') {
        nativeCalls.add('push');
        return const <Object>[];
      }
      return null;
    });

    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: SelfHostedAuthAdapter()),
    ));
    await tester.pumpAndSettle();

    expect(nativeCalls, containsAllInOrder(['glance:true', 'clear', 'push']));
    expect(bridgeGlance, [true]);

    // Navigate to Me tab -> Settings: toggle is gone, info row explains default behavior.
    await tester.tap(find.text('Me').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('lock_screen_talk_switch')), findsNothing);
    expect(find.byKey(const Key('lock_screen_talk_info')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final id in ['sample-id', null]) {
    testWidgets('Managed session enables glance iff accountId is known and never polls talk, accountId=$id', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final adapter = _ManagedTestAdapter(id);
      final bridge = LiveSummaryPushBridge.instance;
      final seen = <bool>[];
      final native = <bool>[];
      bridge.addGlanceListener(seen.add);
      const ch = MethodChannel('live_record/recorder');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(ch, (call) async {
        if (call.method == 'deviceName') return 'UnitPhone';
        if (call.method == 'version') return '1.10.0+1';
        if (['status', 'recorder', 'permissions'].contains(call.method)) return <String, Object>{};
        if (call.method == 'glance') {
          expect((call.arguments as Map)['pollTalk'], isFalse);
          native.add((call.arguments as Map)['on'] as bool);
        }
        if (call.method == 'pushTokens') return <Object>[];
        return null;
      });
      tester.view.physicalSize = const Size(390, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Home(authAdapter: adapter),
      ));
      await tester.pumpAndSettle();

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();

      expect([
        native.last,
        seen.last,
        bridge.glanceEnabled,
      ], everyElement(id != null));
    });
  }
}
