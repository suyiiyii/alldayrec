import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'client_extensions.dart';
import 'settings.dart';

/// Store a single owner-tagged snapshot, never the entire client-config response.
class UiSession {
  static const key = 'interface_v1';
  final SharedPreferences prefs;
  final String owner;
  UiLayout layout = const UiLayout();
  ClientExtensions entries = const ClientExtensions();
  bool? choice;

  UiSession(this.prefs, String identity, String server) : owner = identity.isEmpty ? '' : Settings.ownerTag(identity) {
    final raw = prefs.get(key);
    if (raw == null) return;
    try {
      final data = raw is String ? jsonDecode(raw) : null;
      if (owner.isNotEmpty && data is Map && data['owner'] == owner && data['layout'] is Map) {
        layout = UiLayout.parse(data['layout'], server);
        entries = ClientExtensions.parse(data['layout']);
        if (data['choice'] is bool) choice = data['choice'];
        return;
      }
    } on FormatException {
      // An unreadable snapshot must not block opening the native controls.
    }
    prefs.remove(key).ignore();
  }

  bool web(bool supported) => supported && layout.fullscreen != null && (choice ?? layout.preferWeb);

  void save() {
    if (owner.isEmpty) return;
    final json = jsonEncode({
      'owner': owner, 'choice': choice,
      'layout': {...layout.toJson(), 'me_entries': entries.me, 'settings_entries': entries.settings},
    });
    if (json != prefs.get(key)) prefs.setString(key, json).ignore();
  }

  void clear() {
    choice = null;
    entries = const ClientExtensions();
    layout = const UiLayout();
    prefs.remove(key).ignore();
  }
}

const defaultPaths = ['/', '/live', '/speakers'];

/// Find an exact configured route first, then its conventional parent. An absent
/// deep-link destination opens independently, never in an unrelated tab.
int? tabForPath(List<String> paths, String target) {
  final exact = paths.indexOf(target);
  if (exact >= 0) return exact;
  final path = Uri.parse(target).path;
  final root = switch (path) {
    '/conversations' || '/calendar' || '/todos' => '/',
    _ when path.startsWith('/c/') => '/',
    _ when path.startsWith('/p/') => '/speakers',
    _ => path,
  };
  final index = paths.indexOf(root);
  return index < 0 ? null : index;
}

enum WebFailure { load, timeout, outside }

/// A stalled JavaScript evaluation must not own the deadline. Keep an independent
/// timer and invalidate outstanding samples on navigation, pause and disposal.
class WebHealth {
  final Future<bool> Function() probe;
  final void Function(WebFailure) onFailure;
  Timer? _poll, _deadline;
  int _epoch = 0;
  bool _closed = false;
  Uri? document;

  WebHealth(this.probe, this.onFailure);

  void started(Uri url) {
    document = url;
    _epoch++;
  }

  void httpError(int? code, Uri? url) {
    if (code != null && code >= 400 && (url == null || url.removeFragment() == document?.removeFragment())) {
      fail(WebFailure.load);
    }
  }

  void foreground(bool active) {
    _epoch++;
    _poll?.cancel();
    _deadline?.cancel();
    if (!active || _closed) return;
    _arm();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) async {
      final epoch = _epoch;
      try {
        if (await probe().timeout(const Duration(seconds: 2)) && epoch == _epoch) _arm();
      } catch (_) {
        // Count an unresponsive document as a missed sample.
      }
    });
  }

  void _arm() {
    _deadline?.cancel();
    _deadline = Timer(const Duration(seconds: 10), () => fail(WebFailure.timeout));
  }

  void fail(WebFailure reason) {
    if (_closed) return;
    dispose();
    onFailure(reason);
  }

  void dispose() {
    _closed = true;
    foreground(false);
  }
}

const visibleDocument = r'''
(() => {
  if (window !== window.top || document.readyState === 'loading' || !document.body) return false;
  const visible = el => {
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0 || r.bottom <= 0 || r.right <= 0 ||
        r.top >= innerHeight || r.left >= innerWidth) return false;
    for (let node = el; node; node = node.parentElement) {
      const s = getComputedStyle(node);
      if (s.visibility !== 'visible' || s.display === 'none' || Number(s.opacity) === 0) return false;
    }
    return true;
  };
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) {
    const n = walker.currentNode;
    if (n.textContent.trim() && visible(n.parentElement)) return true;
  }
  return [...document.querySelectorAll('img,svg,canvas,video,input,button,textarea')]
    .some(el => visible(el) && (el.tagName !== 'IMG' || el.naturalWidth > 0));
})()
''';
