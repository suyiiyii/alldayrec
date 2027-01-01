// Charging anomaly state machine (usb_idle + legacy full fallback) and exact mV formatting across
// recorder_status helpers, RecorderPage, and Home status panel.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_page.dart';
import 'package:live_record/recorder_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  group('effectiveCharge and powerText', () {
    test('downgrades legacy full when battery < 80% or 0 < mv < 3950', () {
      expect(effectiveCharge('full', battery: 0), 'usb_idle');
      expect(effectiveCharge('full', battery: 79), 'usb_idle');
      expect(effectiveCharge('full', battery: 80), 'full');
      expect(effectiveCharge('full', battery: 90, mv: 3949), 'usb_idle');
      expect(effectiveCharge('full', battery: 90, mv: 3950), 'full');
      expect(effectiveCharge('full', battery: null, mv: 1400), 'usb_idle');
      expect(effectiveCharge('full', battery: null, mv: 0), 'full');
      expect(effectiveCharge('usb_idle', battery: 100, mv: 4200), 'usb_idle');
      expect(effectiveCharge('charging', battery: 0, mv: 1400), 'charging');
      expect(effectiveCharge('battery', battery: 0, mv: 1400), 'battery');
      expect(effectiveCharge(null, battery: 0, mv: 1400), isNull);
    });

    test('formats exact voltage when mv > 0 and omits when absent or 0', () {
      expect(powerText(zh, {'battery': 60, 'charge': 'battery', 'mv': 3820}), '用电池 · 3.82 V');
      expect(powerText(en, {'battery': 60, 'charge': 'battery', 'mv': 3820}), 'On battery · 3.82 V');
      expect(powerText(zh, {'battery': 0, 'charge': 'usb_idle', 'mv': 1400}), '已插电 · 充电异常 · 1.40 V');
      expect(powerText(en, {'battery': 0, 'charge': 'usb_idle', 'mv': 1400}), 'Plugged in · charging issue · 1.40 V');
      expect(powerText(zh, {'battery': 0, 'charge': 'full'}), '已插电 · 充电异常');
      expect(powerText(zh, {'battery': 100, 'charge': 'full', 'mv': 4180}), '已充满 · 4.18 V');
      expect(powerText(zh, {'battery': 50, 'charge': 'battery', 'mv': 0}), '用电池');
      expect(powerText(zh, {'battery': 50, 'charge': 'battery'}), '用电池');
    });
  });

  group('RecorderPage battery tile', () {
    const ch = MethodChannel('live_record/recorder');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
    });

    Future<void> pumpRecorderPage(WidgetTester tester, Map<String, Object?> hw, {Locale locale = const Locale('zh')}) async {
      SharedPreferences.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        switch (call.method) {
          case 'recorder':
            return {'name': 'LR-R2C-TEST', 'model': 'LR-R2C', 'fw': '20261228.000000-abcdef0'};
          case 'status':
            return {
              'running': true,
              'connected': true,
              'link': {'code': 'connected'},
              'hw': {'name': 'LR-R2C-TEST', 'store': 0, 'free_kb': 10000, 'total_kb': 16000, ...hw},
              'sync': {'phase': 'live', 'owed_s': 0, 'stuck_s': 0, 'done_kb': 0, 'total_kb': 0},
            };
          default:
            return null;
        }
      });
      await tester.pumpWidget(MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: RecorderDetailPage(deviceName: 'LR-R2C-TEST', onSource: (_) async {})),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('shows anomaly state and exact mV for usb_idle', (tester) async {
      await pumpRecorderPage(tester, {'battery': 0, 'charge': 'usb_idle', 'mv': 1400});
      expect(find.text('0%'), findsOneWidget);
      expect(find.text('已插电 · 充电异常 · 1.40 V'), findsOneWidget);
      expect(find.text('已充满'), findsNothing);
      expect(find.byIcon(Icons.battery_alert_rounded), findsOneWidget);
    });

    testWidgets('downgrades legacy 0% + full to anomaly without showing Charged', (tester) async {
      await pumpRecorderPage(tester, {'battery': 0, 'charge': 'full'});
      expect(find.text('0%'), findsOneWidget);
      expect(find.text('已插电 · 充电异常'), findsOneWidget);
      expect(find.text('已充满'), findsNothing);
      expect(find.byIcon(Icons.battery_alert_rounded), findsOneWidget);
    });

    testWidgets('shows exact voltage alongside normal battery status', (tester) async {
      await pumpRecorderPage(tester, {'battery': 65, 'charge': 'battery', 'mv': 3820}, locale: const Locale('en'));
      expect(find.text('65%'), findsOneWidget);
      expect(find.text('On battery · 3.82 V'), findsOneWidget);
      expect(find.byIcon(Icons.battery_alert_rounded), findsNothing);
    });
  });
}
