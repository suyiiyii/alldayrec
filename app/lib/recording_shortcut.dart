import 'dart:async';

import 'package:flutter/widgets.dart';

/// The permission result can arrive just before the system dismisses its
/// prompt. Never queue an unattended start for a later background return.
Future<void> waitForMicForeground() async {
  if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.inactive) return;
  final ready = Completer<void>();
  final listener = AppLifecycleListener(
    onStateChange: (state) {
      if (state != AppLifecycleState.inactive && !ready.isCompleted) ready.complete();
    },
  );
  try {
    await ready.future.timeout(const Duration(seconds: 2), onTimeout: () {});
  } finally {
    listener.dispose();
  }
}

/// Mirror the manual controls. A BLE service can be running solely to sync
/// files, and a disconnected recorder's last hardware sample can be stale.
enum RecordingAction {
  startMic,
  stopMic,
  startBean,
  stopBean,
  resumeBean,
  resumeBoard,
  disconnected,
  unsupported,
  unchanged,
  unavailable,
}

RecordingAction recordingAction(String command, String source, Map status) {
  if (!const {'start', 'stop', 'toggle'}.contains(command) || status['dfuBusy'] == true) {
    return RecordingAction.unavailable;
  }
  final rawSource = status['source'];
  final hasMultiMic = status['mic'] is Map;
  bool start(bool active) => command == 'toggle' ? !active : command == 'start';

  // Concurrent phone mic + hardware ("both"): shortcuts cleanly control phone mic without failing or disturbing hardware.
  if (rawSource == 'both') {
    final micActive = hasMultiMic ? (status['mic'] as Map)['running'] == true : true;
    if (start(micActive)) return micActive ? RecordingAction.unchanged : RecordingAction.startMic;
    return micActive || status['micRecovery'] != null ? RecordingAction.stopMic : RecordingAction.unchanged;
  }

  // Multi-device status with explicit `mic` block: phone-mic shortcuts remain usable even while hardware runs.
  if (source == 'mic' && hasMultiMic) {
    final active = (status['mic'] as Map)['running'] == true;
    if (start(active)) return active ? RecordingAction.unchanged : RecordingAction.startMic;
    return active || status['micRecovery'] != null ? RecordingAction.stopMic : RecordingAction.unchanged;
  }

  if (rawSource != null && rawSource != source) {
    return RecordingAction.unavailable;
  }
  if (source == 'mic') {
    final active = status['running'] == true;
    if (start(active)) return active ? RecordingAction.unchanged : RecordingAction.startMic;
    return active || status['micRecovery'] != null ? RecordingAction.stopMic : RecordingAction.unchanged;
  }
  if (source != 'ble') return RecordingAction.unavailable;
  if (status['connected'] != true) return RecordingAction.disconnected;
  final hw = status['hw'] as Map?;
  final paused = (status['pausedUntil'] as int? ?? 0) > DateTime.now().millisecondsSinceEpoch;
  final name = hw?['name'] ?? status['tag'];
  if (name is! String) return RecordingAction.unavailable;
  if (!name.startsWith('D3200-')) {
    // LR boards only implement a timed pause. Never present that as a stop.
    if (!name.startsWith('LR-')) return RecordingAction.unsupported;
    if (!start(!paused)) return RecordingAction.unsupported;
    return paused ? RecordingAction.resumeBoard : RecordingAction.unchanged;
  }
  final active = hw?['recording'];
  if (active is! bool) return RecordingAction.unavailable;
  if (start(active && !paused)) {
    if (paused) return RecordingAction.resumeBean;
    return active ? RecordingAction.unchanged : RecordingAction.startBean;
  }
  return active || paused ? RecordingAction.stopBean : RecordingAction.unchanged;
}
