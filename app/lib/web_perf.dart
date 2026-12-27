// Opt-in, privacy-sanitized WebView profiling bridge for AllDayRec.
// Disabled by default unless the server's /api/client-config enables `client_perf`.
// Tracks cold-start/tab-switch -> onPageStarted -> onPageFinished -> Web ready timings,
// WebView resource errors, webContentProcessTerminated, and foreground load timeouts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

typedef PerfSender = Future<int> Function(String server, String token, String jsonBody);

const _prefKey = 'client_perf';
const _maxQueue = 40;
const _flushSize = 10;
const _flushEvery = Duration(seconds: 10);
const _defaultTimeout = Duration(seconds: 12);

final _originRe = RegExp(r'''https?://[^/\s)"']+''');
final _queryStackRe = RegExp(r'''\?[^\s)"']*?(:\d+:\d+)(?=[\s)"']|$)''');
final _queryRe = RegExp(r'''\?[^\s)"']*''');
final _hashRe = RegExp(r'''#[^\s)"']*''');
final _dynRouteRe = RegExp(r'''/(p|c|device)/[^/\s?#,"')]+''');
final _dynApiRe = RegExp(
  r'''/api/(person|conversation|voice-clip|speakers|sentences|todos|live|ask/live|mcp-links|aliases|names|voiceprint|device-gain|device-log|audio|listen|stars|recap|tags|terms)/[^\s?#,"')]+''',
);
final _mcpSecretRe = RegExp(r'''/mcp/k/[^\s?#,"')]+''');
final _bearerRe = RegExp(r'\bBearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false);
final _secretRe = RegExp(
  r'''["']?\b(token|secret|password|passwd|api[_-]?key|cookie|auth|authorization|session|k)\b["']?\s*[:=]\s*(?:"[^"\n]*"|'[^'\n]*'|[^\s,;"'&)}\]]+)''',
  caseSensitive: false,
);
final _emailRe = RegExp(r'[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}');
final _ipRe = RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}\b');
final _uuidRe = RegExp(r'\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b', caseSensitive: false);
final _unixPathRe = RegExp(
  r'''/(?:Users|home|opt|root|var/mobile|private/var|data/user|data/data|storage/emulated)/[^\s:)"']+''',
);
final _winPathRe = RegExp(r'''[A-Za-z]:\\[^\s:)"']+''');
final _longTokRe = RegExp(r'\b[A-Za-z0-9_-]{24,}\b');
final _cjkRe = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+');

const _knownRoutes = {
  '/',
  '/conversations',
  '/live',
  '/me',
  '/todos',
  '/c/:id',
  '/calendar',
  '/progress',
  '/speakers',
  '/p/:name',
  '/device/:name',
  '/import',
  '/record',
  '/connect',
  '/terms',
};

/// Normalize a path to a bounded route template; never retains query strings, IDs, or names.
String normalizePerfRoute(String raw) {
  var s = raw.trim().replaceFirst(_originRe, '');
  final q = s.indexOf('?');
  if (q >= 0) s = s.substring(0, q);
  final h = s.indexOf('#');
  if (h >= 0) s = s.substring(0, h);
  if (s.isEmpty) return '/';
  if (!s.startsWith('/')) s = '/$s';
  if (s.length > 1 && s.endsWith('/')) s = s.replaceFirst(RegExp(r'/+$'), '');
  if (RegExp(r'^/c/[^/]+$').hasMatch(s)) return '/c/:id';
  if (RegExp(r'^/p/[^/]+$').hasMatch(s)) return '/p/:name';
  if (RegExp(r'^/device/[^/]+$').hasMatch(s)) return '/device/:name';
  return _knownRoutes.contains(s) ? s : '/other';
}

/// Scrub origins, query strings (preserving stack :line:col), tokens, emails, IPs, UUIDs, local paths and CJK text.
String sanitizePerfText(String raw, {int limit = 160}) {
  var s = raw.replaceAll('\r', ' ').trim();
  s = s.replaceAll(_originRe, '<origin>');
  s = s.replaceAllMapped(_queryStackRe, (m) => m[1]!);
  s = s.replaceAll(_queryRe, '');
  s = s.replaceAll(_hashRe, '');
  s = s.replaceAllMapped(_dynRouteRe, (m) => '/${m[1]}/:redacted');
  s = s.replaceAllMapped(_dynApiRe, (m) => '/api/${m[1]}/:redacted');
  s = s.replaceAll(_mcpSecretRe, '/mcp/k/:secret');
  s = s.replaceAll(_bearerRe, 'Bearer <redacted>');
  s = s.replaceAllMapped(_secretRe, (m) => '${m[1]}=<redacted>');
  s = s.replaceAll(_emailRe, '<email>');
  s = s.replaceAll(_ipRe, '<ip>');
  s = s.replaceAll(_uuidRe, '<uuid>');
  s = s.replaceAll(_unixPathRe, '/<path>');
  s = s.replaceAll(_winPathRe, '<path>');
  s = s.replaceAll(_longTokRe, '<token>');
  s = s.replaceAll(_cjkRe, '<text>');
  s = s.replaceAll(RegExp(r'[ \t]{2,}'), ' ');
  return s.length > limit ? s.substring(0, limit) : s;
}

class _TabSession {
  final int seq;
  final int tab;
  final String route;
  final String trigger;
  final int clickMs;
  bool visible;
  int? pageStartMs;
  int? pageFinishMs;
  bool settled = false;
  Timer? timeoutTimer;

  _TabSession({
    required this.seq,
    required this.tab,
    required this.route,
    required this.trigger,
    required this.clickMs,
    required this.visible,
  });

  void cancelTimers() {
    timeoutTimer?.cancel();
    timeoutTimer = null;
  }
}

class WebPerfTracker {
  bool _enabled = false;
  String _server = '';
  String _token = '';
  String _appVer = 'app';
  final String _platform;
  final int Function() _nowMs;
  final PerfSender _sender;
  final Duration loadTimeout;
  bool inForeground = true;

  int _seq = 0;
  final Map<int, _TabSession> _sessions = {};
  final List<Map<String, Object?>> queue = [];
  Timer? _flushTimer;

  WebPerfTracker({
    String? platform,
    int Function()? nowMs,
    PerfSender? sender,
    this.loadTimeout = _defaultTimeout,
  })  : _platform = platform ?? (defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android'),
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
        _sender = sender ?? _httpSend;

  bool get enabled => _enabled;

  Future<void> loadCached() async {
    try {
      final p = await SharedPreferences.getInstance();
      setEnabled(p.getBool(_prefKey) ?? false, persist: false);
    } catch (_) {}
  }

  void configure({required String server, required String auth, String? appVer}) {
    _server = server.trim().replaceFirst(RegExp(r'/+$'), '');
    _token = auth.trim();
    if (appVer != null && appVer.isNotEmpty) _appVer = appVer;
  }

  void setEnabled(bool on, {bool persist = true}) {
    if (persist) {
      SharedPreferences.getInstance().then((p) => p.setBool(_prefKey, on)).ignore();
    }
    if (_enabled == on) return;
    _enabled = on;
    if (!on) {
      _clearAll();
    } else {
      _ensureFlushTimer();
    }
  }

  void _clearAll() {
    queue.clear();
    _flushTimer?.cancel();
    _flushTimer = null;
    for (final s in _sessions.values) {
      s.cancelTimers();
    }
    _sessions.clear();
  }

  void _ensureFlushTimer() {
    if (!_enabled || _flushTimer != null) return;
    _flushTimer = Timer.periodic(_flushEvery, (_) => flush().ignore());
  }

  void _enqueue(Map<String, Object?> event) {
    if (!_enabled) return;
    if (queue.length >= _maxQueue) queue.removeAt(0);
    queue.add({
      'source': 'app',
      'platform': _platform,
      'app_ver': _appVer,
      ...event,
    });
    if (queue.length >= _flushSize) {
      flush().ignore();
    }
  }

  /// Build JS snippet to inject the active tab's click/start/finish timestamps into the WebView page.
  String? contextScript(int tab) {
    if (!_enabled) return null;
    final s = _sessions[tab];
    if (s == null) return null;
    final ctx = <String, Object?>{
      'seq': s.seq,
      'trigger': s.trigger,
      'clickMs': s.clickMs,
      'platform': _platform,
      'appVer': _appVer,
      'enabled': true,
    };
    if (s.pageStartMs != null) ctx['pageStartMs'] = s.pageStartMs;
    if (s.pageFinishMs != null) ctx['pageFinishMs'] = s.pageFinishMs;
    final encoded = jsonEncode(ctx);
    return 'window.__ADR_PERF_CTX__=$encoded;window.__ADR_PERF_SET_CTX__&&window.__ADR_PERF_SET_CTX__($encoded);';
  }

  /// Start timing a WebView load triggered by cold start, tab switch, retry, reload, or background prewarm.
  /// Background prewarm tabs do not start a foreground timeout timer until they become visible via [onTabVisible].
  void onTrigger(int tab, String route, String trigger, {bool visible = true}) {
    if (!_enabled) return;
    _sessions[tab]?.cancelTimers();
    final norm = normalizePerfRoute(route);
    final isVisible = visible && trigger != 'prewarm';
    final s = _TabSession(
      seq: ++_seq,
      tab: tab,
      route: norm,
      trigger: trigger,
      clickMs: _nowMs(),
      visible: isVisible,
    );
    if (isVisible) {
      s.timeoutTimer = Timer(loadTimeout, () => _onTimeout(s));
    }
    _sessions[tab] = s;
  }

  /// Called when the user switches to [tab]: promotes an in-flight prewarm/hidden session to visible and starts timeout guard.
  void onTabVisible(int tab) {
    if (!_enabled) return;
    final s = _sessions[tab];
    if (s == null || s.settled) return;
    s.visible = true;
    s.timeoutTimer ??= Timer(loadTimeout, () => _onTimeout(s));
  }

  /// Called when the user switches away from [tab]: marks any in-flight load hidden and pauses its foreground timeout.
  void onTabHidden(int tab) {
    final s = _sessions[tab];
    if (s == null || s.settled) return;
    s.visible = false;
    s.cancelTimers();
  }

  void onPageStarted(int tab, String route, {void Function(String js)? evalJs}) {
    if (!_enabled) return;
    var s = _sessions[tab];
    if (s == null || s.settled) {
      onTrigger(tab, route, 'navigate');
      s = _sessions[tab]!;
    }
    s.pageStartMs ??= _nowMs();
    final js = contextScript(tab);
    if (js != null) evalJs?.call(js);
  }

  void onPageFinished(int tab, String route, {required bool failed, void Function(String js)? evalJs}) {
    if (!_enabled) return;
    final s = _sessions[tab];
    if (s == null) return;
    s.pageFinishMs = _nowMs();
    if (failed) {
      s.settled = true;
      s.cancelTimers();
      return;
    }
    // Keep the foreground 12s timeout running until Web posts a genuine `complete`/`blank` milestone:
    // an SPA shell that finishes HTML load (<1s) but white-screens in JS will still be caught by timeout.
    final js = contextScript(tab);
    if (js != null) evalJs?.call(js);
  }

  void onWebResourceError(int tab, String route, WebResourceError e, {required bool mainFrameFailed}) {
    if (!_enabled) return;
    if (e.errorCode == -999 || e.errorCode == 102) return;
    if (e.errorType == WebResourceErrorType.webContentProcessTerminated) return;
    final norm = normalizePerfRoute(route);
    final mainFrame = e.isForMainFrame ?? true;
    _enqueue({
      'kind': 'webview',
      'route': norm,
      'name': 'resource_error',
      'ok': 0,
      'data': {
        'event': 'resource_error',
        'tab': tab,
        'code': e.errorCode,
        'error_type': e.errorType?.name ?? 'unknown',
        'main_frame': mainFrame,
        'desc': sanitizePerfText(e.description),
      },
    });
    if (mainFrameFailed) {
      final s = _sessions[tab];
      final elapsed = s != null ? (_nowMs() - s.clickMs).toDouble() : null;
      s?.settled = true;
      s?.cancelTimers();
      final data = <String, Object?>{
        'outcome': 'load_failed',
        'trigger': s?.trigger ?? 'navigate',
        'reason': e.errorType?.name ?? 'resource_error',
      };
      if (elapsed != null) data['elapsed_ms'] = elapsed;
      _enqueue({
        'kind': 'avail',
        'route': norm,
        'name': 'load_failed',
        'ok': 0,
        'ms': elapsed,
        'data': data,
      });
    }
  }

  void onProcessTerminated(int tab, String route, {required bool inForeground}) {
    if (!_enabled) return;
    final norm = normalizePerfRoute(route);
    _sessions[tab]?.cancelTimers();
    _enqueue({
      'kind': 'webview',
      'route': norm,
      'name': 'process_terminated',
      'ok': 0,
      'data': {
        'event': 'process_terminated',
        'tab': tab,
        'in_foreground': inForeground,
      },
    });
  }

  /// Handle milestone messages posted from Web via `AllDayRecPerf` JSChannel.
  void onWebMessage(int tab, String route, String raw) {
    if (!_enabled) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      if (decoded['type'] != 'milestone') return;
      final stage = decoded['stage']?.toString() ?? '';
      final s = _sessions[tab];
      if (s == null || s.settled) return;
      final seq = decoded['seq'];
      if (seq is int && seq != 0 && seq != s.seq) return;
      if (stage == 'complete' || stage == 'blank') {
        final readyMs = (_nowMs() - s.clickMs).toDouble();
        _emitPageLoad(s, readyMs: stage == 'complete' ? readyMs : null, ok: stage == 'complete' ? 1 : 0);
      }
    } catch (e) {
      _enqueue({
        'kind': 'error',
        'route': normalizePerfRoute(route),
        'name': 'jsbridge',
        'ok': 0,
        'data': {
          'error_type': 'BridgeDecodeError',
          'message': sanitizePerfText(e.toString()),
          'tag': 'AllDayRecPerf',
        },
      });
    }
  }

  void _emitPageLoad(_TabSession s, {double? readyMs, int ok = 1}) {
    if (s.settled) return;
    s.settled = true;
    s.cancelTimers();
    final startMs = s.pageStartMs != null ? (s.pageStartMs! - s.clickMs).clamp(0, 3600000).toDouble() : null;
    final finishMs = s.pageFinishMs != null ? (s.pageFinishMs! - s.clickMs).clamp(0, 3600000).toDouble() : null;
    final sToF = (s.pageStartMs != null && s.pageFinishMs != null)
        ? (s.pageFinishMs! - s.pageStartMs!).clamp(0, 3600000).toDouble()
        : null;
    final data = <String, Object?>{
      'event': 'page_load',
      'tab': s.tab,
      'trigger': s.trigger,
    };
    if (startMs != null) data['click_to_start_ms'] = startMs;
    if (sToF != null) data['start_to_finish_ms'] = sToF;
    if (finishMs != null) data['click_to_finish_ms'] = finishMs;
    if (readyMs != null) data['click_to_ready_ms'] = readyMs;
    _enqueue({
      'kind': 'webview',
      'route': s.route,
      'name': 'page_load',
      'ok': ok,
      'ms': readyMs ?? finishMs,
      'data': data,
    });
  }

  void _onTimeout(_TabSession s) {
    if (!_enabled || s.settled) return;
    if (!inForeground || !s.visible) return;
    s.settled = true;
    s.cancelTimers();
    final elapsed = (_nowMs() - s.clickMs).clamp(0, 3600000).toDouble();
    _enqueue({
      'kind': 'webview',
      'route': s.route,
      'name': 'load_timeout',
      'ok': 0,
      'ms': elapsed,
      'data': {
        'event': 'load_timeout',
        'tab': s.tab,
        'trigger': s.trigger,
        'elapsed_ms': elapsed,
      },
    });
    _enqueue({
      'kind': 'avail',
      'route': s.route,
      'name': 'timeout',
      'ok': 0,
      'ms': elapsed,
      'data': {
        'outcome': 'timeout',
        'trigger': s.trigger,
        'reason': 'webview_timeout',
        'elapsed_ms': elapsed,
      },
    });
  }

  void onLifecycle(AppLifecycleState state) {
    inForeground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.paused) {
      flush().ignore();
    }
  }

  Future<void> flush() async {
    if (!_enabled || queue.isEmpty || _server.isEmpty || _token.isEmpty) return;
    final batch = List<Map<String, Object?>>.from(queue);
    queue.clear();
    try {
      final code = await _sender(_server, _token, jsonEncode({'events': batch}));
      if (code == 403) {
        setEnabled(false);
      }
    } catch (_) {
      // Profiling transport is strictly best-effort.
    }
  }

  void dispose() {
    _enabled = false;
    _clearAll();
  }

  static Future<int> _httpSend(String server, String token, String jsonBody) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await c.postUrl(Uri.parse('$server/api/perf/client'));
      req.headers.set('Authorization', 'Bearer $token');
      req.headers.contentType = ContentType.json;
      req.write(jsonBody);
      final res = await req.close().timeout(const Duration(seconds: 8));
      await res.drain<void>();
      return res.statusCode;
    } finally {
      c.close();
    }
  }
}
