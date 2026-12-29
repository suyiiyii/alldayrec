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

  testWidgets('Cold start syncs glance(false) and clearLiveSummary strictly before pushTokens', (tester) async {
    // Even if a legacy/mismatched glance=true lingers without a matching glance_owner, cold start fails closed.
    SharedPreferences.setMockInitialValues({
      'server': 'https://self.example.invalid',
      'token': 'tok-1',
      'auth_mode': 'selfHosted',
      'glance': true,
    });
    final sequence = <String>[];
    bool? glanceArg;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.8.0+1';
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

    expect(glanceArg, isFalse);
    final idxGlance = sequence.indexOf('glance:false');
    final idxClear = sequence.indexOf('clearLiveSummary');
    final idxTokens = sequence.indexOf('pushTokens');
    expect(idxGlance, greaterThanOrEqualTo(0), reason: 'sequence=$sequence');
    expect(idxClear, greaterThan(idxGlance), reason: 'sequence=$sequence');
    expect(idxTokens, greaterThan(idxClear), reason: 'sequence=$sequence');

    // Verify account-scoped glance owner resolution (including same-server different tokens).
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
    final s = Settings()
      ..server = 'https://self.example.invalid'
      ..token = 'tok-1'
      ..authMode = 'selfHosted'
      ..glance = true;
    await s.save(glanceOwner: ownerA);
    expect(await Settings.resolveGlanceForOwner(ownerA), isTrue);
    expect(await Settings.resolveGlanceForOwner(ownerB), isFalse);
    expect(await Settings.resolveGlanceForOwner(null), isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('Same-server self-hosted account switch crash window keeps glance(false) on rebuild', (tester) async {
    // 1. Account A enables glance=true and persists cleanly.
    SharedPreferences.setMockInitialValues({});
    const host = 'https://same.example.invalid';
    final ownerA = Settings.glanceOwnerKey(server: host, token: 'tokA', authMode: 'selfHosted')!;
    final sA = Settings()
      ..server = host
      ..token = 'tokA'
      ..authMode = 'selfHosted'
      ..glance = true;
    await sA.save(glanceOwner: ownerA);
    expect(await Settings.resolveGlanceForOwner(ownerA), isTrue);

    // 2. Simulate crash mid-switch to Account B on the same host: new token written while A's old
    //    glance=true & glance_owner were left behind (or cleared before glance_owner write).
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('token', 'tokB');

    // Rebuilding Home MUST fail closed to glance(false) for Account B.
    final glanceCalls = <bool>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.8.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'glance') {
        glanceCalls.add((call.arguments as Map)['on'] == true);
      } else if (call.method == 'pushTokens') {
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

    expect(glanceCalls, isNotEmpty);
    expect(glanceCalls.every((v) => v == false), isTrue, reason: 'glanceCalls=$glanceCalls');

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
      if (call.method == 'version') return '1.8.0+1';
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
    expect(sequence, containsAllInOrder(['glance:false', 'clearLiveSummary']));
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
    final ownerB = Settings.glanceOwnerKey(server: host, token: 'accB', authMode: 'selfHosted')!;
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

    // Dispose Home A, switch persisted account to B(glance=false), mount Home B.
    await tester.pumpWidget(const SizedBox());
    await (Settings()
          ..server = host
          ..token = 'accB'
          ..authMode = 'selfHosted'
          ..glance = false
          ..glanceOwner = ownerB)
        .save();
    await tester.pumpWidget(app());
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(secondSeen, [false]);

    // Release Home A's blocked listener: listener #2 must never receive stale `true`.
    gate.complete();
    await tester.pump();
    expect(secondSeen, [false]);
    expect(LiveSummaryPushBridge.instance.glanceEnabled, isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('DataPage lock-screen switch on -> off -> on notifies push bridge and clears on off', (tester) async {
    const host = 'https://data.example.invalid';
    final owner = Settings.glanceOwnerKey(server: host, token: 'tokD', authMode: 'selfHosted')!;
    SharedPreferences.setMockInitialValues({});
    await (Settings()
          ..server = host
          ..token = 'tokD'
          ..authMode = 'selfHosted'
          ..glance = false
          ..glanceOwner = owner)
        .save();

    final nativeCalls = <String>[];
    final bridgeGlance = <bool>[];
    LiveSummaryPushBridge.instance.addGlanceListener(bridgeGlance.add);

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'UnitPhone';
      if (call.method == 'version') return '1.8.0+1';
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

    // Navigate to Me tab -> Data & Preferences -> toggle lock-screen talk ON -> OFF -> ON.
    await tester.tap(find.text('Me').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Data and preferences').last);
    await tester.pumpAndSettle();

    nativeCalls.clear();
    bridgeGlance.clear();

    final sw = find.byKey(const Key('lock_screen_talk_switch'));
    expect(sw, findsOneWidget);

    // 1. OFF -> ON
    await tester.tap(sw);
    await tester.pumpAndSettle();
    expect(nativeCalls, containsAllInOrder(['glance:true', 'push']));
    expect(nativeCalls, isNot(contains('clear')));
    expect(bridgeGlance, [true]);
    expect(await Settings.resolveGlanceForOwner(owner), isTrue);

    // 2. ON -> OFF (must clear live summary & notify bridge)
    nativeCalls.clear();
    await tester.tap(sw);
    await tester.pumpAndSettle();
    expect(nativeCalls, containsAllInOrder(['glance:false', 'clear', 'push']));
    expect(bridgeGlance, [true, false]);
    expect(await Settings.resolveGlanceForOwner(owner), isFalse);

    // 3. OFF -> ON
    nativeCalls.clear();
    await tester.tap(sw);
    await tester.pumpAndSettle();
    expect(nativeCalls, containsAllInOrder(['glance:true', 'push']));
    expect(bridgeGlance, [true, false, true]);
    expect(await Settings.resolveGlanceForOwner(owner), isTrue);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final id in ['sample-id', null]) {
    testWidgets('Managed DataPage lock-screen switch enforces owner consistency, accountId=$id', (tester) async {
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
        if (call.method == 'version') return '1.0.0+1';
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
      for (final label in ['Me', 'Data and preferences']) {
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      final sw = find.byKey(const Key('lock_screen_talk_switch'));
      expect(tester.widget<SwitchListTile>(sw).value, isFalse);
      expect(bridge.glanceEnabled, isFalse);
      expect(native.last, isFalse);

      seen.clear();
      native.clear();
      await tester.tap(sw);
      await tester.pumpAndSettle();

      final prefs = await SharedPreferences.getInstance();
      final owner = Settings.glanceOwnerKey(
        server: adapter.currentSession.server,
        accountId: id,
        authMode: 'managed',
      );
      final saved = prefs.getBool('glance');
      final ui = tester.widget<SwitchListTile>(sw).value;
      final storedOwner = prefs.getString('glance_owner');

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();

      expect(storedOwner, owner);
      expect(saved, id != null);
      expect([
        ui,
        native.contains(true),
        seen.contains(true),
        bridge.glanceEnabled,
      ], everyElement(id != null));
    });
  }
}
