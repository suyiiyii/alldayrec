// 待传: shown for a real backlog, a failure or what a stop left, never for the piece on its way while it records.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_status.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/upload_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const channel = MethodChannel('live_record/recorder');

void main() {
  test('shouldShowPendingBacklog', () {
    const now = 1000000000;
    bool show(int pending, {bool running = true, int ageMs = 1000, Object? note}) => shouldShowPendingBacklog(
        {'running': running, 'pending': pending, 'pendingBytes': 4096 * pending, 'oldest': pending == 0 ? null : now - ageMs, 'note': note},
        nowMs: now);
    expect([show(0), show(1), show(2), show(2, ageMs: 44999)], everyElement(isFalse));
    expect([show(3), show(1, ageMs: 45000)], everyElement(isTrue));
    expect(show(1, note: {'code': 'uploadFailed', 'detail': 'HTTP 502'}), isTrue);
    expect(show(1, running: false), isTrue);
    expect([show(0, running: false), show(0, note: 'x')], everyElement(isFalse));
    expect(shouldShowPendingBacklog({}), isFalse);
    expect(shouldShowPendingBacklog({'running': true, 'pending': 1}), isFalse);  // no age known
  });

  bool queued(int ageMs, {int waitedMs = 0}) => shouldShowPendingBacklog(
      {'running': true, 'pending': 1, 'oldest': 1000000000 - ageMs, 'oldestQueued': 1000000000 - waitedMs}, nowMs: 1000000000);
  test('a 60 s piece queued just now is on its way', () => expect(queued(60000), isFalse));
  test('a piece in the queue for 45 s is a backlog', () {
    expect(queued(105000, waitedMs: 44999), isFalse);
    expect(queued(105000, waitedMs: 45000), isTrue);
  });

  for (final source in ['mic', 'ble']) {
    testWidgets('the $source status panel stays still while pieces come and go', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': source});
      var pending = 0, running = true;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => switch (call.method) {
            'deviceName' => 'Phone',
            'version' => '1.0.0+1',
            'nearby' => <Object>[],
            'status' => {
                'running': running, 'source': source, 'uploading': false, 'pending': pending, 'pendingBytes': 4096 * pending,
                'oldest': pending == 0 ? null : DateTime.now().millisecondsSinceEpoch,
                if (source == 'ble') ...{'connected': true, 'link': {'code': 'connected'}, 'hw': {'name': 'LR-TEST', 'battery': 80}},
              },
            'recorder' || 'permissions' => <String, Object>{},
            _ => null,
          });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates, supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale('en'), home: Home()));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ActionChip));
      await tester.pumpAndSettle();
      Future<double> poll(int n) async {
        pending = n;
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        return tester.getSize(find.byType(BottomSheet)).height;
      }

      final still = await poll(0);
      for (final n in [1, 0, 2]) {
        expect(await poll(n), still);
        expect(find.textContaining('to upload'), findsNothing, reason: '$n');
      }
      await poll(3);
      expect(find.textContaining('3 pieces to upload'), findsOneWidget);
      running = false;
      await poll(1);
      expect(find.textContaining('1 piece'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('the upload page is calm for a piece on its way, orange for a backlog', (tester) async {
    var pending = 1;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => call.method == 'status'
        ? {'running': true, 'pending': pending, 'pendingBytes': 4096, 'oldest': DateTime.now().millisecondsSinceEpoch, 'sent': 9}
        : null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates, supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'), home: Scaffold(body: UploadPage(settings: Settings()..device = 'Phone'))));
    await tester.pump();
    await tester.pump();
    Color color() => tester.widget<Icon>(find.byIcon(Icons.inventory_2_rounded)).color!;
    expect(color(), Colors.green.shade600);
    pending = 3;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(color(), Colors.orange.shade700);
    await tester.pumpWidget(const SizedBox());
  });

  for (final (locale, label) in [(const Locale('en'), 'To upload'), (const Locale('zh'), '待传')]) {
    testWidgets('375px mic status panel shows full $label tile without ellipsis truncation', (tester) async {
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': 'mic'});
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => switch (call.method) {
            'deviceName' => 'Phone',
            'version' => '1.8.0+137',
            'nearby' => <Object>[],
            'status' => {
              'running': false,
              'source': 'mic',
              'uploading': false,
              'pending': 12,
              'pendingBytes': 65536,
            },
            'recorder' || 'permissions' => <String, Object>{},
            _ => null,
          });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: locale,
        home: const Home(),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ActionChip));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();

      final labelFinder = find.text(label);
      expect(labelFinder, findsOneWidget);
      final labelWidget = tester.widget<Text>(labelFinder);
      expect(labelWidget.overflow, isNot(TextOverflow.ellipsis));
      // Lone mic tile spans the sheet instead of being squeezed to 1/3 width (109px) on a 375px screen.
      final cardFinder = find.ancestor(of: labelFinder, matching: find.byType(Card));
      expect(tester.getSize(cardFinder).width, greaterThan(300));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }
}
