import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'recorder.dart';

bool validServerId(Object? value) =>
    value is String && RegExp(r'^[A-Za-z0-9_-]{16,64}$').hasMatch(value);

// Only numeric endpoints returned by DNS-SD. Never resolve a TXT name as a
// hostname or carry a credential across an HTTP redirect.
bool localAddress(String host) {
  final ip = InternetAddress.tryParse(host);
  if (ip == null || host.contains('%')) return false;
  final bytes = ip.rawAddress;
  if (ip.type == InternetAddressType.IPv6) {
    return ip.isLoopback || ip.isLinkLocal || bytes.first & 0xfe == 0xfc;
  }
  final a = bytes[0], b = bytes[1];
  return a == 10 ||
      a == 127 ||
      a == 172 && b >= 16 && b <= 31 ||
      a == 192 && b == 168 ||
      a == 100 && b >= 64 && b <= 127 ||
      a == 169 && b == 254;
}

class NearbyServer {
  final String url, id, name;
  const NearbyServer._(this.url, this.id, this.name);

  static NearbyServer? parse(Object? record) {
    if (record is! Map || record['v'] != '1') return null;
    final host = record['host'], port = record['port'];
    final id = record['server_id'], name = record['name'];
    if (host is! String ||
        !localAddress(host) ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        !validServerId(id) ||
        name is! String ||
        name.trim().isEmpty) {
      return null;
    }
    return NearbyServer._(
      Uri(scheme: 'http', host: host, port: port).toString(),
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
        return value.trim();
      default:
        throw PairFailure.invalid;
    }
  }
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
/// a candidate address until it proves possession of this account's key.
Future<String?> verifiedMove(
  String old,
  String credential,
  String id, {
  required bool Function() current,
  Future<List<NearbyServer>> Function() discover = discoverServers,
}) async {
  final uri = Uri.tryParse(old);
  if (uri == null ||
      !validServer(old) ||
      !validServerId(id) ||
      credential.isEmpty ||
      !localAddress(uri.host) ||
      uri.path.isNotEmpty && uri.path != '/') {
    return null;
  }
  try {
    for (final candidate in await discover()) {
      if (!current()) return null;
      if (candidate.id != id) continue;
      // Keep an explicitly selected secure transport.
      final endpoint = NearbyServer._(
        Uri.parse(candidate.url)
            .replace(scheme: uri.scheme, port: Uri.parse(candidate.url).port)
            .toString(),
        id,
        candidate.name,
      );
      if (endpoint.url == uri.origin) continue;
      try {
        if (await _verify(endpoint, credential) && current()) {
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
