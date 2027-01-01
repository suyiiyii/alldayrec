import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/pairing.dart';
import 'package:live_record/qr_scan_page.dart';
import 'package:live_record/session_controller.dart';
import 'package:live_record/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

const identity = 'stable-demo-server';
const channel = MethodChannel('live_record/recorder');
Map<String, Object> record(int port) => {
  'host': '127.0.0.1',
  'port': port,
  'server_id': identity,
  'v': '1',
  'name': 'Study',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final previous = HttpOverrides.current;
  late HttpServer server;
  late NearbyServer item;
  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    item = NearbyServer.parse(record(server.port))!;
  });
  tearDown(() async {
    await server.close(force: true);
    messenger.setMockMethodCallHandler(channel, null);
    HttpOverrides.global = previous;
  });

  test('rediscovery only applies to local and tailnet origins', () {
    expect(canRediscover('http://desk.local:8770'), isTrue);
    expect(canRediscover('http://desk.example.ts.net'), isTrue);
    final host = InternetAddress.fromRawAddress(
      Uint8List.fromList([100, 64, 1, 1]),
    );
    expect(canRediscover('http://${host.address}'), isTrue);
    expect(canRediscover('https://example.org'), isFalse);
    expect(canRediscover('http://desk.local/prefix'), isFalse);
  });

  test('ignore invalid TXT, public addresses and hostnames, preserve old and extended QR links', () {
    for (final bad in [
      {'host': 'example.org'},
      {'v': '2'},
      {'server_id': 'short'},
      {'port': 0},
      {
        'host': InternetAddress.fromRawAddress(Uint8List.fromList([8, 8, 8, 8]))
            .address,
      },
      {'name': null},
      {'v': 1},
    ]) {
      expect(NearbyServer.parse({...record(80), ...bad}), isNull);
    }
    for (final extra in ['', '&server_id=$identity']) {
      expect(parseSignInQr('https://example.org/sub/?token=a%2Bb$extra'), {
        'server': 'https://example.org/sub',
        'token': 'a+b',
      });
    }
  });

  for (final outcome in [
    'approved',
    'rejected',
    'consumed',
    'expired',
    'timeout',
    '403',
    '429',
    'wrong id',
    'wrong digits',
    'cancelled',
  ]) {
    test('pairing • $outcome', () async {
      final codes = <String>[];
      var polls = 0;
      var active = true;
      server.listen((req) async {
        final res = req.response;
        expect(req.headers.value('Authorization'), isNull);
        expect(req.uri.query, isEmpty);
        if (req.method == 'POST') {
          expect(req.uri.path, '/api/pair/request');
          await req.drain();
          res.statusCode = int.tryParse(outcome) ?? 201;
          res.write(
            jsonEncode({
              'server_id': identity,
              'request_id': 'req',
              'poll_secret': 'poll',
              'code': '004321',
              'expires_in': outcome == 'timeout' ? 0 : 120,
            }),
          );
        } else {
          expect(req.uri.path, '/api/pair/status/req');
          expect(req.headers.value('X-Pair-Secret'), 'poll');
          polls++;
          final status = outcome.startsWith('wrong') ? 'approved' : outcome;
          res.write(
            jsonEncode(
              polls == 1
                  ? {'status': 'pending'}
                  : {
                      'status': status,
                      'token': 'demo',
                      'server_id': outcome == 'wrong id'
                          ? 'different'
                          : identity,
                      if (outcome == 'wrong digits') 'code': '012345',
                    },
            ),
          );
        }
        await res.close();
      });
      final pending = pairWith(
        item,
        version: '1',
        interval: Duration.zero,
        onCode: (code) {
          codes.add(code);
          active = outcome != 'cancelled';
        },
        active: () => active,
      );
      if (outcome == 'approved') {
        expect(await pending, 'demo');
        expect(codes, ['004321']);
        expect(polls, 2);
      } else {
        await expectLater(
          pending,
          throwsA(switch (outcome) {
            '403' => PairFailure.forbidden,
            '429' => PairFailure.limited,
            'rejected' => PairFailure.rejected,
            'wrong id' || 'wrong digits' => PairFailure.invalid,
            _ => PairFailure.expired,
          }),
        );
        if (outcome == 'timeout' || outcome == 'cancelled') expect(polls, 0);
      }
    });
  }

  test(
    'manual login learns the ID from config, persisted only for that login',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async => 'Phone');
      final s = Settings()
        ..server = item.url
        ..token = 'demo';
      await s.save();
      server.listen((req) async {
        req.response.write(
          jsonEncode({'server_id': identity, 'slice': defaultSlices}),
        );
        await req.response.close();
      });
      await Slices.fetch(s);
      expect((await Settings.load()).serverId, identity);
      s.token = '';
      await s.save();
      expect((await Settings.load()).serverId, isNull);
    },
  );

  for (final outcome in [
    'valid',
    'wrong key',
    'wrong nonce',
    'wrong id',
    'different TXT',
    'redirect',
    'signed out',
    'forbidden',
  ]) {
    test('only a verified move may rebind native uploads • $outcome', () async {
      const old = 'http://127.0.0.1:1';
      const key = 'example';
      final s = Settings()
        ..server = old
        ..token = key
        ..serverId = identity;
      final sessions = SessionController()
        ..bind(AccountSession(server: old, accessToken: key));
      final calls = <String>[], paths = <String>[];
      await s.save();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'discoverServers') {
          return [
            {
              ...record(server.port),
              if (outcome == 'different TXT') 'server_id': 'different-server',
            },
          ];
        }
        if (call.method == 'rememberMove') {
          expect(call.arguments, {'from': old, 'to': item.url});
          return true;
        }
        // The fake native recorder sends its waiting bytes on account selection.
        expect(call.method, 'account');
        final c = HttpClient();
        try {
          final req = await c.postUrl(
            Uri.parse('${call.arguments["server"]}/api/chunks'),
          );
          req.headers.set('Authorization', 'Bearer ${call.arguments["token"]}');
          req.add([1, 2, 3]);
          await (await req.close()).drain();
        } finally {
          c.close();
        }
        return null;
      });
      server.listen((req) async {
        paths.add(req.uri.path);
        final res = req.response;
        if (req.uri.path == '/api/pair/verify') {
          expect(req.method, 'POST');
          expect(req.headers.value('Authorization'), isNull);
          expect(req.cookies, isEmpty);
          final body = jsonDecode(await utf8.decoder.bind(req).join());
          final nonce = body['nonce'];
          expect(nonce, matches(RegExp(r'^[A-Za-z0-9_-]{32,128}$')));
          String sign(String value, String text) => Hmac(
            sha256,
            utf8.encode(value),
          ).convert(utf8.encode(text)).toString();
          expect(body, {
            'server_id': identity,
            'nonce': nonce,
            'key_id': sign(key, 'alldayrec-key-v1\n$identity').substring(0, 16),
          });
          if (outcome == 'signed out') sessions.bind(null);
          if (outcome == 'redirect') {
            res.statusCode = 307;
            res.headers.set('Location', '${item.url}/other');
          }
          if (outcome == 'forbidden') res.statusCode = 403;
          res.write(
            jsonEncode({
              'v': 1,
              'server_id': outcome == 'wrong id' ? 'other' : identity,
              'nonce': outcome == 'wrong nonce' ? 'stale' : nonce,
              'proof': sign(
                outcome == 'wrong key' ? 'other' : key,
                'alldayrec-verify-v1\n$identity\n$nonce',
              ),
            }),
          );
        } else {
          expect(req.uri.path, '/api/chunks');
          expect(req.headers.value('Authorization'), 'Bearer $key');
          expect(await req.expand((b) => b).toList(), [1, 2, 3]);
        }
        await res.close();
      });
      Future<void> check(bool offline) => sessions.checkAddress(
        s,
        offline: offline,
        current: () => true,
        rebind: () async {
          await s.save();
          sessions.bind(AccountSession(server: s.server, accessToken: s.token));
          await sessions.syncRecorder(s);
        },
      );
      await check(true);
      await check(false);
      await check(true);
      expect(calls, isEmpty);
      await check(true);
      final verified = outcome == 'valid';
      expect(paths, [
        if (outcome != 'different TXT') '/api/pair/verify',
        if (verified) '/api/chunks',
      ]);
      expect(calls, [
        'discoverServers',
        if (verified) ...['rememberMove', 'account'],
      ]);
      expect(
        (await SharedPreferences.getInstance()).getString('server'),
        verified ? item.url : old,
      );
    });
  }

  for (final outcome in [
    'valid',
    'bad signature',
    'wrong instance',
    'expired ts',
    'downgrade attempt',
    'wrong id',
  ]) {
    test('pinned Ed25519 verify enforces signature without downgrading • $outcome', () async {
      const old = 'http://127.0.0.1:1';
      const key = 'example';
      const inst = 'inst_home_001';
      const pub = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      const validSig = 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
      final fixedNow = DateTime.utc(2027, 1, 2, 12, 0, 0);
      final fixedTs = fixedNow.millisecondsSinceEpoch ~/ 1000;

      final s = Settings()
        ..server = old
        ..token = key
        ..serverId = identity
        ..instanceId = inst
        ..serverVerifyPub = pub
        ..queueOwner = 'qo_alice';
      final sessions = SessionController()
        ..bind(AccountSession(server: old, accessToken: key));
      final calls = <String>[], paths = <String>[];
      await s.save();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'discoverServers') return [record(server.port)];
        if (call.method == 'rememberMove') return true;
        if (call.method == 'account') {
          expect(call.arguments['queueOwner'], 'qo_alice');
          expect(call.arguments['instanceId'], inst);
          expect(call.arguments['accountId'], isNull);
          return null;
        }
        return null;
      });
      String? capturedMsg;
      server.listen((req) async {
        paths.add(req.uri.path);
        final res = req.response;
        expect(req.uri.path, '/api/pair/verify');
        expect(req.headers.value('Authorization'), isNull);
        expect(req.cookies, isEmpty);
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        expect(body['mode'], 'ed25519');
        expect(body['server_id'], identity);
        expect(body['instance_id'], inst);
        final nonce = body['nonce'] as String;
        if (outcome == 'downgrade attempt') {
          // Attacker tries to answer with legacy v1 HMAC format when Ed25519 pubkey is pinned.
          res.write(jsonEncode({'v': 1, 'server_id': identity, 'nonce': nonce, 'proof': '0' * 64}));
        } else {
          final respInst = outcome == 'wrong instance' ? 'inst_other' : inst;
          final respId = outcome == 'wrong id' ? 'other-server' : identity;
          final respTs = outcome == 'expired ts' ? fixedTs - 600 : fixedTs;
          capturedMsg = 'alldayrec-verify-ed25519-v1\n$respId\n$respInst\n$nonce\n$respTs';
          res.write(jsonEncode({
            'v': 2,
            'alg': 'ed25519',
            'server_id': respId,
            'instance_id': respInst,
            'nonce': nonce,
            'ts': respTs,
            'signature': validSig,
          }));
        }
        await res.close();
      });

      Future<void> check(bool offline) => sessions.checkAddress(
        s,
        offline: offline,
        now: () => fixedNow,
        verifyEd25519: (p, sig, msg) async {
          expect(p, pub);
          expect(sig, validSig);
          expect(msg, capturedMsg);
          return outcome == 'valid';
        },
        current: () => true,
        rebind: () async {
          await s.save();
          sessions.bind(AccountSession(server: s.server, accessToken: s.token));
          await sessions.syncRecorder(s);
        },
      );

      await check(true);
      await check(true);
      final verified = outcome == 'valid';
      expect(paths, ['/api/pair/verify']);
      expect(calls, ['discoverServers', if (verified) ...['rememberMove', 'account']]);
      expect(
        (await SharedPreferences.getInstance()).getString('server'),
        verified ? item.url : old,
      );
    });
  }

  test('pairWithDetails returns instance_id, server_verify_pub, and queue_owner', () async {
    const pub = 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC';
    server.listen((req) async {
      final res = req.response;
      if (req.method == 'POST') {
        res.statusCode = 201;
        res.write(jsonEncode({
          'server_id': identity,
          'request_id': 'req1',
          'poll_secret': 'poll1',
          'code': '123456',
          'expires_in': 120,
          'instance_id': 'inst_lan',
          'server_verify_pub': pub,
        }));
      } else {
        res.write(jsonEncode({
          'status': 'approved',
          'token': 'dev-tok',
          'server_id': identity,
          'instance_id': 'inst_lan',
          'server_verify_pub': pub,
          'queue_owner': 'qo_lan_alice',
        }));
      }
      await res.close();
    });
    final got = await pairWithDetails(
      item,
      version: '1.10.0',
      interval: Duration.zero,
      onCode: (_) {},
      active: () => true,
    );
    expect(got.token, 'dev-tok');
    expect(got.serverId, identity);
    expect(got.instanceId, 'inst_lan');
    expect(got.serverVerifyPub, pub);
    expect(got.queueOwner, 'qo_lan_alice');
  });
}
