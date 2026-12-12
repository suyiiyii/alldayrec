// The debug interface (debug_server.dart, SU-710) against a fake native side: off until started, on the phone's own
// address only, the token on every call, off by itself after its life, and each call in the device log.
import 'dart:convert';
import 'dart:io';

import 'package:live_record/debug_server.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;  // flutter_test answers every HttpClient request with 400: real sockets here
  final calls = <Map>[];
  Object? Function(Map a) answer = (_) => null;
  setUp(() {
    calls.clear();
    answer = (_) => null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (c) async {
      if (c.method != 'debug') return c.method == 'recorder' ? {'name': 'D3200-0A0B'} : {};
      final a = Map.of(c.arguments as Map);
      calls.add(a);
      return answer(a);
    });
  });
  List<Map> logs() => calls.where((c) => c['action'] == 'log').toList();

  Future<(int, Object?)> call(DebugServer s, String method, String path, {String? token, Object? body}) async {
    final c = HttpClient();
    try {
      final q = await c.openUrl(method, Uri.parse('http://127.0.0.1:${s.boundPort}$path'));
      q.headers.set('x-debug-caller', 'test');
      if (token != null) q.headers.set('authorization', 'Bearer $token');
      if (body != null) q.write(jsonEncode(body));
      final r = await q.close();
      final text = await utf8.decoder.bind(r).join();
      await Future.delayed(const Duration(milliseconds: 20));  // the call's log goes after the answer
      return (r.statusCode, text.isEmpty ? null : jsonDecode(text));
    } finally {
      c.close(force: true);
    }
  }

  test('off until started, then on 127.0.0.1 only, with its token; stop closes it', () async {
    final s = DebugServer(port: 0);
    expect(s.on, false);
    expect(s.address, InternetAddress.loopbackIPv4);
    await s.start();
    expect(calls.first, {'action': 'on', 'on': true});
    final t = s.token.value!;
    expect(t, matches(RegExp(r'^[a-z2-9]{8}$')));
    expect((await call(s, 'GET', '/state')).$1, 401, reason: 'no token');
    expect((await call(s, 'GET', '/state', token: 'wrong')).$1, 401);
    final (code, state) = await call(s, 'GET', '/state', token: t);
    expect(code, 200);
    expect((state as Map)['recorder'], {'name': 'D3200-0A0B'});
    final port = s.boundPort;
    await s.stop();
    expect(s.on, false);
    expect(calls.last, {'action': 'on', 'on': false});
    await expectLater(Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()), reason: 'closed');
  });

  test('off by itself after its life', () async {
    final s = DebugServer(port: 0, life: const Duration(milliseconds: 200));
    await s.start();
    final port = s.boundPort;
    await Future.delayed(const Duration(milliseconds: 400));
    expect(s.on, false);
    expect(s.token.value, null);
    expect(calls.last, {'action': 'on', 'on': false});
    await expectLater(Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()));
  });

  test('each call in the device log: who, what, its parameters, the answer; refused ones too', () async {
    final s = DebugServer(port: 0);
    await s.start();
    answer = (a) => a['action'] == 'ask' ? {'queued': 1} : null;
    await call(s, 'POST', '/bean/read', body: {'file': 1797057139, 'from': 138019});
    final (code, got) = await call(s, 'POST', '/bean/read', token: s.token.value, body: {'file': 1797057139, 'from': 138019});
    expect(code, 200);
    expect(got, {'queued': 1});
    expect(calls.firstWhere((c) => c['action'] == 'ask')['ask'],
        {'do': 'read', 'file': 1797057139, 'from': 138019, 'to': -1, 'via': 'wifi', 'upload': true});
    final l = logs().skip(1).toList();  // the first: turned on
    expect(l.map((c) => [c['caller'], c['method'], c['path'], c['status']]).toList(),
        [['test', 'POST', '/bean/read', 401], ['test', 'POST', '/bean/read', 200]]);
    expect(l[1]['params'], {'file': 1797057139, 'from': 138019});
    expect(l[1]['result'], {'queued': 1});
    await s.stop();
  });

  test('bad parameters: 400, nothing asked; the bean not there: 409', () async {
    final s = DebugServer(port: 0);
    await s.start();
    final t = s.token.value;
    for (final b in [{'from': 1}, {'file': 1, 'from': -1}, {'file': 1, 'from': 5, 'to': 4}, {'file': 1, 'via': 'usb'}, {'file': '1'}]) {
      expect((await call(s, 'POST', '/bean/read', token: t, body: b)).$1, 400, reason: '$b');
    }
    expect((await call(s, 'POST', '/bean/record', token: t, body: {})).$1, 400);
    expect((await call(s, 'GET', '/nope', token: t)).$1, 404);
    expect(calls.where((c) => c['action'] == 'ask'), isEmpty);
    answer = (a) => a['action'] == 'ask' ? {'error': 'notStarted'} : null;
    expect((await call(s, 'POST', '/bean/record', token: t, body: {'on': false})).$1, 409);
    await s.stop();
  });

  test('events: Android JSON and iOS maps alike, by kind', () async {
    final s = DebugServer(port: 0);
    await s.start();
    answer = (a) => a['action'] == 'events'
        ? {'next': 3, 'events': [
            jsonEncode({'n': 2, 'data': {'kind': 'bean_wifi_stall'}}),
            {'n': 3, 'data': {'kind': 'upload'}},
          ]}
        : null;
    final (code, got) = await call(s, 'GET', '/events?poll=1&after=1&kinds=bean_', token: s.token.value);
    expect(code, 200);
    expect(got, {'next': 3, 'events': [{'n': 2, 'data': {'kind': 'bean_wifi_stall'}}]});
    expect(calls.firstWhere((c) => c['action'] == 'events')['after'], 1);
    await s.stop();
  });

  test('/off closes it after the answer', () async {
    final s = DebugServer(port: 0);
    await s.start();
    expect((await call(s, 'POST', '/off', token: s.token.value)).$1, 200);
    expect(s.on, false);
  });
}
