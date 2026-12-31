import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/add_recorder_page.dart';
import 'package:live_record/find_recorders_page.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ch = MethodChannel('live_record/recorder');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
  });

  test('isOwnRecorderName accepts LR-* hardware and excludes third-party beans', () {
    expect(isOwnRecorderName('LR-R2C-0A01'), isTrue);
    expect(isOwnRecorderName('LR-P3-12AB'), isTrue);
    expect(isOwnRecorderName('LR-R2C'), isTrue);
    expect(isOwnRecorderName('D3200-0A0B'), isFalse);
    expect(isOwnRecorderName('OtherDevice'), isFalse);
    expect(isOwnRecorderName(null), isFalse);
  });

  test('hyphenated LR models keep one binding across address changes', () {
    const name = 'LR-N6-2022-ABCD';
    expect(isOwnRecorderName(name), isTrue);
    expect(isOwnRecorderName('LR-N6--ABCD'), isFalse);
    expect(isOwnRecorderName('LR-N6-'), isFalse);
    final rows = mergeNearby([], [{'address': 'one', 'fullNameConfirmed': true, 'name': name, 'rssi': -60}]);
    expect(mergeNearby(rows, [{'address': 'two', 'fullNameConfirmed': true, 'name': name, 'rssi': -55}]).single['address'], 'two');
  });

  test('RecorderAliases loads, saves, trims, clears, and handles bad JSON', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await RecorderAliases.load(), isEmpty);
    expect(RecorderAliases.display({}, 'LR-R2C-0A01'), 'LR-R2C-0A01');

    final afterSet = await RecorderAliases.set('LR-R2C-0A01', '  Desk Black  ');
    expect(afterSet, {'LR-R2C-0A01': 'Desk Black'});
    expect(RecorderAliases.display(afterSet, 'LR-R2C-0A01'), 'Desk Black');
    expect(await RecorderAliases.load(), {'LR-R2C-0A01': 'Desk Black'});

    final afterClear = await RecorderAliases.set('LR-R2C-0A01', '   ');
    expect(afterClear, isEmpty);
    expect(await RecorderAliases.load(), isEmpty);

    SharedPreferences.setMockInitialValues({'recorder_aliases': 'not-json'});
    expect(await RecorderAliases.load(), isEmpty);
  });

  testWidgets('FindRecordersPage lists LR-* devices, edits alias, rings, stops, and surfaces errors', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final calls = <MethodCall>[];
    String? failCode;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'permissions':
          return {'bluetooth': true, 'bluetoothOn': true, 'notifications': true, 'battery': true};
        case 'scan':
          return null;
        case 'recorder':
          return {'name': 'LR-R2C-0A01'};
        case 'status':
          return {'running': false, 'connected': false};
        case 'nearby':
          return [
            {'name': 'LR-R2C-0A01', 'address': 'addr-1', 'rssi': -55, 'state': 1, 'mv': 3800, 'card': 0, 'busy': false},
            {'name': 'LR-R2C-0B02', 'address': 'addr-2', 'rssi': -72, 'state': 0, 'mv': 3900, 'card': 0, 'busy': false},
            {'name': 'D3200-0C03', 'address': 'addr-3', 'rssi': -50, 'state': 0, 'mv': -1, 'card': -1, 'busy': false},
          ];
        case 'find':
          if (failCode != null) throw PlatformException(code: failCode);
          return null;
        default:
          return null;
      }
    });

    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: FindRecordersPage()),
      ),
    );
    await tester.pump();
    await tester.pump();

    // Lists our LR-* hardware and excludes D3200-*
    expect(find.text('LR-R2C-0A01'), findsOneWidget);
    expect(find.text('LR-R2C-0B02'), findsOneWidget);
    expect(find.text('D3200-0C03'), findsNothing);

    // Tap Ring on first recorder -> invokes find with seconds: 5
    await tester.tap(find.text('响一下').first);
    await tester.pump();
    final ringCall = calls.lastWhere((c) => c.method == 'find');
    expect(ringCall.arguments, {'address': 'addr-1', 'name': 'LR-R2C-0A01', 'seconds': 5});
    expect(find.textContaining('停止'), findsOneWidget);

    // Tap Stop -> invokes find with seconds: 0
    await tester.tap(find.textContaining('停止').first);
    await tester.pump();
    final stopCall = calls.lastWhere((c) => c.method == 'find');
    expect(stopCall.arguments, {'address': 'addr-1', 'name': 'LR-R2C-0A01', 'seconds': 0});

    // Edit alias for first recorder
    await tester.tap(find.byIcon(Icons.edit_outlined).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField), '01号测试豆');
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('01号测试豆'), findsOneWidget);
    expect(await RecorderAliases.load(), {'LR-R2C-0A01': '01号测试豆'});

    // Unsupported firmware error displays localized snackbar
    failCode = 'findUnsupported';
    await tester.tap(find.text('响一下').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('固件暂不支持寻找功能'), findsOneWidget);
  });
}
