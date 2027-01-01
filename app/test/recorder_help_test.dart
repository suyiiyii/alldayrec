// The recorder page's short lines and what sits behind them: the "?" sheets, a small flash told as recording time, the
// card's bar as the space left, and listening on this phone folded away in 设备诊断, off as soon as that is out of sight.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/l10n/app_localizations_en.dart';
import 'package:live_record/l10n/app_localizations_zh.dart';
import 'package:live_record/recorder_page.dart';
import 'package:live_record/recorder_status.dart';

const r2c = {'store': 0, 'free_kb': 15872, 'total_kb': 16282, 'battery': 80};  // 15.5 of 15.9 MB
const sd = {'store': 0, 'free_kb': 31160000, 'total_kb': 31162368, 'battery': 80};
Future<void> _noop(String _) async {}

void main() {
  late List<bool> listens;
  late Map recorder, status;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    listens = [];
    recorder = {'name': 'LR-R2C-TEST', 'model': 'LR-R2C'};
    status = {'running': true, 'connected': true, 'hw': r2c};
  });

  Future<void> open(WidgetTester tester, {Locale locale = const Locale('zh')}) async {
    // 390 wide, all of the page; English wider, the test font's letters are squares
    tester.view.physicalSize = Size(locale.languageCode == 'en' ? 1800 : 1170, 7500);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'boardAction') return {};
      if (call.method == 'deviceName') return 'phone';
      if (call.method == 'recorder') return recorder;
      if (call.method == 'status') return {...status, if (listens.lastOrNull == true) 'listen': []};
      if (call.method == 'listen') listens.add(call.arguments['on'] as bool);
      return null;
    });
    await tester.pumpWidget(MaterialApp(key: UniqueKey(), locale: locale, localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales, home: const Scaffold(body: RecorderPage(onSource: _noop))));
    await tester.pump();
    await tester.pump();
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));  // a transfer's bar never settles
    }
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));  // timers gone with the page
  }

  Future<void> listen(WidgetTester tester) async {
    await open(tester);
    expect(find.text('在这台手机上听'), findsNothing);  // folded at first
    await tester.tap(find.text('设备诊断'));
    await settle(tester);
    expect(listens, isEmpty);  // unfolding starts nothing
    await tester.tap(find.text('在这台手机上听'));
    await settle(tester);
    expect(listens, [true]);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isTrue);
  }

  testWidgets('folding the diagnostics stops listening', (tester) async {
    await listen(tester);
    await tester.tap(find.text('设备诊断'));
    await settle(tester);
    expect(listens, [true, false]);
    await tester.tap(find.text('设备诊断'));
    await settle(tester);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
    await close(tester);
  });

  testWidgets('a tap on the switch while it folds away does not start listening again', (tester) async {
    await listen(tester);
    final at = tester.getCenter(find.byType(Switch));
    await tester.tap(find.text('设备诊断'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final finger = await tester.startGesture(at);
    await tester.pump(const Duration(milliseconds: 60));
    await finger.up();
    await settle(tester);
    expect(find.byType(SwitchListTile), findsNothing);
    expect(listens, [true, false]);
    await close(tester);
  });

  testWidgets('leaving the page stops listening', (tester) async {
    await listen(tester);
    await tester.pumpWidget(const SizedBox());
    expect(listens, [true, false]);
    await close(tester);
  });

  testWidgets('a page over this one stops listening, a help sheet does not', (tester) async {
    await listen(tester);
    await tester.tap(find.byTooltip('电量说明'));
    await settle(tester);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(listens, [true]);
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    nav.pop();
    await settle(tester);
    nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await settle(tester);
    expect(listens, [true, false]);
    await close(tester);
  });

  test('a small flash of a measured model is told as time, rounded down', () {
    final zh = AppLocalizationsZh(), en = AppLocalizationsEn();
    String? at(num freeMib, {String model = 'LR-R2C', num total = 16282}) => offlineText(zh, model, freeMib * 1024, total);
    expect([at(15.5), at(15.9)], ['约 1.5 小时', '约 1.5 小时']);
    expect(at(10), '约 1 小时');
    expect(at(5), '约 30 分钟');
    expect([at(1), at(0)], ['不足 10 分钟', '不足 10 分钟']);
    expect(offlineText(en, 'LR-R2C', 15872, 16282), 'About 1.5 h');
    expect(at(60, total: 65535), isNotNull);
    expect(at(60, total: 65536), isNull);  // 64 MiB and up: the capacity
    expect(at(15.5, model: 'D3200'), isNull);  // not measured
    expect(at(0, total: 0), isNull);
  });

  double bar(WidgetTester tester) => tester.widgetList<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).elementAt(1).value!;

  testWidgets('a small flash: time on the page, its MB behind the "?", the bar what is left', (tester) async {
    await open(tester);
    expect(find.text('约 1.5 小时'), findsOneWidget);
    expect(find.text('离线可录'), findsOneWidget);
    expect(find.textContaining('MB'), findsNothing);
    expect(bar(tester), closeTo(0.975, 0.001));
    await tester.tap(find.byTooltip('存储卡说明'));
    await settle(tester);
    expect(find.textContaining('离线可录约 1.5 小时'), findsOneWidget);
    expect(find.text('容量：可用 15.5 MB，共 15.9 MB'), findsOneWidget);
    await close(tester);
  });

  testWidgets('more free than there is counts as all of it', (tester) async {
    status = {...status, 'hw': {...r2c, 'free_kb': 32768}};
    await open(tester);
    expect(find.text('约 1.5 小时'), findsOneWidget);
    expect(bar(tester), 1);
    await close(tester);
  });

  testWidgets('a big card keeps its capacity', (tester) async {
    recorder = {'name': 'LR-P3-TEST', 'model': 'LR-P3'};
    status = {...status, 'hw': {...sd, 'free_kb': 7790592}};
    await open(tester);
    expect(find.text('7.43 GB'), findsOneWidget);
    expect(find.text('可用，共 29.72 GB'), findsOneWidget);
    expect(find.text('离线可录'), findsNothing);
    expect(bar(tester), closeTo(0.25, 0.001));
    await close(tester);
  });

  for (final (fields, summary) in <(Map, String)>[
    ({'pending': 7, 'pendingBytes': 2097152}, '待传 7 块 · 2.0 MB'),
    ({'pending': 0, 'sync': {'phase': 'synced'}}, '已同步'),
    ({'sync': {'phase': 'catching', 'held': 'paused', 'total_kb': 140, 'done_kb': 40}}, '设备尚未同步 · 100 KB'),
    ({}, '未传数量未知'),
  ]) {
    testWidgets('transfer warning shows $summary', (tester) async {
      status = {...status, ...fields};
      await open(tester);
      await tester.tap(find.text('转让设备'));
      await settle(tester);
      final dialog = find.byType(AlertDialog);
      expect(find.descendant(of: dialog, matching: find.textContaining(summary)), findsOneWidget);
      expect(find.textContaining('解除配对不会清除录音'), findsOneWidget);
      if (fields.isNotEmpty) expect(find.textContaining('未传数量未知'), findsNothing);
      await close(tester);
    });
  }

  testWidgets('unbinding says what it does in its dialog', (tester) async {
    await open(tester);
    await tester.tap(find.text('解除绑定'));
    await settle(tester);
    expect(find.descendant(of: find.byType(AlertDialog), matching: find.textContaining('录音仍留在设备上')), findsOneWidget);
    await close(tester);
  });

  // every state of the page, in both languages: no long text left on it, each "?" opens its sheet
  final states = <String, (Map, Map, List<String>)>{
    'unbound': ({}, {}, ['没绑定时它不录音']),
    'taken by another phone': ({'name': 'LR-P3-TEST', 'model': 'LR-P3', 'kicked': true}, {}, ['请核对归属后重新添加']),
    'away': ({'name': 'LR-P3-TEST', 'model': 'LR-P3'}, {'running': true, 'connected': false, 'hw': {}}, ['录音设备开着就一直在录']),
    'fetching the card': ({'name': 'LR-P3-TEST', 'model': 'LR-P3'}, {'running': true, 'connected': true, 'hw': sd,
      'sync': {'phase': 'catching', 'done_kb': 1000, 'total_kb': 5000}}, ['服务端定稿先停在积压处']),
    for (final (card, kb, store, help) in [('none', 0, -19, '没插卡或没插好'), ('blank', 0, -19, '全新的空白卡'), ('foreign', 0, -19, 'GUID 分区表'),
        ('failing', 9, -5, '重插或换一张卡；'), ('ok', 9, -16, '存储卡暂不可用')])
      'card $card $store': ({'name': 'LR-P3-TEST', 'model': 'LR-P3'},
          {'running': true, 'connected': true, 'hw': {'store': store, 'free_kb': 0, 'total_kb': kb, 'card': card, 'card_kb': 31166976}}, [help]),
    'bean, Wi-Fi transfer': ({'name': 'D3200-TEST', 'model': 'D3200'}, {'running': true, 'connected': false, 'hw': {'battery': 60, 'store': 0,
        'free_kb': 100000, 'total_kb': 200000}, 'wifiStep': {'step': 'transfer'}, 'sync': {'phase': 'wifi', 'done_kb': 100, 'total_kb': 900}},
        ['停止只结束录音', '让它开热点']),
  };
  for (final MapEntry(key: name, value: (rec, st, helps)) in states.entries) {
    testWidgets('$name: the long text is behind a "?"', (tester) async {
      for (final locale in AppLocalizations.supportedLocales) {
        recorder = rec;
        status = st;
        await open(tester, locale: locale);
        final zh = locale.languageCode == 'zh', seen = StringBuffer();
        if (zh) {
          for (final h in helps) {
            expect(find.textContaining(h), findsNothing);
          }
        }
        final marks = find.byIcon(Icons.help_outline_rounded);
        expect(marks, findsAtLeast(1));
        for (var i = 0; i < marks.evaluate().length; i++) {
          await tester.tap(marks.at(i));
          await settle(tester);
          final texts = tester.widgetList<Text>(find.descendant(of: find.byType(BottomSheet), matching: find.byType(Text)));
          expect(texts.length, greaterThan(1));  // a title and at least a paragraph
          seen.writeAll(texts.map((t) => t.data), '\n');
          tester.state<NavigatorState>(find.byType(Navigator)).pop();
          await settle(tester);
        }
        if (zh) {
          for (final h in helps) {
            expect('$seen', contains(h));
          }
          if (name.startsWith('card ')) expect('$seen', isNot(contains('录音先存在录音设备里')));  // it is not, just now
        }
        await close(tester);
      }
    });
  }
}
