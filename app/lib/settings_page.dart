import 'dart:io';

import 'package:flutter/material.dart';

import 'account_auth.dart';
import 'l10n/app_localizations.dart';
import 'qr_scan_page.dart';
import 'recorder.dart';
import 'settings.dart';
import 'telemetry.dart';
import 'telemetry_preview_page.dart';

class SettingsPage extends StatefulWidget {
  final Settings settings;
  final Future<void> Function() onSaved;
  final AccountAuthAdapter? authAdapter;
  final AccountUiHost? uiHost;
  final AccountPrivacyApi? privacyApi;
  /// Non-null only when a managed auth plugin is available while currently in self-hosted mode.
  final VoidCallback? onSwitchToManaged;
  const SettingsPage({
    super.key,
    required this.settings,
    required this.onSaved,
    this.authAdapter,
    this.uiHost,
    this.privacyApi,
    this.onSwitchToManaged,
  });
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final server = TextEditingController(text: widget.settings.server),
      token = TextEditingController(text: widget.settings.token);
  late bool archive = widget.settings.archive, glance = widget.settings.glance;
  bool showToken = false;
  bool telemetryEnabled = false;
  bool telemetryLoading = Telemetry.instance.config.isConfigured;
  bool telemetryBusy = false;

  AudioRetentionState? _retention;
  bool _retentionBusy = false;
  bool _voiceprintsSupported = false;
  bool _clearingVoiceprints = false;

  AccountAuthAdapter get _adapter => widget.authAdapter ?? AccountAuthRegistry.instance;
  AccountPrivacyApi get _privacyApi => widget.privacyApi ?? const AccountPrivacyApi();

  @override
  void initState() {
    super.initState();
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
    _loadServerPrivacyCapabilities();
  }

  Future<void> _loadServerPrivacyCapabilities() async {
    final s = widget.settings;
    if (s.server.trim().isEmpty || s.token.trim().isEmpty) return;
    final results = await Future.wait<Object?>([
      _privacyApi.fetchAudioRetention(s, adapter: _adapter),
      _privacyApi.supportsVoiceprintClear(s, adapter: _adapter),
    ]);
    if (!mounted) return;
    setState(() {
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
      final updated = await _privacyApi.updateAudioRetention(widget.settings, days, adapter: _adapter);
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
      await _privacyApi.clearVoiceprints(widget.settings, adapter: _adapter);
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsDone), behavior: SnackBarBehavior.floating));
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text(l.clearVoiceprintsFailed), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _clearingVoiceprints = false);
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

  Future<void> _save() async {
    FocusScope.of(context).unfocus();
    final s = widget.settings;
    if (_adapter.mode == AuthMode.selfHosted) {
      final address = server.text.trim().replaceFirst(RegExp(r'/+$'), '');
      if (token.text.trim().isNotEmpty && !validServer(address)) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(AppLocalizations.of(context).invalidServer)));
        return;
      }
      s.server = address;
      s.token = token.text.trim();
    }
    s.archive = archive;
    s.glance = glance;
    await widget.onSaved();
  }

  /// The web page's "连接手机" QR fills these two fields instead of typing them by hand, then saves the same way
  /// the 保存 button does.
  Future<void> _scan() async {
    final r = await Navigator.push<Map<String, String>>(
        context, MaterialPageRoute(builder: (_) => const QrScanPage()));
    if (r == null) return;
    server.text = r['server']!;
    token.text = r['token']!;
    await _save();
  }

  String _retentionLabel(AppLocalizations l, int? days) => switch (days) {
        null => l.audioRetentionForever,
        0 => l.audioRetentionZero,
        final d => l.audioRetentionDays(d),
      };

  @override
  void dispose() {
    server.dispose();
    token.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), l = AppLocalizations.of(context), cs = t.colorScheme;
    final host = widget.uiHost;
    final managedAccountSection =
        _adapter.mode == AuthMode.managed && host != null ? _adapter.buildAccountSettingsSection(context, host) : null;
    final privacyExtension = host != null ? _adapter.buildPrivacyExtension(context, host) : null;
    final showPrivacySection = _retention != null || _voiceprintsSupported || privacyExtension != null;

    Widget section(String s) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 24, 4, 8),
        child: Text(s, style: t.textTheme.labelLarge?.copyWith(color: t.colorScheme.primary)));

    final retentionChoices = _retention == null
        ? const <int?>[]
        : [
            for (final d in const <int?>[null, 90, 30, 0])
              if (_retention!.allowed.contains(d)) d,
          ];

    return ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
      if (managedAccountSection != null) ...[
        managedAccountSection,
        const SizedBox(height: 12),
      ] else ...[
        section(l.server),
        TextField(controller: server, keyboardType: TextInputType.url,
            decoration: InputDecoration(labelText: l.serverAddress, hintText: l.serverHint, border: const OutlineInputBorder())),
        const SizedBox(height: 12),
        TextField(
          controller: token,
          obscureText: !showToken,
          decoration: InputDecoration(
            labelText: 'Token',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
                icon: Icon(showToken ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                onPressed: () => setState(() => showToken = !showToken)),
          ),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
            onPressed: _scan, icon: const Icon(Icons.qr_code_scanner_rounded), label: Text(l.scanToSignIn)),
        if (widget.onSwitchToManaged != null) ...[
          const SizedBox(height: 8),
          TextButton.icon(
            key: const Key('settings_switch_to_managed_button'),
            onPressed: widget.onSwitchToManaged,
            icon: const Icon(Icons.swap_horiz_rounded),
            label: Text(l.switchToManagedAccount),
          ),
        ],
        const SizedBox(height: 12),
      ],
      InputDecorator(
          decoration: InputDecoration(labelText: l.deviceName, helperText: l.deviceNameHelp, helperMaxLines: 3,
              border: const OutlineInputBorder()),
          child: Text(widget.settings.device)),
      section(l.recordingSection),
      Card.outlined(
        margin: EdgeInsets.zero,
        child: Column(children: [
          SwitchListTile(
            title: Text(l.keepRecordings),
            subtitle: Text(Platform.isIOS ? l.keepRecordingsIos : l.keepRecordingsAndroid(applicationId)),
            value: archive,
            onChanged: (v) => setState(() => archive = v),
          ),
          const Divider(height: 1),
          SwitchListTile(
            title: Text(l.lockScreenTalk),
            subtitle: Text(l.lockScreenTalkHelp),
            value: glance,
            onChanged: (v) => setState(() => glance = v),
          ),
          const Divider(height: 1),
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
      ),
      if (showPrivacySection) ...[
        section(l.privacyDataSection),
        if (_retention != null || _voiceprintsSupported)
          Card.outlined(
            key: const Key('settings_privacy_data_card'),
            margin: EdgeInsets.zero,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (_retention != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(l.audioRetentionTitle, style: t.textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(l.audioRetentionSub, style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final days in retentionChoices)
                          ChoiceChip(
                            key: Key('retention_chip_${days ?? 'forever'}'),
                            label: Text(_retentionLabel(l, days)),
                            selected: _retention!.audioRetentionDays == days,
                            onSelected: _retentionBusy ? null : (_) => _selectRetention(days),
                          ),
                      ],
                    ),
                  ]),
                ),
              if (_retention != null && _voiceprintsSupported) const Divider(height: 1),
              if (_voiceprintsSupported)
                ListTile(
                  key: const Key('settings_clear_voiceprints_tile'),
                  leading: Icon(Icons.record_voice_over_outlined, color: cs.error),
                  title: Text(l.clearVoiceprintsTitle),
                  subtitle: Text(l.clearVoiceprintsSub),
                  trailing: _clearingVoiceprints
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                  onTap: _clearingVoiceprints ? null : _confirmAndClearVoiceprints,
                ),
            ]),
          ),
        if (privacyExtension != null) ...[
          if (_retention != null || _voiceprintsSupported) const SizedBox(height: 12),
          privacyExtension,
        ],
      ],
      if (Telemetry.instance.config.isConfigured) ...[
        section(l.telemetrySection),
        Card.outlined(
          margin: EdgeInsets.zero,
          child: Column(children: [
            SwitchListTile(
              key: const Key('settings_telemetry_switch'),
              title: Text(l.telemetryToggleTitle),
              subtitle: Text(l.telemetryToggleSub),
              value: telemetryEnabled,
              onChanged: (telemetryLoading || telemetryBusy) ? null : _toggleTelemetry,
            ),
            const Divider(height: 1),
            ListTile(
              key: const Key('settings_telemetry_preview_tile'),
              leading: const Icon(Icons.data_object_rounded),
              title: Text(l.telemetryPreviewTitle),
              subtitle: Text(l.telemetryPreviewSub),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => Navigator.push<void>(
                context,
                MaterialPageRoute(builder: (_) => const TelemetryPreviewPage()),
              ),
            ),
          ]),
        ),
      ],
      const SizedBox(height: 24),
      FilledButton(onPressed: _save, style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)), child: Text(l.save)),
    ]);
  }
}
