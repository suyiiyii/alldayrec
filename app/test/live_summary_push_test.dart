import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/live_summary_push.dart';
import 'package:live_record/recorder.dart';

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
  });
}
