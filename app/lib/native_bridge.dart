import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

import 'action_prompt.dart';
import 'client_extensions.dart';
import 'device_command.dart';
import 'recorder.dart';
import 'recorder_status.dart';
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
  final Future<Map> Function()? state;
  final Future<Map> Function(String, Map, Future<bool> Function(), Future<void> Function())? control;
  final bool Function()? visible;

  // Platform pointer events are not available to page scripts. Pair a single
  // tap with the exact call made synchronously by the top document's button.
  Stopwatch? _tap;
  String? _tappedDevice;
  void tap(String? device) {
    _tap = Stopwatch()..start();
    _tappedDevice = device;
  }

  // Use a new verifier for every document. A page-defined legacy hook
  // must never stand in for our capture listener.
  String _verifier = '';
  String installClick() {
    final random = Random.secure();
    if (_verifier.isEmpty) {
      _verifier = '_adr_${List.generate(4, (_) => random.nextInt(1 << 32)).join('_')}';
    }
    return captureClick.replaceAll('__alldayrecConsume', _verifier);
  }

  static const captureClick = r'''
    (() => {
      if (window !== window.top || window.__alldayrecGesture) return;
      let click, request;
      window.addEventListener('click', e => {
        click = e.isTrusted && e.target.closest?.('button') ? e : null;
        request = null;
      }, true);
      Object.defineProperty(window, '__alldayrecGesture', {value: raw => {
        if (!click || window.event !== click || !click.eventPhase ||
            !document.hasFocus() || document.visibilityState !== 'visible') return;
        click = null;
        request = raw;
      }});
      Object.defineProperty(window, '__alldayrecConsume', {value: raw => {
        const ok = raw === request && document.hasFocus() && document.visibilityState === 'visible';
        request = null;
        return ok;
      }});
    })()
  ''';

  final Future<bool> Function(String, int, Map) confirm;
  final void Function() offline;
  NativeBridge({required this.server, required this.owner, required this.active, required this.currentUrl,
    required this.evaluate, required this.reply, required this.scan, required this.commands,
    required this.confirm, required this.offline, this.control, this.visible, this.state});

  bool _queried = false;
  int _document = 0;
  void started() {
    _document++;
    _tap = null;
    _verifier = '';
    _queried = false;
  }

  static const methods = ['capabilities', 'scan_qr', 'share', 'notify', 'recorder_status', 'device_command',
    'recording_control', 'set_recording_source', 'retry_upload', 'upload_status',
    'open_permissions', 'open_connection', 'open_device', 'device_action'];

  Future<Map> snapshot() => state?.call() ?? Recorder.status();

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
    final method = msg['method'], args = msg['params'] ?? const {};
    final beanRequest = method == 'recording_control' && args is Map && args['source'] == 'bean';
    final tap = _tap, tappedDevice = _tappedDevice;
    final clicked = beanRequest && tap != null && tap.elapsedMilliseconds < 900 && visible?.call() == true;
    if (beanRequest) _tap = null;
    if (method != 'capabilities' && visible?.call() == false) return;
    final url = await currentUrl();
    if (!current() || !strictOrigin(url, server)) return;
    final pageOrigin = Uri.parse(url!).origin;
    Future<bool> trusted() async {
      if (!current()) return false;
      final page = await currentUrl();
      return current() && strictOrigin(page, server) && Uri.parse(page!).origin == pageOrigin;
    }
    Future<bool> allowed() async => await trusted() && visible?.call() != false;
    final origin = jsonEncode(pageOrigin);
    final guard = 'window === window.top && location.origin === $origin';
    final id = jsonEncode(msg['id']);
    if (await evaluate('$guard && window.__alldayrecBridgeClaim?.($id, ${jsonEncode(raw)}) === true') != true ||
        !await trusted()) {
      return;
    }
    Map? result;
    String? error, message;
    try {
      if (args is! Map) throw PlatformException(code: 'invalid_params');
      if (method == 'capabilities') {
        final summary = recorderSummary(await snapshot());
        final board = summary['device_type'] == 'lr' && summary['connected'] == true;
        final bean = summary['device_type'] == 'bean' && summary['connected'] == true;
        result = {'bridge_version': 1, 'platform': Platform.operatingSystem, 'app_version': (await Recorder.version()).split('+').first,
          'methods': methods, 'device_actions': board ? boardActions : [],
          'recording_actions': board ? ['pause','resume'] : bean || summary['source'] == 'phone'
              ? ['start','pause','resume','stop'] : [],
          'raw_op_ranges': board ? [[48,127]] : []};
        if (!await trusted()) return;
        _queried = true;
      } else if (!_queried || !methods.contains(method)) {
        error = 'unsupported_method';
      } else if (!await allowed()) {
        return;
      } else if (method == 'device_command') {
        result = await commands.execute(args, owner, allowed, confirm);
      } else if (method == 'upload_status') {
        final s = await snapshot(), note = s['note'];
        final code = note is Map ? note['code'] : null;
        result = {'pending_count': s['pending'] ?? 0,
          'last_error': code is String && RegExp(r'^[a-zA-Z0-9_]{1,64}$').hasMatch(code) ? code : null};
      } else if (method is String && method.startsWith('open_')) {
        if (control == null) throw PlatformException(code: 'unsupported_method');
        result = await control!(method, args, allowed, () async {});
      } else if (const {'recording_control','set_recording_source','device_action','retry_upload'}.contains(method)) {
        final name = args['action'];
        final action = boardActions.contains(name) || const ['start','stop','resume'].contains(name) ? name : method;
        result = await commands.action(owner, args['command_id'], action, allowed, (commit) async {
          if (beanRequest) {
            final status = await snapshot();
            if (deniedLinks.contains(status['link']?['detail'])) throw PlatformException(code: 'permission_denied');
            if (status['connected'] != true || status['hw']?['name'] == null) {
              throw PlatformException(code: 'device_not_connected');
            }
            if (_verifier.isEmpty || !clicked || tappedDevice == null || !(tappedDevice.startsWith('D3200-')) ||
                await evaluate('$guard && window.$_verifier?.(${jsonEncode(raw)}) === true') != true ||
                status['hw']['name'] != tappedDevice) {
              throw PlatformException(code: 'user_gesture_required');
            }
          }
          if (control == null) throw PlatformException(code: 'unsupported_method');
          if (!await allowed()) throw PlatformException(code: 'untrusted_origin');
          return control!(method, {...args, if (beanRequest) '_clicked': tappedDevice}, allowed, commit);
        });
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
        result = recorderSummary(await snapshot());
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
  final rawSource = state['source'];
  final type = rawSource == 'mic' ? 'phone' : (rawSource != 'ble' && rawSource != 'both') || name is! String ? null :
      name.startsWith('D3200-') ? 'bean' : name.startsWith('LR-') ? 'lr' : null;
  final pause = state['pausedUntil'] as int? ?? 0;
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final micRaw = state['mic'] is Map ? state['mic'] as Map : null;
  final micSummary = {
    'enabled': micRaw != null ? micRaw['enabled'] == true : rawSource == 'mic' && state['running'] == true,
    'running': micRaw != null ? micRaw['running'] == true : rawSource == 'mic' && state['running'] == true,
    'pending': micRaw?['pending'] ?? (rawSource == 'mic' ? state['pending'] ?? 0 : 0),
  };
  final rawDevices = state['devices'] is List ? state['devices'] as List : null;
  final devicesSummary = rawDevices == null
      ? const <Map>[]
      : [
          for (final d in rawDevices.whereType<Map>())
            if (d['name'] is String)
              () {
                final devConnected = d['connected'] == true;
                final devHw = devConnected && d['hw'] is Map ? d['hw'] as Map : const {};
                final devName = d['name'] as String;
                final devType = d['kind'] == 'bean' || devName.startsWith('D3200-') ? 'bean' : 'lr';
                final devPause = (d['pausedUntil'] as num?)?.toInt() ?? 0;
                return {
                  'device_name': devName,
                  'device_type': devType,
                  'enabled': d['enabled'] == true,
                  'running': d['running'] == true,
                  'connected': devConnected,
                  'paused_until_ms': devPause,
                  'queue_n': devHw['queue_n'] ?? d['pending'] ?? 0,
                  'recording': devConnected && (devHw['recording'] ?? (devPause <= nowMs)),
                  for (final k in ['model', 'fw', 'battery', 'charge', 'rssi']) k: devHw[k] ?? d[k],
                };
              }(),
        ];
  return {
    'source': type == 'phone' || type == 'bean' ? type : rawSource, 'device_type': type, 'connected': connected,
    'device_name': hw['name'], 'paused_until_ms': pause, 'queue_n': hw['queue_n'] ?? state['pending'] ?? 0,
    'recording': type == 'phone' ? state['running'] == true :
        connected && (hw['recording'] ?? (pause <= nowMs)),
    for (final k in ['model','fw','battery','charge','rssi','raw_time_b64','raw_adv_b64']) k: hw[k],
    'mic': micSummary,
    'devices': devicesSummary,
  };
}
