import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/connection.dart';
import 'package:live_record/l10n/app_localizations.dart';

void main() {
  for (final language in ['zh', 'en']) {
    testWidgets(
      'Discovery is passive, $language guide opens externally and manual login still works',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final calls = <String>[];
        final logins = <String>[];
        String? opened;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('live_record/recorder'),
          (call) async {
            calls.add(call.method);
            if (call.method == 'open') {
              opened = call.arguments['url'];
              return true;
            }
            return [
              {
                'v': '1',
                'host': '127.0.0.1',
                'port': 8770,
                'name': 'Study',
                'server_id': 'primary-demo-server',
              },
              {
                'v': '9',
                'host': '127.0.0.1',
                'port': 8771,
                'name': 'Unknown',
                'server_id': 'unknown-demo-server',
              },
            ];
          },
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              colorSchemeSeed: const Color(0xff0f6569),
              useMaterial3: true,
            ),
            locale: Locale(language),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ConnectionPage(
                form: ConnectionForm(
                  initialServer: '',
                  onConnect: (
                    url,
                    key, {
                    serverId,
                    instanceId,
                    serverVerifyPub,
                    queueOwner,
                  }) async =>
                      logins.add(url),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final l = AppLocalizations.of(
          tester.element(find.byType(ConnectionForm)),
        );
        expect(find.text('Study'), findsOneWidget);
        expect(find.text('Unknown'), findsNothing);
        expect(find.text(l.scanToSignIn), findsOneWidget);
        expect(calls, ['discoverServers']);
        expect(logins, isEmpty);
        await tester.tap(find.text(l.startServer));
        await tester.pumpAndSettle();
        expect(
          opened,
          language == 'zh'
              ? '${Uri.parse(l.demoUrl).origin}/start'
              : 'https://suyiiyii.github.io/alldayrec/en/start',
        );
        await tester.enterText(
          find.byType(TextFormField).first,
          'https://example.org/sub/',
        );
        await tester.enterText(find.byType(TextFormField).last, 'demo');
        await tester.ensureVisible(find.text(l.connectAction));
        await tester.pumpAndSettle();
        await tester.tap(find.text(l.connectAction));
        await tester.pumpAndSettle();
        expect(logins, ['https://example.org/sub']);
      },
    );
  }
}
