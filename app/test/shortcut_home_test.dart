import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('cold start waits for source restore, rejects an offline bean and never replays on reconnect', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'source': 'ble', 'server': 'http://127.0.0.1:1', 'token': 'test'});
    final messenger = tester.binding.defaultBinaryMessenger;
    final controls = <String>[];
    var connected = false;
    String? command = 'start';
    const entries = MethodChannel('live_record/entries');
    messenger.setMockMethodCallHandler(entries, (call) async {
      final value = command;
      command = null;
      return {'command': value};
    });
    messenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'version') return '1.0.0';
      if (call.method == 'deviceName') return 'Phone';
      if (call.method == 'status') {
        return {
          'running': true,
          'source': 'ble',
          'connected': connected,
          'hw': {'name': 'D3200-TEST', 'recording': false},
        };
      }
      if (call.method == 'start' || call.method == 'stop') controls.add(call.method);
      if (call.method == 'beanControl') controls.add('bean:${call.arguments['action']}');
      return null;
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Home(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Connect the selected recorder'), findsOneWidget);
    expect(controls, isEmpty);
    connected = true;
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(controls, isEmpty);
    command = 'toggle';
    for (var i = 0; i < 2; i++) {
      await messenger.handlePlatformMessage(
        entries.name,
        entries.codec.encodeMethodCall(const MethodCall('ready')),
        null,
      );
      await tester.pump();
    }
    expect(controls, ['bean:start']);
    await tester.pumpWidget(const SizedBox());
  });
}
