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
      if (body is String) {
        q.write(body);
      } else if (body != null) {
        q.write(jsonEncode(body));
      }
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
    await s.start();
    final other = [
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) ...i.addresses,
    ].where((a) => !a.isLoopback).firstOrNull;
    if (other != null) {
      await expectLater(Socket.connect(other, s.boundPort), throwsA(isA<SocketException>()), reason: 'the phone\'s own address only');
    }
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
    expect([l[0]['params'], l[0]['result']], [null, null], reason: 'refused: what it sent is not kept');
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

  test('the token never in the log: ?token= on a read, the poll and the event stream', () async {
    final s = DebugServer(port: 0);
    await s.start();
    final t = s.token.value!;
    answer = (a) => a['action'] == 'events' ? {'next': 0, 'events': []} : null;
    expect((await call(s, 'GET', '/state?token=$t')).$1, 200);
    expect((await call(s, 'GET', '/events?poll=1&kinds=bean_&token=$t')).$1, 200);
    final c = HttpClient();
    final r = await (await c.getUrl(Uri.parse('http://127.0.0.1:${s.boundPort}/events?token=$t'))).close();
    expect(r.statusCode, 200);
    await r.first;
    c.close(force: true);
    final l = logs().skip(1).toList();
    expect(l.map((c) => c['status']), [200, 200, 200]);
    expect(l.map((c) => c['params']), [null, {'poll': '1', 'kinds': 'bean_'}, {}]);
    expect(jsonEncode(calls), isNot(contains(t)));
    await s.stop();
  });

  test('the token before the body: a bad one with bad JSON is 401; a body over 64 KB is 413', () async {
    final s = DebugServer(port: 0);
    await s.start();
    expect((await call(s, 'POST', '/bean/read', token: 'wrong', body: '{nope')).$1, 401);
    expect((await call(s, 'POST', '/bean/read', token: s.token.value, body: '{nope')).$1, 400);
    expect((await call(s, 'POST', '/flags', token: s.token.value, body: {'x': 'y' * (DebugServer.maxBody + 1)})).$1, 413);
    expect(calls.where((c) => c['action'] == 'flags'), isEmpty);
    await s.stop();
  });

  test('flags: known ones of the right kind only', () async {
    final s = DebugServer(port: 0);
    await s.start();
    final t = s.token.value;
    for (final b in [{'nope': 1}, {'stall_s': true}, {'stall_s': 0}, {'stall_s': 3601}, {'reopens': -1}, {'reopens': 21}, {'auto_start': 1}, {'keepalive': 'no'}, {'max_kbps': -1}, {'max_kbps': 100001}, {'max_kbps': 1.5}, {'reasks': 21}, {'reconnect_s': -1}, {'reconnect_s': 61}, {'reconnects': 21}, {'frame_log': 1}, {'keep_files': 'yes'}, {'read_gap_ms': -1}, {'read_gap_ms': 10001}, {'wire_log': 'yes'}]) {
      expect((await call(s, 'POST', '/flags', token: t, body: b)).$1, 400, reason: '$b');
    }
    expect(calls.where((c) => c['action'] == 'flags'), isEmpty);
    answer = (a) => a['action'] == 'flags' ? {'stall_s': 2} : null;
    final (code, got) = await call(s, 'POST', '/flags', token: t, body: {'stall_s': 2, 'reopens': 0, 'auto_start': false, 'keepalive': true, 'max_kbps': 300, 'reasks': 2});
    expect([code, got], [200, {'stall_s': 2}]);
    calls.clear();
    final all = {'reconnect_s': 3, 'reconnects': 2, 'frame_log': true, 'keep_files': true, 'read_gap_ms': 10000, 'wire_log': true};
    expect((await call(s, 'POST', '/flags', token: t, body: all)).$1, 200);
    expect(calls.firstWhere((c) => c['action'] == 'flags')['flags'], all);
    await s.stop();
  });

  test('flags: ecn and ack_stretch on iOS only', () async {
    final s = DebugServer(port: 0)..ios = false;
    await s.start();
    final t = s.token.value;
    for (final b in [{'ecn': false}, {'ack_stretch': true}]) {
      final (code, got) = await call(s, 'POST', '/flags', token: t, body: b);
      expect([code, (got as Map)['error']], [400, '${b.keys.single}: iOS only'], reason: '$b');
    }
    expect(calls.where((c) => c['action'] == 'flags'), isEmpty);
    s.ios = true;
    expect((await call(s, 'POST', '/flags', token: t, body: {'ecn': 1})).$1, 400);
    expect((await call(s, 'POST', '/flags', token: t, body: {'ecn': false, 'ack_stretch': false})).$1, 200);
    expect(calls.where((c) => c['action'] == 'flags').single['flags'], {'ecn': false, 'ack_stretch': false});
    await s.stop();
  });

  test('flags: ws_impl and the own frames\' knobs on iOS only, and their ranges', () async {
    final s = DebugServer(port: 0)..ios = false;
    await s.start();
    final t = s.token.value;
    final good = {'ws_impl': 'nw', 'read_chunk': 4096, 'mask': '0A0b0c0d', 'frame_max': 8};
    for (final MapEntry(:key, :value) in good.entries) {
      final (code, got) = await call(s, 'POST', '/flags', token: t, body: {key: value});
      expect([code, (got as Map)['error']], [400, '$key: iOS only'], reason: key);
    }
    s.ios = true;
    for (final b in [{'ws_impl': 'okhttp'}, {'ws_impl': true}, {'read_chunk': 0}, {'read_chunk': 1048577}, {'read_chunk': '4096'},
        {'mask': 'fixed'}, {'mask': '0a0b0c'}, {'mask': '0a0b0c0d0e'}, {'mask': 'zzzzzzzz'}, {'mask': 1}, {'frame_max': -1}, {'frame_max': 65537}]) {
      expect((await call(s, 'POST', '/flags', token: t, body: b)).$1, 400, reason: '$b');
    }
    expect(calls.where((c) => c['action'] == 'flags'), isEmpty);
    expect((await call(s, 'POST', '/flags', token: t, body: good)).$1, 200);
    final edges = {'ws_impl': 'default', 'read_chunk': 1, 'mask': 'random', 'frame_max': 0};
    expect((await call(s, 'POST', '/flags', token: t, body: edges)).$1, 200);
    expect((await call(s, 'POST', '/flags', token: t, body: {'read_chunk': 1048576, 'frame_max': 65536})).$1, 200);
    expect(calls.where((c) => c['action'] == 'flags').map((c) => c['flags']), [good, edges, {'read_chunk': 1048576, 'frame_max': 65536}]);
    await s.stop();
  });

  test('flags: the TLS, TCP, keep-alive and ping knobs on iOS only, and their ranges', () async {
    final s = DebugServer(port: 0)..ios = false;
    await s.start();
    final t = s.token.value;
    final good = {'nodelay': true, 'tls_min': '1.2', 'tls_max': '1.3', 'tls_ciphers': ['c030', '1301'], 'alpn': 'http/1.1',
      'udp_keepalive_ms': 100, 'ping_ms': 100, 'pong': 'manual'};
    for (final MapEntry(:key, :value) in good.entries) {
      final (code, got) = await call(s, 'POST', '/flags', token: t, body: {key: value});
      expect([code, (got as Map)['error']], [400, '$key: iOS only'], reason: key);
    }
    expect(calls.where((c) => c['action'] == 'flags'), isEmpty);
    s.ios = true;
    for (final b in [{'nodelay': 1}, {'tls_min': '1.4'}, {'tls_min': '1.1'}, {'tls_max': 1.2}, {'tls_ciphers': 'c030'}, {'tls_ciphers': ['C030']},
        {'tls_ciphers': ['c03']}, {'tls_ciphers': List.filled(33, 'c030')}, {'alpn': 'h2'}, {'udp_keepalive_ms': 19},
        {'udp_keepalive_ms': 10001}, {'ping_ms': 99}, {'ping_ms': 60001}, {'pong': 'none'}]) {
      expect((await call(s, 'POST', '/flags', token: t, body: b)).$1, 400, reason: '$b');
    }
    expect(calls.where((c) => c['action'] == 'flags'), isEmpty);
    expect((await call(s, 'POST', '/flags', token: t, body: good)).$1, 200);
    final off = {'tls_min': 'default', 'tls_ciphers': <String>[], 'alpn': 'default', 'udp_keepalive_ms': 0, 'ping_ms': 0, 'pong': 'auto'};
    expect((await call(s, 'POST', '/flags', token: t, body: off)).$1, 200, reason: 'back to the defaults');
    expect(calls.where((c) => c['action'] == 'flags').map((c) => c['flags']), [good, off]);
    calls.clear();
    for (final b in [{'tls_min': '1.3', 'tls_max': '1.2'}]) {
      final (code, got) = await call(s, 'POST', '/flags', token: t, body: b);
      expect([code, (got as Map)['error']], [400, 'tls_min 1.3 above tls_max 1.2']);
    }
    expect((await call(s, 'POST', '/flags', token: t, body: {'tls_max': '1.2'})).$1, 200);
    expect((await call(s, 'POST', '/flags', token: t, body: {'tls_min': '1.3'})).$1, 400, reason: 'above the tls_max set before');
    expect((await call(s, 'POST', '/flags', token: t, body: {'tls_min': '1.2'})).$1, 200);
    expect(calls.where((c) => c['action'] == 'flags').map((c) => c['flags']), [{'tls_max': '1.2'}, {'tls_min': '1.2'}]);
    await s.stop();
    await s.start();
    expect((await call(s, 'POST', '/flags', token: s.token.value, body: {'tls_min': '1.3'})).$1, 200, reason: 'closed: the native side reset, so is this');
    await s.stop();
  });

  test('wire: what the native side kept', () async {
    final s = DebugServer(port: 0);
    await s.start();
    final kept = {'platform': 'ios', 'events': [{'t': 'frame', 'ms': 5, 'dir': 'in', 'op': 'binary', 'fin': null, 'masked': null, 'len': 2, 'head': '09ff'}], 'dropped': 0};
    answer = (a) => a['action'] == 'wire' ? kept : null;
    final (code, got) = await call(s, 'GET', '/bean/wire', token: s.token.value);
    expect([code, got], [200, kept]);
    await s.stop();
  });

  test('frames: what the native side kept', () async {
    final s = DebugServer(port: 0);
    await s.start();
    final kept = {'frames': [{'ms': 5, 'dir': 'in', 'op': 'ping', 'len': 0, 'cmd': null, 'first': null, 'last': null}], 'dropped': 0};
    answer = (a) => a['action'] == 'frames' ? kept : null;
    final (code, got) = await call(s, 'GET', '/bean/frames', token: s.token.value);
    expect([code, got], [200, kept]);
    await s.stop();
  });

  test('the fast transfer stopped: what the native side says of it', () async {
    final s = DebugServer(port: 0);
    await s.start();
    answer = (a) => a['action'] == 'stopWifi' ? {'stopping': false, 'step': null} : null;
    final (code, got) = await call(s, 'POST', '/bean/wifi', token: s.token.value, body: {'on': false});
    expect([code, got], [200, {'stopping': false, 'step': null}]);
    await s.stop();
  });

  test('back in front: past its time it closes; closed while listening anew, nothing is left open', () async {
    final s = DebugServer(port: 0)..rebindOnResume = true;
    await s.start();
    s.until = DateTime.now().subtract(const Duration(seconds: 1));
    await s.resume();
    expect(s.on, false);

    final p = DebugServer(port: 0)..rebindOnResume = true;
    await p.start();
    final again = p.resume();
    await p.stop();  // its time up as the app came back: between closing and listening anew
    await again;
    expect(p.on, false);
    await expectLater(Socket.connect('127.0.0.1', p.boundPort), throwsA(isA<SocketException>()));
  });

  test('a refused call with a long caller, method and path: each cut in the log', () async {
    final s = DebugServer(port: 0);
    await s.start();
    final c = HttpClient();
    final q = await c.openUrl('M' * 1000, Uri.parse('http://127.0.0.1:${s.boundPort}/${'p' * 1000}'));
    q.headers.set('x-debug-caller', 'c' * 1000);
    expect((await q.close()).statusCode, 401);
    c.close(force: true);
    await Future.delayed(const Duration(milliseconds: 20));
    final l = logs().last;
    expect([for (final k in ['caller', 'method', 'path']) (l[k] as String).length], [201, 201, 201]);
    await s.stop();
  });

  test('closed while it binds: it stays closed, the native side too', () async {
    final s = DebugServer(port: 0);
    final starting = s.start();
    await s.stop();
    await starting;
    expect(s.on, false);
    expect(calls.where((c) => c['action'] == 'on').toList(), [{'action': 'on', 'on': false}]);
  });

  test('a new engine starts with the native side off', () async {
    await debugReset();
    expect(calls, [{'action': 'on', 'on': false}]);
  });
}
