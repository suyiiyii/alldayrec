// What each Android build does by itself. app.yml runs this file three times: as the GitHub APK (no define), with
// --dart-define=LR_STORE=true (Google Play) and with --dart-define=LR_FDROID=true.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/update.dart';
import 'package:shared_preferences/shared_preferences.dart';

const channel = MethodChannel('live_record/recorder');
// the build asked for, read here and not from settings.dart: a mix-up there must fail these tests
const play = bool.fromEnvironment('LR_STORE'), viaFdroid = bool.fromEnvironment('LR_FDROID'), github = !play && !viaFdroid;
const build = play ? 'Play' : viaFdroid ? 'F-Droid' : 'GitHub';

Widget app(Widget home, {Locale locale = const Locale('en')}) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates, supportedLocales: AppLocalizations.supportedLocales,
    locale: locale, home: home);

void main() {
  late List<MethodCall> calls;
  void native(WidgetTester tester, [Map<String, Object?> answers = const {}]) {
    calls = [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return answers[call.method];
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
  }

  for (final (locale, how, button) in [
    ('en', 'Updates come from F-Droid', 'Open F-Droid'),
    ('zh', '更新也在 F-Droid 里进行', '前往 F-Droid'),
  ]) {
    testWidgets('$build build, $locale: a newer /app.apk on the server', (tester) async {
      SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test'});
      native(tester, {'deviceName': 'Phone', 'app': 17, 'packageName': applicationId, 'open': false});
      final asked = <String>[];
      final server = MockClient((r) async {
        asked.add(r.url.path);
        return http.Response(jsonEncode({'package': applicationId, 'versionName': '9.9.9', 'versionCode': 18, 'size': 1}), 200);
      });
      await http.runWithClient(() async {
        final key = GlobalKey<UpdateBannerState>();
        await tester.pumpWidget(app(Scaffold(body: UpdateBanner(key: key)), locale: Locale(locale)));
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 10));  // the saved settings, the request and its answer
        }
        expect(asked, github ? ['/api/app/latest'] : isEmpty);
        expect(find.textContaining('9.9.9'), github ? findsOneWidget : findsNothing);

        key.currentState!.checkNow('1.2.3+17').ignore();  // 设置 › 检查更新
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(AlertDialog), findsOneWidget);
        final open = find.byKey(const Key('open_store_button'));
        expect(open, github ? findsNothing : findsOneWidget);
        if (github) {
          expect(asked, hasLength(2));
        } else {
          if (viaFdroid) {
            expect(find.textContaining(how), findsOneWidget);
            expect(find.text(button), findsOneWidget);
          }
          await tester.tap(open);
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          expect(asked, isEmpty);
          expect([for (final c in calls) if (c.method == 'open') c.arguments], [
            {'url': 'market://details?id=$applicationId', 'package': viaFdroid ? 'org.fdroid.fdroid' : 'com.android.vending'},
            {'url': viaFdroid ? 'https://f-droid.org/packages/$applicationId/' : 'https://play.google.com/store/apps/details?id=$applicationId'},
          ]);
        }
        expect(calls.map((c) => c.method), isNot(contains('download')));  // only once 更新 is tapped
        await tester.pumpWidget(const SizedBox());  // its timers
      }, () => server);
    });
  }

  testWidgets('$build build: pieces left over ${play ? 'wait for 立即上传' : 'go up by themselves'}', (tester) async {
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': 'mic'});
    native(tester, {
      'deviceName': 'Phone', 'version': '1.0.0+1', 'nearby': <Object>[], 'app': 17, 'recorder': <String, Object>{}, 'permissions': <String, Object>{},
      'status': {'running': false, 'source': 'mic', 'uploading': false, 'pending': 2, 'pendingBytes': 8192, 'oldest': 0},
    });
    await tester.pumpWidget(app(const Home()));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(calls.map((c) => c.method), play ? isNot(contains('upload')) : contains('upload'));
    await tester.pumpWidget(const SizedBox());
  });
}
