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

    // Verify account-scoped glance owner resolution.
    final ownerA = Settings.glanceOwnerKey(server: 'https://self.example.invalid', authMode: 'selfHosted');
    final ownerB = Settings.glanceOwnerKey(server: 'https://other.example.invalid', authMode: 'selfHosted');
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
}
