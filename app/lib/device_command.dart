import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'client_extensions.dart';
import 'l10n/app_localizations.dart';
import 'recorder.dart';

final _board = RegExp(r'^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*-[0-9A-F]{4}$');
final _identifier = RegExp(r'^[A-Za-z0-9._:-]{8,64}$');
String hexOp(int op) => '0x${op.toRadixString(16).padLeft(2, '0')}';

Future<bool> confirmCommand(BuildContext context, String device, int op, Map args) async {
  final l = AppLocalizations.of(context);
  return await showDialog<bool>(context: context, builder: (c) => AlertDialog(
    scrollable: true,
    title: Text(nonempty(args['title']) ?? l.recorder),
    content: Text('${nonempty(args['body']) ?? l.recorderCommand}\n\n$device · ${hexOp(op)}'),
    actions: [
      TextButton(onPressed: () => Navigator.pop(c, false), child: Text(nonempty(args['cancel_label']) ?? l.cancel)),
      FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(nonempty(args['confirm_label']) ?? l.allowCommand)),
    ],
  )) == true;
}

/// Shared by every WebView. Persist the id before the write: a timeout does not
/// tell us whether the board already acted. Never retry in the background.
class DeviceCommands {
  bool _busy = false;

  // Validation and prompts precede commit. Only the closure invoking the
  // native operation may reserve an id, in the same ledger as raw writes.
  Future<Map> action(String owner, Object? id, String action, Future<bool> Function() trusted,
      Future<Map> Function(Future<void> Function() commit) run) async {
    final watch = Stopwatch()..start();
    final acquired = !_busy;
    if (acquired) _busy = true;
    String? error;
    final valid = id is String && _identifier.hasMatch(id);
    _Ledger? ledger;
    try {
      if (!acquired) throw PlatformException(code: 'busy');
      if (!valid) throw PlatformException(code: 'invalid_params');
      if (owner.isEmpty || !await trusted()) throw PlatformException(code: 'untrusted_origin');
      ledger = await _Ledger.open(owner, id);
      final result = await run(() async {
        await ledger!.remember('?$id');
        if (!await trusted() || watch.elapsed >= const Duration(seconds: 120)) {
          await ledger!.release();
          throw PlatformException(code: 'cancelled');
        }
      });
      await ledger.remember(id);
      return result;
    } catch (e) {
      error = e is PlatformException ? e.code : e is TimeoutException ? 'timeout' : 'io_error';
      if (error == 'cancelled') await ledger?.remember('!$id');
      if (error == 'expired_before_write') {
        await ledger?.release();
        error = 'timeout';
      }
      if (error == 'notConnected') error = 'device_not_connected';
      throw PlatformException(code: error, message: e is PlatformException ? e.message : null);
    } finally {
      if (acquired) _busy = false;
      Recorder.commandLog({
        'command_id': valid ? id : null, 'action': action, 'duration_ms': watch.elapsedMilliseconds,
        'outcome': switch (error) {
          null => 'ok', 'device_not_connected' => 'not_connected', 'device_not_supported' => 'not_supported',
          'duplicate_command' => 'duplicate', 'timeout' || 'busy' || 'cancelled' => error, _ => 'error',
        }, 'error': ?error,
      }).ignore();
    }
  }

  Future<Map> execute(Map args, String owner, Future<bool> Function() trusted,
      Future<bool> Function(String, int, Map) confirm) async {
    final watch = Stopwatch()..start();
    final id = args['command_id'], op = args['op'];
    final validId = id is String && _identifier.hasMatch(id);
    final silent = args['kind'] == 'silent';
    var length = 0, replyLength = 0;
    String? error, message;
    final acquired = !_busy;
    if (acquired) _busy = true;
    try {
      if (!acquired) throw PlatformException(code: 'busy');
      if (op is! int || op < 0x30 || op > 0x7f) throw PlatformException(code: 'opcode_forbidden');
      final encoded = args.containsKey('payload_b64') ? args['payload_b64'] : '';
      final timeout = args['timeout_ms'] ?? 10000, expect = args['expect_reply'] ?? true;
      if (!validId || encoded is! String || encoded.length > 320 || timeout is! int || expect is! bool) {
        throw PlatformException(code: 'invalid_params');
      }
      final bytes = base64Decode(encoded);
      length = bytes.length;
      if (length > 240 || base64Encode(bytes) != encoded) throw PlatformException(code: 'invalid_params');
      if (owner.isEmpty || !await trusted()) throw PlatformException(code: 'untrusted_origin');
      final ledger = await _Ledger.open(owner, id);
      final state = await Recorder.status();
      final hw = state['hw'];
      final device = hw is Map ? hw['name'] : null;
      if (state['source'] == 'mic' || (device is String && device.startsWith('D3200-')) ||
          (args['device'] is String && !_board.hasMatch(args['device']))) {
        throw PlatformException(code: 'device_not_supported');
      }
      if (state['source'] != 'ble' || state['connected'] != true || device is! String || !_board.hasMatch(device) ||
          (args.containsKey('device') && args['device'] != device)) {
        throw PlatformException(code: 'device_not_connected');
      }
      if (!await trusted()) throw PlatformException(code: 'untrusted_origin');
      final approved = silent || await confirm(device, op, args);
      if (!await trusted()) throw PlatformException(code: 'untrusted_origin');
      // Reserve before handing off to BLE, so losing the process between ATT
      // acknowledgement and a notification cannot cause a second write.
      await ledger.remember(approved ? '?$id' : '!$id');
      if (!approved) throw PlatformException(code: 'cancelled');
      if (!await trusted()) {
        await ledger.release();
        throw PlatformException(code: 'untrusted_origin');
      }
      final ms = timeout.clamp(1000, 30000);
      final List<int>? reply;
      try {
        reply = await Recorder.deviceCommand(device, op, bytes, expect, ms)
            .timeout(Duration(milliseconds: ms + 500));
      } on PlatformException catch (e) {
        // Only release ids for guaranteed pre-write failures. A disconnect
        // while awaiting a notification can still mean the board acted.
        if (const {'busy', 'device_not_connected', 'device_not_supported', 'invalid_params',
            'expired_before_write', 'opcode_forbidden'}.contains(e.code)) {
          await ledger.release();
        }
        throw PlatformException(code: switch (e.code) {
          'reply_disconnected' => 'device_not_connected', 'reply_oversize' => 'invalid_params',
          'expired_before_write' => 'timeout', _ => e.code,
        });
      }
      replyLength = reply?.length ?? 0;
      if (expect && (reply == null || reply.isEmpty || reply.first != (op | 0x80) || replyLength > 244)) {
        throw PlatformException(code: 'io_error');
      }
      await ledger.remember(id);
      return {'command_id': id, 'device': device, 'op': op, 'reply_b64': expect ? base64Encode(reply!) : null,
        'deduplicated': false, 'duration_ms': watch.elapsedMilliseconds};
    } catch (e) {
      error = switch (e) {
        PlatformException() => e.code,
        TimeoutException() => 'timeout',
        FormatException() => 'invalid_params',
        _ => 'io_error',
      };
      if (e is PlatformException) message = e.message;
      throw PlatformException(code: error, message: message);
    } finally {
      if (acquired) _busy = false;
      final outcome = switch (error) {
        null => 'ok', 'opcode_forbidden' => 'rejected_opcode', 'device_not_connected' => 'not_connected',
        'device_not_supported' => 'not_supported', 'duplicate_command' => 'duplicate',
        'timeout' || 'busy' || 'cancelled' => error, _ => 'error',
      };
      Recorder.commandLog({
        'command_id': validId ? id : null, 'op': op is int ? hexOp(op) : null, 'command_kind': silent ? 'silent' : 'confirm',
        'payload_len': length, 'reply_len': replyLength, 'duration_ms': watch.elapsedMilliseconds,
        'outcome': outcome, 'error': ?error,
      }).ignore();
    }
  }
}

class _Ledger {
  final SharedPreferences prefs;
  final String key;
  final List<String> ids;
  _Ledger(this.prefs, this.key, this.ids);

  static Future<_Ledger> open(String owner, String id) async {
      final prefs = await SharedPreferences.getInstance();
      final key = 'lr_commands:$owner';
      final ids = prefs.getStringList(key) ?? [];
      // Prefixes cannot occur in a valid id. A cancelled prompt is not a sent command.
      if (ids.contains('?$id')) {
        throw PlatformException(code: 'duplicate_command', message: 'Command may have been sent. Check the device before trying again.');
      }
      if (ids.contains(id) || ids.contains('!$id')) throw PlatformException(code: 'duplicate_command');
    return _Ledger(prefs, key, ids);
  }

  Future<void> remember(String entry) async {
    if (!await prefs.setStringList(key, [entry, ...ids.take(199)])) throw PlatformException(code: 'io_error');
  }
  Future<void> release() async { await prefs.setStringList(key, ids); }
}
