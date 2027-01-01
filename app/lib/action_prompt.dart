import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'firmware.dart' show checkBridgeDfu;
import 'l10n/app_localizations.dart';
import 'recorder.dart';
import 'recorder_status.dart';
import 'settings.dart';

const boardActions = [
  'delete',
  'unbind',
  'format',
  'pause',
  'gain',
  'find',
  'sync_now',
  'reread_file',
  'fetch_logs',
  'firmware_update',
];
const dangerous = {'delete', 'format', 'unbind'};

typedef Prompt = ({String title, String body, String confirm, String cancel});

/// Null means a valid, live opt-out. No policy is kept between invocations.
Prompt? actionPrompt(
  String action,
  String device,
  Map facts,
  Object? policy, {
  required bool zh,
  required bool connected,
  bool force = false,
  String detail = '',
}) {
  final danger = dangerous.contains(action);
  final count = facts['count'], bytes = facts['bytes'];
  final known = count is int && count >= 0 && bytes is int && bytes >= 0;
  final size = known ? (bytes < 1024 ? '$bytes B' : sizeText(bytes / 1024)) : '';
  final link = connected ? (zh ? '已连接' : 'connected') : (zh ? '未连接' : 'disconnected');
  final values = {'device_name': device, 'connected': link, 'pending_count': '$count', 'pending_bytes': size};
  final label = switch (action) {
    'format' => zh ? '格式化' : 'Format card',
    'delete' => zh ? '删除录音' : 'Delete recording',
    'unbind' => zh ? '解绑' : 'Unbind',
    'pause' => zh ? '更改录音状态' : 'Change recording state',
    'gain' => zh ? '调整麦克风增益' : 'Change microphone gain',
    'find' => zh ? '查找设备' : 'Find recorder',
    'sync_now' => zh ? '立即同步' : 'Sync now',
    'reread_file' => zh ? '重读录音' : 'Read file again',
    'fetch_logs' => zh ? '上传设备日志' : 'Upload recorder logs',
    _ => zh ? '升级固件' : 'Update firmware',
  };
  final warning = !danger
      ? ''
      : !known
      ? (zh ? '可能还有没传完的录音。' : 'Some recordings may not have finished uploading.')
      : count == 0
      ? ''
      : zh
      ? '还有 $count 段（$size）未上传。'
      : '$count pending ($size) still need to upload.';
  final loss = switch (action) {
    'delete' => zh ? '所选录音将永久丢失。' : 'The selected recording will be permanently lost.',
    'format' => zh ? '卡上的全部录音将永久丢失。' : 'All recordings on the card will be permanently lost.',
    'unbind' => zh ? '录音仍留在设备上，不会清空存储卡。' : 'Recordings will remain on the device. The card will not be erased.',
    _ => '',
  };
  String body(String text) => [
    text,
    if (detail.isNotEmpty) detail,
    if (warning.isNotEmpty && !text.contains(warning)) warning,
    if (loss.isNotEmpty && !text.contains(loss)) loss,
  ].join('\n');
  Prompt fallback() => (
    title: label,
    body: body('$device · $link'),
    confirm: action == 'format' ? (zh ? '清空并格式化' : 'Erase and format') : label,
    cancel: zh ? '取消' : 'Cancel',
  );
  if (policy is! Map || (danger && !known)) return fallback();
  if (policy.containsKey('confirm') && policy['confirm'] is! bool) {
    return fallback();
  }
  if (policy['confirm'] == false) return force ? fallback() : null;
  String? fill(Object? s) {
    if (s is! String || s.trim().isEmpty || s.contains(RegExp(r'[<>\x00]'))) {
      return null;
    }
    final pattern = RegExp(r'\{(device_name|pending_count|pending_bytes|connected)\}');
    if (s.replaceAll(pattern, '').contains(RegExp('[{}]'))) return null;
    return s.replaceAllMapped(pattern, (m) => values[m[1]]!);
  }

  Prompt? parse(Object? branch) {
    if (branch is! Map) return null;
    final title = fill(branch['title']), text = fill(branch['body']);
    final ok = fill(branch['confirm_label']), cancel = fill(branch['cancel_label']);
    if (title == null || text == null || ok == null || cancel == null) {
      return null;
    }
    return (title: title, body: body(text), confirm: ok, cancel: cancel);
  }

  final clean = parse(policy['without_pending']), pending = parse(policy['with_pending']);
  if (clean == null || (danger && pending == null)) return fallback();
  return danger && count > 0 ? pending : clean;
}

Future<Map> prepareBoardAction(
  BuildContext context,
  String device,
  String action,
  Future<bool> Function() trusted, {
  int? file,
  bool force = false,
  String detail = '',
  bool connected = true,
  bool bean = false,
  Settings? account,
  String? firmwareModel,
}) async {
  final l = AppLocalizations.of(context);
  final zh = l.localeName.startsWith('zh');

  Map? config;
  var waiting = true;
  try {
    await Slices.fetch(
      account ?? await Settings.load(),
      stillCurrent: () => waiting && context.mounted,
      onExtensions: (body) => config = body,
    ).timeout(const Duration(seconds: 5));
  } catch (_) {
    config = null;
  } finally {
    waiting = false;
  }
  if (!await trusted()) throw PlatformException(code: 'untrusted_origin');
  final facts = connected && !bean
      ? await Recorder.boardAction(device, 'inspect', {'file': ?file})
      : <String, dynamic>{};
  if (action == 'format' &&
      (facts['kb'] is! int || facts['kb'] <= 0 || !const {'ok', 'blank'}.contains(facts['card']))) {
    throw PlatformException(code: 'invalid_params');
  }
  if (action == 'firmware_update') {
    checkBridgeDfu((await Recorder.status())['hw'], expectedModel: firmwareModel);
  }
  final prompts = config?['action_prompts'];
  final pause = config?['capture_upload'];
  final seconds = pause is Map ? pause['pause_s'] : null;
  final defaultPause = seconds is int && seconds >= 1 && seconds <= 86400 ? seconds : 300;
  final prompt = actionPrompt(
    action,
    device,
    facts,
    prompts is Map ? prompts[action] : null,
    connected: connected,
    zh: zh,
    force: force,
    detail: [
      if (file != null) '#$file',
      if (action == 'format')
        force
            ? sizeText(facts['kb'])
            : l.formatCardBody(sizeText(facts['kb']), facts['kb'] >= 0x2000000 ? 'exFAT' : 'FAT32'),
      if (detail.isNotEmpty) detail else if (action == 'pause') '$defaultPause s',
    ].join(' · '),
  );
  if (!await trusted() || !context.mounted) {
    throw PlatformException(code: 'untrusted_origin');
  }
  if (prompt != null) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        scrollable: true,
        title: Text(prompt.title),
        content: Text(prompt.body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(prompt.cancel)),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(prompt.confirm)),
        ],
      ),
    );
    if (ok != true) throw PlatformException(code: 'cancelled');
  }
  final bound = await Recorder.recorder();
  final after = await Recorder.status();
  if (bound['name'] != device ||
      (connected && (after['connected'] != true || after['hw']?['name'] != device)) ||
      !await trusted()) {
    throw PlatformException(code: 'cancelled');
  }
  if (action == 'firmware_update') checkBridgeDfu(after['hw'], expectedModel: firmwareModel);
  return {...facts, 'force': force, 'file': ?file, 'defaultPause': defaultPause};
}

String upgradeRequired(AppLocalizations l) => l.localeName.startsWith('zh')
    ? '请先升级录音设备固件，再重新确认格式化。'
    : 'Update the recorder firmware first, then confirm formatting again.';
