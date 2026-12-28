import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_record/main.dart' as app;
import 'package:live_record/consent.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings_page.dart';
import 'package:live_record/upload_page.dart';
import 'package:live_record/recorder_page.dart';

void main() {
  test('Chinese for any zh, English for everything else', () {
    expect([for (final l in [const Locale('zh', 'CN'), const Locale('zh', 'TW'), const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
             const Locale('en', 'US'), const Locale('ja'), null]) app.appLocale(l)],
        [const Locale('zh'), const Locale('zh'), const Locale('zh'), const Locale('en'), const Locale('en'), const Locale('en')]);
  });

  test('the privacy policy in the app\'s language and build-time URL overrides', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    expect(zh.privacyPolicyUrl, 'https://suyiiyii.github.io/alldayrec/reference/app-privacy.html');
    expect(en.privacyPolicyUrl, 'https://suyiiyii.github.io/alldayrec/en/reference/app-privacy.html');
    // Default (empty overrides): falls back to open-source docs site.
    expect(privacyPolicyUrlFor(zh, overrideUrl: '', overrideUrlZh: '', overrideUrlEn: ''), zh.privacyPolicyUrl);
    expect(privacyPolicyUrlFor(en, overrideUrl: '', overrideUrlZh: '', overrideUrlEn: ''), en.privacyPolicyUrl);
    // Generic override applies to both locales.
    const generic = 'https://example.invalid/privacy';
    expect(privacyPolicyUrlFor(zh, overrideUrl: generic, overrideUrlZh: '', overrideUrlEn: ''), generic);
    expect(privacyPolicyUrlFor(en, overrideUrl: generic, overrideUrlZh: '', overrideUrlEn: ''), generic);
    // Locale-specific overrides take precedence over generic override.
    const zhOverride = 'https://example.invalid/privacy-zh';
    const enOverride = 'https://example.invalid/privacy-en';
    expect(privacyPolicyUrlFor(zh, overrideUrl: generic, overrideUrlZh: zhOverride, overrideUrlEn: enOverride), zhOverride);
    expect(privacyPolicyUrlFor(en, overrideUrl: generic, overrideUrlZh: zhOverride, overrideUrlEn: enOverride), enOverride);
    expect(privacyPolicyUrlFor(zh, overrideUrl: generic, overrideUrlZh: '', overrideUrlEn: enOverride), generic);
    // Malformed, whitespace-containing, hostless, or non-HTTP(S) overrides safely fall back.
    expect(privacyPolicyUrlFor(zh, overrideUrl: 'javascript:alert(1)', overrideUrlZh: 'not-a-url', overrideUrlEn: ''), zh.privacyPolicyUrl);
    expect(privacyPolicyUrlFor(en, overrideUrl: '   ', overrideUrlZh: '', overrideUrlEn: 'ftp://example.invalid/p'), en.privacyPolicyUrl);
    expect(privacyPolicyUrlFor(zh, overrideUrl: 'https://example.invalid/privacy policy', overrideUrlZh: 'https://:80/privacy', overrideUrlEn: ''), zh.privacyPolicyUrl);
    expect(privacyPolicyUrlFor(en, overrideUrl: 'https:///privacy', overrideUrlZh: '', overrideUrlEn: 'https://example.invalid/p\nbar'), en.privacyPolicyUrl);
  });

  // flutter test's locale is en_US: the pages in English
  testWidgets('application pages remain navigable and dispose their polling', (tester) async {
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1'});
    var pending = 0;  // one more each poll: the open status sheet has to follow
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'deviceName') return 'Smoke phone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'nearby') return <Object>[];
      if (call.method == 'status') return {'running': false, 'uploading': false, 'pending': ++pending};
      if (call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      return null;
    });
    final handler = FlutterError.onError;
    final platformHandler = tester.binding.platformDispatcher.onError;
    app.main();
    await tester.pumpAndSettle();
    expect(find.byType(Home), findsNothing);  // first launch: nothing records before the consent page is agreed to
    expect(find.widgetWithText(TextButton, 'Privacy policy'), findsOneWidget);  // App Store 5.1.1(i), before agreeing too
    await tester.tap(find.text('Agree and continue'));
    await tester.pumpAndSettle();
    expect(find.byType(Home), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getBool('consented'), isTrue);  // once: not shown again
    final start = find.widgetWithText(FilledButton, 'Start recording');
    expect(start, findsNothing);  // in the status sheet, behind the top bar's chip
    await tester.tap(find.byTooltip('Not recording'));
    await tester.pumpAndSettle();
    expect(start, findsOneWidget);
    await tester.pump(const Duration(seconds: 2));  // a poll while the sheet is open
    await tester.pump();
    final n = pending;
    expect(find.text('$n pieces to upload'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));  // the next one
    await tester.pump();
    expect(find.text('${n + 1} pieces to upload'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));  // the scrim: the sheet goes
    await tester.pumpAndSettle();
    expect(start, findsNothing);
    expect(tester.widgetList<NavigationDestination>(find.byType(NavigationDestination)).map((d) => d.label),
        ['Timeline', 'Live', 'People', 'Me']);
    await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
    await tester.pumpAndSettle();
    expect(find.byType(ActionChip), findsOneWidget);  // the status is on every tab
    expect(find.text('1.0.0+1'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Privacy policy'), findsOneWidget);  // App Store 5.1.1(i)
    for (final entry in <String, Type>{'Settings': SettingsPage, 'Upload': UploadPage, 'Recorder': RecorderPage}.entries) {
      await tester.tap(find.widgetWithText(ListTile, entry.key));
      await tester.pumpAndSettle();
      expect(find.byType(entry.value), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(entry.value), findsNothing);  // gone with its route, polling and all
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    FlutterError.onError = handler;
    tester.binding.platformDispatcher.onError = platformHandler;
    expect(tester.takeException(), isNull);
  });

  testWidgets('a stop by Xiaomi\'s cleanup is told once on opening', (tester) async {
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1'});
    int? cleaned = DateTime(2026, 1, 2, 3, 4).millisecondsSinceEpoch;
    final asked = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'cleaned') return [cleaned, cleaned = null].first;  // once, as MainActivity
      if (call.method == 'askPermission') asked.add(call.arguments['which']);
      if (call.method == 'version' || call.method == 'deviceName') return 'x';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      return null;
    });
    await tester.pumpWidget(const MaterialApp(home: Home(), localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales, locale: Locale('en')));
    await tester.pumpAndSettle();
    expect(find.text("Closed by the system's cleanup"), findsOneWidget);
    expect(find.textContaining('3:04 AM'), findsOneWidget);
    await tester.tap(find.text('Autostart'));
    await tester.tap(find.text('Battery saver'));
    expect(asked, ['autostart', 'powerSaver']);
    await tester.tap(find.text('Got it'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}
