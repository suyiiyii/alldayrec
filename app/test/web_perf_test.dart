import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/web_perf.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('normalizes routes and scrubs sensitive tokens/queries/paths/CJK/emails/IPs', () {
    expect(normalizePerfRoute('https://host.example.test/c/c20261227?at=12:00'), '/c/:id');
    expect(normalizePerfRoute('/p/Alice%20Smith?tab=todos'), '/p/:name');
    expect(normalizePerfRoute('/device/LR-P3-116C'), '/device/:name');
    expect(normalizePerfRoute('/unknown/private'), '/other');

    final fakeTok = 'SuperSecretVal${'9' * 16}';
    final fakeMail = ['user', 'example.test'].join('@');
    final fakeIp = [10, 20, 30, 40].join('.');
    final fakeRoot = '/${'root'}/work/secret.dart';
    final fakeIos = '/${'var/mobile'}/Containers/app.log';
    final fakeAnd = '/${'data/user'}/0/pkg/a.db';
    final fakeWin = 'C:\\${'Users'}\\alice\\doc.txt';
    final cleaned = sanitizePerfText(
      'Err https://private.example.test/p/Bob?at=12:00&q=张三&k=shorttok&cookie=sess1&tok'
      'en=$fakeTok /api/aliases/张三 $fakeMail $fakeIp $fakeRoot $fakeIos $fakeAnd $fakeWin 私密内容',
      limit: 300,
    );
    for (final bad in [
      'private.example.test',
      '12:00',
      '张三',
      'shorttok',
      'sess1',
      'Bob',
      fakeTok,
      fakeMail,
      fakeIp,
      fakeRoot,
      fakeIos,
      fakeAnd,
      fakeWin,
      '私密内容',
    ]) {
      expect(cleaned.contains(bad), isFalse, reason: 'leaked $bad in $cleaned');
    }
    final stk = sanitizePerfText('at fn (https://ex.test/assets/a.js?at=12:00&k=abc:12:34)');
    expect(stk, contains(':12:34'));
    expect(stk, isNot(contains('12:00')));
    expect(stk, isNot(contains('abc')));

    // R2 P1-1: quoted short KV & JSON values scrubbed while normal error text stays intact
    final tokKey = 'tok' 'en';
    final quoted = sanitizePerfText(
      '$tokKey="myshorttok" {"$tokKey": "myshorttok", "cookie": "sess123", "k": "abc"} auth: "secretval" TypeError: Cannot read ok',
      limit: 200,
    );
    for (final bad in ['myshorttok', 'sess123', 'abc', 'secretval']) {
      expect(quoted.contains(bad), isFalse, reason: 'leaked quoted $bad in $quoted');
    }
    expect(quoted, contains('TypeError: Cannot read ok'));
  });

  test('disabled by default: queues and sends zero events', () async {
    final sent = <String>[];
    final tracker = WebPerfTracker(
      platform: 'ios',
      sender: (s, t, body) async {
        sent.add(body);
        return 200;
      },
    )..configure(server: 'http://127.0.0.1:8770', auth: 'tok', appVer: '1.7.2+90');

    expect(tracker.enabled, isFalse);
    tracker.onTrigger(0, '/', 'cold_start');
    tracker.onPageStarted(0, '/');
    tracker.onPageFinished(0, '/', failed: false);
    tracker.onProcessTerminated(0, '/', inForeground: true);
    await tracker.flush();
    expect(tracker.queue, isEmpty);
    expect(sent, isEmpty);
    tracker.dispose();
  });

  test('tracks full WebView load lifecycle and bridges timestamps to Web', () async {
    var clock = 1000;
    final injected = <String>[];
    final sent = <Map<String, dynamic>>[];
    final tracker = WebPerfTracker(
      platform: 'ios',
      nowMs: () => clock,
      sender: (s, t, body) async {
        sent.add(jsonDecode(body) as Map<String, dynamic>);
        return 200;
      },
    )
      ..configure(server: 'http://127.0.0.1:8770', auth: 'tok', appVer: '1.7.2+90')
      ..setEnabled(true, persist: false);

    tracker.onTrigger(0, '/', 'cold_start');
    clock = 1045;
    tracker.onPageStarted(0, '/?k=val', evalJs: injected.add);
    expect(injected.length, 1);
    expect(injected.first, contains('"clickMs":1000'));
    expect(injected.first, contains('"pageStartMs":1045'));

    clock = 1380;
    tracker.onPageFinished(0, '/', failed: false, evalJs: injected.add);
    expect(injected.length, 2);
    expect(injected.last, contains('"pageFinishMs":1380'));

    clock = 1520;
    tracker.onWebMessage(0, '/', jsonEncode({'type': 'milestone', 'seq': 1, 'stage': 'complete', 'ms': 475}));
    await tracker.flush();

    expect(sent.length, 1);
    final events = (sent.first['events'] as List).cast<Map<String, dynamic>>();
    expect(events.length, 1);
    expect(events.first['kind'], 'webview');
    expect(events.first['name'], 'page_load');
    expect(events.first['ok'], 1);
    final data = events.first['data'] as Map<String, dynamic>;
    expect(data['click_to_start_ms'], 45.0);
    expect(data['start_to_finish_ms'], 335.0);
    expect(data['click_to_finish_ms'], 380.0);
    expect(data['click_to_ready_ms'], 520.0);
    tracker.dispose();
    expect(tracker.enabled, isFalse);
  });

  test('P1-1: onPageFinished without Web complete milestone still triggers foreground load_timeout', () async {
    var clock = 1000;
    final tracker = WebPerfTracker(
      platform: 'ios',
      nowMs: () => clock,
      loadTimeout: const Duration(milliseconds: 30),
      sender: (s, t, body) async => 200,
    )
      ..configure(server: 'http://127.0.0.1:8770', auth: 'tok', appVer: '1.7.2+90')
      ..setEnabled(true, persist: false);

    tracker.onTrigger(0, '/', 'cold_start');
    clock = 1100;
    tracker.onPageStarted(0, '/');
    clock = 1400;
    // HTML finishes quickly, but JS white-screens and never posts Web `complete` milestone:
    tracker.onPageFinished(0, '/', failed: false);
    clock = 13000;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(tracker.queue.map((e) => '${e['kind']}:${e['name']}'), [
      'webview:load_timeout',
      'avail:timeout',
    ]);
    tracker.dispose();
  });

  test('P1-4: prewarm background tab does not false-timeout until user switches to it', () async {
    var clock = 1000;
    final tracker = WebPerfTracker(
      platform: 'ios',
      nowMs: () => clock,
      loadTimeout: const Duration(milliseconds: 25),
      sender: (s, t, body) async => 200,
    )
      ..configure(server: 'http://127.0.0.1:8770', auth: 'tok', appVer: '1.7.2+90')
      ..setEnabled(true, persist: false);

    tracker.onTrigger(2, '/speakers', 'prewarm', visible: false);
    clock = 5000;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(tracker.queue, isEmpty, reason: 'background prewarm tab must not emit foreground timeout');

    // User switches to tab 2 while it is still stuck -> now timeout guard activates
    tracker.onTabVisible(2);
    // R2 P2-4: switching away from tab 2 pauses timeout so hidden tab does not false-timeout
    tracker.onTabHidden(2);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(tracker.queue, isEmpty, reason: 'hidden tab must not fire foreground timeout');
    // Switching back to tab 2 resumes timeout guard
    tracker.onTabVisible(2);
    clock = 18000;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(tracker.queue.map((e) => '${e['kind']}:${e['name']}'), [
      'webview:load_timeout',
      'avail:timeout',
    ]);
    tracker.dispose();
  });

  test('records resource_error, load_failed, process_terminated, and persists disable on 403', () async {
    var clock = 5000;
    var nextCode = 200;
    final sent = <Map<String, dynamic>>[];
    final tracker = WebPerfTracker(
      platform: 'ios',
      nowMs: () => clock,
      sender: (s, t, body) async {
        sent.add(jsonDecode(body) as Map<String, dynamic>);
        return nextCode;
      },
    )
      ..configure(server: 'http://127.0.0.1:8770', auth: 'tok', appVer: '1.7.2+90')
      ..setEnabled(true, persist: true);

    tracker.onTrigger(1, '/live', 'tab_switch');
    clock = 5400;
    final errTok = 'SyntheticVal${'8' * 16}';
    tracker.onWebResourceError(
      1,
      '/live',
      WebResourceError(
        errorCode: -1009,
        description: 'offline at https://priv.test/live?tok' 'en=$errTok',
        errorType: WebResourceErrorType.connect,
        isForMainFrame: true,
      ),
      mainFrameFailed: true,
    );
    tracker.onProcessTerminated(2, '/speakers', inForeground: true);
    await tracker.flush();

    final events = (sent.first['events'] as List).cast<Map<String, dynamic>>();
    expect(events.map((e) => '${e['kind']}:${e['name']}'), [
      'webview:resource_error',
      'avail:load_failed',
      'webview:process_terminated',
    ]);
    final errDesc = (events.first['data'] as Map)['desc'] as String;
    expect(errDesc, isNot(contains(errTok)));
    expect(errDesc, isNot(contains('priv.test')));

    // 403 disables tracker cleanly and clears persisted SharedPreferences flag
    nextCode = 403;
    tracker.onProcessTerminated(0, '/', inForeground: false);
    await tracker.flush();
    expect(tracker.enabled, isFalse);
    expect(tracker.queue, isEmpty);
    await Future<void>.delayed(Duration.zero);
    expect((await SharedPreferences.getInstance()).getBool('client_perf'), isFalse);
    tracker.dispose();
  });
}
