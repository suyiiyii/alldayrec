import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'client_extensions.dart';
import 'device_command.dart';
import 'recorder.dart';
import 'settings.dart';

/// Channels also receive messages from subframes. Consume an exact pending
/// request in the main document once before acting, then fence the reply.
class NativeBridge {
  final String server, owner;
  final bool Function() active;
  final Future<String?> Function() currentUrl;
  final Future<Object> Function(String) evaluate;
  final Future<void> Function(String) reply;
  final Future<String?> Function(String?) scan;
  final DeviceCommands commands;
  final Future<bool> Function(String, int, Map) confirm;
  final void Function() offline;
  NativeBridge({required this.server, required this.owner, required this.active, required this.currentUrl,
    required this.evaluate, required this.reply, required this.scan, required this.commands,
    required this.confirm, required this.offline});

  bool _queried = false;
  int _document = 0;
  void started() {
    _document++;
    _queried = false;
  }

  static const methods = ['capabilities', 'scan_qr', 'share', 'notify', 'recorder_status', 'device_command'];

  Future<void> receive(String raw) async {
    final generation = _document;
    bool current() => active() && generation == _document;
    if (!current()) return;
    final dynamic msg;
    try {
      msg = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (msg is! Map || msg['id'] is! String || !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(msg['id'])) return;
    final url = await currentUrl();
    if (!current() || !strictOrigin(url, server)) return;
    final pageOrigin = Uri.parse(url!).origin;
    Future<bool> trusted() async {
      if (!current()) return false;
      final page = await currentUrl();
      return current() && strictOrigin(page, server) && Uri.parse(page!).origin == pageOrigin;
    }
    final origin = jsonEncode(pageOrigin);
    final guard = 'window === window.top && location.origin === $origin';
    final id = jsonEncode(msg['id']);
    if (await evaluate('$guard && window.__alldayrecBridgeClaim?.($id, ${jsonEncode(raw)}) === true') != true ||
        !await trusted()) {
      return;
    }
    final method = msg['method'], args = msg['params'] ?? const {};
    Map? result;
    String? error, message;
    try {
      if (args is! Map) throw PlatformException(code: 'invalid_params');
      if (method == 'capabilities') {
        result = {'bridge_version': 1, 'platform': Platform.operatingSystem, 'app_version': (await Recorder.version()).split('+').first,
          'methods': methods};
        if (!await trusted()) return;
        _queried = true;
      } else if (!_queried || !methods.contains(method)) {
        error = 'unsupported_method';
      } else if (method == 'device_command') {
        result = await commands.execute(args, owner, trusted, confirm);
      } else if (method == 'scan_qr') {
        final hint = nonempty(args['hint']);
        final text = await scan(hint != null && hint.length <= 120 ? hint : null);
        if (text == null) error = 'cancelled';
        result = {'text': text};
      } else if (method == 'share') {
        final text = nonempty(args['text']), link = nonempty(args['url']);
        if ((text == null && link == null) || (args.containsKey('url') && !webUrl(link)) ||
            (text != null && utf8.encode(text).length > 32768)) {
          throw PlatformException(code: 'invalid_params');
        }
        await Recorder.shareText([nonempty(args['title']), text, link].nonNulls.join('\n'));
        result = {'completed': true};
      } else if (method == 'notify') {
        final title = nonempty(args['title']), body = nonempty(args['body']);
        if (title == null || body == null || title.length > 120 || body.length > 500) {
          throw PlatformException(code: 'invalid_params');
        }
        final path = args['path'], tag = nonempty(args['tag']);
        final link = path is String && localPath(path) && owner.isNotEmpty ? 'local:${Settings.ownerTag(owner)}:$path' : null;
        await Recorder.notifyLocal(title, body, link, tag != null && tag.length <= 64 ? tag : null);
        result = {'delivered': true};
      } else {
        result = recorderSummary(await Recorder.status());
      }
    } on PlatformException catch (e) {
      error = e.code;
      if (error == 'duplicate_command') message = e.message;
    } catch (_) {
      error = 'io_error';
    }
    if (!await trusted()) return;
    if (error == 'device_not_connected') offline();
    final response = jsonEncode({'ok': error == null, if (error == null) 'result': result else 'error': {
      'code': error, 'message': message ?? error.replaceAll('_', ' '),
    }});
    await reply('if ($guard) window.__alldayrecBridgeReply?.($id, $response)');
  }
}

// Only status fields: never forward the native account, file paths or diagnostics.
Map recorderSummary(Map state) {
  final connected = state['connected'] == true;
  final hw = connected && state['hw'] is Map ? state['hw'] as Map : const {};
  final name = state['hw'] is Map ? state['hw']['name'] ?? state['tag'] : state['tag'];
  final type = state['source'] == 'mic' ? 'phone' : state['source'] != 'ble' || name is! String ? null :
      name.startsWith('D3200-') ? 'bean' : name.startsWith('LR-') ? 'lr' : null;
  final pause = state['pausedUntil'] as int? ?? 0;
  return {
    'source': type == 'phone' || type == 'bean' ? type : state['source'], 'device_type': type, 'connected': connected,
    'device_name': hw['name'], 'paused_until_ms': pause, 'queue_n': hw['queue_n'] ?? state['pending'] ?? 0,
    'recording': type == 'phone' ? state['running'] == true :
        connected && (hw['recording'] ?? (pause <= DateTime.now().millisecondsSinceEpoch)),
    for (final k in ['model','fw','battery','charge','rssi','raw_time_b64','raw_adv_b64']) k: hw[k],
  };
}
