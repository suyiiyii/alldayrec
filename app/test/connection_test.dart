import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder.dart';
import 'package:live_record/recorder_status.dart';
import 'package:live_record/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('record and retry share an HTTP(S) endpoint requirement', () {
    final s = Settings()..token = 'test';
    for (final address in [
      '',
      'host',
      'http://',
      'http:///path',
      'https://bad host',
      'ftp://example.com',
      'https://example.com:65536',
    ]) {
      s.server = address;
      expect(s.hasUploadCredentials, isFalse);
      expect(
        () => Recorder.start(
          server: s.server,
          token: s.token,
          device: 'phone',
          archive: false,
          source: 'mic',
          slices: defaultSlices,
        ),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'connectionRequired',
          ),
        ),
      );
    }
    for (final address in [
      'http://localhost:8770',
      'https://example.com/subpath',
    ]) {
      s.server = address;
      expect(s.hasUploadCredentials, isTrue);
    }
    s.token = ' ';
    expect(s.hasUploadCredentials, isFalse);
  });

  test('mic warning requires five continuous seconds and clears on recovery, stop or source change', () {
    final state = <String, Object>{'source': 'mic', 'running': true};
    expect(showMicWarning(state), isFalse);
    for (final ms in [4999, 5000, 0, 5000]) {
      state['micQuietMs'] = ms;
      expect(showMicWarning(state), ms >= 5000);
    }
    expect(showMicWarning({...state, 'micRetrying': true}), isFalse);
    expect(showMicWarning({...state, 'running': false}), isFalse);
    expect(showMicWarning({...state, 'source': 'ble'}), isFalse);
  });

  testWidgets(
    'invalid persisted server blocks deep links, upload and recording until connection',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'server': 'invalid',
        'glance': true,
        'token': 'test',
        'source': 'ble',
      });
      final calls = <String>[];
      const channel = MethodChannel('live_record/recorder');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        return switch (call.method) {
          'deviceName' || 'version' => 'Test',
          'status' => {'running': false, 'pending': 2},
          'takeLink' => 'alldayrec://live',
          _ => null,
        };
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Home(authAdapter: SelfHostedAuthAdapter()),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.byType(ActionChip), findsNothing);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.textContaining('Uploads paused'), findsOneWidget);
      expect(calls, isNot(contains('upload')));
      expect(calls, isNot(contains('start')));
      await tester.ensureVisible(find.text('Connect'));
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Enter a valid HTTP'), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);
      await tester.enterText(
        find.byType(TextField).first,
        'http://localhost:8770/',
      );
      await tester.enterText(find.byType(TextField).last, 'test');
      await tester.ensureVisible(find.text('Connect'));
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(find.byType(NavigationBar), findsOneWidget);
      expect((await SharedPreferences.getInstance()).getBool('glance'), isFalse);
      expect(
        (await SharedPreferences.getInstance()).getString('server'),
        'http://localhost:8770',
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
}
