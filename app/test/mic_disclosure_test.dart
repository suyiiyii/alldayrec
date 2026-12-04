import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/consent.dart';
import 'package:live_record/l10n/app_localizations.dart';

// micPermission (Android): the system's microphone prompt only right after the page that says it records in the background too
// (Google Play's prominent disclosure), and none of it once granted.
void main() {
  late List<bool> asked;  // the `request` of each hasPermission the record plugin got
  late bool granted;

  setUp(() {
    asked = [];
    granted = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('com.llfbandit.record/messages'), (call) async {
      if (call.method != 'hasPermission') return null;
      final request = (call.arguments as Map)['request'] as bool;
      asked.add(request);
      if (request) granted = true;  // the person allows it at the system's prompt
      return granted;
    });
  });

  Future<bool?> run(WidgetTester tester, {String? tap}) async {
    bool? result;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(builder: (c) => TextButton(onPressed: () async => result = await micPermission(c), child: const Text('go'))),
    ));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    if (tap != null) {
      expect(find.textContaining('also while the app is in the background'), findsOneWidget);
      expect(asked, [false]);  // nothing asked of the system while the page shows
      await tester.tap(find.text(tap));
      await tester.pumpAndSettle();
    }
    return result;
  }

  testWidgets('the page, then the system prompt', (tester) async {
    expect(await run(tester, tap: 'Continue'), isTrue);
    expect(asked, [false, true]);
  });

  testWidgets('declined on the page: no system prompt', (tester) async {
    expect(await run(tester, tap: 'Not now'), isFalse);
    expect(asked, [false]);
  });

  testWidgets('granted already: no page', (tester) async {
    granted = true;
    expect(await run(tester), isTrue);
    expect(find.byType(MicDisclosure), findsNothing);
    expect(asked, [false]);
  });

  testWidgets('iOS: no page, the system prompt as before', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final r = await run(tester);
    debugDefaultTargetPlatformOverride = null;
    expect(r, isTrue);
    expect(find.byType(MicDisclosure), findsNothing);
    expect(asked, [true]);
  });
}
