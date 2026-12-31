// apkOffer: the update banner shows the server's APK only when its build number is higher than this build's and than
// the one whose offer was closed that day; checkResult: what 设置 › 检查更新 says.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/update.dart';

Map apk(int code) => {'package': applicationId, 'versionName': '1.4.$code', 'versionCode': code, 'size': 71311007};

void main() {
  test('newer than this build: offered', () {
    expect(apkOffer(apk(18), 17, 0), apk(18));
  });
  test('a different or unknown package is never offered', () {
    expect(apkOffer({...apk(18), 'package': 'other.app'}, 17, 0), isNull);
    expect(apkOffer({'versionCode': 18}, 17, 0), isNull);
  });
  test('the same or an older build: nothing', () {
    expect(apkOffer(apk(17), 17, 0), isNull);
    expect(apkOffer(apk(16), 17, 0), isNull);
  });
  test('closed for that version: not again, a later one is', () {
    expect(apkOffer(apk(18), 17, 18), isNull);
    expect(apkOffer(apk(19), 17, 18), apk(19));
  });
  test('anything else from the server: nothing', () {
    expect(apkOffer(null, 17, 0), isNull);
    expect(apkOffer({'detail': 'no apk uploaded'}, 17, 0), isNull);
    expect(apkOffer({'versionCode': '18'}, 17, 0), isNull);
  });
  test('closed today: not again today, again the next day', () {
    final at = DateTime(2026, 11, 20, 23, 50);
    expect(dismissedToday(18, '2026-11-20', at), 18);
    expect(dismissedToday(18, '2026-11-20', at.add(const Duration(minutes: 20))), 0);
    expect(dismissedToday(18, null, at), 0);  // closed before 1.6.13: closing was for good, now offered again
    expect(apkOffer(apk(18), 17, dismissedToday(18, '2026-11-19', at)), apk(18));
  });
  test('check now: newer, latest, or why neither', () {
    expect(checkResult(200, apk(18), 17), UpdateCheck.newer);
    expect(checkResult(200, apk(17), 17), UpdateCheck.latest);
    expect(checkResult(200, apk(16), 17), UpdateCheck.latest);
    expect(checkResult(200, {'versionCode': '18'}, 17), UpdateCheck.failed);
    expect(checkResult(200, null, 17), UpdateCheck.failed);
    expect(checkResult(401, null, 17), UpdateCheck.unauthorized);
    expect(checkResult(404, null, 17), UpdateCheck.noApk);
    expect(checkResult(502, null, 17), UpdateCheck.failed);
  });

  group('an app-store build links to its page in the store', () {
    late List<String> opened;
    late bool? Function(String url) opens;

    Future<void> show(WidgetTester tester, {String iosUrl = ''}) async {
      opened = [];
      const channel = MethodChannel('live_record/recorder');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'packageName') return 'com.example.recorder';
        if (call.method != 'open') return null;
        final url = (call.arguments as Map)['url'] as String;
        expect((call.arguments as Map)['package'], url.startsWith('market:') ? 'com.android.vending' : null);
        opened.add(url);
        return opens(url);
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(body: Builder(builder: (c) =>
            TextButton(onPressed: () => showStoreUpdate(c, '1.2.3+4', iosUrl: iosUrl), child: const Text('check')))),
      ));
      await tester.tap(find.text('check'));
      await tester.pumpAndSettle();
      expect(find.textContaining('1.2.3+4'), findsOneWidget);
    }

    final button = find.byKey(const Key('open_store_button'));
    const market = 'market://details?id=com.example.recorder';
    const play = 'https://play.google.com/store/apps/details?id=com.example.recorder';

    testWidgets('Android: the store app, by the running package', (tester) async {
      opens = (_) => true;
      await show(tester);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(opened, [market]);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('Android without a store app: Google Play in the browser', (tester) async {
      opens = (url) => url.startsWith('https:');
      await show(tester);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(opened, [market, play]);
      expect(find.byType(SnackBar), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('Android with neither: says so', (tester) async {
      opens = (_) => false;
      await show(tester);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(opened, [market, play]);
      expect(find.byType(SnackBar), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('iPhone: the App Store page named at build time', (tester) async {
      opens = (_) => true;
      await show(tester, iosUrl: 'https://apps.apple.com/app/id0000000000');
      expect(find.text('Open the App Store'), findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(opened, ['https://apps.apple.com/app/id0000000000']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('iPhone that cannot open it: says so', (tester) async {
      for (final answer in [false, null]) {  // null: a host that does not say
        opens = (_) => answer;
        await show(tester, iosUrl: 'https://apps.apple.com/app/id0000000000');
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsOneWidget, reason: '$answer');
        await tester.pumpWidget(const SizedBox());
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('iPhone with no page, or not one of the App Store: no button', (tester) async {
      opens = (_) => true;
      for (final url in ['', 'https://example.invalid/app', 'http://apps.apple.com/app/id0', 'https://apps.apple.com/']) {
        await show(tester, iosUrl: url);
        expect(button, findsNothing, reason: url);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });
}
