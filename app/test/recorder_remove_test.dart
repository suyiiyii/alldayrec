// RecorderDetailPage remove/unbind UX (inheriting SU-1891): one bottom entry ("移除这台设备" / "Remove this recorder")
// across online, offline, self-developed, and D3200 devices, minimal dialog without checkboxes, and software pairing
// reset tucked inside the collapsed "设备诊断" / "Device diagnostics" section for self-developed recorders only.
// In multi-device mode, removing one device never forces phone mic on or stops other bound devices.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_page.dart';

void main() {
  const channel = MethodChannel('live_record/recorder');
  late List<MethodCall> calls;
  late List<String> sources;
  late int synced;
  late Map<String, Object?> recorder;
  late Map<String, Object?> status;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    sources = [];
    synced = 0;
    recorder = {'name': 'LR-R2C-TEST', 'model': 'LR-R2C'};
    status = {
      'running': true,
      'connected': true,
      'hw': {'name': 'LR-R2C-TEST', 'store': 0, 'free_kb': 15872, 'total_kb': 16282, 'battery': 80},
    };
  });

  Future<void> open(WidgetTester tester, {Locale locale = const Locale('zh')}) async {
    tester.view.physicalSize = Size(locale.languageCode == 'en' ? 1800 : 1170, 7500);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'recorder':
          return recorder;
        case 'status':
          return status;
        case 'deviceName':
          return 'phone';
        case 'boardAction':
          return {'count': 0, 'bytes': 0, 'session': 'sess-test'};
        case 'unbind':
          return 'verified';
        default:
          return null;
      }
    });
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: RecorderDetailPage(
          deviceName: recorder['name'] as String,
          onSource: (s) async => sources.add(s),
          onSyncDevices: () async => synced++,
        ),
      ),
    ));
    await tester.pump();
    await tester.pump();
    calls.clear();
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  }

  testWidgets('connected LR shows single Remove entry on detail page, minimal dialog without checkbox, and calls localRemove only', (tester) async {
    for (final (locale, removeTitle, removeSub, dialogTitle, buttonGuide, cancelText, confirmText, diagTitle, resetTitle, forbidden) in [
      (
        const Locale('zh'),
        '移除这台设备',
        '这台手机不再连接它，不影响其他设备和手机麦克风',
        '移除 LR-R2C-TEST？',
        '长按录音豆按键 10 秒',
        '取消',
        '移除',
        '设备诊断',
        '重置设备蓝牙配对',
        ['仅从本机移除', '解除绑定', '本机待传队列', '板端', '归属'],
      ),
      (
        const Locale('en'),
        'Remove this recorder',
        'This phone will stop connecting to it. Other devices and the phone microphone are unaffected',
        'Remove LR-R2C-TEST?',
        'hold the recorder button for 10 seconds',
        'Cancel',
        'Remove',
        'Device diagnostics',
        'Reset recorder Bluetooth pairing',
        ['Remove from this phone', 'Unbind', 'pending uploads'],
      ),
    ]) {
      sources.clear();
      synced = 0;
      await open(tester, locale: locale);

      expect(find.text(removeTitle), findsOneWidget);
      expect(find.text(removeSub), findsOneWidget);
      expect(find.text(diagTitle), findsOneWidget);
      expect(find.text(resetTitle), findsNothing);
      for (final bad in forbidden) {
        expect(find.textContaining(bad), findsNothing);
      }

      // Cancel keeps everything untouched
      await tester.tap(find.text(removeTitle));
      await settle(tester);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.descendant(of: dialog, matching: find.text(dialogTitle)), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining(buttonGuide)), findsOneWidget);
      await tester.tap(find.descendant(of: dialog, matching: find.text(cancelText)));
      await settle(tester);
      expect(calls.where((c) => c.method == 'local_remove' || c.method == 'unbind'), isEmpty);
      expect(sources, isEmpty);

      // Confirm calls local_remove only (never unbind) and never forces phone mic switch
      await tester.tap(find.text(removeTitle));
      await settle(tester);
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text(confirmText)));
      await settle(tester);
      expect(calls.where((c) => c.method == 'local_remove').single.arguments, {'device': 'LR-R2C-TEST'});
      expect(calls.where((c) => c.method == 'unbind'), isEmpty);
      expect(sources, isEmpty);
      expect(synced, 1);

      await close(tester);
    }
  });

  testWidgets('offline LR keeps the exact same single Remove entry and disables Reset pairing inside diagnostics', (tester) async {
    status = {'running': true, 'connected': false, 'hw': {}};

    for (final (locale, removeTitle, diagTitle, resetTitle, resetOfflineSub, confirmText) in [
      (const Locale('zh'), '移除这台设备', '设备诊断', '重置设备蓝牙配对', '连上录音设备后可用', '移除'),
      (const Locale('en'), 'Remove this recorder', 'Device diagnostics', 'Reset recorder Bluetooth pairing', 'Available when the recorder is connected', 'Remove'),
    ]) {
      sources.clear();
      synced = 0;
      await open(tester, locale: locale);

      expect(find.text(removeTitle), findsOneWidget);
      expect(find.text(resetTitle), findsNothing);

      // Expanding diagnostics reveals Reset pairing disabled when offline
      await tester.tap(find.text(diagTitle));
      await settle(tester);
      expect(find.text(resetTitle), findsOneWidget);
      expect(find.text(resetOfflineSub), findsOneWidget);
      final resetTile = tester.widget<ListTile>(find.ancestor(of: find.text(resetTitle), matching: find.byType(ListTile)));
      expect(resetTile.onTap, isNull);

      // Tapping main Remove still works identically offline
      await tester.tap(find.text(removeTitle));
      await settle(tester);
      expect(find.byType(Checkbox), findsNothing);
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text(confirmText)));
      await settle(tester);
      expect(calls.where((c) => c.method == 'local_remove').single.arguments, {'device': 'LR-R2C-TEST'});
      expect(calls.where((c) => c.method == 'unbind'), isEmpty);
      expect(sources, isEmpty);
      expect(synced, 1);

      await close(tester);
    }
  });

  testWidgets('expanding diagnostics when online exposes Reset pairing and runs the unbind confirmation chain', (tester) async {
    for (final (locale, diagTitle, resetTitle, resetOnlineSub, actionConfirm) in [
      (const Locale('zh'), '设备诊断', '重置设备蓝牙配对', '仅在无法长按设备按键时使用：清除设备上的手机配对，保留设备里的录音', '解绑'),
      (const Locale('en'), 'Device diagnostics', 'Reset recorder Bluetooth pairing', 'Use only if you cannot hold the recorder button: clears paired phones on the recorder and keeps its recordings', 'Unbind'),
    ]) {
      sources.clear();
      synced = 0;
      await open(tester, locale: locale);

      expect(find.text(resetTitle), findsNothing);
      await tester.tap(find.text(diagTitle));
      await settle(tester);
      expect(find.text(resetTitle), findsOneWidget);
      expect(find.text(resetOnlineSub), findsOneWidget);
      final resetTile = tester.widget<ListTile>(find.ancestor(of: find.text(resetTitle), matching: find.byType(ListTile)));
      expect(resetTile.onTap, isNotNull);

      await tester.tap(find.text(resetTitle));
      await settle(tester);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      await tester.tap(find.descendant(of: dialog, matching: find.widgetWithText(FilledButton, actionConfirm)));
      await settle(tester);

      expect(calls.where((c) => c.method == 'unbind').single.arguments, {'device': 'LR-R2C-TEST', 'session': 'sess-test'});
      expect(calls.where((c) => c.method == 'local_remove'), isEmpty);
      expect(sources, isEmpty);
      expect(synced, 1);

      await close(tester);
    }
  });

  testWidgets('D3200 bean shows single Remove entry with bean dialog, no diagnostics reset, and disables during sync/transfer', (tester) async {
    recorder = {'name': 'D3200-TEST', 'model': 'D3200'};
    status = {
      'running': true,
      'connected': true,
      'hw': {'name': 'D3200-TEST', 'battery': 80, 'store': 0, 'free_kb': 100000, 'total_kb': 200000},
    };

    for (final (locale, removeTitle, removeSub, dialogTitle, beanBodyPart, forbiddenGuide, confirmText, diagTitle, resetTitle, waitText) in [
      (
        const Locale('zh'),
        '移除这台设备',
        '这台手机不再连接它，不影响其他设备和手机麦克风',
        '移除 D3200-TEST？',
        '录音豆本身和里面未取回的录音都不会更改',
        '长按录音豆按键 10 秒',
        '移除',
        '设备诊断',
        '重置设备蓝牙配对',
        '正在取回录音豆里的录音，取完再移除',
      ),
      (
        const Locale('en'),
        'Remove this recorder',
        'This phone will stop connecting to it. Other devices and the phone microphone are unaffected',
        'Remove D3200-TEST?',
        'Nothing on the bean or its remaining recordings will be changed',
        'hold the recorder button',
        'Remove',
        'Device diagnostics',
        'Reset recorder Bluetooth pairing',
        'Wait until the bean finishes transferring recordings',
      ),
    ]) {
      sources.clear();
      synced = 0;
      status = {
        'running': true,
        'connected': true,
        'hw': {'name': 'D3200-TEST', 'battery': 80, 'store': 0, 'free_kb': 100000, 'total_kb': 200000},
      };
      await open(tester, locale: locale);

      expect(find.text(removeTitle), findsOneWidget);
      expect(find.text(removeSub), findsOneWidget);
      expect(find.text(diagTitle), findsNothing);
      expect(find.text(resetTitle), findsNothing);

      // Idle bean dialog and confirm -> local_remove only
      await tester.tap(find.text(removeTitle));
      await settle(tester);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.descendant(of: dialog, matching: find.text(dialogTitle)), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining(beanBodyPart)), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining(forbiddenGuide)), findsNothing);
      await tester.tap(find.descendant(of: dialog, matching: find.text(confirmText)));
      await settle(tester);
      expect(calls.where((c) => c.method == 'local_remove').single.arguments, {'device': 'D3200-TEST'});
      expect(calls.where((c) => c.method == 'unbind'), isEmpty);
      expect(sources, isEmpty);
      expect(synced, 1);
      await close(tester);

      // Syncing over BLE disables Remove with wait subtitle
      status = {
        'running': true,
        'connected': true,
        'hw': {'name': 'D3200-TEST', 'battery': 80, 'store': 0, 'free_kb': 100000, 'total_kb': 200000},
        'sync': {'phase': 'catching', 'done_kb': 50, 'total_kb': 500},
      };
      await open(tester, locale: locale);
      expect(find.text(waitText), findsOneWidget);
      final tile = tester.widget<ListTile>(find.ancestor(of: find.text(removeTitle), matching: find.byType(ListTile)));
      expect(tile.onTap, isNull);
      await close(tester);
    }
  });
}
