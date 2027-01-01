import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/add_recorder_page.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('live_record/recorder');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const name = 'LR-R2C-A1B2';
  final calls = <MethodCall>[];
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'bind') throw PlatformException(code: 'permission_denied');
      if (call.method == 'unbind') return 'legacy';
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('denied selection never stops or changes the old source', () async {
    await expectLater(Recorder.bind(name, 'candidate'), throwsA(isA<PlatformException>()));
    expect(calls.map((c) => c.method), ['bind']);
    expect(calls.single.arguments, {'name': name, 'address': 'candidate', 'confirmed': true});
  });

  test('offline removal and confirmed clear are independent', () async {
    await Recorder.localRemove(name);
    expect(calls.single.method, 'local_remove');
    expect(await Recorder.unbind(device: name, session: 'connection'), 'legacy');
    expect(calls.map((c) => c.method), ['local_remove', 'unbind']);
    expect(calls[1].arguments, {'device': name, 'session': 'connection'});
  });

  test('missing board confirmation never becomes a local removal', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true; // an old host cannot attest the result
    });
    await expectLater(Recorder.unbind(device: name, session: 'connection'),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'uncertain')));
    expect(calls.single.method, 'unbind');
  });

  test('canRingNearbyUnbound allows only reachable idle unbound LR units', () {
    Map row({String n = 'LR-R2C-A1B2', String addr = 'aa', int state = 0, bool busy = false, bool gone = false, bool ambiguous = false}) =>
        {'name': n, 'address': addr, 'state': state, 'busy': busy, 'gone': gone, 'ambiguous': ambiguous};

    // Allowed: unbound LR (legacy state=0, v2 LR_AUTHS state=0x20, paused state=0x04)
    expect(canRingNearbyUnbound(row(state: 0)), isTrue);
    expect(canRingNearbyUnbound(row(state: 0x20)), isTrue);
    expect(canRingNearbyUnbound(row(state: 0x24)), isTrue);

    // Denied: BOUND (0x01), CLAIMED (0x40), both (0x41), busy, connected (0x02), gone, ambiguous, unknown (-1), D3200
    expect(canRingNearbyUnbound(row(state: 0x01)), isFalse);
    expect(canRingNearbyUnbound(row(state: 0x21)), isFalse);
    expect(canRingNearbyUnbound(row(state: 0x40)), isFalse);
    expect(canRingNearbyUnbound(row(state: 0x60)), isFalse);
    expect(canRingNearbyUnbound(row(state: 0x41)), isFalse);
    expect(canRingNearbyUnbound(row(state: 0x02)), isFalse);
    expect(canRingNearbyUnbound(row(state: -1)), isFalse);
    expect(canRingNearbyUnbound(row(busy: true)), isFalse);
    expect(canRingNearbyUnbound(row(gone: true)), isFalse);
    expect(canRingNearbyUnbound(row(ambiguous: true)), isFalse);
    expect(canRingNearbyUnbound(row(n: 'D3200-CAFE', state: 0)), isFalse);
    expect(canRingNearbyUnbound(row(n: 'OtherDevice-1234', state: 0)), isFalse);
    expect(canRingNearbyUnbound(row(n: 'Bean-0001', state: 0)), isFalse);
    expect(canRingNearbyUnbound(row(n: 'LR-', state: 0)), isFalse);
    expect(canRingNearbyUnbound(row(addr: '')), isFalse);
  });

  test('bindConfirmKind distinguishes v2 LR, legacy LR, and D3200 bean', () {
    expect(bindConfirmKind({'name': 'LR-R2C-A1B2', 'state': 0x20}), BindConfirmKind.v2Recorder);
    expect(bindConfirmKind({'name': 'LR-R2C-A1B2', 'state': 0x61}), BindConfirmKind.v2Recorder);
    expect(bindConfirmKind({'name': 'LR-P3-1234', 'state': 0}), BindConfirmKind.legacyRecorder);
    expect(bindConfirmKind({'name': 'LR-P3-1234', 'state': -1}), BindConfirmKind.legacyRecorder);
    expect(bindConfirmKind({'name': 'D3200-CAFE', 'state': 0}), BindConfirmKind.bean);
    expect(bindConfirmKind({'name': 'D3200-CAFE', 'state': 0x20}), BindConfirmKind.bean);
  });

  testWidgets('AddRecorderPage shows Ring only for unbound LR, prevents double-tap, shows error SnackBar, and allows bind', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Completer<void>? findGate;
    String? findError;

    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'permissions':
          return {'bluetooth': true, 'bluetoothOn': true, 'notifications': true, 'battery': true};
        case 'scan':
          return null;
        case 'nearby':
          return [
            {'name': 'LR-R2C-1111', 'address': 'a1', 'fullNameConfirmed': true, 'rssi': -50, 'state': 0x20, 'mv': 3900, 'card': 0, 'busy': false, 'flags': -1},
            {'name': 'LR-P3-2222', 'address': 'a2', 'fullNameConfirmed': true, 'rssi': -60, 'state': 0x00, 'mv': 3800, 'card': 0, 'busy': false, 'flags': -1},
            {'name': 'LR-R2C-3333', 'address': 'a3', 'fullNameConfirmed': true, 'rssi': -65, 'state': 0x61, 'mv': 3850, 'card': 0, 'busy': false, 'flags': -1},
            {'name': 'LR-P3-4444', 'address': 'a4', 'fullNameConfirmed': true, 'rssi': -70, 'state': -1, 'mv': -1, 'card': -1, 'busy': false, 'flags': -1},
            {'name': 'D3200-5555', 'address': 'a5', 'fullNameConfirmed': true, 'rssi': -55, 'state': 0, 'mv': -1, 'card': -1, 'busy': false, 'flags': 0x80},
            {'name': 'OtherBle-6666', 'address': 'a6', 'fullNameConfirmed': true, 'rssi': -58, 'state': 0, 'mv': -1, 'card': -1, 'busy': false, 'flags': -1},
          ];
        case 'find':
          if (findGate != null) await findGate.future;
          if (findError != null) throw PlatformException(code: findError);
          return null;
        case 'recorder':
          return <String, Object?>{};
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

    // Only the two unbound LR units (LR-R2C-1111 & LR-P3-2222) show Ring ("响一下").
    expect(find.text('响一下'), findsNWidgets(2));
    // A bean's vendor binding is said in words, without its raw flags byte.
    expect(find.textContaining('已绑定厂商 App'), findsOneWidget);
    expect(find.textContaining('0x'), findsNothing);
    // All five devices can still be bound.
    expect(find.text('绑定'), findsNWidgets(5));

    // In-flight ring shows spinner, prevents double-tap, and does NOT block tapping Bind.
    findGate = Completer<void>();
    await tester.tap(find.text('响一下').first);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(calls.where((c) => c.method == 'find').single.arguments, {'address': 'a1', 'name': 'LR-R2C-1111', 'seconds': 5});

    // Tapping Bind while Ring is in-flight still opens the v2 confirmation dialog immediately.
    await tester.tap(find.text('绑定').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('绑定 LR-R2C-1111？'), findsOneWidget);
    expect(find.textContaining('绑定到当前账号'), findsOneWidget);
    expect(find.textContaining('认领'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Finish the first ring -> button enters cooldown and stays disabled against rapid repeat taps.
    findGate.complete();
    findGate = null;
    await tester.pump();
    expect(find.textContaining('响铃中'), findsOneWidget);

    // Second unbound LR fails -> surfaces clear floating SnackBar.
    findError = 'findTimeout';
    await tester.tap(find.text('响一下').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('连接超时'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('AddRecorderPage bind dialog shows plain-language copy for v2 LR, legacy LR, and D3200 in zh and en', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'permissions':
          return {'bluetooth': true, 'bluetoothOn': true, 'notifications': true, 'battery': true};
        case 'scan':
          return null;
        case 'nearby':
          return [
            {'name': 'LR-R2C-A1B2', 'address': 'a1', 'fullNameConfirmed': true, 'rssi': -50, 'state': 0x20, 'mv': 3900, 'card': 0, 'busy': false, 'flags': -1},
            {'name': 'LR-P3-C3D4', 'address': 'a2', 'fullNameConfirmed': true, 'rssi': -60, 'state': 0x00, 'mv': 3800, 'card': 0, 'busy': false, 'flags': -1},
            {'name': 'D3200-E5F6', 'address': 'a3', 'fullNameConfirmed': true, 'rssi': -65, 'state': 0, 'mv': -1, 'card': -1, 'busy': false, 'flags': 0x00},
          ];
        default:
          return null;
      }
    });

    for (final (locale, bindLabel, cancelLabel, expects, forbidden) in <(Locale, String, String, List<String>, List<String>)>[
      (
        const Locale('zh'),
        '绑定',
        '取消',
        ['绑定到当前账号', '普通蓝牙配对', '不会更改原厂绑定'],
        ['认领', '租约', '签发'],
      ),
      (
        const Locale('en'),
        'Bind',
        'Cancel',
        ['bound to your current account', 'standard Bluetooth', 'without changing its vendor pairing'],
        ['claim', 'lease'],
      ),
    ]) {
      await tester.pumpWidget(MaterialApp(
        key: ValueKey(locale.languageCode),
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const AddRecorderPage(),
      ));
      await tester.pump();
      await tester.pump();

      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text(bindLabel).at(i));
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        expect(dialog, findsOneWidget);
        expect(find.descendant(of: dialog, matching: find.textContaining(expects[i])), findsOneWidget);
        for (final bad in forbidden) {
          expect(find.descendant(of: dialog, matching: find.textContaining(bad)), findsNothing);
        }
        await tester.tap(find.text(cancelLabel));
        await tester.pumpAndSettle();
      }
    }

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
