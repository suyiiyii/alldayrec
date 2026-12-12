// The app's debug interface (SU-710): an agent on a computer drives the app and the bean over USB (Android: adb forward,
// iOS: iproxy; app/tools/appdebug.py does both), instead of someone tapping each step. Off unless turned on on the phone
// (我的 › 关于, long press), off again after `life`; it listens on the phone's own address only and wants the token the
// phone shows with each request. Every call goes into the device log (debug_call: who, what, its parameters, the answer).
// What it does is not undone after: the agent asked for it (the owner, 12-12).
//
//   GET  /state               the link, the fast transfer's step, the backlog, the bean's files and the read under way,
//                             the knobs, the phone (Recorder.status() and recorder() with the native debug state)
//   GET  /events?after=N      the device log's events from number N on, as they come (SSE; poll=1: those so far as
//                             JSON; kinds=bean_,debug_: by the start of their kind)
//   POST /bean/read           {file, from, to?, via: wifi|ble, upload: true}: from that unit on, what the phone or the
//                             server has not looked at; upload false: counted only, nothing kept
//   POST /bean/wifi           {on}: the fast transfer as the device page's button, or the one under way stopped
//   POST /bean/record         {on}: the bean records, or stops
//   POST /bean/delete         {file}: that file off the bean, whatever the server has of it
//   POST /bean/unbind         as the recorder page's 解除绑定
//   POST /flags               {stall_s, reopens, auto_start, keepalive (Android)}: until the interface closes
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
  DebugServer({this.port = 8724, this.life = const Duration(hours: 2), InternetAddress? address})
      : address = address ?? InternetAddress.loopbackIPv4;

  final int port;
  final Duration life;
  final InternetAddress address;
  /// The token while on, null off: what the phone shows (DebugBanner).
  final token = ValueNotifier<String?>(null);
  DateTime? until;
  /// The bean unbound: the app's source back to the microphone (Home._setSource).
  Future<void> Function()? onUnbound;
  HttpServer? _http;
  Timer? _off;

  bool get on => token.value != null;
  int get boundPort => _http?.port ?? port;

  Future<void> start() async {
    if (on) return;
    await _bind();
    final r = Random.secure();
    until = DateTime.now().add(life);
    _off = Timer(life, stop);
    token.value = List.generate(8, (_) => 'abcdefghjkmnpqrstuvwxyz23456789'[r.nextInt(31)]).join();
    await Recorder.debug('on', {'on': true});
    await _log('phone', 'ON', '/', null, 200, {'until': until!.toIso8601String()});
  }

  Future<void> stop() async {
    if (!on) return;
    _off?.cancel();
    await _http?.close(force: true);
    _http = null;
    token.value = null;
    await _log('phone', 'OFF', '/', null, 200, null);
    await Recorder.debug('on', {'on': false});
  }

  /// Back in front (iOS suspends the app in the background, its listening socket may not survive that): listening anew.
  Future<void> resume() async {
    if (!on) return;
    await _http?.close(force: true);
    await _bind();
  }

  Future<void> _bind() async {
    _http = await HttpServer.bind(address, port);
    _http!.listen((q) => _handle(q).catchError((_) {}));
  }

  bool _authorized(HttpRequest q) {
    final t = token.value;
    final said = q.headers.value('x-debug-token') ?? q.uri.queryParameters['token'] ??
        q.headers.value(HttpHeaders.authorizationHeader)?.replaceFirst(RegExp(r'^Bearer\s+'), '');
    return t != null && said == t;
  }

  Future<void> _handle(HttpRequest q) async {
    final caller = q.headers.value('x-debug-caller') ?? 'unknown';
    final path = q.uri.path, r = q.response;
    Map<String, dynamic>? params;
    var status = 200;
    Object? result;
    try {
      if (q.method == 'POST') {
        final body = await utf8.decoder.bind(q).join();
        params = body.trim().isEmpty ? {} : (jsonDecode(body) as Map).cast<String, dynamic>();
      }
      if (!_authorized(q)) {
        status = 401; result = {'error': 'token'};
      } else if (q.method == 'GET' && path == '/events' && q.uri.queryParameters['poll'] != '1') {
        await _log(caller, q.method, path, q.uri.queryParameters, 200, 'stream');
        return await _stream(q);
      } else {
        result = await _route(q.method, path, params ?? {}, q.uri.queryParameters);
        if (result is Map && result['error'] != null) status = 409;
      }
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
    await _log(caller, q.method, path, params ?? (q.uri.queryParameters.isEmpty ? null : q.uri.queryParameters), status,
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
        await Recorder.debug('stopWifi');
        return {'stopping': true};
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
        return Recorder.debug('flags', {'flags': p});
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

  Future<void> _log(String caller, String method, String path, Object? params, int status, Object? result) =>
      Recorder.debug('log', {'caller': caller, 'method': method, 'path': path, 'params': params, 'status': status,
          'result': result}).catchError((_) => null);
}

class _Bad implements Exception {
  _Bad(this.message, [this.status = 400]);
  final String message;
  final int status;
}

/// The app's one debug interface.
final debugServer = DebugServer();

/// 我的 › 关于, long press: the debug interface on, once the person says so; off when it is on.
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
