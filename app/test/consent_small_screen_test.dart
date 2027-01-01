import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/consent.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final lang in ['en', 'zh']) {
    testWidgets('the agree button is whole on an iPhone SE ($lang)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        locale: Locale(lang),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Consent(child: Text('home')),
      ));
      await tester.pumpAndSettle();
      final button = find.byKey(const Key('consent_agree_button'));
      expect(tester.getRect(button).bottom, lessThanOrEqualTo(667));
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('home'), findsOneWidget);
    });
  }
}
