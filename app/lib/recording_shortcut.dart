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
  if (!const {'start', 'stop', 'toggle'}.contains(command) ||
      status['dfuBusy'] == true ||
      (status['source'] != null && status['source'] != source)) {
    return RecordingAction.unavailable;
  }
  bool start(bool active) => command == 'toggle' ? !active : command == 'start';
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
