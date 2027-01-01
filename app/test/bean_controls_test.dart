import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _noop(String _) async {}

void main() {
  const channel = MethodChannel('live_record/recorder');

  testWidgets('bean controls follow device status, including rejection, pause and disconnect', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final commands = <Map>[];
    var connected = true, recording = true, paused = false;
    int total = 7551136;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'recorder') return {'name': 'D3200-TEST', 'model': 'D3200'};
      if (call.method == 'status') {
        return {
          'running': true,
          'connected': connected,
          'source': 'ble',
          'hw': {'name': 'D3200-TEST', 'model': 'D3200', 'recording': recording, 'battery': 80, 'total_kb': total},
          'pausedUntil': paused ? DateTime.now().millisecondsSinceEpoch + 900000 : 0,
          'sync': {'phase': 'catching', 'held': 'recording', 'owed_s': 7200},
        };
      }
      if (call.method == 'beanControl') {
        commands.add(call.arguments as Map);
        if (commands.length == 1) throw PlatformException(code: 'beanControlFailed');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const Scaffold(body: RecorderDetailPage(deviceName: 'D3200-TEST', onSource: _noop)),
    ));
    await tester.pumpAndSettle();
    expect(commands, isEmpty);
    expect(find.textContaining('豆子停录后补'), findsOneWidget);
    expect(find.textContaining('停止录音后开始补传'), findsOneWidget);
    expect(find.textContaining('暂停到时自动继续'), findsOneWidget);
    final labels = ['停止录音', '暂停 15 分钟', '暂停 1 小时'];
    expect(tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).where(labels.contains), labels);

    Future<void> tap(String label) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await tap('停止录音');
    expect(find.textContaining('未确认操作成功'), findsOneWidget);
    expect(find.text('开始录音'), findsNothing);
    await tap('暂停 15 分钟');
    await tap('暂停 1 小时');
    paused = true;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('继续'), findsOneWidget);
    await tap('停止录音');
    paused = recording = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    await tap('开始录音');
    expect(commands, [
      {'action': 'stop', 'seconds': 0, 'device': 'D3200-TEST'},
      {'action': 'pause', 'seconds': 900, 'device': 'D3200-TEST'},
      {'action': 'pause', 'seconds': 3600, 'device': 'D3200-TEST'},
      {'action': 'stop', 'seconds': 0, 'device': 'D3200-TEST'},
      {'action': 'start', 'seconds': 0, 'device': 'D3200-TEST'},
    ]);
    expect(find.textContaining('读不到自己的存储'), findsNothing);
    total = 0;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('读不到自己的存储'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '开始录音')).onPressed, isNotNull);
    connected = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('连上录音豆后才能控制录音'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '开始录音')).onPressed, isNull);
    await tap('开始录音');
    expect(commands, hasLength(5));
  });
}
