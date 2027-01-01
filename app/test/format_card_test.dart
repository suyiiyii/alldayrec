import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_page.dart';

// A recorder whose card has no file system: the page offers to format it, asks first with its size, waits for the
// board, then says the new size; a mounted card requires explicit force.
void main() {
  Map hw = {};
  final asked = <int>[];
  var answer = 0;  // the board's
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    asked.clear();
    answer = 0;
    hw = {'store': -19, 'free_kb': 0, 'total_kb': 0, 'card': 'blank', 'card_kb': 31166976, 'battery': 80};
  });
  Future<void> open(WidgetTester tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'deviceName') return 'phone';
      if (call.method == 'recorder') return {'name': 'LR-P3-TEST', 'model': 'LR-P3'};
      if (call.method == 'status') return {'running': true, 'connected': true, 'hw': {...hw, 'name': 'LR-P3-TEST'}};
      if (call.method == 'boardAction') {
        if (call.arguments['action'] == 'inspect') return {'kb': hw['card_kb'], 'card': hw['card']};
        expect(call.arguments['force'], hw['card'] == 'ok');
        asked.add(call.arguments['kb']);
        await Future.delayed(const Duration(seconds: 20));
        if (answer == 0) hw = {'store': 0, 'free_kb': 31160000, 'total_kb': 31162368, 'card': 'ok', 'card_kb': 31166976, 'battery': 80};
        return {'status': answer};
      }
      return null;
    });
    await tester.pumpWidget(const MaterialApp(localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales, home: Scaffold(body: RecorderDetailPage(deviceName: 'LR-P3-TEST', onSource: _noop))));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('a card with no file system is formatted after asking', (tester) async {
    await open(tester);
    expect(find.text('Not formatted'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Format card'), 200);
    await tester.tap(find.text('Format card'));
    await tester.pump();
    expect(find.textContaining('Everything on the card will be erased'), findsOneWidget);
    expect(find.textContaining('29.72 GB'), findsOneWidget);
    expect(find.textContaining('formatted as FAT32'), findsOneWidget);  // the board's choice up to 32 GB
    expect(find.textContaining('may not mount on a Mac'), findsNothing);  // USB disk mode removed
    expect(find.text('USB disk mode'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(asked, isEmpty);
    await tester.tap(find.text('Format card'));
    await tester.pump();
    await tester.tap(find.text('Erase and format'));
    await tester.pump();
    expect(find.textContaining('Formatting, this takes tens of seconds'), findsOneWidget);
    expect(asked, [31166976]);  // its size as the board gave it: the code
    await tester.pump(const Duration(seconds: 21));
    await tester.pump();
    expect(find.text('Formatted: 29.72 GB. The recorder now records to the card.'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pump();
    expect(find.text('Format card'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a format the board turned down says why', (tester) async {
    answer = -17;
    await open(tester);
    await tester.scrollUntilVisible(find.text('Format card'), 200);
    await tester.tap(find.text('Format card'));
    await tester.pump();
    await tester.tap(find.text('Erase and format'));
    await tester.pump(const Duration(seconds: 21));
    await tester.pump();
    expect(find.text('Not formatted: the card now has a file system or partition, and everything on it is still there.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('confirmed mounted card reports old firmware and never retries', (tester) async {
    hw = {...hw, 'card': 'ok', 'store': 0};
    answer = -17;
    await open(tester);
    await tester.scrollUntilVisible(find.text('Format card'), 200);
    await tester.tap(find.text('Format card'));
    await tester.pump();
    expect(find.textContaining('may not have finished uploading'), findsOneWidget);
    await tester.tap(find.text('Erase and format'));
    await tester.pump(const Duration(seconds: 21));
    await tester.pump();
    expect(find.textContaining('Update the recorder firmware first'), findsOneWidget);
    expect(asked, [31166976]);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a failing or absent card has no format button', (tester) async {
    for (final card in ['failing', 'none', null]) {
      hw = {'store': card == 'ok' ? 0 : -5, 'free_kb': 1, 'total_kb': card == 'ok' ? 2 : 0, 'card': card, 'card_kb': 31166976};
      await open(tester);
      expect(find.text('Format card'), findsNothing);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a card the board cannot mount but shows a volume is never offered a format', (tester) async {
    hw = {...hw, 'card': 'foreign'};  // GPT, a damaged FAT/exFAT volume: may hold files, a computer's job
    await open(tester);
    expect(find.text('Not readable'), findsOneWidget);
    expect(find.text('Format card'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a card over 32 GB is to be exFAT', (tester) async {
    hw = {...hw, 'card_kb': 62367744};
    await open(tester);
    await tester.scrollUntilVisible(find.text('Format card'), 200);
    await tester.tap(find.text('Format card'));
    await tester.pump();
    expect(find.textContaining('formatted as exFAT'), findsOneWidget);
    expect(find.textContaining('may not mount on a Mac'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('legacy firmware store -16 shows neutral unavailable card state and no USB disk toggle', (tester) async {
    hw = {'store': -16, 'free_kb': 0, 'total_kb': 31162368, 'card': 'ok', 'battery': 80};
    await open(tester);
    expect(find.text('Unavailable'), findsOneWidget);
    expect(find.textContaining('unplug USB'), findsOneWidget);
    expect(find.text('USB disk mode'), findsNothing);
    expect(find.text('Card as a USB disk'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}

Future<void> _noop(String s) async {}
