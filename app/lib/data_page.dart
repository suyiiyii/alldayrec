// 我的 › 数据与偏好: how long the server keeps the audio, clearing the voiceprints, and what the lock screen shows.
import 'package:flutter/material.dart';

import 'account_auth.dart';
import 'l10n/app_localizations.dart';
import 'page_widgets.dart';
import 'settings.dart';

class DataPage extends StatefulWidget {
  final Settings settings;
  final AccountAuthAdapter adapter;
  final AccountPrivacyApi privacyApi;
  final Future<void> Function(bool on) onLockScreenTalk;
  const DataPage({
    super.key,
    required this.settings,
    required this.adapter,
    required this.onLockScreenTalk,
    this.privacyApi = const AccountPrivacyApi(),
  });
  @override
  State<DataPage> createState() => _DataPageState();
}

class _DataPageState extends State<DataPage> {
  late bool glance = widget.settings.glance;
  bool _loading = true;
  AudioRetentionState? _retention;
  bool _retentionBusy = false;
  bool _voiceprintsSupported = false;
  bool _clearingVoiceprints = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final results = await Future.wait<Object?>([
      widget.privacyApi.fetchAudioRetention(widget.settings, adapter: widget.adapter),
      widget.privacyApi.supportsVoiceprintClear(widget.settings, adapter: widget.adapter),
    ]);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _retention = results[0] as AudioRetentionState?;
      _voiceprintsSupported = results[1] == true;
    });
  }

  Future<void> _selectRetention(int? days) async {
    if (_retentionBusy || _retention == null || _retention!.audioRetentionDays == days) return;
    final l = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _retentionBusy = true);
    try {
      final updated = await widget.privacyApi.updateAudioRetention(widget.settings, days, adapter: widget.adapter);
      if (!mounted) return;
      setState(() => _retention = updated);
      messenger.showSnackBar(SnackBar(content: Text(l.audioRetentionSaved), behavior: SnackBarBehavior.floating));
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.audioRetentionFailed), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _retentionBusy = false);
    }
  }

  Future<void> _confirmAndClearVoiceprints() async {
    if (_clearingVoiceprints) return;
    final l = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(l.clearVoiceprintsConfirmTitle),
        content: Text(l.clearVoiceprintsConfirmBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(l.cancel)),
          FilledButton(
            key: const Key('confirm_clear_voiceprints_button'),
            style: FilledButton.styleFrom(backgroundColor: Theme.of(c).colorScheme.error),
            onPressed: () => Navigator.pop(c, true),
            child: Text(l.clearVoiceprintsAction),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _clearingVoiceprints = true);
    try {
      await widget.privacyApi.clearVoiceprints(widget.settings, adapter: widget.adapter);
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsDone), behavior: SnackBarBehavior.floating));
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsFailed), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _clearingVoiceprints = false);
    }
  }

  String _retentionLabel(AppLocalizations l, int? days) => switch (days) {
        null => l.audioRetentionForever,
        0 => l.audioRetentionZero,
        final d => l.audioRetentionDays(d),
      };

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), l = AppLocalizations.of(context), cs = t.colorScheme;
    final retention = _retention;
    return ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
      groupCard(context, l.server, key: const Key('data_server_group'), [
        if (_loading)
          const Padding(
            padding: EdgeInsets.all(20),
            child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))),
          ),
        if (!_loading && retention == null && !_voiceprintsSupported)
          ListTile(
            key: const Key('data_unavailable'),
            leading: const Icon(Icons.cloud_off_outlined),
            title: Text(l.dataUnavailable, style: t.textTheme.bodyMedium),
            trailing: TextButton(
              onPressed: () {
                setState(() => _loading = true);
                _load();
              },
              child: Text(l.telemetryRetry),
            ),
          ),
        if (retention != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(l.audioRetentionTitle, style: t.textTheme.bodyLarge),
              const SizedBox(height: 4),
              Text(l.audioRetentionSub, style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final days in const <int?>[null, 90, 30, 0])
                  if (retention.allowed.contains(days))
                    ChoiceChip(
                      key: Key('retention_chip_${days ?? 'forever'}'),
                      label: Text(_retentionLabel(l, days)),
                      selected: retention.audioRetentionDays == days,
                      onSelected: _retentionBusy ? null : (_) => _selectRetention(days),
                    ),
              ]),
            ]),
          ),
        if (_voiceprintsSupported)
          ListTile(
            key: const Key('clear_voiceprints_tile'),
            title: Text(l.clearVoiceprintsTitle, style: TextStyle(color: cs.error)),
            subtitle: Text(l.clearVoiceprintsSub),
            trailing: _clearingVoiceprints
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
            onTap: _clearingVoiceprints ? null : _confirmAndClearVoiceprints,
          ),
      ]),
      groupCard(context, l.lockScreenSection, [
        SwitchListTile(
          key: const Key('lock_screen_talk_switch'),
          title: Text(l.lockScreenTalk),
          subtitle: Text(l.lockScreenTalkHelp),
          value: glance,
          onChanged: (v) {
            setState(() => glance = v);
            widget.onLockScreenTalk(v);
          },
        ),
      ]),
    ]);
  }
}
