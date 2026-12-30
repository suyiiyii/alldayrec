// 我的 › 设置, the only page of settings: what this phone records and shows, the pages' language, what the server keeps,
// diagnostics, updates and the app itself. The account is on account_page.dart. Each switch takes effect at once.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'account_auth.dart';
import 'consent.dart';
import 'debug_server.dart';
import 'l10n/app_localizations.dart';
import 'page_widgets.dart';
import 'recorder.dart';
import 'settings.dart';
import 'telemetry.dart';
import 'telemetry_preview_page.dart';

class SettingsPage extends StatefulWidget {
  final Settings settings;
  final AccountAuthAdapter adapter;
  final AccountPrivacyApi privacyApi;
  final String version;
  final Future<void> Function(bool on) onKeepRecordings;  // throws when it did not take
  final Future<void> Function(bool on) onLockScreenTalk;  // the same
  final ValueChanged<String> onLanguage;
  final VoidCallback onCheckUpdate;
  final void Function(String title, String path) onWeb;  // opens a page of the server
  final Widget? Function(ValueListenable<bool> clearing)? privacyExtra;  // a managed provider's own, under 隐私与数据
  const SettingsPage({
    super.key,
    required this.settings,
    required this.adapter,
    required this.version,
    required this.onKeepRecordings,
    required this.onLockScreenTalk,
    required this.onLanguage,
    required this.onCheckUpdate,
    required this.onWeb,
    this.privacyApi = const AccountPrivacyApi(),
    this.privacyExtra,
  });
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late bool archive = widget.settings.archive;
  bool _archiveBusy = false;
  bool telemetryEnabled = false;
  bool telemetryLoading = Telemetry.instance.config.isConfigured;
  bool telemetryBusy = false;
  late bool glance = widget.settings.glance;
  bool _glanceBusy = false;
  String? _language;
  bool _languageBusy = false;
  bool _loading = true;  // the two the server keeps
  AudioRetentionState? _retention;
  bool _retentionBusy = false;
  bool _voiceprintsSupported = false;
  final _clearing = ValueNotifier(false);  // the voiceprints; the provider's section follows it

  @override
  void initState() {
    super.initState();
    _load();
    _changeLanguage();
    if (Telemetry.instance.config.isConfigured) {
      Telemetry.instance.readStoredEnabled().then((v) {
        if (mounted) {
          setState(() {
            telemetryEnabled = v;
            telemetryLoading = false;
          });
        }
      }).catchError((_) {
        if (mounted) setState(() => telemetryLoading = false);
      });
    }
  }

  @override
  void dispose() {
    _clearing.dispose();
    super.dispose();
  }

  Future<void> _setArchive(bool on) async {
    final failed = AppLocalizations.of(context).settingNotSaved, messenger = ScaffoldMessenger.of(context);
    setState(() {
      archive = on;
      _archiveBusy = true;
    });
    try {
      await widget.onKeepRecordings(on);
    } catch (_) {
      if (!mounted) return;
      setState(() => archive = !on);
      messenger.showSnackBar(SnackBar(content: Text(failed), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _archiveBusy = false);
    }
  }

  Future<void> _toggleTelemetry(bool value) async {
    if (telemetryLoading || telemetryBusy) return;
    final prev = telemetryEnabled;
    setState(() {
      telemetryEnabled = value;
      telemetryBusy = true;
    });
    try {
      final effective = await Telemetry.instance.setEnabled(value);
      if (mounted && value && !effective) {
        setState(() => telemetryEnabled = prev);
      }
    } catch (_) {
      if (mounted) setState(() => telemetryEnabled = prev);
    } finally {
      if (mounted) setState(() => telemetryBusy = false);
    }
  }

  Future<void> _changeLanguage([String? save]) async {
    if (_languageBusy) return;
    setState(() => _languageBusy = true);
    final notify = widget.onLanguage;
    try {
      final value = await widget.privacyApi.language(widget.settings, adapter: widget.adapter, save: save);
      // A successful save still applies if the user already went back.
      if (save != null) notify(value);
      if (mounted) setState(() => _language = value);
    } catch (_) {
      if (mounted && save != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(AppLocalizations.of(context).settingNotSaved)));
      }
    } finally {
      if (mounted) setState(() => _languageBusy = false);
    }
  }

  /// Both, or on a retry the one that is missing: one that was there may have been changed meanwhile, and stays.
  Future<void> _load() async {
    final results = await Future.wait<Object?>([
      if (_retention == null) widget.privacyApi.fetchAudioRetention(widget.settings, adapter: widget.adapter) else Future.value(),
      if (_voiceprintsSupported) Future.value() else widget.privacyApi.supportsVoiceprintClear(widget.settings, adapter: widget.adapter),
    ]);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _retention ??= results[0] as AudioRetentionState?;
      _voiceprintsSupported |= results[1] == true;
    });
  }

  Future<void> _setGlance(bool on) async {
    final failed = AppLocalizations.of(context).settingNotSaved, messenger = ScaffoldMessenger.of(context);
    setState(() {
      glance = on;
      _glanceBusy = true;
    });
    try {
      await widget.onLockScreenTalk(on);
    } catch (_) {
      if (!mounted) return;
      setState(() => glance = !on);
      messenger.showSnackBar(SnackBar(content: Text(failed), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _glanceBusy = false);
    }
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
    if (_clearing.value) return;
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
    setState(() => _clearing.value = true);
    try {
      await widget.privacyApi.clearVoiceprints(widget.settings, adapter: widget.adapter);
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsDone), behavior: SnackBarBehavior.floating));
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsFailed), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _clearing.value = false);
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
    final terms = termsOfServiceUrl(), extra = widget.privacyExtra?.call(_clearing);
    final next = Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant);
    final outside = Icon(Icons.open_in_new_rounded, size: 20, color: cs.onSurfaceVariant);
    Widget web(String title, String path, [String? sub]) =>
        ListTile(title: Text(title), subtitle: sub == null ? null : Text(sub), trailing: next, onTap: () => widget.onWeb(title, path));
    return ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
      groupCard(context, l.recordingSection, [
        SwitchListTile(
          key: const Key('settings_keep_recordings_switch'),
          title: Text(l.keepRecordings),
          subtitle: Text(Platform.isIOS ? l.keepRecordingsIos : l.keepRecordingsAndroid(applicationId)),
          value: archive,
          onChanged: _archiveBusy ? null : _setArchive,
        ),
      ]),
      groupCard(context, l.summariesAndAi, [
      Padding(
          key: const Key('page_language_tile'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l.pageLanguage, style: t.textTheme.bodyLarge),
            const SizedBox(height: 4),
            Text(l.pageLanguageHelp, style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
            const SizedBox(height: 10),
            if (_language != null)
              Wrap(spacing: 8, children: [
                for (final (code, label) in [('zh', '中文'), ('en', 'English')])
                  ChoiceChip(
                    label: Text(label),
                    selected: _language == code,
                    onSelected: _languageBusy ? null : (_) => _changeLanguage(code),
                  ),
              ])
            else if (_languageBusy)
              const LinearProgressIndicator()
            else
              TextButton.icon(onPressed: _changeLanguage, icon: const Icon(Icons.refresh), label: Text(l.retryLanguage)),
          ]),
        ),
        SwitchListTile(
          key: const Key('lock_screen_talk_switch'),
          title: Text(l.lockScreenTalk),
          subtitle: Text(l.lockScreenTalkHelp),
          value: glance,
          onChanged: _glanceBusy ? null : _setGlance,
        ),
        web(l.terms, '/terms', l.termsSub),
        web(l.connectAi, '/connect#ai', l.connectAiSub),
      ]),
      groupCard(context, l.privacyAndData, [
        if (_loading)
          const Padding(
            padding: EdgeInsets.all(20),
            child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))),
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
            trailing: _clearing.value
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
            onTap: _clearing.value ? null : _confirmAndClearVoiceprints,
          ),
        if (!_loading && (retention == null || !_voiceprintsSupported))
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
      ]),
      if (extra != null) ...[const SizedBox(height: 12), extra],
      if (Telemetry.instance.config.isConfigured)
        groupCard(context, l.telemetrySection, [
          SwitchListTile(
            key: const Key('settings_telemetry_switch'),
            title: Text(l.telemetryToggleTitle),
            subtitle: Text(l.telemetryToggleSub),
            value: telemetryEnabled,
            onChanged: (telemetryLoading || telemetryBusy) ? null : _toggleTelemetry,
          ),
          ListTile(
            key: const Key('settings_telemetry_preview_tile'),
            title: Text(l.telemetryPreviewTitle),
            subtitle: Text(l.telemetryPreviewSub),
            trailing: next,
            onTap: () => Navigator.push<void>(
              context,
              MaterialPageRoute(builder: (_) => const TelemetryPreviewPage()),
            ),
          ),
        ]),
      groupCard(context, l.about, [
        ListTile(key: const Key('settings_check_update'), title: Text(l.checkUpdate), trailing: next, onTap: widget.onCheckUpdate),
        ListTile(title: Text(l.privacyPolicy), trailing: outside, onTap: () => openPrivacyPolicy(context)),
        if (terms != null)
          ListTile(title: Text(l.termsOfService), trailing: outside, onTap: () => Recorder.open(terms).ignore()),
        ListTile(
          title: Text(l.versionAndLicenses),
          subtitle: Text(widget.version),
          trailing: next,
          onTap: () => showAboutDialog(context: context, applicationName: 'AllDayRec', applicationVersion: widget.version),
          onLongPress: () => toggleDebug(context),  // the debug interface (debug_server.dart)
        ),
      ]),
      groupCard(context, l.advanced, [
        web(l.processingProgress, '/progress'),
        ListTile(
          title: Text(l.phoneRecording),
          subtitle: Text(l.phoneRecordingSub),
          trailing: next,
          onTap: () => Navigator.push<void>(context, MaterialPageRoute(builder: (_) => _PhoneRecordingPage(widget.settings))),
        ),
      ]),
    ]);
  }
}

/// 设置 › 高级 › 手机录音参数: read only.
class _PhoneRecordingPage extends StatelessWidget {
  final Settings settings;
  const _PhoneRecordingPage(this.settings);

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.phoneRecording)),
      body: ListView(children: [
        ListTile(title: Text(l.deviceName), subtitle: Text('${settings.device}\n${l.deviceNameHelp}')),
        FutureBuilder<Map<String, int>>(
          future: Slices.cached(),
          builder: (_, snap) {
            final s = snap.data ?? defaultSlices;
            return ListTile(
              title: Text(l.pieceLength),
              subtitle: Text(Platform.isIOS  // iOS has no reliable screen-off signal; background stands for it
                  ? l.piecesIos(s['foreground']!, s['background']!)
                  : l.piecesAndroid(s['foreground']!, s['background']!, s['screenOff']!)),
            );
          },
        ),
      ]),
    );
  }
}
