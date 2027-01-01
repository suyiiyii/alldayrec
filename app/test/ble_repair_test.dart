// One-tap iOS re-pair candidate banner and accurate kicked/pairing-lost wording.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_page.dart';
import 'package:live_record/recorder_status.dart';

Future<void> _noop(String _) async {}

void main() {
  group('bleRepairCandidate', () {
    test('returns candidate only for active disconnected matching LR board', () {
      final base = {
        'running': true,
        'connected': false,
        'source': 'ble',
        'repairCandidate': {'name': 'LR-R2C-1A2B', 'id': 'ble-id-new', 'rssi': -60},
      };
      expect(bleRepairCandidate(base, boundName: 'LR-R2C-1A2B'), (name: 'LR-R2C-1A2B', id: 'ble-id-new'));
      expect(bleRepairCandidate({...base, 'connected': true}, boundName: 'LR-R2C-1A2B'), isNull);
      expect(bleRepairCandidate({...base, 'running': false}, boundName: 'LR-R2C-1A2B'), isNull);
      expect(bleRepairCandidate({...base, 'source': 'mic'}, boundName: 'LR-R2C-1A2B'), isNull);
      expect(bleRepairCandidate(base, boundName: 'LR-R2C-9999'), isNull);
      expect(
        bleRepairCandidate({
          ...base,
          'repairCandidate': {'name': 'D3200-1A2B', 'id': 'ble-id-new'},
        }, boundName: 'D3200-1A2B'),
        isNull,
      );
      expect(
        bleRepairCandidate({
          ...base,
          'repairCandidate': {'name': 'LR-R2C-1A2B', 'id': ''},
        }, boundName: 'LR-R2C-1A2B'),
        isNull,
      );
    });
  });

  group('RecorderPage one-tap re-pair & kicked copy', () {
    late Map recorder;
    late Map status;
    late List<MethodCall> calls;
    String? repairError;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      calls = [];
      repairError = null;
      recorder = {'name': 'LR-R2C-1A2B', 'model': 'LR-R2C', 'kicked': false};
      status = {
        'running': true,
        'connected': false,
        'source': 'ble',
        'link': {'code': 'away', 'lastSeen': 1800000000000},
        'repairCandidate': {'name': 'LR-R2C-1A2B', 'id': 'ble-id-new', 'rssi': -58},
        'hw': {},
      };
    });

    Future<void> open(WidgetTester tester, {Locale locale = const Locale('zh')}) async {
      tester.view.physicalSize = const Size(1170, 2532);  // 390 x 844 logical
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('live_record/recorder'),
        (call) async {
          calls.add(call);
          if (call.method == 'recorder') return recorder;
          if (call.method == 'status') return status;
          if (call.method == 'repair') {
            if (repairError != null) throw PlatformException(code: repairError!);
            status = {
              ...status,
              'link': {'code': 'connecting'},
              'repairCandidate': null,
            };
            return null;
          }
          return null;
        },
      );
      await tester.pumpWidget(MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: RecorderDetailPage(deviceName: 'LR-R2C-1A2B', onSource: _noop)),
      ));
      await tester.pump();
      await tester.pump();
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    }

    testWidgets('shows one-tap Re-pair banner and invokes native repair without unbind/stop', (tester) async {
      await open(tester, locale: const Locale('zh'));
      expect(find.text('发现可重新配对的 LR-R2C-1A2B'), findsOneWidget);
      expect(find.text('一键重新配对'), findsOneWidget);

      await tester.tap(find.text('一键重新配对'));
      await tester.pump();
      await tester.pump();

      final repairCalls = calls.where((c) => c.method == 'repair').toList();
      expect(repairCalls, hasLength(1));
      expect(repairCalls.single.arguments, {'name': 'LR-R2C-1A2B', 'address': 'ble-id-new'});
      expect(calls.where((c) => c.method == 'stop' || c.method == 'unbind'), isEmpty);
      expect(find.text('一键重新配对'), findsNothing);
      await close(tester);
    });

    testWidgets('shows English Re-pair button and surfaces native repair error', (tester) async {
      repairError = 'repairNotFound';
      await open(tester, locale: const Locale('en'));
      expect(find.text('Ready to re-pair LR-R2C-1A2B'), findsOneWidget);
      expect(find.text('Re-pair'), findsOneWidget);

      await tester.tap(find.text('Re-pair'));
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('no longer nearby to re-pair'), findsOneWidget);
      await close(tester);
    });

    testWidgets('hides Re-pair banner when already connected', (tester) async {
      status = {...status, 'connected': true, 'link': {'code': 'connected'}};
      await open(tester, locale: const Locale('zh'));
      expect(find.text('一键重新配对'), findsNothing);
      await close(tester);
    });

    testWidgets('kicked state shows accurate reset-or-other-phone wording in zh and en', (tester) async {
      recorder = {'name': 'LR-R2C-1A2B', 'model': 'LR-R2C', 'kicked': true};
      status = {'running': true, 'connected': false, 'source': 'ble', 'link': {'code': 'kicked'}, 'hw': {}};

      await open(tester, locale: const Locale('zh'));
      expect(find.text('配对已失效'), findsOneWidget);
      expect(find.textContaining('配对已失效（设备可能被重置或被其他手机绑定）'), findsOneWidget);
      expect(find.text('一键重新配对'), findsNothing);
      await close(tester);

      await open(tester, locale: const Locale('en'));
      expect(find.text('Pairing lost'), findsOneWidget);
      expect(find.textContaining('Pairing lost (device may have been reset or bound to another phone)'), findsOneWidget);
      expect(find.text('Re-pair'), findsNothing);
      await close(tester);
    });
  });
}
