import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_page.dart';
import 'package:live_record/recorder_status.dart';

Future<void> _noop(String _) async {}

Map<String, Object?> _beanStatus({
  bool recording = true,
  bool connected = true,
  bool running = true,
  String tag = 'D3200-TEST',
  String phase = 'catching',
  num owedS = 180,
  num totalKb = 0,
  Map<String, Object?>? bleSlow = const {'episode': 1, 'units_s': 33.8, 'since': 1700000000000},
}) =>
    {
      'running': running,
      'connected': connected,
      'source': 'ble',
      'tag': tag,
      'link': {'code': connected ? 'connected' : 'away'},
      'hw': {'name': tag, 'model': 'D3200', 'battery': 80, 'recording': recording},
      'sync': {'phase': phase, 'owed_s': owedS, 'done_kb': 0, 'total_kb': totalKb},
      'bleSlow': bleSlow,
    };

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BeanSlowDismissed.reset();
    BeanSlowReconnectCooldown.reset();
  });

  test('bleSlowEpisodeKey and shouldShowBleSlowBanner enforce bean, active work, and once-per-episode rules', () {
    final s = _beanStatus();
    final key = bleSlowEpisodeKey(s);
    expect(key, 'D3200-TEST:1700000000000:1');
    expect(shouldShowBleSlowBanner(s, const {}), isTrue);
    expect(shouldShowBleSlowBanner(s, {key!}), isFalse);

    // Same slow episode after reconnect keeps the same key -> stays dismissed
    final afterReconnect = _beanStatus(bleSlow: const {'episode': 1, 'units_s': 34.5, 'since': 1700000000000});
    expect(bleSlowEpisodeKey(afterReconnect), key);
    expect(shouldShowBleSlowBanner(afterReconnect, {key}), isFalse);

    // New slow episode gets a new key -> shows again
    final ep2 = _beanStatus(bleSlow: const {'episode': 2, 'units_s': 33.2, 'since': 1700003600000});
    expect(shouldShowBleSlowBanner(ep2, {key}), isTrue);

    // Hidden when no bleSlow, non-bean, disconnected, during Wi-Fi fast transfer, or idle synced
    expect(shouldShowBleSlowBanner(_beanStatus(bleSlow: null), const {}), isFalse);
    expect(shouldShowBleSlowBanner(_beanStatus(tag: 'LR-R2C-0001'), const {}), isFalse);
    expect(shouldShowBleSlowBanner(_beanStatus(connected: false), const {}), isFalse);
    expect(shouldShowBleSlowBanner(_beanStatus(phase: 'wifi'), const {}), isFalse);
    expect(shouldShowBleSlowBanner(_beanStatus(recording: false, phase: 'synced', owedS: 0, totalKb: 0), const {}), isFalse);

    // Shown when stopped with backlog still pending over BLE
    expect(shouldShowBleSlowBanner(_beanStatus(recording: false, phase: 'catching', owedS: 240, totalKb: 4000), const {}), isTrue);
  });

  testWidgets('BeanSlowBanner shows zh/en copy, hides Wi-Fi CTA while recording, and dismisses once per episode', (tester) async {
    // Chinese while recording: shows notice + workaround + recording tip, no Wi-Fi CTA button
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: BeanSlowBanner(status: _beanStatus(recording: true), onWifi: () {})),
    ));
    expect(find.text('蓝牙受限，约 0.67×'), findsOneWidget);
    expect(find.textContaining('Apple Watch'), findsOneWidget);
    expect(find.textContaining('无线 CarPlay'), findsOneWidget);
    expect(find.textContaining('飞行模式 10 秒'), findsOneWidget);
    expect(find.textContaining('有线 CarPlay'), findsOneWidget);
    expect(find.textContaining('停录后可用 Wi‑Fi 快传'), findsOneWidget);
    expect(find.text('Wi‑Fi 快传'), findsNothing);

    // Dismissing hides the banner for this episode
    await tester.tap(find.text('知道了'));
    await tester.pump();
    expect(find.text('蓝牙受限，约 0.67×'), findsNothing);

    // New episode in English while stopped with backlog shows one-tap Wi-Fi CTA
    var wifiTapped = 0;
    final stoppedEp2 = _beanStatus(
      recording: false,
      phase: 'catching',
      owedS: 300,
      totalKb: 5000,
      bleSlow: const {'episode': 2, 'units_s': 34.0, 'since': 1700003600000},
    );
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: BeanSlowBanner(status: stoppedEp2, onWifi: () => wifiTapped++)),
    ));
    expect(find.text('Bluetooth limited (~0.67×)'), findsOneWidget);
    expect(find.textContaining('Apple Watch'), findsOneWidget);
    expect(find.textContaining('Airplane Mode for 10 s'), findsOneWidget);
    expect(find.text('Wi‑Fi fast transfer'), findsOneWidget);

    await tester.tap(find.text('Wi‑Fi fast transfer'));
    await tester.pump();
    expect(wifiTapped, 1);
    expect(find.text('Bluetooth limited (~0.67×)'), findsNothing);
  });

  testWidgets('RecorderPage triggers beanWifi from slow banner CTA and suppresses repeat notice in same episode', (tester) async {
    final calls = <String>[];
    final stoppedStatus = _beanStatus(
      recording: false,
      phase: 'catching',
      owedS: 360,
      totalKb: 6000,
      bleSlow: const {'episode': 1, 'units_s': 33.9, 'since': 1700000000000},
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      calls.add(call.method);
      if (call.method == 'recorder') return {'name': 'D3200-TEST', 'model': 'D3200'};
      if (call.method == 'status') return stoppedStatus;
      if (call.method == 'beanWifi') return 'ok';
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const Scaffold(body: RecorderDetailPage(deviceName: 'D3200-TEST', onSource: _noop)),
    ));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.text('查找周边LR录音豆'), 200);  // only here since it left 我的
    await tester.scrollUntilVisible(find.text('蓝牙受限，约 0.67×'), -200);
    expect(find.text('蓝牙受限，约 0.67×'), findsOneWidget);
    final cta = find.descendant(of: find.byType(BeanSlowBanner), matching: find.text('Wi‑Fi 快传'));
    expect(cta, findsOneWidget);

    await tester.tap(cta);
    await tester.pumpAndSettle();
    expect(calls, contains('beanWifi'));
    expect(find.text('蓝牙受限，约 0.67×'), findsNothing);

    // Polling status again with the exact same episode does not re-show the banner
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('蓝牙受限，约 0.67×'), findsNothing);
  });

  testWidgets('BeanSlowBanner fits 390 px width without overflow and shares dismissal across pages', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final stoppedStatus = _beanStatus(
      recording: false,
      phase: 'catching',
      owedS: 420,
      totalKb: 7000,
      bleSlow: const {'episode': 3, 'units_s': 33.4, 'since': 1700007200000},
    );
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: Column(children: [
          BeanSlowBanner(status: stoppedStatus, onWifi: () {}),
          BeanSlowBanner(status: stoppedStatus, onWifi: () {}),
        ]),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('蓝牙受限，约 0.67×'), findsNWidgets(2));

    // Dismissing one banner immediately dismisses all views for the same episode
    await tester.tap(find.text('知道了').first);
    await tester.pumpAndSettle();
    expect(find.text('蓝牙受限，约 0.67×'), findsNothing);
  });

  test('BeanSlowReconnectCooldown merges native and local cooldown windows', () {
    final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    expect(BeanSlowReconnectCooldown.remainingSeconds(_beanStatus(), now: t0), 0);

    // Native cooldown_until governs when set in bleSlow
    final withNative = _beanStatus(bleSlow: {
      'episode': 1,
      'units_s': 33.5,
      'since': 1700000000000,
      'reconnect_cooldown_until': t0.millisecondsSinceEpoch + 45500,
    });
    expect(BeanSlowReconnectCooldown.remainingSeconds(withNative, now: t0), 46);

    // Local tap enforces 90 s cooldown immediately
    BeanSlowReconnectCooldown.markTriggered(now: t0);
    expect(BeanSlowReconnectCooldown.remainingSeconds(withNative, now: t0), 90);
    expect(BeanSlowReconnectCooldown.remainingSeconds(_beanStatus(), now: t0.add(const Duration(seconds: 90))), 0);

    // recordNativeResult only activates cooldown for ok/cooldown/inFlight, never for rejections
    for (final reject in ['notConnected', 'wifi', 'dfu', null]) {
      BeanSlowReconnectCooldown.reset();
      BeanSlowReconnectCooldown.recordNativeResult(reject, now: t0);
      expect(BeanSlowReconnectCooldown.remainingSeconds(_beanStatus(), now: t0), 0, reason: '$reject must not lock');
    }
    for (final accept in ['ok', 'cooldown', 'inFlight']) {
      BeanSlowReconnectCooldown.reset();
      BeanSlowReconnectCooldown.recordNativeResult(accept, now: t0);
      expect(BeanSlowReconnectCooldown.remainingSeconds(_beanStatus(), now: t0), 90, reason: '$accept locks 90s');
    }
  });

  test('requestBeanSlowReconnect does not lock local cooldown on native error or rejection', () async {
    Object? reply = 'notConnected';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'beanSlowReconnect') {
        if (reply is PlatformException) throw reply;
        return reply;
      }
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));

    for (final r in ['notConnected', 'wifi', 'dfu']) {
      reply = r;
      expect(await requestBeanSlowReconnect(), r);
      expect(BeanSlowReconnectCooldown.remainingSeconds(_beanStatus()), 0);
      expect(BeanSlowReconnectCooldown.isPending, isFalse);
    }

    reply = PlatformException(code: 'notStarted');
    await expectLater(requestBeanSlowReconnect(), throwsA(isA<PlatformException>()));
    expect(BeanSlowReconnectCooldown.remainingSeconds(_beanStatus()), 0);
    expect(BeanSlowReconnectCooldown.isPending, isFalse);

    reply = 'ok';
    expect(await requestBeanSlowReconnect(), 'ok');
    expect(BeanSlowReconnectCooldown.remainingSeconds(_beanStatus()), greaterThan(0));
  });

  testWidgets('BeanSlowBanner manual reconnect button supports zh/en l10n, cooldown anti-spam, and 390 px layout', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    var reconnectTaps = 0;
    final stopped = _beanStatus(
      recording: false,
      phase: 'catching',
      owedS: 300,
      totalKb: 5000,
      bleSlow: const {'episode': 4, 'units_s': 33.5, 'since': 1700010000000},
    );
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: BeanSlowBanner(
          status: stopped,
          onWifi: () {},
          onReconnect: () {
            reconnectTaps++;
            BeanSlowReconnectCooldown.recordNativeResult('ok');
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Wi‑Fi 快传'), findsOneWidget);
    expect(find.text('尝试重新连接'), findsOneWidget);

    // First tap triggers reconnect and immediately puts button into cooldown
    await tester.tap(find.text('尝试重新连接'));
    await tester.pump();
    expect(reconnectTaps, 1);
    expect(find.text('尝试重新连接'), findsNothing);
    expect(find.textContaining('重新连接（'), findsOneWidget);

    // Tapping again while in cooldown is ignored
    await tester.tap(find.textContaining('重新连接（'));
    await tester.pump();
    expect(reconnectTaps, 1);

    // English copy & native cooldown
    BeanSlowReconnectCooldown.reset();
    final enStatus = _beanStatus(
      recording: true,
      bleSlow: {
        'episode': 5,
        'units_s': 33.2,
        'since': 1700020000000,
        'reconnect_cooldown_until': DateTime.now().millisecondsSinceEpoch + 30000,
      },
    );
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: BeanSlowBanner(status: enStatus, onReconnect: () => reconnectTaps++)),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('Reconnect ('), findsOneWidget);

    // Clearing native cooldown shows enabled English CTA
    final enReady = _beanStatus(
      recording: true,
      bleSlow: const {'episode': 5, 'units_s': 33.2, 'since': 1700020000000},
    );
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: BeanSlowBanner(status: enReady, onReconnect: () => reconnectTaps++)),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Try reconnecting'), findsOneWidget);
  });

  testWidgets('RecorderPage triggers beanSlowReconnect channel, skips cooldown on rejection, and hides during DFU', (tester) async {
    final calls = <String>[];
    String reconnectReply = 'notConnected';
    Map<String, Object?> status = _beanStatus(
      recording: true,
      phase: 'live',
      owedS: 0,
      bleSlow: const {'episode': 6, 'units_s': 33.7, 'since': 1700030000000},
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      calls.add(call.method);
      if (call.method == 'recorder') return {'name': 'D3200-TEST', 'model': 'D3200'};
      if (call.method == 'status') return status;
      if (call.method == 'beanSlowReconnect') return reconnectReply;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const Scaffold(body: RecorderDetailPage(deviceName: 'D3200-TEST', onSource: _noop)),
    ));
    await tester.pumpAndSettle();

    // Rejection (notConnected) shows snackbar and keeps button enabled (no 90 s false cooldown)
    final btn = find.descendant(of: find.byType(BeanSlowBanner), matching: find.text('尝试重新连接'));
    expect(btn, findsOneWidget);
    await tester.tap(btn);
    await tester.pumpAndSettle();
    expect(calls, contains('beanSlowReconnect'));
    expect(find.text('录音豆当前未连接，无需重新连接'), findsOneWidget);
    expect(find.text('尝试重新连接'), findsOneWidget);
    expect(find.textContaining('重新连接（'), findsNothing);

    // Accepted ('ok') shows snackbar and activates cooldown
    reconnectReply = 'ok';
    // Let the rejection snackbar clear the reconnect button.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(btn);
    await tester.pumpAndSettle();
    expect(find.text('已断开蓝牙，约 15–25 秒后重新连接'), findsOneWidget);
    expect(find.textContaining('重新连接（'), findsOneWidget);

    // When dfuBusy is true, manual reconnect CTA is omitted
    BeanSlowReconnectCooldown.reset();
    status = {
      ..._beanStatus(recording: true, phase: 'live', owedS: 0, bleSlow: const {'episode': 7, 'units_s': 33.7, 'since': 1700040000000}),
      'dfuBusy': true,
    };
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('尝试重新连接'), findsNothing);
    expect(find.textContaining('重新连接（'), findsNothing);
  });

  testWidgets('beanSlowReconnectText maps all return codes in zh and en', (tester) async {
    late AppLocalizations zh;
    late AppLocalizations en;
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(builder: (c) {
        zh = AppLocalizations.of(c);
        return const SizedBox.shrink();
      }),
    ));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(builder: (c) {
        en = AppLocalizations.of(c);
        return const SizedBox.shrink();
      }),
    ));
    expect(beanSlowReconnectText(zh, 'ok'), contains('15–25 秒'));
    expect(beanSlowReconnectText(zh, 'cooldown'), contains('1 分钟'));
    expect(beanSlowReconnectText(zh, 'inFlight'), contains('1 分钟'));
    expect(beanSlowReconnectText(zh, 'wifi'), contains('快传'));
    expect(beanSlowReconnectText(zh, 'dfu'), contains('固件'));
    expect(beanSlowReconnectText(zh, 'notConnected'), contains('未连接'));
    expect(beanSlowReconnectText(en, 'ok'), contains('15–25 s'));
    expect(beanSlowReconnectText(en, 'cooldown'), contains('minute'));
    expect(beanSlowReconnectText(en, 'wifi'), contains('Wi‑Fi'));
    expect(beanSlowReconnectText(en, 'notConnected'), contains('not connected'));
  });
}
