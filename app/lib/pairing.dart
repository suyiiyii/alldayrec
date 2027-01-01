import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'recorder.dart';

bool validServerId(Object? value) =>
    value is String && RegExp(r'^[A-Za-z0-9_-]{16,64}$').hasMatch(value);

bool validIdentityId(Object? value) =>
    value is String && RegExp(r'^[A-Za-z0-9_-]{4,64}$').hasMatch(value);

/// Strict canonical unpadded base64url 32-byte Ed25519 public key (43 ASCII chars).
bool validVerifyPub(Object? value) =>
    value is String && RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(value);

class PairResult {
  final String token;
  final String? serverId;
  final String? instanceId;
  final String? serverVerifyPub;
  final String? queueOwner;

  const PairResult({
    required this.token,
    this.serverId,
    this.instanceId,
    this.serverVerifyPub,
    this.queueOwner,
  });
}

bool canRediscover(String server) {
  final uri = Uri.tryParse(server);
  if (uri == null ||
      !validServer(server) ||
      uri.path.isNotEmpty && uri.path != '/') {
    return false;
  }
  return localServer(server) ||
      uri.host.endsWith('.ts.net') ||
      InternetAddress.tryParse(uri.host)?.isLoopback == true;
}

class NearbyServer {
  final String url, id, name;
  const NearbyServer._(this.url, this.id, this.name);

  static NearbyServer? parse(Object? record) {
    if (record is! Map || record['v'] != '1') return null;
    final host = record['host'], port = record['port'];
    final id = record['server_id'], name = record['name'];
    // Never resolve an untrusted name to a second address after verification.
    if (host is! String || host.contains('%')) return null;
    final address = InternetAddress.tryParse(host);
    if (address == null ||
        !localAddress(address) ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        !validServerId(id) ||
        name is! String ||
        name.trim().isEmpty) {
      return null;
    }
    return NearbyServer._(
      Uri(scheme: 'http', host: address.address, port: port).toString(),
      id,
      name.trim(),
    );
  }
}

Future<List<NearbyServer>> discoverServers({bool prompt = false}) async {
  final records = await Recorder.discover(prompt);
  return {
    for (final item
        in records.map(NearbyServer.parse).whereType<NearbyServer>())
      (item.id, item.url): item,
  }.values.toList();
}

enum PairFailure { forbidden, limited, rejected, expired, invalid, unavailable }

/// One isolated direct request. The status credential never goes in a URL.
/// No business client, ambient cookies or proxy, including on verification.
Future<Map> _request(
  String url, {
  Map? body,
  String? poll,
  required int expected,
}) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  Future<Map> send() async {
    final req = await client.openUrl(
      body == null ? 'GET' : 'POST',
      Uri.parse(url),
    );
    req.followRedirects = false;
    if (poll != null) req.headers.set('X-Pair-Secret', poll);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final response = await req.close();
    if (response.statusCode == 403) throw PairFailure.forbidden;
    if (response.statusCode == 429) throw PairFailure.limited;
    if (response.statusCode != expected) throw PairFailure.unavailable;
    final data = jsonDecode(await response.transform(utf8.decoder).join());
    if (data is! Map) throw PairFailure.invalid;
    return data;
  }

  try {
    return await send().timeout(const Duration(seconds: 6));
  } finally {
    client.close(force: true);
  }
}

Future<String> pairWith(
  NearbyServer server, {
  required String version,
  required void Function(String) onCode,
  required bool Function() active,
  Duration interval = const Duration(seconds: 2),
}) async =>
    (await pairWithDetails(
      server,
      version: version,
      onCode: onCode,
      active: active,
      interval: interval,
    ))
        .token;

Future<PairResult> pairWithDetails(
  NearbyServer server, {
  required String version,
  required void Function(String) onCode,
  required bool Function() active,
  Duration interval = const Duration(seconds: 2),
}) async {
  final watch = Stopwatch()..start();
  final platform = Platform.isIOS ? 'ios' : 'android';
  final result = await _request(
    '${server.url}/api/pair/request',
    expected: 201,
    body: {
      'platform': platform,
      'device_name': Platform.isIOS ? 'iPhone' : 'Android',
      'app_version': version,
    },
  );
  final id = result['request_id'], key = result['poll_secret'];
  final code = result['code'], seconds = result['expires_in'];
  final safe = RegExp(r'^[A-Za-z0-9_-]+$');
  if (result['server_id'] != server.id ||
      id is! String ||
      !safe.hasMatch(id) ||
      key is! String ||
      !safe.hasMatch(key) ||
      code is! String ||
      !RegExp(r'^[0-9]{6}$').hasMatch(code) ||
      seconds is! int) {
    throw PairFailure.invalid;
  }
  final reqInstanceId = validIdentityId(result['instance_id']) ? result['instance_id'] as String : null;
  final reqVerifyPub = validVerifyPub(result['server_verify_pub']) ? result['server_verify_pub'] as String : null;
  final deadline = Duration(seconds: min(120, seconds));
  Duration remaining() {
    final left = deadline - watch.elapsed;
    if (!active() || left <= Duration.zero) throw PairFailure.expired;
    return left;
  }

  remaining();
  onCode(code);
  while (true) {
    final left = remaining();
    await Future<void>.delayed(left < interval ? left : interval);
    final timeout = remaining();
    final row = await _request(
      '${server.url}/api/pair/status/$id',
      poll: key,
      expected: 200,
    ).timeout(timeout, onTimeout: () => throw PairFailure.expired);
    remaining();
    switch (row['status']) {
      case 'pending':
        continue;
      case 'rejected':
        throw PairFailure.rejected;
      case 'expired':
      case 'consumed':
        throw PairFailure.expired;
      case 'approved':
        final value = row['token'];
        if (row['server_id'] != server.id ||
            value is! String ||
            value.trim().isEmpty ||
            (row.containsKey('code') && row['code'] != code)) {
          throw PairFailure.invalid;
        }
        final instId = validIdentityId(row['instance_id']) ? row['instance_id'] as String : reqInstanceId;
        final pubKey = validVerifyPub(row['server_verify_pub']) ? row['server_verify_pub'] as String : reqVerifyPub;
        final qOwner = validIdentityId(row['queue_owner']) ? row['queue_owner'] as String : null;
        return PairResult(
          token: value.trim(),
          serverId: server.id,
          instanceId: instId,
          serverVerifyPub: pubKey,
          queueOwner: qOwner,
        );
      default:
        throw PairFailure.invalid;
    }
  }
}

typedef Ed25519Verifier = Future<bool> Function(String pubB64, String sigB64, String message);

const _verifyMaxSkewSeconds = 300;

Future<bool> _verifyEd25519(
  NearbyServer server, {
  required String? expectedInstanceId,
  required String serverVerifyPub,
  required Ed25519Verifier verifyEd25519,
  required DateTime Function() now,
}) async {
  final random = Random.secure();
  final nonce = base64Url.encode(List.generate(24, (_) => random.nextInt(256))).replaceAll('=', '');
  final id = server.id;
  final data = await _request(
    '${server.url}/api/pair/verify',
    expected: 200,
    body: {
      'mode': 'ed25519',
      'server_id': id,
      if (expectedInstanceId != null && expectedInstanceId.isNotEmpty) 'instance_id': expectedInstanceId,
      'nonce': nonce,
    },
  );
  final sig = data['signature'];
  final respInst = data['instance_id'];
  final ts = data['ts'];
  if (data['v'] != 2 ||
      data['alg'] != 'ed25519' ||
      data['server_id'] != id ||
      data['nonce'] != nonce ||
      !validIdentityId(respInst) ||
      (expectedInstanceId != null && expectedInstanceId.isNotEmpty && respInst != expectedInstanceId) ||
      ts is! int ||
      sig is! String ||
      sig.length != 86) {
    return false;
  }
  final nowSec = now().millisecondsSinceEpoch ~/ 1000;
  if ((nowSec - ts).abs() > _verifyMaxSkewSeconds) {
    return false;
  }
  final message = 'alldayrec-verify-ed25519-v1\n$id\n$respInst\n$nonce\n$ts';
  return verifyEd25519(serverVerifyPub, sig, message);
}

Future<bool> _verify(NearbyServer server, String credential) async {
  final random = Random.secure();
  final nonce = base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
  final mac = Hmac(sha256, utf8.encode(credential));
  String sign(String text) => mac.convert(utf8.encode(text)).toString();
  final id = server.id;
  final data = await _request(
    '${server.url}/api/pair/verify',
    expected: 200,
    body: {
      'server_id': id,
      'nonce': nonce,
      'key_id': sign('alldayrec-key-v1\n$id').substring(0, 16),
    },
  );
  final proof = data['proof'];
  if (data['v'] != 1 ||
      data['server_id'] != id ||
      data['nonce'] != nonce ||
      proof is! String ||
      proof.length != 64) {
    return false;
  }
  final expected = sign('alldayrec-verify-v1\n$id\n$nonce');
  var diff = 0;
  for (var i = 0; i < expected.length; i++) {
    diff |= proof.codeUnitAt(i) ^ expected.codeUnitAt(i);
  }
  return diff == 0;
}

/// Call only following transport failures. Nothing outside this function sees
/// a candidate address until it proves possession of this server's signing key
/// (when [serverVerifyPub] is pinned) or legacy account HMAC key.
/// Never downgrades to HMAC once [serverVerifyPub] is pinned.
Future<String?> verifiedMove(
  String old,
  String credential,
  String id, {
  String? instanceId,
  String? serverVerifyPub,
  Ed25519Verifier? verifyEd25519,
  DateTime Function()? now,
  required bool Function() current,
}) async {
  if (!canRediscover(old) || !validServerId(id) || credential.isEmpty) {
    return null;
  }
  final pinnedPub = validVerifyPub(serverVerifyPub) ? serverVerifyPub : null;
  final verifier = verifyEd25519 ?? Recorder.verifyEd25519;
  final clock = now ?? DateTime.now;
  final uri = Uri.parse(old);
  try {
    for (final candidate in await discoverServers()) {
      if (!current()) return null;
      if (candidate.id != id) continue;
      // Keep an explicitly selected secure transport.
      final url = Uri.parse(candidate.url);
      final endpoint = NearbyServer._(
        url.replace(scheme: uri.scheme, port: url.port).toString(),
        id,
        candidate.name,
      );
      if (endpoint.url == uri.origin) continue;
      try {
        final verified = pinnedPub != null
            ? await _verifyEd25519(
                endpoint,
                expectedInstanceId: instanceId,
                serverVerifyPub: pinnedPub,
                verifyEd25519: verifier,
                now: clock,
              )
            : await _verify(endpoint, credential);
        if (verified && current()) {
          return endpoint.url;
        }
      } catch (_) {
        // Stale advertisements and invalid replies cannot block other interfaces.
      }
    }
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
  return null;
}
