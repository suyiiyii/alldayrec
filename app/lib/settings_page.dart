// 我的 › 设置, the only page of settings: what this phone records and shows, the pages' language, what the server keeps,
// diagnostics, updates and the app itself. The account is on account_page.dart. Each switch takes effect at once.
import 'dart:io';

import 'package:flutter/material.dart';

import 'account_auth.dart';
import 'consent.dart';
import 'debug_server.dart';
import 'client_extensions.dart';
import 'l10n/app_localizations.dart';
import 'page_widgets.dart';
import 'recorder.dart';
import 'recording_copies.dart';
import 'settings.dart';

class SettingsPage extends StatefulWidget {
  final UiLayout layout;
  final bool webAvailable, useWeb;
  final ValueChanged<bool>? onInterface;
  final List<ServerEntry> entries;
  final void Function(String, String)? onEntry;
  final Settings settings;
  final AccountAuthAdapter adapter;
  final AccountPrivacyApi privacyApi;
  final String version;
  final Future<void> Function(bool on) onLockScreenTalk;  // the same
  final ValueChanged<String> onLanguage;
  final VoidCallback onCheckUpdate;
  final void Function(String title, String path) onWeb;  // opens a page of the server
  final Widget? privacyExtra;  // a managed provider's own, under 隐私与数据
  const SettingsPage({
    super.key,
    required this.settings,
    required this.adapter,
    required this.version,
    required this.onLockScreenTalk,
    required this.onLanguage,
    required this.onCheckUpdate,
    required this.onWeb,
    this.layout = const UiLayout(),
    this.webAvailable = false,
    this.useWeb = false,
    this.onInterface,
    this.entries = const [],
    this.onEntry,
    this.privacyApi = const AccountPrivacyApi(),
    this.privacyExtra,
  });
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late bool glance = widget.settings.glance;
  bool _glanceBusy = false;
  String? _language;
  bool _languageBusy = false;
  bool _loading = true;  // the two the server keeps
  AudioRetentionState? _retention;
  bool _retentionBusy = false;
  bool _voiceprintsSupported = false;

  @override
  void initState() {
    super.initState();
    _load();
    _changeLanguage();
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
    final busy = widget.adapter.consentBusy;
    if (busy.value) return;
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
    if (confirmed != true || !mounted || busy.value) return;
    busy.value = true;
    try {
      await widget.privacyApi.clearVoiceprints(widget.settings, adapter: widget.adapter);
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsDone), behavior: SnackBarBehavior.floating));
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsFailed), behavior: SnackBarBehavior.floating));
    } finally {
      busy.value = false;  // also when the page is gone: the next one waits for it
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
    final choices = retention == null ? const <int?>[] : widget.layout.orderedDays(retention.allowed);
    final terms = termsOfServiceUrl(), extra = widget.privacyExtra;
    final next = Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant);
    final outside = Icon(Icons.open_in_new_rounded, size: 20, color: cs.onSurfaceVariant);
    final items = widget.layout.settings;
    bool shown(String id) => items[id]?.hidden != true;
    bool native(String id) => shown(id) && items[id]?.path == null;
    String name(String id, String original) => items[id]?.label(context, original) ?? original;
    Widget replacement(String id, String original) {
      final title = name(id, original);
      return ListTile(title: Text(title), trailing: next,
          onTap: () => (widget.onEntry ?? widget.onWeb)(title, items[id]!.path!));
    }
    Widget web(String title, String path, [String? sub]) =>
        ListTile(title: Text(title), subtitle: sub == null ? null : Text(sub), trailing: next, onTap: () => widget.onWeb(title, path));
    return ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
      groupCard(context, l.groupGeneral, [
        ListTile(
          key: const Key('interface'),
          title: Text(l.interfaceTitle),
          subtitle: Text(widget.useWeb ? l.webInterface : l.appInterface),
          trailing: next,
          onTap: () async {
            final web = await showModalBottomSheet<bool>(
              context: context, showDragHandle: true, useSafeArea: true,
              builder: (sheet) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
                ListTile(title: Text(l.appInterface), leading: const Icon(Icons.phone_android),
                  trailing: widget.useWeb ? null : const Icon(Icons.check),
                  onTap: () => Navigator.pop(sheet, false)),
                ListTile(title: Text(l.webInterface), leading: const Icon(Icons.language),
                  trailing: widget.useWeb ? const Icon(Icons.check) : null,
                  enabled: widget.webAvailable,
                  subtitle: widget.webAvailable ? null : Text(l.webUnavailable),
                  onTap: widget.webAvailable ? () => Navigator.pop(sheet, true) : null),
              ])),
            );
            if (mounted && web != null) widget.onInterface?.call(web);
          },
        ),
        for (final e in widget.entries) e.tile(context, widget.onEntry ?? widget.onWeb),
      ]),
      if (shown('copies')) groupCard(context, l.recordingSection, [
        if (native('copies')) RecordingCopiesTile(title: name('copies', l.keepRecordings))
        else replacement('copies', l.keepRecordings),
      ]),
      if (['language', 'lock_screen_talk', 'terms', 'connect_ai'].any(shown)) groupCard(context, l.summariesAndAi, [
        if (shown('language') && !native('language')) replacement('language', l.pageLanguage),
        if (native('language')) Padding(
          key: const Key('page_language_tile'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name('language', l.pageLanguage), style: t.textTheme.bodyLarge),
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
        if (shown('lock_screen_talk') && !native('lock_screen_talk')) replacement('lock_screen_talk', l.lockScreenTalk),
        if (native('lock_screen_talk')) SwitchListTile(
          key: const Key('lock_screen_talk_switch'),
          title: Text(name('lock_screen_talk', l.lockScreenTalk)),
          subtitle: Text(l.lockScreenTalkHelp),
          value: glance,
          onChanged: _glanceBusy ? null : _setGlance,
        ),
        if (shown('terms') && !native('terms')) replacement('terms', l.terms),
        if (native('terms')) web(name('terms', l.terms), '/terms', l.termsSub),
        if (shown('connect_ai') && !native('connect_ai')) replacement('connect_ai', l.connectAi),
        if (native('connect_ai')) web(name('connect_ai', l.connectAi), '/connect#ai', l.connectAiSub),
      ]),
      if (shown('audio_retention') || shown('clear_voiceprints')) groupCard(context, l.privacyAndData, [
        if (_loading && (native('audio_retention') || shown('clear_voiceprints')))
          const Padding(
            padding: EdgeInsets.all(20),
            child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))),
          ),
        if (shown('audio_retention') && !native('audio_retention')) replacement('audio_retention', l.audioRetentionTitle),
        if (native('audio_retention') && retention != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name('audio_retention', l.audioRetentionTitle), style: t.textTheme.bodyLarge),
              const SizedBox(height: 4),
              Text(l.audioRetentionSub, style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                if (!choices.contains(retention.audioRetentionDays))
                  ChoiceChip(
                    key: Key('retention_chip_${retention.audioRetentionDays ?? 'forever'}'),
                    label: Text(_retentionLabel(l, retention.audioRetentionDays)),
                    selected: true,
                    onSelected: null,
                  ),
                for (final days in choices)
                    ChoiceChip(
                      key: Key('retention_chip_${days ?? 'forever'}'),
                      label: Text(_retentionLabel(l, days)),
                      selected: retention.audioRetentionDays == days,
                      onSelected: _retentionBusy ? null : (_) => _selectRetention(days),
                    ),
              ]),
            ]),
          ),
        if (_voiceprintsSupported && shown('clear_voiceprints') && !native('clear_voiceprints'))
          replacement('clear_voiceprints', l.clearVoiceprintsTitle),
        if (_voiceprintsSupported && native('clear_voiceprints'))
          ValueListenableBuilder(
            valueListenable: widget.adapter.consentBusy,
            builder: (_, busy, _) => ListTile(
              key: const Key('clear_voiceprints_tile'),
              title: Text(name('clear_voiceprints', l.clearVoiceprintsTitle), style: TextStyle(color: cs.error)),
              subtitle: Text(l.clearVoiceprintsSub),
              trailing: busy
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
              onTap: busy ? null : _confirmAndClearVoiceprints,
            ),
          ),
        if (!_loading && (native('audio_retention') && retention == null ||
            shown('clear_voiceprints') && !_voiceprintsSupported))
          ListTile(
            key: const Key('data_unavailable'),
            leading: const Icon(Icons.cloud_off_outlined),
            title: Text(l.dataUnavailable, style: t.textTheme.bodyMedium),
            trailing: TextButton(
              onPressed: () {
                setState(() => _loading = true);
                _load();
              },
              child: Text(l.retry),
            ),
          ),
      ]),
      if (extra != null) ...[const SizedBox(height: 12), extra],
      groupCard(context, l.about, [
        if (shown('check_update') && !native('check_update')) replacement('check_update', l.checkUpdate),
        if (native('check_update')) ListTile(key: const Key('settings_check_update'), title: Text(name('check_update', l.checkUpdate)), trailing: next, onTap: widget.onCheckUpdate),
        ListTile(title: Text(l.privacyPolicy), trailing: outside, onTap: () => openPrivacyPolicy(context)),
        if (terms != null && shown('terms_of_service') && !native('terms_of_service'))
          replacement('terms_of_service', l.termsOfService),
        if (terms != null && native('terms_of_service'))
          ListTile(title: Text(name('terms_of_service', l.termsOfService)), trailing: outside, onTap: () => Recorder.open(terms).ignore()),
        ListTile(
          title: Text(l.versionAndLicenses),
          subtitle: Text(widget.version),
          trailing: next,
          onTap: () => showAboutDialog(context: context, applicationName: 'AllDayRec', applicationVersion: widget.version),
          onLongPress: () => toggleDebug(context),  // the debug interface (debug_server.dart)
        ),
      ]),
      groupCard(context, l.advanced, [
        if (shown('progress') && !native('progress')) replacement('progress', l.processingProgress),
        if (native('progress')) web(name('progress', l.processingProgress), '/progress'),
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
