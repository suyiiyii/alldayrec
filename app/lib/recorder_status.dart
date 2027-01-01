// Presentation of native recorder hardware and pause status, and of what the native side says as codes.
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'l10n/app_localizations.dart';

const recordingRed = Color(0xffc62828);

/// Legacy-firmware fallback thresholds: if an older firmware reports `'full'` while battery is below 80%
/// or voltage is in `(0, 3950)` mV, downgrade to `'usb_idle'` (plugged in, charging issue).
const chargeFullMinBatteryPct = 80;
const chargeFullMinMv = 3950;

/// Normalizes [charge] with legacy-firmware fallback so contradictory states like `0% + full` are treated as
/// `'usb_idle'` (plugged in, charging issue).
String? effectiveCharge(Object? charge, {int? battery, int? mv}) {
  if (charge is! String) return null;
  if (charge == 'full') {
    final pctLow = battery != null && battery < chargeFullMinBatteryPct;
    final mvLow = mv != null && mv > 0 && mv < chargeFullMinMv;
    if (pctLow || mvLow) return 'usb_idle';
  }
  return charge;
}

/// Effective charge state extracted from a hardware status map [hw].
String? hwCharge(Map hw) => effectiveCharge(
      hw['charge'],
      battery: (hw['battery'] as num?)?.toInt(),
      mv: (hw['mv'] as num?)?.toInt(),
    );

/// Whether the recorder is plugged in with a charging anomaly (`'usb_idle'` or legacy `'full'` with low battery/mV).
bool isChargeAnomaly({Object? charge, int? battery, int? mv}) =>
    effectiveCharge(charge, battery: battery, mv: mv) == 'usb_idle';

/// Formats millivolts (when > 0) as volts to two decimal places (e.g. `3.82 V`, `1.40 V`).
String? voltageText(Object? mv) {
  final v = (mv as num?)?.toInt();
  return v != null && v > 0 ? '${(v / 1000).toStringAsFixed(2)} V' : null;
}

/// What a BLE recorder runs on (its status' `charge`; none from an older firmware).
String? chargeText(AppLocalizations l, Object? charge) => switch (charge) {
      'battery' => l.onBattery,
      'charging' => l.charging,
      'full' => l.charged,
      'usb_idle' => l.chargeAnomaly,
      _ => null,
    };

/// Human-readable message explaining why the recorder is below the OTA battery floor.
/// Prefers percentage when [battery] is below [min], otherwise voltage when `0 < mv < minMv`, otherwise unknown.
String lowBatteryDfuText(AppLocalizations l, {int? battery, int? mv, int min = 20, int minMv = 3650}) {
  if (battery != null && battery < min) return l.errLowBattery(battery, min);
  if (mv != null && mv > 0 && mv < minMv) {
    return l.errLowBatteryMv((mv / 1000).toStringAsFixed(2), (minMv / 1000).toStringAsFixed(2));
  }
  return l.errLowBatteryUnknown(min);
}

/// What it runs on, exact battery voltage when reported (`hw['mv']`), and for a bean, its charging case as last read.
String? powerText(AppLocalizations l, Map hw) {
  final s = [
    ?chargeText(l, hwCharge(hw)),
    ?voltageText(hw['mv']),
    if (hw['case_battery'] != null) l.caseBattery(hw['case_battery']),
  ].join(' · ');
  return s.isEmpty ? null : s;
}

/// A D3200 whose 01/01 gives a capacity of 0 has lost its storage: it echoes a start and records nothing (01-01).
bool beanNoStorage(Map hw) => hw['model'] == 'D3200' && hw['total_kb'] == 0;

/// A BLE recorder's card when it does not record to it: its status' store is an errno. An error with nothing mounted
/// this boot (total_kb 0) is no card or one not seated (-19; a mount that timed out, -116: LR-P3-2420 without one,
/// 10-07); -28 full; -16 busy (legacy firmware card lent); any other error a card that failed once mounted. A newer firmware says
/// it too (hw card): 'blank', a card with no file system, can be formatted from here; 'foreign', a GPT card or a FAT/exFAT
/// volume the board cannot mount, never is (a computer's job: it may still hold files). tile: under 存储卡; help: the whole of it, behind the tile's "?".
({String tile, String sub, String help})? cardState(AppLocalizations l, Map hw) {
  final store = hw['store'] as int?, total = (hw['total_kb'] as num?) ?? 0;
  if (beanNoStorage(hw)) return (tile: l.beanStorageTile, sub: l.cardNoneSub, help: l.beanNoStorage);
  if (store == null || store == 0) return null;
  return switch (store) {
    -28 => (tile: l.cardFullTile, sub: l.cardFullSub, help: l.cardFullSub),
    -16 => (tile: l.cardBusyTile, sub: l.cardBusySub, help: l.cardBusyHelp),
    _ when hw['card'] == 'blank' => (tile: l.cardBlankTile, sub: l.cardBlankSub, help: l.cardBlankHelp),
    _ when hw['card'] == 'formatting' => (tile: l.cardFormattingTile, sub: l.formatCardWait, help: l.formatCardWait),
    _ when hw['card'] == 'foreign' => (tile: l.cardForeignTile, sub: l.cardForeignSub, help: l.cardForeignHelp),
    _ when total == 0 => (tile: l.cardNoneTile, sub: l.cardNoneSub, help: l.cardNoneHelp),
    _ => (tile: l.cardErrorTile, sub: l.cardErrorSub, help: l.cardErrorHelp),
  };
}

/// What a recorder's scan response says of its power and card, for the add-recorder list (after the
/// state byte, whose bits 3-4 are the charge, the battery mV / 20 and the card's errno); '' from an older firmware.
String advText(AppLocalizations l, Map d) {
  final state = d['state'] as int, mv = d['mv'] as int? ?? -1, card = d['card'] as int? ?? -1;
  if (state < 0 || mv < 0) return '';
  final rawCharge = ['battery', 'charging', 'full', 'usb_idle'].elementAtOrNull(state >> 3 & 3);
  final charge = effectiveCharge(rawCharge, mv: mv > 0 ? mv : null);
  return [
    if (charge == 'battery' && mv > 0) l.advBattery((mv / 1000).toStringAsFixed(2)) else ?chargeText(l, charge),
    switch (card) { 0 => l.advCardOk, 28 => l.advCardFull, 16 => l.cardBusyTile, 19 || 116 => l.cardNoneTile, _ => l.advCardError },
  ].join(' · ');
}

/// FORMAT's answer (Recorder.boardAction) in plain words: why the card was not formatted.
String formatFailText(AppLocalizations l, int err) => switch (err) {
      -17 => l.formatFailHasFs,
      -22 => l.formatFailChanged,
      -19 => l.formatFailNoCard,
      _ => l.formatFailWrite,
    };

/// KB a minute a recorder with a small flash writes at most, by model: the busiest 15 min of 45 recorded nonstop with
/// VAD off, 9.809 MiB/h. A model not measured is not here and shows its capacity.
const offlineKbPerMin = {'LR-R2C': 9.809 * 1024 / 60};

/// How long a recorder with under 64 MiB still records away from the phone, in words, at least; null: show its capacity.
String? offlineText(AppLocalizations l, Object? model, num freeKb, num totalKb) {
  final rate = offlineKbPerMin[model];
  if (rate == null || totalKb <= 0 || totalKb >= 65536) return null;
  final min = freeKb ~/ rate;
  if (min < 10) return l.offlineUnder10;
  if (min < 60) return l.offlineMinutes(min ~/ 10 * 10);
  return l.offlineHours(min % 60 < 30 ? '${min ~/ 60}' : '${min ~/ 60}.5');
}

/// So many KB as KB, MB (to [mb] decimals) or GB.
String sizeText(num kb, [int mb = 1]) =>
    kb >= 1048576 ? '${(kb / 1048576).toStringAsFixed(2)} GB' : kb >= 1024 ? '${(kb / 1024).toStringAsFixed(mb)} MB' : '$kb KB';

/// A transfer's progress: so many KB of so many, the done part to a hundredth of a MB (the owner, 11-23: no percentage).
String progressText(num doneKb, num totalKb) => '${sizeText(doneKb, 2)} / ${sizeText(totalKb)}';

/// The steps of a bean's Wi-Fi fast transfer the device page counts: hotspot, join, socket, transfer, back to Bluetooth.
const wifiSteps = 5;

/// Default per-tap limit. Android sends the effective limit with the progress update.
const wifiReopens = 8;

/// A fast transfer's step (BeanSync.wifiStep) on the device page: what goes on, its number of [wifiSteps] (null: before
/// the first), the bytes while it transfers and which hotspot anew it is on (null: the tap's own); null once it is over
/// or none was asked for.
({String text, int? n, String? bytes, String? reopen})? wifiStepSpec(AppLocalizations l, Map? w, num doneKb, num totalKb, {bool android = false}) {
  final n = (w?['try'] as num?)?.toInt() ?? 1, r = (w?['reopen'] as num?)?.toInt() ?? 0;
  final limit = (w?['maxRestarts'] as num?)?.toInt() ?? wifiReopens;
  final reopen = r > 0 ? l.wifiStepReopened(r) : null;
  return switch (w?['step']) {
    'asked' => (text: android ? l.wifiStepAndroidPrompt : l.wifiStepAsked, n: null, bytes: null, reopen: null),
    'reopen' => (text: android ? l.wifiStepAndroidReopen(r, limit) : l.wifiStepReopen(r, limit), n: null, bytes: null, reopen: null),
    'hotspot' => (text: android ? l.wifiStepAndroidPrompt : l.wifiStepHotspot, n: 1, bytes: null, reopen: reopen),
    'join' => (text: android ? l.wifiStepAndroidPrompt : n > 1 ? l.wifiStepJoinAgain(n) : l.wifiStepJoin, n: 2, bytes: null, reopen: reopen),
    'socket' => (text: n > 1 ? l.wifiStepSocketAgain(n) : l.wifiStepSocket, n: 3, bytes: null, reopen: reopen),
    'transfer' => (text: l.wifiStepTransfer, n: 4, bytes: progressText(doneKb, totalKb), reopen: reopen),
    'back' => (text: l.wifiStepBack, n: 5, bytes: null, reopen: reopen),
    _ => null,
  };
}

/// How a fast transfer ended (BeanSync.wifiStep's end: all its hotspots); a failure's reason is the wifiNote, when there
/// is one.
String? wifiEndText(AppLocalizations l, Map? w) {
  final s = (w?['s'] as num?)?.toInt() ?? 0, took = ((w?['ms'] as num?)?.toInt() ?? 0) ~/ 1000;
  final audio = s < 60 ? l.seconds(s) : durationText(l, s), time = took < 60 ? l.seconds(took) : l.minutesSeconds(took ~/ 60, took % 60);
  final limit = (w?['maxRestarts'] as num?)?.toInt() ?? wifiReopens;
  return switch (w?['end']) {
    'all' => l.wifiEndAll(audio, time),
    'part' => limit > 0 && (w?['reopen'] as num? ?? 0) >= limit ? l.wifiEndReopens(limit, audio, time) : l.wifiEndPart(audio, time),
    'none' => l.wifiEndNone,
    'fail' => l.wifiEndFail,
    _ => null,
  };
}

/// A battery glyph with as many bars as the level (unknown: a question mark).
IconData batteryIcon(int? p) {
  if (p == null) return Icons.battery_unknown_rounded;
  const icons = [Icons.battery_0_bar_rounded, Icons.battery_1_bar_rounded, Icons.battery_2_bar_rounded, Icons.battery_3_bar_rounded,
    Icons.battery_4_bar_rounded, Icons.battery_5_bar_rounded, Icons.battery_6_bar_rounded, Icons.battery_full_rounded];
  return icons[(p * 7 / 100).round().clamp(0, 7)];
}

/// A battery level's colour on the native pages: red at 20 % or less, orange to 50 %, green above.
Color batteryColor(ColorScheme cs, int? p) =>
    p == null ? cs.outline : p <= 20 ? cs.error : p <= 50 ? Colors.orange.shade700 : Colors.green.shade600;

/// Battery icon for a hardware status map [hw]: alert on charging anomaly, bolt while charging, bars otherwise.
IconData hwBatteryIcon(Map hw, {bool linked = true}) {
  if (!linked) return batteryIcon(null);
  final charge = hwCharge(hw);
  if (charge == 'usb_idle') return Icons.battery_alert_rounded;
  if (charge == 'charging') return Icons.battery_charging_full_rounded;
  return batteryIcon((hw['battery'] as num?)?.toInt());
}

/// Battery colour for a hardware status map [hw]: red at <=20%, amber on charging anomaly above 20%, else [batteryColor].
Color hwBatteryColor(ColorScheme cs, Map hw, {bool linked = true}) {
  if (!linked) return cs.outline;
  final b = (hw['battery'] as num?)?.toInt();
  if (b != null && b <= 20) return cs.error;
  if (hwCharge(hw) == 'usb_idle') return Colors.amber.shade700;
  return batteryColor(cs, b);
}

/// Whether the pieces waiting to go up (`pending`, `oldestQueued`: since when the longest-waiting one is in the queue) are
/// worth showing. While it records and nothing failed, one or two are always on their way: only a real backlog counts,
/// 3 pieces or one waiting for 45 s (not `oldest`, when its audio began: a screen-off piece is 60 s long when it is
/// queued). Stopped, or with an error, any piece left does.
bool shouldShowPendingBacklog(Map s, {int? nowMs}) {
  final n = (s['pending'] as num?) ?? 0, since = (s['oldestQueued'] ?? s['oldest']) as num?;
  if (n <= 0) return false;
  if (s['running'] != true || s['note'] != null || n >= 3) return true;
  return since != null && (nowMs ?? DateTime.now().millisecondsSinceEpoch) - since >= 45000;
}

/// How close a recorder is by its signal (dBm): 2 right here, 1 nearby, 0 farther away.
int signalLevel(int rssi) => rssi > -60 ? 2 : rssi > -80 ? 1 : 0;

/// Seconds as minutes, or hours and minutes.
String durationText(AppLocalizations l, num s) {
  final m = (s / 60).round();
  return m >= 60 ? l.hoursMinutes(m ~/ 60, m % 60) : l.minutes(m);
}

// Older builds truncate a sub-second unread tail to zero seconds.
String beanDuration(AppLocalizations l, num seconds, {bool compact = false}) =>
    seconds <= 0 ? l.seconds('<1') : seconds < 60 ? l.seconds(seconds)
        : compact ? l.minutes((seconds / 60).round()) : durationText(l, seconds);

/// What the top bar's chip shows and the status panel says, from the native status (`ble`: the BLE recorder is the
/// source; `stopping`: the microphone is being stopped). The chip answers "is my day being recorded, and for how
/// long still": an icon for what goes on, a number for how much of it (the recorder's battery, the catch-up's share
/// done, the pause's minutes left), and `line`, what goes on in a few words (the chip's tooltip, the panel's header).
/// The BLE link keeps the last read hw after a disconnect: its battery shows greyed then.
/// Extracts the bound hardware device status list from native [status] and optional [recorder] metadata,
/// falling back seamlessly to a 1-element list for legacy single-device payloads/mocks.
List<Map> boundDeviceList(Map status, [Map? recorder]) {
  final rawStatus = status['devices'];
  final rawRec = recorder?['devices'];
  if (rawStatus is List && rawStatus.isNotEmpty) {
    final recByName = <String, Map>{
      if (rawRec is List)
        for (final r in rawRec.whereType<Map>())
          if (r['name'] is String) r['name'] as String: r,
    };
    return [
      for (final d in rawStatus.whereType<Map>())
        if (d['name'] is String)
          {...?recByName[d['name']], ...d},
    ];
  }
  if (rawRec is List && rawRec.isNotEmpty) {
    return [for (final r in rawRec.whereType<Map>()) if (r['name'] is String) Map.of(r)];
  }
  // Legacy fallback: single-device response without `devices[]`.
  final name = (recorder?['name'] ?? (status['hw'] as Map?)?['name'] ?? status['tag']) as String?;
  if (name == null || name.isEmpty) return const [];
  final isBean = name.startsWith('D3200-');
  return [
    {
      'name': name,
      'kind': isBean ? 'bean' : 'lr',
      'enabled': status['running'] == true || status['source'] == 'ble' || recorder?['kicked'] != true,
      'model': recorder?['model'] ?? (status['hw'] as Map?)?['model'],
      'fw': recorder?['fw'] ?? (status['hw'] as Map?)?['fw'],
      'bootloader': recorder?['bootloader'],
      'otaTransport': recorder?['otaTransport'],
      'kicked': recorder?['kicked'] == true,
      'running': status['running'] == true,
      'connected': status['connected'] == true,
      'link': status['link'],
      'repairCandidate': status['repairCandidate'],
      'hw': status['hw'],
      'bleSlow': status['bleSlow'],
      'sync': status['sync'],
      'syncDone': status['syncDone'],
      'syncTotal': status['syncTotal'],
      'syncLive': status['syncLive'],
      'lastSync': status['lastSync'],
      'wifiNote': status['wifiNote'],
      'wifiStep': status['wifiStep'],
      'wifiBusyOther': status['wifiBusyOther'] == true,
      'pausedUntil': status['pausedUntil'],
      'listen': status['listen'],
      'dfu': status['dfu'] ?? recorder?['dfu'],
      'dfuBusy': status['dfuBusy'] == true,
    },
  ];
}

/// Extracts phone-microphone status slice from native [status], falling back to legacy top-level fields.
Map micStatusMap(Map status) {
  if (status['mic'] is Map) return status['mic'] as Map;
  final isBleOnly = status['source'] == 'ble';
  return {
    'enabled': !isBleOnly && status['running'] == true,
    'running': !isBleOnly && status['running'] == true,
    'files': isBleOnly ? null : status['files'],
    'slice': isBleOnly ? null : status['slice'],
    'micQuietMs': status['micQuietMs'] ?? 0,
    'error': isBleOnly ? null : status['error'],
    'retrying': status['micRetrying'] == true,
    'recovery': status['micRecovery'],
    'pending': status['pending'] ?? 0,
    'pendingBytes': status['pendingBytes'] ?? 0,
  };
}

/// Whether one hardware device map is genuinely recording right now: connected, not paused, and for D3200
/// actively recording (`hw.recording == true`). Searching/disconnected/paused/idle/disabled devices never count.
bool isDeviceActivelyRecording(Map d) {
  if (d['enabled'] == false || d['running'] != true || d['connected'] != true) return false;
  if (pauseLeftMin(d) > 0) return false;
  final name = (d['name'] as String?) ?? '';
  final isBean = d['kind'] == 'bean' || name.startsWith('D3200-');
  final hw = (d['hw'] as Map?) ?? const {};
  if (isBean) return hw['recording'] == true;
  return true;
}

int _activeHardwareCount(Map status) {
  final devs = status['devices'];
  if (devs is List) {
    return devs.whereType<Map>().where(isDeviceActivelyRecording).length;
  }
  if (status['source'] == 'both' || status['source'] == 'ble') {
    return isDeviceActivelyRecording({
      'running': status['running'],
      'connected': status['connected'],
      'pausedUntil': status['pausedUntil'],
      'name': (status['hw'] as Map?)?['name'] ?? status['tag'],
      'hw': status['hw'],
    })
        ? 1
        : 0;
  }
  return 0;
}

/// Counts sources that are genuinely recording right now (phone mic actively recording + connected, unpaused,
/// actively recording hardware devices). Never counts searching, away, paused, idle D3200, or disabled devices.
int activeSourceCount(Map status) {
  final mic = micStatusMap(status);
  final micRecording = mic['running'] == true && mic['retrying'] != true;
  return (micRecording ? 1 : 0) + _activeHardwareCount(status);
}

/// Whether the home status bar and panel header should display phone mic "Recording" instead of a non-recording
/// hardware state (idle D3200, paused hardware, disconnected/away): true when phone mic is actively recording,
/// no hardware is actively recording, and no hardware is currently syncing or running Wi-Fi fast transfer.
bool preferPhoneMicChip(Map s) {
  final mic = micStatusMap(s);
  if (mic['running'] != true || mic['retrying'] == true) return false;
  if (_activeHardwareCount(s) > 0) return false;
  final y = syncSpec(s);
  final syncing = (y.phase == 'wifi' && y.reading) || y.totalKb > 0 || y.phase == 'catching';
  return !syncing;
}

({IconData icon, Color color, IconData? battery, String? number, Color numberColor, bool spin, String line}) chipSpec(
    BuildContext context, Map s, {required bool ble, bool stopping = false}) {
  final l = AppLocalizations.of(context), cs = Theme.of(context).colorScheme, amber = Colors.amber.shade700;
  final activeCount = activeSourceCount(s);
  if (activeCount >= 2 && !stopping) {
    return (
      icon: Icons.mic_rounded,
      color: recordingRed,
      battery: null,
      number: l.activeSourcesCount(activeCount),
      numberColor: cs.onSurfaceVariant,
      spin: false,
      line: l.multiSourcesRecording(activeCount),
    );
  }
  final micOn = micStatusMap(s)['running'] == true;
  final hw = (s['hw'] as Map?) ?? {}, b = (hw['battery'] as num?)?.toInt(), pct = b == null ? null : '$b%';
  final charge = hwCharge(hw), chargeAnomaly = charge == 'usb_idle';
  final connected = s['connected'] == true, y = syncSpec(s);
  final link = s['link'] as Map?, pausedMin = pauseLeftMin(s);
  IconData? glyph() => chargeAnomaly
      ? Icons.battery_alert_rounded
      : b == null
          ? null
          : charge == 'charging'
              ? Icons.battery_charging_full_rounded
              : batteryIcon(b);
  final low = b != null && b <= 20 ? cs.error : chargeAnomaly ? amber : cs.onSurfaceVariant;  // as batteryColor
  // When phone mic is recording and no hardware is recording/syncing/fast-transferring (e.g. idle D3200,
  // paused hardware, or disconnected hardware), show phone mic "Recording" instead of hardware idle/paused/starting.
  if (!ble || preferPhoneMicChip(s)) {
    return stopping
        ? (icon: Icons.mic_rounded, color: amber, battery: null, number: null, numberColor: low, spin: false,
            line: '${l.stopping} · ${l.waitingLastPieces(s['pending'] ?? 0)}')
        : (micOn || (!ble && s['running'] == true))
            ? (icon: Icons.mic_rounded, color: recordingRed, battery: null, number: null, numberColor: low, spin: false, line: l.recordingNow)
            : (icon: Icons.mic_off_rounded, color: cs.outline, battery: null, number: null, numberColor: low, spin: false, line: l.notRecording);
  }
  if (pausedMin > 0 && connected) {  // a paused recorder that went away shows as away (the pause's line says both)
    return (icon: Icons.pause_rounded, color: cs.outline, battery: null, number: l.minutes(pausedMin), numberColor: cs.onSurfaceVariant,
        spin: false, line: l.statePaused(pausedMin));
  }
  // from the tap to Bluetooth back (BLE is down meanwhile): the bytes read so far (the owner, 11-23: no percentage; the
  // whole x / y stays on the panel and the device page, a narrow bar keeps its title); waiting for Bluetooth the link's
  // own state (a bean gone meanwhile: 正在找 …, not 快传中 for ever: syncSpec's reading)
  if (y.phase == 'wifi' && y.reading) {
    return (icon: Icons.sync_rounded, color: cs.primary, battery: null,
        number: y.totalKb > 0 ? sizeText(y.doneKb, 2) : null, numberColor: cs.onSurfaceVariant, spin: true,
        line: l.linkBeanWifi);
  }
  if (y.totalKb > 0) {  // the card's backlog being read; before LIVE is up only the file being recorded: no share yet
    final eta = y.etaS;
    return (icon: Icons.sync_rounded, color: cs.primary, battery: null,
        number: connected ? '${(y.doneKb * 100 / y.totalKb).floor()}%' : null, numberColor: cs.onSurfaceVariant, spin: true,
        line: eta == null || eta <= 0 ? l.catchingUp : l.stateCatchingUp(durationText(l, eta)));
  }
  if (!connected) {
    final lastSeen = link?['lastSeen'] as int?;
    return (icon: Icons.bluetooth_searching_rounded, color: amber, battery: glyph(), number: pct, numberColor: cs.outline, spin: false,
        line: link == null ? (s['running'] == true ? l.starting : l.notConnected)
            : link['code'] != 'away' ? nativeText(context, link)
            : lastSeen == null ? (pausedMin > 0 ? l.statePausedAway : l.stateAway)
            : (pausedMin > 0 ? l.statePausedAwaySince : l.stateAwaySince)(
                TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(lastSeen)).format(context)));
  }
  if (y.owedS > 0 || y.phase == 'stuck') {  // a bean's recording not on the phone yet (beanOwed): being read, or held back
    final held = !y.reading;  // or only what the bean would not give (never 「Recording」 alone)
    return (icon: Icons.sync_rounded, color: held ? amber : cs.primary, battery: null,
        number: beanDuration(l, y.owedS > 0 ? y.owedS : y.stuckS, compact: true), numberColor: cs.onSurfaceVariant, spin: !held,
        line: beanOwed(l, y));
  }
  if (y.phase == 'synced') {  // a bean connected, not recording: its button stopped it, or the start did not take
    return (icon: Icons.bluetooth_connected_rounded, color: cs.outline, battery: glyph(), number: pct, numberColor: low, spin: false,
        line: l.linkBeanIdle);
  }
  return (icon: Icons.mic_rounded, color: recordingRed, battery: glyph(), number: pct, numberColor: low, spin: false, line: l.recordingNow);
}

/// The recorder's sync as native ledger() works it out from what the bean (or the card) has, the phone has and the
/// server has (the status's `sync`, BeanSync.ledger(), fixtures/sync-ledger.json): the one answer the top bar's chip,
/// the status panel's card, the device page and Android's notification (RecorderService.notice) all give (11-23: the
/// chip said 补传中 while the device page said 已连接). phase: live (recording, all here), catching (lacking: `held`
/// back, live or recording, else read now), wifi (a fast transfer from its tap to Bluetooth back), synced (not
/// recording, all here), stuck (lacking only what the bean would not give, tried again in a day); none without a
/// recorder's link. Seconds lacking and when they are all here; seconds the bean would not give; KB of closed files
/// read now (the LR card's, a bean's stopped). `reading`: being read now, Bluetooth or Wi-Fi (not a fast transfer
/// waiting for Bluetooth: asked, back between hotspots or to BLE, with BLE down).
typedef SyncSpec = ({String phase, String? held, num owedS, num? etaS, num stuckS, num doneKb, num totalKb, bool reading});

SyncSpec syncSpec(Map s) {
  final y = (s['sync'] as Map?) ?? {}, phase = y['phase'] as String? ?? 'none', held = y['held'] as String?;
  final waiting = s['connected'] != true && const ['asked', 'reopen', 'back'].contains((s['wifiStep'] as Map?)?['step']);
  return (phase: phase, held: held, owedS: (y['owed_s'] as num?) ?? 0, etaS: y['eta_s'] as num?, stuckS: (y['stuck_s'] as num?) ?? 0,
      doneKb: (y['done_kb'] as num?) ?? 0, totalKb: (y['total_kb'] as num?) ?? 0,
      reading: phase == 'wifi' && !waiting || phase == 'catching' && held == null);
}

/// What of a bean's recording the phone lacks (syncSpec): how much, being read or why it waits, and how long it takes;
/// or what the bean would not give.
String beanOwed(AppLocalizations l, SyncSpec y) {
  if (y.owedS <= 0) return [l.beanBehind(beanDuration(l, y.stuckS)), l.beanStuck].join(' · ');
  final eta = y.etaS;
  return [
    l.beanBehind(beanDuration(l, y.owedS)),
    switch (y.held) { 'live' => l.beanHeldLive, 'recording' => l.beanHeldRecording, _ => l.catchingUp },
    if (eta != null && eta > 0) l.beanEta(durationText(l, eta)),
  ].join(' · ');
}

/// The top bar's chip (chipSpec): an icon, the battery's glyph when there is one, a number; an amber dot on the icon
/// when something wants a look (`warn`: an upload's note, an error), the number stays.
class StatusChip extends StatelessWidget {
  final Map status;
  final bool ble, stopping, warn;
  final VoidCallback onPressed;
  const StatusChip({super.key, required this.status, required this.ble, required this.onPressed, this.stopping = false, this.warn = false});

  @override
  Widget build(BuildContext context) {
    final c = chipSpec(context, status, ble: ble, stopping: stopping), l = AppLocalizations.of(context);
    final hw = (status['hw'] as Map?) ?? {};
    final anomaly = status['connected'] == true && hwCharge(hw) == 'usb_idle';
    final tip = [
      c.line,
      if (c.battery != null && c.number != null) '${l.battery} ${c.number}',
      if (anomaly) l.chargeAnomaly,
    ].join(' · ');
    Widget icon = Icon(c.icon, size: 20, color: c.color);
    if (c.spin && !MediaQuery.disableAnimationsOf(context)) icon = _Spin(child: icon);
    return ActionChip(
      tooltip: tip,
      label: Row(mainAxisSize: MainAxisSize.min, children: [
        Badge(isLabelVisible: warn, smallSize: 8, backgroundColor: Colors.amber.shade700, child: icon),
        if (c.battery != null) Padding(padding: const EdgeInsets.only(left: 6), child: Icon(c.battery, size: 18, color: c.numberColor)),
        if (c.number != null)
          Padding(
            padding: EdgeInsets.only(left: c.battery == null ? 6 : 1),
            child: Text(c.number!, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: c.numberColor,
                fontFeatures: const [FontFeature.tabularFigures()])),
          ),
      ]),
      labelPadding: const EdgeInsets.symmetric(horizontal: 2),  // standard density: a 48 px target
      side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      onPressed: onPressed,
    );
  }
}

class _Spin extends StatefulWidget {
  final Widget child;
  const _Spin({required this.child});
  @override
  State<_Spin> createState() => _SpinState();
}

class _SpinState extends State<_Spin> with SingleTickerProviderStateMixin {
  late final turns = AnimationController(vsync: this, duration: const Duration(seconds: 2))..repeat();
  @override
  void dispose() {
    turns.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(turns: turns, child: widget.child);
}

/// Minutes the recorder's pause has left (0: recording), from the link's status.
int pauseLeftMin(Map status) {
  final until = (status['pausedUntil'] as num?) ?? 0;
  final left = until - DateTime.now().millisecondsSinceEpoch;
  return left > 0 ? (left / 60000).ceil() : 0;
}

/// A `linkError`'s details for a link that was refused (Ownership.kt, TenantCertAuth.swift: deniedCode).
const deniedLinks = {'permission_denied', 'accountUnverified', 'otherOwner'};

/// What the native side says as a code and its values (a map with `code`: the link's state, the upload's note,
/// the last catch-up, a firmware update's step, a method-channel error; Ble.kt and Ble.swift,
/// RecorderService.kt and Recorder.swift, Dfu.kt and DfuRun.swift), in words in the app's language. Anything else is a
/// system's or a library's own message, shown as it is. managed: signed in with a managed account, no code to scan.
String nativeText(BuildContext context, Object? v, {bool managed = false}) {
  if (v is String && (v.contains('ENOSPC') || v.contains('No space left on device') || v == 'storageFull')) {
    return AppLocalizations.of(context).copiesFull;
  }
  if (v is! Map) return '${v ?? ''}';
  final l = AppLocalizations.of(context), detail = '${v['detail'] ?? ''}';
  String time(String key) => TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(v[key] as int)).format(context);
  return switch (v['code']) {
    'scanning' => v['name'] == null ? l.linkScanning : l.linkScanningName(v['name']),
    'bluetoothOff' => l.linkBluetoothOff,
    'noPermission' => l.linkNoPermission,
    'unbound' => l.linkUnbound,
    'kicked' => l.linkKicked,
    'elsewhere' => l.linkElsewhere(v['name']),
    'bluetoothNotOn' => l.linkBluetoothNotOn(v['s']),
    'scanFailed' => l.linkScanFailed(v['err'], v['s']),
    'connectFailed' => l.linkConnectFailed(v['s']),
    'away' => v['lastSeen'] == null ? l.linkAway : l.linkAwaySince(time('lastSeen')),
    'connecting' => l.linkConnecting,
    'stalePairing' => l.linkStalePairing(v['name'] ?? l.recorder),
    'mtu' => l.linkMtu,
    'pairing' => l.linkPairing,
    'pairingDialog' => l.linkPairingDialog,
    'encrypting' => l.linkEncrypting,
    'pairingFailed' => l.linkPairingFailed,
    'services' => l.linkServices,
    'clock' => l.linkClock,
    'status' => l.linkStatus,
    'joining' => l.linkJoining,
    'connected' => l.linkConnected,
    'beanIdle' => l.linkBeanIdle,
    'beanWifi' => l.linkBeanWifi,
    'permission_denied' => l.recorderUnreachable,
    'accountUnverified' => l.accountUnverified,
    'otherOwner' => l.ownershipDenied,
    'uncertain' => l.clearPending,
    'linkError' => deniedLinks.contains(detail) ? nativeText(context, {'code': detail}) : l.linkError(detail),
    'synced' => l.lastSynced(time('at'), v['kb']),
    'beanWifiRecording' => l.beanWifiRecording,
    'beanWifiPhoneOff' => l.beanWifiPhoneOff,
    'beanWifiLowBattery' => l.beanWifiLowBattery(v['battery']),
    'beanWifiNoHotspot' => l.beanWifiNoHotspot,
    'beanWifiNoBle' => [if (v['before'] != null) nativeText(context, v['before']), l.beanWifiNoBle].join(' · '),  // its failure first
    'beanWifiGone' => l.beanWifiGone,
    'beanWifiDenied' => l.beanWifiDenied,
    'beanWifiUnavailable' => l.beanWifiUnavailable,
    'beanWifiBackground' => l.beanWifiBackground,
    'beanWifiLeft' => l.beanWifiLeft,
    'beanWifiNoJoin' => l.beanWifiNoJoin,
    'beanWifiJoinLate' => l.beanWifiJoinLate,
    'beanWifiNoAsk' => l.beanWifiNoAsk,
    'beanWifiNoSocket' => l.beanWifiNoSocket,
    'beanWifiNoAnswer' => l.beanWifiNoAnswer,
    'beanWifiBusy' => l.beanWifiBusy,
    'beanWifiOtherBusy' => l.beanWifiOtherBusy,
    'beanWifiNoUnits' => l.beanWifiNoUnits,
    'beanWifiJoinTimeout' => l.beanWifiJoinTimeout,
    'beanWifiFailed' => l.beanWifiFailed(detail),
    'rejected' => l.noteRejected,
    'uploadFailed' => l.noteUploadFailed(detail),
    'uploadRefused' => l.noteUploadRefused,
    'uploadForbidden' => l.noteUploadForbidden,
    'uploadIdentityChanged' => l.identityChangedBanner,
    'uploadUnauthorized' => managed ? l.noteUploadUnauthorizedManaged : l.noteUploadUnauthorized,
    'endFailed' => detail.contains('401')
        ? (managed ? l.noteUploadUnauthorizedManaged : l.noteUploadUnauthorized)
        : detail.contains('403')
            ? l.noteUploadForbidden
            : l.noteEndFailed(detail),
    'archiveFailed' => l.noteArchiveFailed(detail),
    'killed' => l.noteKilled(v['count']),
    'interrupted' => l.micInterrupted(time('at')),
    'routeFailed' => l.micRouteFailed(time('at'), detail),
    'resumeFailed' => l.micResumeFailed(time('at'), detail),
    'dfuPreparing' => l.dfuPreparing,
    'dfuRebooting' => l.dfuRebooting,
    'dfuStarting' => l.dfuStarting,
    'dfuProgress' => l.dfuProgress(v['pct'], (v['kbps'] as num).toStringAsFixed(1)),
    'dfuDone' => l.dfuDone,
    'dfuUsbRequired' => l.dfuUsbRequired,
    'dfuBootUnknown' => l.dfuBootUnknown,
    'dfuAborted' => l.dfuAborted,
    'dfuFailed' => l.dfuFailed(v['why'] == null ? detail : nativeText(context, {'code': v['why'], 'detail': v['detail']})),
    'dfuNoBluetooth' => l.dfuNoBluetooth,
    'dfuUnknown' => l.dfuUnknown,
    'dfuNoConnect' => l.dfuNoConnect,
    'dfuNoService' => l.dfuNoService,
    'dfuNoReboot' => l.dfuNoReboot,
    'dfuRefused' => l.dfuRefused(detail),
    'dfuDropped' => l.dfuDropped,
    'dfuNoBootloader' => l.dfuNoBootloader,
    'connectionRequired' => l.connectionRequired,
    'permission' => l.errPermission,
    'notStarted' => l.errNotStarted,
    'beanControlFailed' => l.beanControlFailed,
    'notConnected' => l.errNotConnected,
    'listen' => l.errListen(detail),
    'updating' => l.errUpdating,
    'linked' => l.errLinked,
    'noModel' => l.errNoModel,
    'model' => l.errModel(v['want'], v['model']),
    'same' => l.errSame(v['version']),
    'lowBattery' => lowBatteryDfuText(
        l,
        battery: (v['battery'] as num?)?.toInt(),
        mv: (v['mv'] as num?)?.toInt(),
        min: (v['min'] as num?)?.toInt() ?? 20,
        minMv: (v['minMv'] as num?)?.toInt() ?? 3650,
      ),
    'sha256' => l.errSha256,
    'transportMismatch' => l.errTransportMismatch,
    'zip' => l.errZip(detail),
    'findUnsupported' => l.errFindUnsupported,
    'findNotFound' => l.errFindNotFound,
    'findConnectFailed' => l.errFindConnectFailed,
    'findTimeout' => l.errFindTimeout,
    'findWriteFailed' => l.errFindWriteFailed,
    'repairNotFound' => l.errRepairNotFound,
    'deviceLimitReached' => l.deviceLimitReached(v['max'] ?? 3),
    final code => detail.isNotEmpty ? detail : '$code',  // iOS's start: the system's message
  };
}

/// Calm plain-language banner shown when uploads are paused due to expired sign-in or server identity change.
/// Exposes a single primary action ("重新登录" / "Sign in again") and an optional secondary link to view pending recordings.
class UploadAuthPausedBanner extends StatelessWidget {
  final Map status;
  final bool identityMismatch;
  final VoidCallback onReSignIn;
  final VoidCallback? onViewPending;

  const UploadAuthPausedBanner({
    super.key,
    required this.status,
    required this.onReSignIn,
    this.identityMismatch = false,
    this.onViewPending,
  });

  @override
  Widget build(BuildContext context) {
    final note = status['note'];
    final noteCode = note is Map ? note['code'] as String? : null;
    final authPaused = noteCode == 'uploadUnauthorized';
    final mismatch = identityMismatch || noteCode == 'uploadIdentityChanged';
    if (!authPaused && !mismatch) return const SizedBox.shrink();
    final l = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final notePending = note is Map ? (note['pending'] as num?)?.toInt() ?? 0 : 0;
    final statusPending = (status['pending'] as num?)?.toInt() ?? 0;
    final pending = statusPending > 0 ? statusPending : notePending;
    final text = mismatch ? l.identityChangedBanner : l.noteUploadUnauthorized;
    return Material(
      key: const Key('upload_auth_paused_banner'),
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(Icons.cloud_off_rounded, color: cs.onErrorContainer, size: 20),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    text,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onErrorContainer),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                if (pending > 0 && onViewPending != null)
                  TextButton(
                    key: const Key('upload_auth_view_pending'),
                    onPressed: onViewPending,
                    style: TextButton.styleFrom(foregroundColor: cs.onErrorContainer),
                    child: Text(l.viewPendingAction),
                  ),
                FilledButton.tonal(
                  key: const Key('upload_auth_resign_in'),
                  onPressed: onReSignIn,
                  child: Text(l.reSignInAction),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// A native call's error in words: its code and values (details), or the system's message.
String platformText(BuildContext context, PlatformException e) =>
    nativeText(context, {...?(e.details as Map?), 'code': e.code, 'detail': e.message});

/// Human-readable snackbar text for `Recorder.beanWifi()`'s return code.
String beanWifiAskedText(AppLocalizations l, String? result) => switch (result) {
      'recording' => l.beanWifiRecording,
      'vpn' => l.beanWifiAskedVpn,
      'busy' => l.beanWifiOtherBusy,
      'permission' => l.beanWifiPermission,
      'wifiOff' => l.beanWifiPhoneOff,
      'ok' when defaultTargetPlatform == TargetPlatform.android => l.wifiStepAndroidPrompt,
      _ => l.beanWifiAsked,
    };

/// Requests a manual slow-BLE teardown + 15–25 s delayed reconnect on iOS; returns null on platforms without it.
/// Updates local cooldown only when native accepts (`ok`) or confirms an active cooldown/in-flight attempt
/// (`cooldown`/`inFlight`), never locking the button when native refuses (`notConnected`/`wifi`/`dfu`) or throws.
Future<String?> requestBeanSlowReconnect({String? device}) async {
  BeanSlowReconnectCooldown.setPending(true);
  try {
    final result = await const MethodChannel('live_record/recorder')
        .invokeMethod<String>('beanSlowReconnect', device == null ? null : {'device': device});
    BeanSlowReconnectCooldown.recordNativeResult(result);
    return result;
  } on MissingPluginException {
    return null;
  } finally {
    BeanSlowReconnectCooldown.setPending(false);
  }
}

/// Human-readable snackbar text for `requestBeanSlowReconnect()`'s return code.
String beanSlowReconnectText(AppLocalizations l, String? result) => switch (result) {
      'cooldown' || 'inFlight' => l.beanBleSlowReconnectCooldownTip,
      'wifi' || 'dfu' => l.beanBleSlowReconnectBusy,
      'notConnected' => l.beanBleSlowReconnectNotConnected,
      _ => l.beanBleSlowReconnectAsked,
    };

/// Tracks manual slow-BLE reconnect cooldown in memory (merged with native `bleSlow['reconnect_cooldown_until']`)
/// to prevent rapid repeat clicks across pages before the next native status poll arrives.
class BeanSlowReconnectCooldown {
  static const cooldown = Duration(seconds: 90);
  static final ValueNotifier<int> rev = ValueNotifier<int>(0);
  static DateTime? _localUntil;
  static bool _pending = false;

  static bool get isPending => _pending;

  static void setPending(bool value) {
    if (_pending == value) return;
    _pending = value;
    rev.value++;
  }

  static void recordNativeResult(String? result, {DateTime? now}) {
    if (result == 'ok' || result == 'cooldown' || result == 'inFlight') {
      markTriggered(now: now);
    }
  }

  static int remainingSeconds(Map status, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final nowMs = t.millisecondsSinceEpoch;
    final nativeMs = ((status['bleSlow'] as Map?)?['reconnect_cooldown_until'] as num?)?.toInt() ?? 0;
    final localMs = _localUntil?.millisecondsSinceEpoch ?? 0;
    final untilMs = nativeMs > localMs ? nativeMs : localMs;
    final leftMs = untilMs - nowMs;
    return leftMs > 0 ? (leftMs / 1000).ceil() : 0;
  }

  static void markTriggered({DateTime? now}) {
    _localUntil = (now ?? DateTime.now()).add(cooldown);
    rev.value++;
  }

  @visibleForTesting
  static void reset() {
    _localUntil = null;
    _pending = false;
    rev.value++;
  }
}

/// Key identifying one sustained slow-BLE episode reported by native `status['bleSlow']`.
/// Reconnects within the same episode keep the same key; a new episode gets a new key.
String? bleSlowEpisodeKey(Map status) {
  final slow = status['bleSlow'];
  if (slow is! Map) return null;
  final ep = slow['episode'], since = slow['since'];
  if (ep == null && since == null) return null;
  final tag = status['tag'] ?? (status['hw'] as Map?)?['name'] ?? '';
  return '$tag:$since:$ep';
}

/// Whether to show the calm in-app slow-BLE hint for [status].
/// Only for a connected D3200 bean while actively recording or catching up over BLE (never during
/// Wi-Fi fast transfer, never when synced idle), and at most once per episode.
bool shouldShowBleSlowBanner(Map status, Set<String> dismissed) {
  final key = bleSlowEpisodeKey(status);
  if (key == null || dismissed.contains(key)) return false;
  if (status['running'] != true || status['connected'] != true) return false;
  final hw = (status['hw'] as Map?) ?? const {};
  final name = (status['tag'] ?? hw['name']) as String?;
  if (name?.startsWith('D3200-') != true) return false;
  final y = syncSpec(status);
  if (y.phase == 'wifi') return false;
  final recording = hw['recording'] == true;
  if (!recording && y.owedS <= 0 && y.totalKb <= 0) return false;
  return true;
}

/// Tracks dismissed slow-BLE episode keys in memory and SharedPreferences so one slow episode
/// shows its in-app hint at most once across pages, reconnects, and app restarts.
class BeanSlowDismissed {
  static const _prefKey = 'beanBleSlowDismissed';
  static const _maxKept = 20;
  static final Set<String> _keys = <String>{};
  static final ValueNotifier<int> rev = ValueNotifier<int>(0);
  static bool _loaded = false;

  static Set<String> get keys => _keys;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final p = await SharedPreferences.getInstance();
    final saved = p.getStringList(_prefKey);
    if (saved != null && saved.isNotEmpty) {
      _keys.addAll(saved);
      rev.value++;
    }
  }

  static Future<void> dismiss(String key) async {
    if (!_keys.add(key)) return;
    rev.value++;
    final p = await SharedPreferences.getInstance();
    final list = _keys.toList();
    if (list.length > _maxKept) list.removeRange(0, list.length - _maxKept);
    await p.setStringList(_prefKey, list);
  }

  @visibleForTesting
  static void reset() {
    _keys.clear();
    _loaded = false;
    rev.value++;
  }
}

/// Calm in-app banner explaining sustained 0.67x BLE throttling, shown at most once per episode.
/// When the bean has stopped recording and has backlog, offers a one-tap Wi-Fi fast transfer CTA;
/// optionally offers a cooldown-gated manual BLE reconnect button using the 15–25 s teardown path.
class BeanSlowBanner extends StatelessWidget {
  final Map status;
  final EdgeInsetsGeometry margin;
  final VoidCallback? onWifi;
  final VoidCallback? onReconnect;
  const BeanSlowBanner({super.key, required this.status, this.margin = const EdgeInsets.fromLTRB(12, 8, 12, 4), this.onWifi, this.onReconnect});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([BeanSlowDismissed.rev, BeanSlowReconnectCooldown.rev]),
      builder: (context, _) {
        if (!shouldShowBleSlowBanner(status, BeanSlowDismissed.keys)) return const SizedBox.shrink();
        final key = bleSlowEpisodeKey(status)!;
        final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
        final recording = (status['hw'] as Map?)?['recording'] == true;
        final body = recording ? '${l.beanBleSlowBody} ${l.beanBleSlowRecordingTip}' : l.beanBleSlowBody;
        final cooldownS = BeanSlowReconnectCooldown.remainingSeconds(status);
        final reconnectDisabled = BeanSlowReconnectCooldown.isPending || cooldownS > 0;
        return Padding(
          padding: margin,
          child: Material(
            color: cs.secondaryContainer.withValues(alpha: 0.55),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: cs.outlineVariant),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Row(children: [
                  Icon(Icons.bluetooth_rounded, size: 18, color: Colors.amber.shade800),
                  const SizedBox(width: 6),
                  Expanded(child: Text(l.beanBleSlowTitle, style: t.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600))),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    tooltip: l.beanBleSlowDismiss,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    onPressed: () => BeanSlowDismissed.dismiss(key),
                  ),
                ]),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Text(body, style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                ),
                const SizedBox(height: 6),
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  if (!recording && onWifi != null)
                    FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                      icon: const Icon(Icons.wifi_rounded, size: 16),
                      label: Text(l.beanBleSlowWifiCta),
                      onPressed: () {
                        BeanSlowDismissed.dismiss(key);
                        onWifi!();
                      },
                    ),
                  if (onReconnect != null)
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                      icon: const Icon(Icons.refresh_rounded, size: 16),
                      label: Text(cooldownS > 0 ? l.beanBleSlowReconnectCooldown(cooldownS) : l.beanBleSlowReconnectCta),
                      onPressed: reconnectDisabled ? null : onReconnect,
                    ),
                  TextButton(
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => BeanSlowDismissed.dismiss(key),
                    child: Text(l.beanBleSlowDismiss),
                  ),
                ]),
              ]),
            ),
          ),
        );
      },
    );
  }
}

/// Which phone-microphone recovery banner to show in [Home], if any.
enum MicBannerKind { interrupted, killed, killedPermission }

/// Determines whether the top phone-microphone interruption/post-kill recovery banner should show for [status].
/// Never shown in BLE recorder mode or during normal uninterrupted recording/idle states.
MicBannerKind? micBannerKind(Map status, {required bool ble}) {
  if (ble) return null;
  final running = status['running'] == true;
  if (!running) {
    final rec = status['micRecovery'];
    if (rec is Map) {
      return rec['code'] == 'killedPermission' ? MicBannerKind.killedPermission : MicBannerKind.killed;
    }
    return null;
  }
  final err = status['error'];
  if (err is Map && const {'interrupted', 'resumeFailed', 'routeFailed'}.contains(err['code'])) {
    return MicBannerKind.interrupted;
  }
  return null;
}

/// Calm in-app banner shown when iOS phone-microphone recording was interrupted (e.g. phone/VoIP call) or terminated
/// in the background and could not immediately auto-resume: offers a one-tap Resume CTA and a Stop button to clear the
/// persisted recording state intentionally.
class MicRecoveryBanner extends StatelessWidget {
  final Map status;
  final bool stopping;
  final EdgeInsetsGeometry margin;
  final VoidCallback onResume;
  final VoidCallback onStop;
  const MicRecoveryBanner({
    super.key,
    required this.status,
    required this.onResume,
    required this.onStop,
    this.stopping = false,
    this.margin = const EdgeInsets.fromLTRB(12, 8, 12, 4),
  });

  @override
  Widget build(BuildContext context) {
    final kind = micBannerKind(status, ble: false);
    if (kind == null) return const SizedBox.shrink();
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final retrying = status['micRetrying'] == true;
    final title = retrying
        ? l.micResumingTitle
        : kind == MicBannerKind.interrupted
            ? l.micInterruptedBannerTitle
            : l.micKilledBannerTitle;
    final body = retrying
        ? l.micResumingBody
        : switch (kind) {
            MicBannerKind.interrupted => nativeText(context, status['error']),
            MicBannerKind.killedPermission => l.micKilledPermissionBody,
            MicBannerKind.killed => l.micKilledBody,
          };
    return Padding(
      padding: margin,
      child: Material(
        color: cs.errorContainer.withValues(alpha: 0.45),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: cs.error.withValues(alpha: 0.35)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              Icon(retrying ? Icons.sync_rounded : Icons.mic_off_rounded, size: 18, color: cs.error),
              const SizedBox(width: 6),
              Expanded(child: Text(title, style: t.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600))),
            ]),
            const SizedBox(height: 4),
            Text(body, style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            const SizedBox(height: 6),
            Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                icon: const Icon(Icons.mic_rounded, size: 16),
                label: Text(l.micResumeNow),
                onPressed: stopping ? null : onResume,
              ),
              TextButton(
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: stopping ? null : onStop,
                child: Text(l.stop),
              ),
            ]),
          ]),
        ),
      ),
    );
  }
}

bool showMicWarning(Map status) =>
    status['running'] == true && status['source'] == 'mic' &&
    status['micRetrying'] != true && (status['micQuietMs'] as num? ?? 0) >= 5000;

class MicWarning extends StatelessWidget {
  const MicWarning({super.key});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? const Color(0xffffdfa0) : const Color(0xff714500);
    return Semantics(liveRegion: true, child: ColoredBox(
      color: dark ? const Color(0xff473518) : const Color(0xfffff2d6),
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: Row(children: [
          Icon(Icons.mic_off_outlined, color: ink, size: 21),
          const SizedBox(width: 12),
          Expanded(child: Text(AppLocalizations.of(context).noMicInput,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: ink))),
        ])),
    ));
  }
}

/// Extracts a valid foreground-discovered one-tap re-pair candidate from native [status].
/// Only returns non-null for an active, disconnected LR board (never connected, never stopped, never D3200 bean,
/// never mismatched with [boundName]).
({String name, String id})? bleRepairCandidate(Map status, {String? boundName}) {
  if (status['running'] != true || status['connected'] == true) return null;
  if (status['source'] != null && status['source'] != 'ble') return null;
  final raw = status['repairCandidate'];
  if (raw is! Map) return null;
  final name = (raw['name'] as String?)?.trim() ?? '';
  final id = (raw['id'] as String?)?.trim() ?? '';
  if (name.isEmpty || id.isEmpty || name.startsWith('D3200-')) return null;
  if (boundName != null && boundName.isNotEmpty && name != boundName) return null;
  return (name: name, id: id);
}

/// Banner shown on the recorder page and status panel when iOS foreground away-scan discovers the same bound LR
/// recorder advertising unbound (`LR_BOUND == 0`) under a new peripheral identifier, offering one-tap re-pairing.
class BleRepairBanner extends StatelessWidget {
  final Map status;
  final String? boundName;
  final bool busy;
  final EdgeInsetsGeometry margin;
  final void Function(String name, String id) onRepair;
  const BleRepairBanner({
    super.key,
    required this.status,
    required this.onRepair,
    this.boundName,
    this.busy = false,
    this.margin = const EdgeInsets.fromLTRB(12, 8, 12, 4),
  });

  @override
  Widget build(BuildContext context) {
    final cand = bleRepairCandidate(status, boundName: boundName);
    if (cand == null) return const SizedBox.shrink();
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    return Padding(
      padding: margin,
      child: Material(
        color: cs.primaryContainer.withValues(alpha: 0.45),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: cs.primary.withValues(alpha: 0.35)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              Icon(Icons.bluetooth_searching_rounded, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(child: Text(l.repairAvailableTitle(cand.name), style: t.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600))),
            ]),
            const SizedBox(height: 4),
            Text(l.repairAvailableBody, style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            const SizedBox(height: 8),
            FilledButton.icon(
              style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: busy
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.link_rounded, size: 16),
              label: Text(busy ? l.repairInProgress : l.repairAction),
              onPressed: busy ? null : () => onRepair(cand.name, cand.id),
            ),
          ]),
        ),
      ),
    );
  }
}
