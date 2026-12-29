// The app's debug interface (SU-710): an agent on a computer drives the app and the bean over USB (Android: adb forward,
// iOS: iproxy; app/tools/appdebug.py does both), instead of someone tapping each step. Off unless turned on on the phone
// (设置 › 版本与开源许可, long press), off again after `life`; it listens on the phone's own address only and wants the token the
// phone shows with each request. Every call goes into the device log (debug_call: who, what, its parameters, the answer).
// What it does is not undone after: the agent asked for it (the owner, 12-12).
//
//   GET  /state               the link, the fast transfer's step, the backlog, the bean's files and the read under way,
//                             the knobs, the phone (Recorder.status() and recorder() with the native debug state);
//                             its timeline (SU-722), counted since recording (the bean link) started: ble_sessions,
//                             ble_ms (since this BLE session began: it runs on after the bean drops BLE for its
//                             hotspot), hotspot_opens, hotspot_on, hotspot_opened_at and hotspot_closed_at (wall ms;
//                             closed: the phone left it or the bean said it off, the first of them), hotspot_gap_ms
//                             (the latest open after the close before; monotonic, sleep included on both phones),
//                             hotspot_unclosed (opened again with no close seen: no gap), last_read and last_read_why
//                             (the round before's: all, part, fail; a round that opened a hotspot and never joined it
//                             fails), thermal and low_power (each phone's own names: iOS nominal to critical, Android
//                             none to shutdown); null: not known yet. bean_wifi_hotspot and each socket's
//                             bean_wifi_socket have them as at the open. info_raw and info_raw_ms, here only: the
//                             bean's latest 01/01 answer (hex) and when (monotonic). Its uptime is in none of 01/01's
//                             named fields: whether bytes 56-57 or 62 on, unnamed upstream, count up shows there.
//                             wifi_read, this (or the last) Wi-Fi round's units: units come, dupes the phone had
//                             (uploading, those sent again too: they are had by then), again (sent again by the
//                             bean; one skipped and sent later is not), new, lost (skipped and not sent later),
//                             short (not come by a transfer's end; not counted when one ends failed, by BLE going or
//                             by the debug interface); xfer's again, lost and filled (skipped, sent later) so far.
//                             bean_xfer and bean_wifi_done say the same
//   GET  /events?after=N      the device log's events from number N on, as they come (SSE; poll=1: those so far as
//                             JSON; kinds=bean_,debug_: by the start of their kind)
//   POST /bean/read           {file, from, to?, via: wifi|ble, upload: true}: from that unit on, what the phone or the
//                             server has not looked at; upload false: counted only, nothing kept
//   POST /bean/wifi           {on}: the fast transfer as the device page's button, or the one under way stopped
//                             (off: {stopping: whether one was under way, step})
//   POST /bean/record         {on}: the bean records, or stops; stopped, the app does not start it again on the next
//                             connect either (auto_start false) until the interface closes
//   POST /bean/delete         {file}: that file off the bean, whatever the server has of it (keep_files or not)
//   POST /bean/unbind         as the recorder page's 解除绑定
//   GET  /bean/frames         {frames, dropped}: the WebSocket frames frame_log kept (the latest 5000: ms monotonic,
//                             dir in|out, op, len, cmd, first and last unit), and how many went for room
//   GET  /bean/wire           {platform, events, dropped}: what wire_log kept (the latest 20000, oldest first), the
//                             same on iOS and Android: {t: frame, ms, dir, op, fin, masked, len, head (the first 32
//                             bytes, hex)}, {t: tls, ms, min, max, ciphers, alpn, version, cipher, alpn_got}, {t: tcp,
//                             ms, win_ms, rx_app, rx_stack, rx_tcp, rx_dup, rx_ooo, retx, srtt_ms, rcv_avail, rcvbuf,
//                             udp_ok, udp_fail}; null: what that platform does not give. Emptied when wire_log turns
//                             on and when a /bean/read begins
//   POST /flags               {stall_s 1–3600, reopens 0–20, auto_start, keepalive (Android), max_kbps 0–100000
//                             (Wi-Fi reads paced to that many KB/s, 0: as fast as they come), reasks 0–20 (a debug
//                             read stalled over Wi-Fi asked again on the same socket from the next unit), ecn and
//                             ack_stretch (iOS only, else 400: the bean's TCP without ECN, without stretched ACKs),
//                             reconnect_s 0–60 (3; 0: off; below stall_s, any Wi-Fi read with no unit this long, 8 s
//                             at least for an ask's first: a new socket on the same hotspot from the next unit, up to
//                             reconnects 0–20 times a hotspot, 3), frame_log (the
//                             frames kept for /bean/frames, emptied when it turns on and when a /bean/read begins),
//                             keep_files (the app deletes no file off the bean itself, the server's whole ones too;
//                             each left logged once as bean_delete), wire_log (for /bean/wire), read_gap_ms 0–10000
//                             (the next socket read at least this long after the one before); iOS only (else 400):
//                             nodelay, tls_min and tls_max (default, 1.2, 1.3; min not above max), tls_ciphers (IANA codes, 4 hex digits,
//                             at most 32; none: iOS's own), alpn (default, http/1.1), udp_keepalive_ms (0, or
//                             20–10000: UDP to the bean's port 32003 as Android sends), ping_ms (0, or 100–60000:
//                             WebSocket pings from the phone), pong (auto, manual: the bean's pings answered by the
//                             app, and only then seen), ws_impl (default: Network.framework's WebSocket; nw: the
//                             app's over its TLS and TCP, as Android's, each frame's FIN and mask then in the wire
//                             log), and with nw only: read_chunk 1–1048576 (the most bytes a socket read takes,
//                             65536), mask (random: a new key each frame; or a fixed key, 8 hex digits), frame_max
//                             0–65536 (a message from the phone split into frames of at most that many bytes; 0: one
//                             frame)}: each socket's from its opening (read_chunk, mask and frame_max: at each read
//                             or send, as they are then); until the interface closes; any other key or kind of value
//                             400
//   POST /off                 closes it
//
// The bean's asks are queued for its session (BeanSync.debug(), on the link's own thread): the answer says they are
// queued, their outcome comes as a bean_debug event.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/app_localizations.dart';
import 'recorder.dart';
import 'settings.dart';

class DebugServer {
  DebugServer({this.port = 8724, this.life = const Duration(hours: 2)});

  final int port;
  final Duration life;
  static const maxBody = 64 * 1024;
  /// Back in front, listening anew (resume()): iOS suspends the app in the background, its socket may not survive that;
  /// Android keeps it, and the computer's event stream with it.
  @visibleForTesting
  bool rebindOnResume = Platform.isIOS;
  @visibleForTesting
  bool ios = Platform.isIOS;  // the knobs only iOS has (POST /flags: ecn, ack_stretch)
  /// The token while on, null off: what the phone shows (DebugBanner).
  final token = ValueNotifier<String?>(null);
  DateTime? until;
  /// The bean unbound: the app's source back to the microphone (Home._setSource).
  Future<void> Function()? onUnbound;
  HttpServer? _http;
  Timer? _off;
  /// tls_min and tls_max as set while on (the native side's are reset as it closes): one above the other is a 400.
  final _tls = {'tls_min': 'default', 'tls_max': 'default'};

  bool get on => token.value != null;
  int get boundPort => _http?.port ?? port;

  Future<void> start() async {
    if (on) return;
    final r = Random.secure();
    _tls.updateAll((_, _) => 'default');
    token.value = List.generate(8, (_) => 'abcdefghjkmnpqrstuvwxyz23456789'[r.nextInt(31)]).join();
    until = DateTime.now().add(life);
    try {
      await _bind();
    } catch (_) {
      token.value = null;
      rethrow;
    }
    if (!on) return;  // closed while it bound
    _off = Timer(life, stop);
    await Recorder.debug('on', {'on': true});
    await _log('phone', 'ON', '/', null, 200, {'until': until!.toIso8601String()});
  }

  Future<void> stop() async {
    if (!on) return;
    _off?.cancel();
    token.value = null;
    await _http?.close(force: true);
    _http = null;
    await _log('phone', 'OFF', '/', null, 200, null);
    await Recorder.debug('on', {'on': false});
  }

  /// Back in front: past its time (its timer did not run while suspended), closed; on iOS listening anew.
  Future<void> resume() async {
    if (!on) return;
    if (!DateTime.now().isBefore(until!)) return stop();
    if (!rebindOnResume) return;
    await _http?.close(force: true);
    await _bind();
  }

  Future<void> _bind() async {
    final h = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    if (!on) return h.close(force: true);  // closed while it bound (its time up as the app came back): not left open
    _http = h;
    h.listen((q) => _handle(q).catchError((_) {}));
  }

  bool _authorized(HttpRequest q) {
    final t = token.value;
    final said = q.headers.value('x-debug-token') ?? q.uri.queryParameters['token'] ??
        q.headers.value(HttpHeaders.authorizationHeader)?.replaceFirst(RegExp(r'^Bearer\s+'), '');
    if (t == null || said == null || said.length != t.length) return false;
    var d = 0;  // every character compared, however early one differs
    for (var i = 0; i < t.length; i++) {
      d |= t.codeUnitAt(i) ^ said.codeUnitAt(i);
    }
    return d == 0;
  }

  Future<void> _handle(HttpRequest q) async {
    final caller = q.headers.value('x-debug-caller') ?? 'unknown';
    final path = q.uri.path, r = q.response;
    // the token never goes into the log (?token=: an EventSource sets no header)
    final query = Map.of(q.uri.queryParameters)..remove('token');
    if (!_authorized(q)) {  // what it sent is neither read nor kept
      r.statusCode = 401;
      r.headers.contentType = ContentType.json;
      r.write(jsonEncode({'error': 'token'}));
      await r.close();
      return _log(caller, q.method, path, null, 401, null);
    }
    Map<String, dynamic>? params;
    var status = 200;
    Object? result;
    try {
      if (q.method == 'POST') {
        final body = <int>[];
        await for (final c in q) {
          body.addAll(c);
          if (body.length > maxBody) throw _Bad('body over ${maxBody ~/ 1024} KB', 413);
        }
        final text = utf8.decode(body);
        params = text.trim().isEmpty ? {} : (jsonDecode(text) as Map).cast<String, dynamic>();
      }
      if (q.method == 'GET' && path == '/events' && query['poll'] != '1') {
        await _log(caller, q.method, path, query, 200, 'stream');
        return await _stream(q);
      }
      result = await _route(q.method, path, params ?? {}, query);
      if (result is Map && result['error'] != null) status = 409;
    } on _Bad catch (e) {
      status = e.status; result = {'error': e.message};
    } on PlatformException catch (e) {
      status = 409; result = {'error': e.code, 'message': e.message};
    } on FormatException catch (e) {
      status = 400; result = {'error': 'json: ${e.message}'};
    } catch (e) {
      status = 500; result = {'error': '$e'};
    }
    r.statusCode = status;
    r.headers.contentType = ContentType.json;
    r.write(jsonEncode(result));
    await r.close();
    // what came back from a read of the state or the log is not logged again: only that it was asked for
    await _log(caller, q.method, path, params ?? (query.isEmpty ? null : query), status,
        q.method == 'GET' && status == 200 ? 'ok' : result);
    if (path == '/off' && status == 200) await stop();
  }

  Future<Object?> _route(String method, String path, Map<String, dynamic> p, Map<String, String> query) async {
    int? number(String k, {bool need = false}) {
      final v = p[k];
      if (v == null && !need) return null;
      if (v is! int) throw _Bad('$k: a whole number');
      return v;
    }

    bool flag(String k, {bool? or}) {
      final v = p[k] ?? or;
      if (v is! bool) throw _Bad('$k: true or false');
      return v;
    }

    Future<Object?> ask(Map<String, Object?> a) => Recorder.debug('ask', {'ask': a});
    switch ('$method $path') {
      case 'GET /state':
        return {
          'until': until?.toIso8601String(),
          'status': await Recorder.status(),
          'recorder': await Recorder.recorder(),
          'debug': await Recorder.debug('state'),
        };
      case 'GET /events':
        return _events(int.tryParse(query['after'] ?? '') ?? 0, query['kinds']);
      case 'POST /bean/read':
        final from = number('from') ?? 0, to = number('to'), via = p['via'] ?? 'wifi';
        if (from < 0 || to != null && to < from) throw _Bad('from ≥ 0, to ≥ from');
        if (via != 'wifi' && via != 'ble') throw _Bad('via: wifi or ble');
        return ask({'do': 'read', 'file': number('file', need: true), 'from': from, 'to': to ?? -1, 'via': via,
            'upload': flag('upload', or: true)});
      case 'POST /bean/wifi':
        if (flag('on')) return {'asked': await Recorder.beanWifi()};
        return Recorder.debug('stopWifi');  // {stopping: whether one was under way, step}
      case 'POST /bean/record':
        return ask({'do': 'record', 'on': flag('on')});
      case 'POST /bean/delete':
        return ask({'do': 'delete', 'file': number('file', need: true)});
      case 'POST /bean/unbind':
        final name = (await Recorder.recorder())['name'] as String?;
        final forgot = await Recorder.unbind();
        await onUnbound?.call();
        if (name != null) await releaseHold(name);
        return {'unbound': name, 'recorderForgot': forgot};
      case 'POST /flags':
        for (final MapEntry(:key, :value) in p.entries) {
          final ok = switch (key) {
            'stall_s' => value is int && value >= 1 && value <= 3600,
            'reopens' || 'reasks' || 'reconnects' => value is int && value >= 0 && value <= 20,
            'reconnect_s' => value is int && value >= 0 && value <= 60,
            'read_gap_ms' => value is int && value >= 0 && value <= 10000,
            'max_kbps' => value is int && value >= 0 && value <= 100000,
            'auto_start' || 'keepalive' || 'frame_log' || 'keep_files' || 'wire_log' => value is bool,
            // NWProtocolTCP's, NWProtocolTLS's and NWProtocolWebSocket's options, and what Android does already
            // (UDP keep-alive) or not at all (pings): none of them a knob on Android
            'ecn' || 'ack_stretch' || 'nodelay' => ios ? value is bool : throw _Bad('$key: iOS only'),
            'tls_min' || 'tls_max' => ios ? _tlsVersions.contains(value) : throw _Bad('$key: iOS only'),
            'tls_ciphers' => ios ? value is List && value.length <= 32 && value.every((c) => c is String && _suite.hasMatch(c)) : throw _Bad('$key: iOS only'),
            'alpn' => ios ? value == 'default' || value == 'http/1.1' : throw _Bad('$key: iOS only'),
            'udp_keepalive_ms' => ios ? value is int && (value == 0 || value >= 20 && value <= 10000) : throw _Bad('$key: iOS only'),
            'ping_ms' => ios ? value is int && (value == 0 || value >= 100 && value <= 60000) : throw _Bad('$key: iOS only'),
            'pong' => ios ? value == 'auto' || value == 'manual' : throw _Bad('$key: iOS only'),
            'ws_impl' => ios ? value == 'default' || value == 'nw' : throw _Bad('$key: iOS only'),
            'read_chunk' => ios ? value is int && value >= 1 && value <= 1048576 : throw _Bad('$key: iOS only'),
            'mask' => ios ? value == 'random' || value is String && _mask.hasMatch(value) : throw _Bad('$key: iOS only'),
            'frame_max' => ios ? value is int && value >= 0 && value <= 65536 : throw _Bad('$key: iOS only'),
            _ => throw _Bad('no such flag: $key'),
          };
          final kind = switch (key) {
            'stall_s' => 'a whole number, 1 to 3600',
            'reopens' || 'reasks' || 'reconnects' => 'a whole number, 0 to 20',
            'reconnect_s' => 'a whole number, 0 to 60',
            'read_gap_ms' => 'a whole number, 0 to 10000',
            'tls_min' || 'tls_max' => 'one of ${_tlsVersions.join(', ')}',
            'tls_ciphers' => 'a list of at most 32 IANA codes, 4 hex digits each (c030)',
            'alpn' => 'default or http/1.1',
            'udp_keepalive_ms' => '0, or a whole number 20 to 10000',
            'ping_ms' => '0, or a whole number 100 to 60000',
            'pong' => 'auto or manual',
            'ws_impl' => 'default or nw',
            'read_chunk' => 'a whole number, 1 to 1048576',
            'mask' => 'random, or 8 hex digits',
            'frame_max' => 'a whole number, 0 to 65536',
            'max_kbps' => 'a whole number, 0 to 100000',
            _ => 'true or false',
          };
          if (!ok) throw _Bad('$key: $kind');
        }
        final tls = {..._tls, for (final k in _tls.keys) if (p[k] != null) k: p[k] as String};
        if (tls.values.every((v) => v != 'default') && tls['tls_min']!.compareTo(tls['tls_max']!) > 0) {
          throw _Bad('tls_min ${tls['tls_min']} above tls_max ${tls['tls_max']}');
        }
        final r = await Recorder.debug('flags', {'flags': p});
        _tls.addAll(tls);
        return r;
      case 'GET /bean/frames':
        return Recorder.debug('frames');
      case 'GET /bean/wire':
        return Recorder.debug('wire');
      case 'POST /off':
        return {'off': true};
    }
    throw _Bad('no such call: $method $path', 404);
  }

  /// The events after number `after` (native: maps on iOS, JSON on Android), those of `kinds` (prefixes, comma
  /// separated) only, and the number to ask after next.
  Future<Map<String, Object?>> _events(int after, String? kinds) async {
    final got = (await Recorder.debug('events', {'after': after})) as Map;
    final want = kinds?.split(',').where((k) => k.isNotEmpty).toList();
    final events = [
      for (final e in got['events'] as List)
        if (e is String) jsonDecode(e) else e,
    ].where((e) => want == null || want.any((k) => '${(e['data'] as Map?)?['kind']}'.startsWith(k))).toList();
    return {'next': got['next'], 'events': events};
  }

  /// Server-sent events, each one's number as its id, until the client goes or the interface closes; a comment each
  /// second without any, so a client gone is noticed.
  Future<void> _stream(HttpRequest q) async {
    final r = q.response;
    r.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    r.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    r.bufferOutput = false;
    var after = int.tryParse(q.uri.queryParameters['after'] ?? q.headers.value('last-event-id') ?? '') ?? 0;
    var quiet = 0;
    try {
      while (on) {
        final e = await _events(after, q.uri.queryParameters['kinds']);
        after = e['next'] as int;
        for (final x in e['events'] as List) {
          r.write('id: ${x['n']}\ndata: ${jsonEncode(x)}\n\n');
        }
        if ((e['events'] as List).isEmpty && ++quiet >= 3) { quiet = 0; r.write(': ping\n\n'); }
        await r.flush();
        await Future.delayed(const Duration(milliseconds: 300));
      }
    } catch (_) {}  // the client went
    try { await r.close(); } catch (_) {}
  }

  /// Caller, method and path as sent, cut to 200 characters: one without the token may send any (a refused call is
  /// logged too).
  Future<void> _log(String caller, String method, String path, Object? params, int status, Object? result) {
    String cut(String s) => s.length <= 200 ? s : '${s.substring(0, 200)}…';
    return Recorder.debug('log', {'caller': cut(caller), 'method': cut(method), 'path': cut(path), 'params': params,
        'status': status, 'result': result}).catchError((_) => null);
  }
}

const _tlsVersions = ['default', '1.2', '1.3'];
final _suite = RegExp(r'^[0-9a-f]{4}$');
final _mask = RegExp(r'^[0-9a-fA-F]{8}$');

class _Bad implements Exception {
  _Bad(this.message, [this.status = 400]);
  final String message;
  final int status;
}

/// The app's one debug interface.
final debugServer = DebugServer();

/// The native side's debug state (BeanDebug's knobs and asks, DeviceLog.tap) off as the engine starts: on Android the
/// process, its recorder service, outlives an engine closed with the interface on, and this one starts with it off.
Future<void> debugReset() => Recorder.debug('on', {'on': false}).then((_) {}, onError: (_) {});

/// 设置 › 版本与开源许可, long press: the debug interface on, once the person says so; off when it is on.
Future<void> toggleDebug(BuildContext context) async {
  if (debugServer.on) return debugServer.stop();
  final l = AppLocalizations.of(context);
  final ok = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
    title: Text(l.debugTitle),
    content: Text(l.debugBody(debugServer.life.inHours)),
    actions: [
      TextButton(onPressed: () => Navigator.pop(c, false), child: Text(l.cancel)),
      TextButton(onPressed: () => Navigator.pop(c, true), child: Text(l.debugTurnOn)),
    ],
  ));
  if (ok == true) await debugServer.start();
}

/// While the debug interface is on, a strip at the bottom of every page: that it is, its token and port, until when,
/// and a button that closes it.
class DebugBanner extends StatelessWidget {
  const DebugBanner({super.key, required this.child, this.server});
  final Widget child;
  final DebugServer? server;

  @override
  Widget build(BuildContext context) {
    final s = server ?? debugServer;
    return ValueListenableBuilder<String?>(
      valueListenable: s.token,
      builder: (context, token, _) {
        if (token == null) return child;
        final cs = Theme.of(context).colorScheme, m = MediaQuery.of(context), l = AppLocalizations.of(context);
        return Column(children: [
          Expanded(child: MediaQuery.removePadding(context: context, removeBottom: true, child: child)),
          Material(
            color: cs.errorContainer,
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 6, 4, 6 + m.padding.bottom),
              child: Row(children: [
                Icon(Icons.bug_report_outlined, size: 18, color: cs.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l.debugBanner(token, s.boundPort, TimeOfDay.fromDateTime(s.until!).format(context)),
                    style: TextStyle(color: cs.onErrorContainer, fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ),
                TextButton(onPressed: s.stop, child: Text(l.debugStop)),
              ]),
            ),
          ),
        ]);
      },
    );
  }
}
