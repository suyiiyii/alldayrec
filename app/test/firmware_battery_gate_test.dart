// Low-battery OTA guard boundaries (firmware.dart & recorder_status.dart):
// <20% or <3.65 V on battery refused; >=20% & >=3.65 V allowed; charging/full allowed.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/firmware.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_status.dart';

void main() {
  group('isDfuBatteryTooLow', () {
    test('refuses <20% or <3650 mV when on battery or charge unknown', () {
      expect(isDfuBatteryTooLow(battery: 19, mv: 3700, charge: 'battery'), isTrue);
      expect(isDfuBatteryTooLow(battery: 20, mv: 3649, charge: 'battery'), isTrue);
      expect(isDfuBatteryTooLow(battery: 19, mv: 3649, charge: 'battery'), isTrue);
      expect(isDfuBatteryTooLow(battery: 0, mv: 3300, charge: 'battery'), isTrue);
      expect(isDfuBatteryTooLow(battery: null, mv: 3649, charge: 'battery'), isTrue);
      expect(isDfuBatteryTooLow(battery: 19, mv: null, charge: null), isTrue);
    });

    test('allows >=20% and >=3650 mV on battery', () {
      expect(isDfuBatteryTooLow(battery: 20, mv: 3650, charge: 'battery'), isFalse);
      expect(isDfuBatteryTooLow(battery: 20, mv: 3710, charge: 'battery'), isFalse);
      expect(isDfuBatteryTooLow(battery: 20, mv: null, charge: 'battery'), isFalse);
      expect(isDfuBatteryTooLow(battery: null, mv: 3650, charge: 'battery'), isFalse);
      expect(isDfuBatteryTooLow(battery: 85, mv: 4000, charge: 'battery'), isFalse);
      expect(isDfuBatteryTooLow(battery: null, mv: null, charge: null), isFalse);
      expect(isDfuBatteryTooLow(battery: 25, mv: 0, charge: 'battery'), isFalse);
    });

    test('allows charging and full regardless of battery percentage or voltage', () {
      expect(isDfuBatteryTooLow(battery: 5, mv: 3400, charge: 'charging'), isFalse);
      expect(isDfuBatteryTooLow(battery: 0, mv: 3300, charge: 'charging'), isFalse);
      expect(isDfuBatteryTooLow(battery: 10, mv: 3500, charge: 'full'), isFalse);
    });
  });

  testWidgets('lowBattery platform errors format cleanly in zh and en', (tester) async {
    Future<BuildContext> ctxFor(Locale locale) async {
      late BuildContext ctx;
      await tester.pumpWidget(MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(builder: (c) {
          ctx = c;
          return const SizedBox();
        }),
      ));
      return ctx;
    }

    final zh = await ctxFor(const Locale('zh'));
    expect(
      platformText(zh, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'battery': 15, 'min': 20})),
      '录音设备电量过低（现在 15%），需至少 20%（3.65 V）或充电后再升级',
    );
    expect(
      platformText(zh, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'mv': 3580, 'minMv': 3650})),
      '录音设备电压过低（现在 3.58 V），需至少 3.65 V 或充电后再升级',
    );

    final en = await ctxFor(const Locale('en'));
    expect(
      platformText(en, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'battery': 15, 'min': 20})),
      'Recorder battery is too low (now 15%). Charge to at least 20% (3.65 V) or connect power before updating',
    );
    expect(
      platformText(en, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'mv': 3580, 'minMv': 3650})),
      'Recorder battery voltage is too low (now 3.58 V). Charge to at least 3.65 V or connect power before updating',
    );
  });
}
