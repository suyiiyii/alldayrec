// Multi-device concurrency & independent phone mic UI tests (SU-1778 / SU-1893):
// - Minimal list view in RecorderPage (0, 1, 2, 3 devices), single Add entry, cap-of-3 banner, independent switch,
//   tap card -> RecorderDetailPage (inheriting SU-1891 single Remove entry).
// - AddRecorderPage already-added badge, cap-of-3 enforcement, and binding without stopping existing links.
// - Independent phone mic switch in Home status sheet + StatusChip multi-source indicator.
// - D3200 Wi-Fi fast transfer mutex notice + NativeBridge.recorderSummary multi-device fields + l10n alignment.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_record/add_recorder_page.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/native_bridge.dart';
import 'package:live_record/recorder_page.dart';
import 'package:live_record/recorder_status.dart';

Future<void> _noop(String _) async {}

void main() {
  const channel = MethodChannel('live_record/recorder');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets('RecorderPage minimal list renders bound devices, independent toggle, cap of 3, and navigates to detail', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final calls = <MethodCall>[];
    final toggled = <(String, bool)>[];
    var devices = <Map<String, Object?>>[
      {
        'name': 'LR-R2C-1111',
        'model': 'LR-R2C',
        'enabled': true,
        'running': true,
        'connected': true,
        'hw': {'name': 'LR-R2C-1111', 'model': 'LR-R2C', 'battery': 88, 'charge': 'battery', 'store': 0, 'free_kb': 10000, 'total_kb': 16000},
        'sync': {'phase': 'live', 'owed_s': 0, 'stuck_s': 0, 'done_kb': 0, 'total_kb': 0},
      },
      {
        'name': 'D3200-2222',
        'model': 'D3200',
        'enabled': false,
        'running': false,
        'connected': false,
        'hw': {},
      },
    ];

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('com.llfbandit.record/messages'), (call) async {
      if (call.method == 'hasPermission') return true;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'), null));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'recorder':
          return {'name': devices.first['name'], 'model': devices.first['model'], 'devices': devices};
        case 'status':
          return {'running': true, 'source': 'ble', 'connected': true, 'devices': devices, 'mic': {'running': false}};
        case 'deviceName':
          return 'phone';
        default:
          return null;
      }
    });

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: RecorderPage(
          onSource: _noop,
          onToggleDevice: (name, on) async => toggled.add((name, on)),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('已添加的设备（2/3）'), findsOneWidget);
    expect(find.text('LR-R2C-1111'), findsOneWidget);
    expect(find.text('D3200-2222'), findsOneWidget);
    expect(find.text('88%'), findsOneWidget);
    expect(find.text('未启用'), findsOneWidget);
    expect(find.text('添加录音设备'), findsOneWidget);
    for (final jargon in ['本机待传队列', '板端', '归属', '切片', 'BLE 并发槽']) {
      expect(find.textContaining(jargon), findsNothing);
    }

    // Independent enable switch toggles only that device, never calling stop/stopMic
    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    expect(toggled, [('LR-R2C-1111', false)]);
    expect(calls.where((c) => c.method == 'stop' || c.method == 'stopMic'), isEmpty);

    // Tapping a device card opens RecorderDetailPage with single Remove entry
    await tester.tap(find.text('LR-R2C-1111'));
    await tester.pumpAndSettle();
    expect(find.byType(RecorderDetailPage), findsOneWidget);
    await tester.scrollUntilVisible(find.text('移除这台设备'), 300);
    expect(find.text('移除这台设备'), findsOneWidget);
    expect(find.text('仅从本机移除'), findsNothing);
    expect(find.text('解除绑定'), findsNothing);

    Navigator.of(tester.element(find.byType(RecorderDetailPage))).pop();
    await tester.pumpAndSettle();

    // Reaching cap (3/3) shows cap banner and disables Add button
    devices = [
      ...devices,
      {'name': 'LR-P3-3333', 'model': 'LR-P3', 'enabled': true, 'running': true, 'connected': false, 'hw': {}},
    ];
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('已添加的设备（3/3）'), findsOneWidget);
    expect(find.text('已添加 3/3 台录音设备（已达上限）'), findsOneWidget);
    final addButton = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '添加录音设备'));
    expect(addButton.onPressed, isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('AddRecorderPage marks bound devices, enforces cap of 3, and binds without stopping existing links', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final calls = <MethodCall>[];
    var bound = [
      {'name': 'LR-R2C-1111', 'model': 'LR-R2C'},
      {'name': 'D3200-2222', 'model': 'D3200'},
    ];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('com.llfbandit.record/messages'), (call) async {
      if (call.method == 'hasPermission') return true;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'), null));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'permissions':
          return {'bluetooth': true, 'bluetoothOn': true, 'notifications': true, 'battery': true};
        case 'recorder':
          return {'name': bound.first['name'], 'devices': bound};
        case 'nearby':
          return [
            {'name': 'LR-R2C-1111', 'address': 'a1', 'fullNameConfirmed': true, 'rssi': -50, 'state': 0x20, 'mv': 3900, 'card': 0, 'busy': false, 'flags': -1},
            {'name': 'LR-P3-3333', 'address': 'a3', 'fullNameConfirmed': true, 'rssi': -55, 'state': 0x20, 'mv': 3950, 'card': 0, 'busy': false, 'flags': -1},
          ];
        default:
          return null;
      }
    });

    await tester.pumpWidget(const MaterialApp(
      locale: Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: AddRecorderPage(),
    ));
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('已添加'), findsOneWidget);
    expect(find.text('绑定'), findsOneWidget);

    // Binding the 3rd device calls bind only and never calls stop/stopMic
    await tester.tap(find.text('绑定'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('绑定')));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'bind').single.arguments, {'name': 'LR-P3-3333', 'address': 'a3', 'confirmed': true});
    expect(calls.where((c) => c.method == 'stop' || c.method == 'stopMic'), isEmpty);

    // At 3/3 cap, AddRecorderPage displays banner and disables Bind for a 4th device
    bound = [...bound, {'name': 'LR-P3-3333', 'model': 'LR-P3'}];
    await tester.pumpWidget(const MaterialApp(
      key: ValueKey('cap-reached'),
      locale: Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: AddRecorderPage(),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.text('3/3 recorders added (limit reached)'), findsOneWidget);
    expect(find.textContaining('Added'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('Home status sheet offers independent phone mic toggle without stopping bound hardware', (tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': 'ble'});

    final calls = <MethodCall>[];
    var micRunning = false;
    final devices = [
      {
        'name': 'LR-R2C-1111',
        'model': 'LR-R2C',
        'enabled': true,
        'running': true,
        'connected': true,
        'hw': {'name': 'LR-R2C-1111', 'model': 'LR-R2C', 'battery': 82, 'charge': 'battery'},
        'sync': {'phase': 'live', 'owed_s': 0, 'stuck_s': 0, 'done_kb': 0, 'total_kb': 0},
      },
      {
        'name': 'D3200-2222',
        'model': 'D3200',
        'enabled': true,
        'running': true,
        'connected': true,
        'hw': {'name': 'D3200-2222', 'model': 'D3200', 'battery': 75, 'recording': true},
        'sync': {'phase': 'live', 'owed_s': 0, 'stuck_s': 0, 'done_kb': 0, 'total_kb': 0},
      },
    ];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('com.llfbandit.record/messages'), (call) async {
      if (call.method == 'hasPermission') return true;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'), null));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'recorder':
          return {'name': 'LR-R2C-1111', 'model': 'LR-R2C', 'devices': devices};
        case 'status':
          return {
            'running': true,
            'source': micRunning ? 'both' : 'ble',
            'connected': true,
            'hw': devices.first['hw'],
            'mic': {'running': micRunning},
            'devices': devices,
            'sync': {'phase': 'live', 'owed_s': 0, 'stuck_s': 0, 'done_kb': 0, 'total_kb': 0},
          };
        case 'startMic':
          micRunning = true;
          return null;
        case 'stopMic':
          micRunning = false;
          return null;
        case 'permissions':
          return {'mic': true, 'bluetooth': true, 'bluetoothOn': true, 'notifications': true, 'battery': true};
        case 'deviceName':
          return 'Test phone';
        case 'version':
          return '1.10.0+1';
        case 'nearby':
          return <Object>[];
        default:
          return null;
      }
    });

    await tester.pumpWidget(const MaterialApp(
      locale: Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Home(),
    ));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(seconds: 1));
    }

    // StatusChip shows 2-source badge when 2 hardware devices are active
    expect(find.descendant(of: find.byType(ActionChip), matching: find.text('2 路')), findsOneWidget);

    await tester.tap(find.byType(ActionChip));
    await tester.pumpAndSettle();

    expect(find.text('2 个来源同时录音中'), findsOneWidget);
    expect(find.text('手机麦克风'), findsOneWidget);
    expect(find.text('可与录音硬件同时开启，互不影响'), findsOneWidget);

    // Turning on phone mic calls startMic without calling stop/stopDevice
    await tester.tap(find.widgetWithText(SwitchListTile, '手机麦克风'));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'startMic'), hasLength(1));
    expect(calls.where((c) => c.method == 'stop' || c.method == 'stopDevice'), isEmpty);

    // Turning off phone mic calls stopMic only
    await tester.tap(find.widgetWithText(SwitchListTile, '手机麦克风'));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'stopMic'), hasLength(1));
    expect(calls.where((c) => c.method == 'stop' || c.method == 'stopDevice'), isEmpty);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('RecorderDetailPage shows D3200 Wi-Fi mutex busy notice when another bean holds Wi-Fi', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('com.llfbandit.record/messages'), (call) async {
      if (call.method == 'hasPermission') return true;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'), null));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'recorder':
          return {'name': 'D3200-B2B2', 'model': 'D3200'};
        case 'status':
          return {
            'running': true,
            'connected': true,
            'wifiHolder': 'D3200-A1A1',
            'devices': [
              {
                'name': 'D3200-B2B2',
                'model': 'D3200',
                'enabled': true,
                'running': true,
                'connected': true,
                'wifiBusyOther': true,
                'hw': {'name': 'D3200-B2B2', 'model': 'D3200', 'battery': 70, 'recording': false, 'total_kb': 200000, 'free_kb': 100000, 'store': 0},
                'sync': {'phase': 'live', 'owed_s': 0, 'stuck_s': 0, 'done_kb': 0, 'total_kb': 0},
              },
            ],
          };
        default:
          return null;
      }
    });

    for (final (locale, expected) in [
      (const Locale('zh'), '另一台录音设备正在 Wi‑Fi 快传，请等它传完再试'),
      (const Locale('en'), 'Another recorder is using Wi‑Fi fast transfer. Wait until it finishes and try again.'),
    ]) {
      await tester.pumpWidget(MaterialApp(
        key: ValueKey(locale.languageCode),
        locale: locale,
        theme: ThemeData(platform: TargetPlatform.android),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: RecorderDetailPage(deviceName: 'D3200-B2B2', onSource: _noop)),
      ));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text(expected), 300);
      expect(find.text(expected), findsOneWidget);
      final tile = tester.widget<ListTile>(find.ancestor(of: find.text(expected), matching: find.byType(ListTile)));
      expect(tile.onTap, isNull);
    }

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  test('NativeBridge.recorderSummary preserves legacy keys and adds sanitized mic + devices[]', () {
    final summary = recorderSummary({
      'running': true,
      'source': 'both',
      'connected': true,
      'tag': 'LR-R2C-1111',
      'hw': {'name': 'LR-R2C-1111', 'model': 'LR-R2C', 'battery': 90},
      'mic': {'running': true, 'internalPath': '/private-drop'},
      'maxDevices': 3,
      'wifiHolder': 'D3200-2222',
      'devices': [
        {
          'name': 'LR-R2C-1111',
          'model': 'LR-R2C',
          'enabled': true,
          'running': true,
          'connected': true,
          'hw': {'name': 'LR-R2C-1111', 'battery': 90, 'charge': 'battery'},
        },
        {
          'name': 'D3200-2222',
          'model': 'D3200',
          'enabled': true,
          'running': true,
          'connected': true,
          'wifiBusyOther': false,
          'hw': {'name': 'D3200-2222', 'battery': 65, 'recording': true},
        },
      ],
    });

    expect(summary['recording'], isTrue);
    expect(summary['connected'], isTrue);
    expect(summary['device_name'], 'LR-R2C-1111');
    expect(summary['device_type'], 'lr');
    expect((summary['mic'] as Map)['running'], isTrue);
    expect((summary['mic'] as Map).containsKey('internalPath'), isFalse);
    final devs = summary['devices'] as List;
    expect(devs, hasLength(2));
    expect((devs[0] as Map)['device_type'], 'lr');
    expect((devs[1] as Map)['device_type'], 'bean');
    expect((devs[1] as Map)['recording'], isTrue);
  });

  test('l10n maps beanWifi busy and deviceLimitReached cleanly in zh and en', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    expect(beanWifiAskedText(zh, 'busy'), contains('另一台录音设备'));
    expect(beanWifiAskedText(en, 'busy'), contains('Another recorder'));
    expect(zh.deviceLimitReached(3), contains('3'));
    expect(en.deviceLimitReached(3), contains('3'));
  });
}
