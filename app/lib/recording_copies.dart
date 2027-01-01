import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/app_localizations.dart';

const _channel = MethodChannel('live_record/recorder');
const folderCopies = -2;

bool lowStorage(int? bytes) =>
    bytes != null && bytes >= 0 && bytes < 1000000000;

Future<Map?> recordingCopies() async {
  try {
    return await _channel.invokeMapMethod('recordingCopies');
  } on MissingPluginException {
    return null;
  }
}

String copyLabel(AppLocalizations l, int days) => switch (days) {
  0 => l.copiesOff,
  3 => l.copiesThree,
  30 => l.copiesThirty,
  folderCopies => l.copiesExternal,
  _ => l.copiesForever,
};

Future<int?> chooseCopies(
  BuildContext context,
  int current, {
  bool upgrade = false,
}) async {
  final l = AppLocalizations.of(context);
  final days = await showDialog<int>(
    context: context,
    builder: (dialog) => SimpleDialog(
      title: Text(l.keepRecordings),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
          child: Text(upgrade ? l.copiesUpgrade : l.copiesAfterAck),
        ),
        for (final d in [0, 3, 30, -1, folderCopies])
          ListTile(
            key: Key('copies_$d'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            leading: Icon(
              d == folderCopies
                  ? Icons.folder_open
                  : current == d
                  ? Icons.radio_button_checked
                  : Icons.radio_button_off,
            ),
            selected: d == current,
            title: Text(d == folderCopies ? l.copiesPick : copyLabel(l, d)),
            subtitle: d == folderCopies
                ? Text(Platform.isIOS ? l.copiesFiles : l.copiesProvider)
                : null,
            onTap: () => Navigator.pop(dialog, d),
          ),
      ],
    ),
  );
  if (days == null || !context.mounted) return null;
  try {
    final saved = await _channel.invokeMethod<bool>('setRecordingCopies', {
      'days': days,
    });
    if (saved == true) return days;
    if (saved == false) return null; // picker cancelled
  } on PlatformException {
    // Keep the previous selection visible.
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(l.settingNotSaved)));
  }
  return null;
}

class RecordingCopiesTile extends StatefulWidget {
  final String? title;
  const RecordingCopiesTile({super.key, this.title});
  @override
  State<RecordingCopiesTile> createState() => _RecordingCopiesTileState();
}

class _RecordingCopiesTileState extends State<RecordingCopiesTile> {
  int days = 3;
  bool failed = false, busy = false;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read() async {
    try {
      final state = await recordingCopies();
      if (mounted && state != null) {
        setState(() {
          days = state['days'] as int;
          failed = state['failed'] == true;
        });
      }
    } on PlatformException {
      if (mounted) setState(() => failed = true);
    }
  }

  Future<void> _change({bool retry = false}) async {
    setState(() => busy = true);
    final l = AppLocalizations.of(context);
    try {
      if (retry) {
        if (days == 0) {
          final confirmed = await showDialog<bool>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: Text(l.copiesRemoveTitle),
              content: Text(l.copiesConfirmRemoval),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog),
                  child: Text(l.cancel),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(dialog, true),
                  child: Text(l.copiesRemove),
                ),
              ],
            ),
          );
          if (!mounted || confirmed != true) return;
        }
        if (await _channel.invokeMethod<bool>('retryCopies', {'days': days}) !=
            true) {
          throw PlatformException(code: 'folder');
        }
        await _read();
      } else {
        final choice = await chooseCopies(context, days);
        if (mounted && choice != null) setState(() => days = choice);
      }
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_recovery(l))));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String _recovery(AppLocalizations l) => switch (days) {
    folderCopies => l.copiesRetryFolder,
    0 => l.copiesRetryOff,
    _ => l.copiesRetryLocal,
  };

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Column(
      children: [
        ListTile(
          key: const Key('settings_keep_recordings'),
          title: Text(widget.title ?? l.keepRecordings),
          subtitle: Text(copyLabel(l, days)),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: busy ? null : _change,
        ),
        if (failed)
          ListTile(
            title: Text(l.copiesTemporary),
            subtitle: Text(_recovery(l)),
            trailing: TextButton(
              onPressed: busy ? null : () => _change(retry: true),
              child: Text(l.retry),
            ),
          ),
      ],
    );
  }
}
