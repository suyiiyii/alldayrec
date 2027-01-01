// Low-battery OTA guard boundaries, dialog override flow, and formatting (firmware.dart & recorder_status.dart):
// <20% or <3.65 V on battery refused by default; >=20% & >=3.65 V allowed; charging/full allowed;
// explicit secondary confirmation in the dialog passes allowLowBattery=true to native DFU.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/firmware.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

    test('allows charging, full, and usb_idle regardless of battery percentage or voltage', () {
      expect(isDfuBatteryTooLow(battery: 5, mv: 3400, charge: 'charging'), isFalse);
      expect(isDfuBatteryTooLow(battery: 0, mv: 3300, charge: 'charging'), isFalse);
      expect(isDfuBatteryTooLow(battery: 10, mv: 3500, charge: 'full'), isFalse);
      expect(isDfuBatteryTooLow(battery: 0, mv: 1400, charge: 'usb_idle'), isFalse);
      expect(isDfuBatteryTooLow(battery: null, mv: 600, charge: 'usb_idle'), isFalse);
    });
  });

  Future<BuildContext> ctxFor(WidgetTester tester, Locale locale) async {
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

  testWidgets('lowBattery platform errors format cleanly in zh and en, preferring mv when battery >= min', (tester) async {
    final zh = await ctxFor(tester, const Locale('zh'));
    expect(
      platformText(zh, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'battery': 15, 'min': 20})),
      '录音设备电量过低（现在 15%），需至少 20%（3.65 V）或充电后再升级',
    );
    expect(
      platformText(zh, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'mv': 3580, 'minMv': 3650})),
      '录音设备电压过低（现在 3.58 V），需至少 3.65 V 或充电后再升级',
    );
    expect(
      platformText(zh, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'battery': 20, 'mv': 3640, 'min': 20, 'minMv': 3650})),
      '录音设备电压过低（现在 3.64 V），需至少 3.65 V 或充电后再升级',
    );
    expect(
      platformText(zh, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'min': 20})),
      '录音设备电量过低，需至少 20%（3.65 V）或充电后再升级',
    );

    final en = await ctxFor(tester, const Locale('en'));
    expect(
      platformText(en, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'battery': 15, 'min': 20})),
      'Recorder battery is too low (now 15%). Charge to at least 20% (3.65 V) or connect power before updating',
    );
    expect(
      platformText(en, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'mv': 3580, 'minMv': 3650})),
      'Recorder battery voltage is too low (now 3.58 V). Charge to at least 3.65 V or connect power before updating',
    );
    expect(
      platformText(en, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'battery': 20, 'mv': 3640, 'min': 20, 'minMv': 3650})),
      'Recorder battery voltage is too low (now 3.64 V). Charge to at least 3.65 V or connect power before updating',
    );
    expect(
      platformText(en, PlatformException(code: 'lowBattery', details: {'code': 'lowBattery', 'min': 20})),
      'Recorder battery is too low. Charge to at least 20% (3.65 V) or connect power before updating',
    );
  });

  group('showDfuConfirmDialog', () {
    final fw = {'model': 'LR-R2C', 'version': '20261228.120000-abcdef0', 'sha256': '00'};

    Future<DfuConfirmAction?> openDialog(
      WidgetTester tester, {
      Locale locale = const Locale('zh'),
      String model = 'LR-R2C',
      Map? firmware,
      int? battery,
      int? mv,
      String? charge,
      required Future<void> Function(WidgetTester tester) interact,
    }) async {
      DfuConfirmAction? got;
      await tester.pumpWidget(MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(builder: (c) {
            return ElevatedButton(
              onPressed: () async {
                got = await showDfuConfirmDialog(
                  c,
                  model: model,
                  currentFw: '20261227.000000-1111111',
                  firmware: firmware ?? fw,
                  battery: battery,
                  mv: mv,
                  charge: charge,
                );
              },
              child: const Text('open'),
            );
          }),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await interact(tester);
      return got;
    }

    testWidgets('normal battery enables startUpdate and hides force override', (tester) async {
      final got = await openDialog(
        tester,
        battery: 60,
        mv: 3900,
        charge: 'battery',
        interact: (t) async {
          expect(find.text('忽略低电继续'), findsNothing);
          final btn = t.widget<FilledButton>(find.widgetWithText(FilledButton, '开始升级'));
          expect(btn.onPressed, isNotNull);
          await t.tap(find.text('开始升级'));
          await t.pumpAndSettle();
        },
      );
      expect(got, DfuConfirmAction.start);
    });

    testWidgets('charging bypasses low battery without force override', (tester) async {
      final got = await openDialog(
        tester,
        battery: 3,
        mv: 3360,
        charge: 'charging',
        interact: (t) async {
          expect(find.text('忽略低电继续'), findsNothing);
          final btn = t.widget<FilledButton>(find.widgetWithText(FilledButton, '开始升级'));
          expect(btn.onPressed, isNotNull);
          await t.tap(find.text('开始升级'));
          await t.pumpAndSettle();
        },
      );
      expect(got, DfuConfirmAction.start);
    });

    testWidgets('usb_idle allows update with explicit cable-disturbance warning', (tester) async {
      final got = await openDialog(
        tester,
        battery: 0,
        mv: 1400,
        charge: 'usb_idle',
        interact: (t) async {
          expect(find.text('忽略低电继续'), findsNothing);
          expect(find.textContaining('已插电 · 充电异常（当前 0% · 1.40 V）'), findsOneWidget);
          expect(find.textContaining('切勿碰触充电线'), findsOneWidget);
          expect(find.textContaining('先拔掉录音设备的 USB'), findsNothing);
          expect(find.byIcon(Icons.battery_alert_rounded), findsOneWidget);
          final btn = t.widget<FilledButton>(find.widgetWithText(FilledButton, '开始升级'));
          expect(btn.onPressed, isNotNull);
          await t.tap(find.text('开始升级'));
          await t.pumpAndSettle();
        },
      );
      expect(got, DfuConfirmAction.start);
    });

    testWidgets('legacy 0% + full shows charging anomaly cable warning in English and allows update', (tester) async {
      final got = await openDialog(
        tester,
        locale: const Locale('en'),
        battery: 0,
        mv: null,
        charge: 'full',
        interact: (t) async {
          expect(find.text('Force update'), findsNothing);
          expect(find.textContaining('Plugged in · charging issue (now 0%)'), findsOneWidget);
          expect(find.textContaining('do not touch the charging cable'), findsOneWidget);
          expect(find.textContaining('Unplug the recorder'), findsNothing);
          final btn = t.widget<FilledButton>(find.widgetWithText(FilledButton, 'Start update'));
          expect(btn.onPressed, isNotNull);
          await t.tap(find.text('Start update'));
          await t.pumpAndSettle();
        },
      );
      expect(got, DfuConfirmAction.start);
    });

    testWidgets('low battery disables startUpdate by default and requires second confirmation to force', (tester) async {
      final got = await openDialog(
        tester,
        battery: 2,
        mv: 3360,
        charge: 'battery',
        interact: (t) async {
          expect(find.textContaining('电量过低（现在 2%）'), findsOneWidget);
          final btn = t.widget<FilledButton>(find.widgetWithText(FilledButton, '开始升级'));
          expect(btn.onPressed, isNull);
          await t.tap(find.text('忽略低电继续'));
          await t.pumpAndSettle();
          expect(find.text('忽略低电限制继续升级？'), findsOneWidget);
          // Canceling the second dialog returns to the first dialog without starting.
          await t.tap(find.text('取消').last);
          await t.pumpAndSettle();
          expect(find.text('忽略低电限制继续升级？'), findsNothing);
          expect(find.text('忽略低电继续'), findsOneWidget);
          // Second attempt confirms force override.
          await t.tap(find.text('忽略低电继续'));
          await t.pumpAndSettle();
          await t.tap(find.text('仍要升级'));
          await t.pumpAndSettle();
        },
      );
      expect(got, DfuConfirmAction.forceLowBattery);
    });

    testWidgets('battery >= 20% with voltage < 3.65 V shows voltage error instead of percentage error', (tester) async {
      final got = await openDialog(
        tester,
        locale: const Locale('en'),
        battery: 22,
        mv: 3640,
        charge: 'battery',
        interact: (t) async {
          expect(find.textContaining('battery voltage is too low (now 3.64 V)'), findsOneWidget);
          expect(find.textContaining('now 22%'), findsNothing);
          final btn = t.widget<FilledButton>(find.widgetWithText(FilledButton, 'Start update'));
          expect(btn.onPressed, isNull);
          await t.tap(find.text('Force update'));
          await t.pumpAndSettle();
          expect(find.text('Update despite low battery?'), findsOneWidget);
          await t.tap(find.text('Update anyway'));
          await t.pumpAndSettle();
        },
      );
      expect(got, DfuConfirmAction.forceLowBattery);
    });

    testWidgets('model mismatch never allows force override even when battery is low', (tester) async {
      final got = await openDialog(
        tester,
        model: 'LR-R2C',
        firmware: {'model': 'LR-P3', 'version': '20261228.120000-abcdef0', 'sha256': '00'},
        battery: 5,
        mv: 3400,
        charge: 'battery',
        interact: (t) async {
          expect(find.text('忽略低电继续'), findsNothing);
          final btn = t.widget<FilledButton>(find.widgetWithText(FilledButton, '开始升级'));
          expect(btn.onPressed, isNull);
          await t.tap(find.text('取消'));
          await t.pumpAndSettle();
        },
      );
      expect(got, DfuConfirmAction.cancel);
    });
  });

  group('FirmwarePage DFU channel propagation', () {
    const ch = MethodChannel('live_record/recorder');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
    });

    Future<Map<Object?, Object?>?> runFirmwarePageUpdate(
      WidgetTester tester, {
      required Map<String, Object?> hw,
      required bool expectForce,
    }) async {
      SharedPreferences.setMockInitialValues({'server': 'https://example.invalid', 'token': 'tok'});
      var running = true;
      Map<Object?, Object?>? dfuArgs;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        switch (call.method) {
          case 'deviceName':
            return 'test-phone';
          case 'recorder':
            return {'fw': '20261227.000000-1111111'};
          case 'status':
            return {'running': running, 'dfuBusy': false, 'hw': running ? hw : <String, Object?>{}};
          case 'stop':
            running = false;
            return null;
          case 'dfu':
            dfuArgs = call.arguments as Map<Object?, Object?>;
            return null;
          default:
            return null;
        }
      });

      final client = MockClient((req) async {
        if (req.url.path == '/api/firmware') {
          return http.Response(
            jsonEncode([
              {'model': 'LR-R2C', 'version': '20261228.120000-abcdef0', 'sha256': 'aa' * 32, 'uploaded': '2026-12-28T05:00:00Z', 'notes': 'fix'}
            ]),
            200,
          );
        }
        if (req.url.path == '/api/upgrades') return http.Response('[]', 200);
        if (req.url.path.endsWith('.zip')) return http.Response.bytes(Uint8List.fromList([1, 2, 3, 4]), 200);
        return http.Response('not found', 404);
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: FirmwarePage(name: 'LR-R2C-TEST', model: 'LR-R2C'),
        ));
        await tester.pumpAndSettle();
        await tester.tap(find.text('升级到最新版本'));
        await tester.pumpAndSettle();
        if (expectForce) {
          await tester.tap(find.text('忽略低电继续'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('仍要升级'));
        } else {
          await tester.tap(find.text('开始升级'));
        }
        await tester.pumpAndSettle();
      }, () => client);

      return dfuArgs;
    }

    testWidgets('passes allowLowBattery=true after explicit second confirmation', (tester) async {
      final args = await runFirmwarePageUpdate(
        tester,
        hw: {'fw': '20261227.000000-1111111', 'battery': 2, 'mv': 3360, 'charge': 'battery'},
        expectForce: true,
      );
      expect(args, isNotNull);
      expect(args!['allowLowBattery'], isTrue);
      expect(args['battery'], 2);
      expect(args['mv'], 3360);
      expect(args['charge'], 'battery');
    });

    testWidgets('passes allowLowBattery=false on normal update', (tester) async {
      final args = await runFirmwarePageUpdate(
        tester,
        hw: {'fw': '20261227.000000-1111111', 'battery': 80, 'mv': 4000, 'charge': 'battery'},
        expectForce: false,
      );
      expect(args, isNotNull);
      expect(args!['allowLowBattery'], isFalse);
      expect(args['battery'], 80);
      expect(args['mv'], 4000);
      expect(args['charge'], 'battery');
    });

    testWidgets('usb_idle starts update directly without force override and forwards charge+mv', (tester) async {
      final args = await runFirmwarePageUpdate(
        tester,
        hw: {'fw': '20261227.000000-1111111', 'battery': 0, 'mv': 1400, 'charge': 'usb_idle'},
        expectForce: false,
      );
      expect(args, isNotNull);
      expect(args!['allowLowBattery'], isFalse);
      expect(args['battery'], 0);
      expect(args['mv'], 1400);
      expect(args['charge'], 'usb_idle');
    });
  });

  group('Dual-transport OTA routing and download_path validation', () {
    const ch = MethodChannel('live_record/recorder');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
    });

    test('deviceOtaTransport defaults to legacy_dfu and recognizes mcumgr_smp', () {
      expect(deviceOtaTransport(null), otaTransportLegacy);
      expect(deviceOtaTransport({}), otaTransportLegacy);
      expect(deviceOtaTransport({'otaTransport': 'legacy_dfu'}), otaTransportLegacy);
      expect(deviceOtaTransport({'otaTransport': 'unknown_v99'}), otaTransportLegacy);
      expect(deviceOtaTransport({'otaTransport': 'mcumgr_smp'}), otaTransportMcumgr);
    });

    test('filterFirmwareForTransport filters mixed responses from older servers', () {
      final mixed = <Map>[
        {'model': 'LR-R2C', 'version': '20270101.100000-1111111'}, // legacy without transport field
        {'model': 'LR-R2C', 'version': '20270101.110000-2222222', 'transport': 'legacy_dfu'},
        {'model': 'LR-R2C', 'version': '20270101.120000-3333333', 'transport': 'mcumgr_smp'},
        {'model': 'LR-R2C', 'version': '20270101.130000-4444444', 'transport': 'other_future'},
      ];
      expect(
        filterFirmwareForTransport(mixed, otaTransportLegacy).map((v) => v['version']),
        ['20270101.100000-1111111', '20270101.110000-2222222'],
      );
      expect(
        filterFirmwareForTransport(mixed, otaTransportMcumgr).map((v) => v['version']),
        ['20270101.120000-3333333'],
      );
    });

    test('resolveFirmwareDownloadPath validates relative paths and blocks traversal', () {
      expect(
        resolveFirmwareDownloadPath({
          'model': 'LR-R2C',
          'version': '20270101.120000-abcdef0',
          'transport': 'mcumgr_smp',
          'download_path': '/api/firmware/LR-R2C/mcumgr_smp/20270101.120000-abcdef0.bin',
        }),
        '/api/firmware/LR-R2C/mcumgr_smp/20270101.120000-abcdef0.bin',
      );
      // Fallback when older server omits download_path on legacy_dfu
      expect(
        resolveFirmwareDownloadPath({'model': 'LR-R2C', 'version': '20270101.120000-abcdef0'}),
        '/api/firmware/LR-R2C/20270101.120000-abcdef0.zip',
      );
      // Missing download_path on mcumgr_smp is rejected instead of falling back to legacy .zip
      expect(
        resolveFirmwareDownloadPath({
          'model': 'LR-R2C',
          'version': '20270101.120000-abcdef0',
          'transport': 'mcumgr_smp',
        }),
        isNull,
      );
      // Traversal / absolute URL / outside prefix rejected
      for (final bad in [
        '/api/firmware/../../etc/passwd',
        '/api/firmware/LR-R2C/%2e%2e/secret.bin',
        '/api/firmware/LR-R2C/..\\evil.bin',
        'https://evil.example/api/firmware/LR-R2C/x.bin',
        '/other/firmware/LR-R2C/x.bin',
        '/api/firmware/',
        '/api/firmware/LR-R2C/x.bin?token=1',
      ]) {
        expect(
          resolveFirmwareDownloadPath({'model': 'LR-R2C', 'version': '1', 'download_path': bad}),
          isNull,
          reason: 'Should reject invalid download_path: $bad',
        );
      }
    });

    testWidgets('transportMismatch error formats clearly in zh and en', (tester) async {
      final zh = await ctxFor(tester, const Locale('zh'));
      expect(
        platformText(zh, PlatformException(code: 'transportMismatch')),
        contains('当前固件包不适用于这台设备'),
      );
      final en = await ctxFor(tester, const Locale('en'));
      expect(
        platformText(en, PlatformException(code: 'transportMismatch')),
        contains('does not match this recorder'),
      );
    });

    testWidgets('FirmwarePage queries transport=mcumgr_smp, filters legacy entries, uses download_path and forwards metadata',
        (tester) async {
      SharedPreferences.setMockInitialValues({'server': 'https://example.invalid', 'token': 'tok'});
      var running = true;
      Map<Object?, Object?>? dfuArgs;
      final requestedUrls = <Uri>[];
      final mcubootHash = '0c9e7963cb962e0ad0389283fb1f9d98e1365c84f80759de5f5d8ebf4518d654';

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        switch (call.method) {
          case 'deviceName':
            return 'test-phone';
          case 'recorder':
            return {'fw': '20270101.000000-1111111', 'otaTransport': 'mcumgr_smp', 'bootloader': null};
          case 'status':
            return {
              'running': running,
              'dfuBusy': false,
              'hw': running ? {'fw': '20270101.000000-1111111', 'battery': 85, 'mv': 4050, 'charge': 'battery'} : <String, Object?>{},
            };
          case 'stop':
            running = false;
            return null;
          case 'dfu':
            dfuArgs = call.arguments as Map<Object?, Object?>;
            return null;
          default:
            return null;
        }
      });

      final client = MockClient((req) async {
        requestedUrls.add(req.url);
        if (req.url.path == '/api/firmware') {
          // Simulate an older server returning both legacy and SMP entries even with ?transport=mcumgr_smp
          return http.Response(
            jsonEncode([
              {
                'model': 'LR-R2C',
                'version': '20270101.200000-9999999',
                'sha256': 'ff' * 32,
                'uploaded': '2027-01-01T20:00:00Z',
                'notes': 'legacy only',
                'transport': 'legacy_dfu',
              },
              {
                'model': 'LR-R2C',
                'version': '20270101.120000-abcdef0',
                'sha256': 'aa' * 32,
                'uploaded': '2027-01-01T12:00:00Z',
                'notes': 'mcuboot ab',
                'transport': 'mcumgr_smp',
                'format': 'mcuboot_bin',
                'download_path': '/api/firmware/LR-R2C/mcumgr_smp/20270101.120000-abcdef0.bin',
                'mcuboot_hash': mcubootHash,
              },
            ]),
            200,
          );
        }
        if (req.url.path == '/api/upgrades') return http.Response('[]', 200);
        if (req.url.path == '/api/firmware/LR-R2C/mcumgr_smp/20270101.120000-abcdef0.bin') {
          return http.Response.bytes(Uint8List.fromList([0x3d, 0xb8, 0xf3, 0x96]), 200);
        }
        return http.Response('not found', 404);
      });

      await http.runWithClient(() async {
        await tester.pumpWidget(const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: FirmwarePage(name: 'LR-R2C-TEST', model: 'LR-R2C'),
        ));
        await tester.pumpAndSettle();
        // Legacy version filtered out; SMP version shown
        expect(find.text('20270101.200000-9999999'), findsNothing);
        expect(find.text('20270101.120000-abcdef0'), findsWidgets);
        await tester.tap(find.text('升级到最新版本'));
        await tester.pumpAndSettle();
        // Adafruit unknownBoot warning must be skipped for mcumgr_smp
        expect(find.textContaining('无法读取设备版本'), findsNothing);
        await tester.tap(find.text('开始升级'));
        await tester.pumpAndSettle();
      }, () => client);

      expect(
        requestedUrls.any((u) => u.path == '/api/firmware' && u.queryParameters['transport'] == 'mcumgr_smp'),
        isTrue,
      );
      expect(
        requestedUrls.any((u) => u.path == '/api/firmware/LR-R2C/mcumgr_smp/20270101.120000-abcdef0.bin'),
        isTrue,
      );
      expect(dfuArgs, isNotNull);
      expect(dfuArgs!['transport'], 'mcumgr_smp');
      expect(dfuArgs!['format'], 'mcuboot_bin');
      expect(dfuArgs!['mcubootHash'], mcubootHash);
      expect(dfuArgs!['unknownBootConfirmed'], isFalse);
    });

    test('installFirmware rejects cross-channel package before downloading', () async {
      var httpCalled = false;
      final client = MockClient((req) async {
        httpCalled = true;
        return http.Response('unexpected', 500);
      });
      await http.runWithClient(() async {
        await expectLater(
          () => installFirmware(
            {
              'model': 'LR-R2C',
              'version': '20270101.120000-abcdef0',
              'sha256': 'aa' * 32,
              'transport': 'mcumgr_smp',
              'download_path': '/api/firmware/LR-R2C/mcumgr_smp/20270101.120000-abcdef0.bin',
            },
            80,
            4000,
            'battery',
            deviceTransport: otaTransportLegacy,
          ),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'transportMismatch')),
        );
      }, () => client);
      expect(httpCalled, isFalse);
    });
  });
}
