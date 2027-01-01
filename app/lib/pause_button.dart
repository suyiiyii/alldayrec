import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/app_localizations.dart';
import 'recorder.dart';

/// Pause the connected recorder for 15 min or 1 h, or go on: a menu (status sheet) or two buttons (recorder page).
class PauseButton extends StatelessWidget {
  final bool paused, labels;
  final String? device;
  final void Function(PlatformException? error) onDone;  // the caller words it (platformText)
  const PauseButton({super.key, required this.paused, required this.onDone, this.labels = false, this.device});

  Future<void> _pause(int s) async {
    try {
      await Recorder.pause(s, device: device);
      onDone(null);
    } on PlatformException catch (e) {
      onDone(e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    if (paused) return TextButton.icon(onPressed: () => _pause(0), icon: const Icon(Icons.play_arrow_rounded), label: Text(l.resume));
    if (labels) {
      return Row(mainAxisSize: MainAxisSize.min, children: [
        OutlinedButton(onPressed: () => _pause(900), child: Text(l.pause15Min)),
        const SizedBox(width: 8),
        OutlinedButton(onPressed: () => _pause(3600), child: Text(l.oneHour)),
      ]);
    }
    return PopupMenuButton<int>(
      icon: const Icon(Icons.pause_rounded),
      tooltip: l.pauseRecording,
      onSelected: _pause,
      itemBuilder: (_) => [
        PopupMenuItem(value: 900, child: Text(l.pause15Min)),
        PopupMenuItem(value: 3600, child: Text(l.pause1Hour)),
      ],
    );
  }
}

/// Both the status sheet and recorder page use the bean's last reported state.
class BeanControls extends StatefulWidget {
  final bool connected, recording, noStorage;
  final int pausedMin;
  final String? device;
  final void Function(PlatformException? error) onDone;

  const BeanControls({super.key, required this.connected, required this.recording, required this.noStorage,
      required this.pausedMin, required this.onDone, this.device});

  @override
  State<BeanControls> createState() => _BeanControlsState();
}

class _BeanControlsState extends State<BeanControls> {
  bool busy = false;

  Future<void> _send(String action, [int seconds = 0]) async {
    if (busy) return;
    setState(() => busy = true);
    PlatformException? error;
    try {
      await Recorder.beanControl(action, seconds, device: widget.device);
    } on PlatformException catch (e) {
      error = e;
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (mounted) widget.onDone(error);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final enabled = widget.connected && !busy, paused = widget.pausedMin > 0;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (!widget.connected)
        Text(l.beanNeedsLink)
      else if (paused)
        Text(l.pausedResumesIn(widget.pausedMin))
      else if (widget.recording)
        Text(l.recordingNow)
      else if (widget.noStorage)  // the button stays: the bean may be back before its next 01/01
        Text(l.beanNoStorage, style: TextStyle(color: Theme.of(context).colorScheme.error)),
      Wrap(spacing: 8, runSpacing: 4, children: [
        if (widget.recording || paused) ...[
          OutlinedButton.icon(
            onPressed: enabled ? () => _send('stop') : null,
            icon: const Icon(Icons.stop_rounded),
            label: Text(l.beanStop),
          ),
          if (paused)
            FilledButton.tonal(onPressed: enabled ? () => _send('resume') : null, child: Text(l.resume))
          else ...[
            OutlinedButton(onPressed: enabled ? () => _send('pause', 900) : null, child: Text(l.pause15Min)),
            OutlinedButton(onPressed: enabled ? () => _send('pause', 3600) : null, child: Text(l.pause1Hour)),
          ],
        ] else
          FilledButton.icon(
            onPressed: enabled ? () => _send('start') : null,
            icon: const Icon(Icons.fiber_manual_record_rounded),
            label: Text(l.startRecording),
          ),
      ]),
      if (widget.connected && widget.recording && !paused)
        Text(l.beanPauseHint, style: Theme.of(context).textTheme.bodySmall),
    ]);
  }
}
