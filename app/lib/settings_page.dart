// 我的 › 设置: what this phone records, diagnostics, updates and the app itself. The account is on account_page.dart,
// what the server keeps on data_page.dart. Each switch takes effect at once.
import 'dart:io';

import 'package:flutter/material.dart';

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
  final String version;
  final Future<void> Function(bool on) onKeepRecordings;  // throws when it did not take
  final VoidCallback onCheckUpdate;
  final VoidCallback onProgress;
  const SettingsPage({
    super.key,
    required this.settings,
    required this.version,
    required this.onKeepRecordings,
    required this.onCheckUpdate,
    required this.onProgress,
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

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context), cs = Theme.of(context).colorScheme;
    final terms = termsOfServiceUrl();
    final next = Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant);
    final outside = Icon(Icons.open_in_new_rounded, size: 20, color: cs.onSurfaceVariant);
    return ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), children: [
      groupCard(context, l.recordingSection, [
        ListTile(title: Text(l.deviceName), subtitle: Text('${widget.settings.device}\n${l.deviceNameHelp}')),
        SwitchListTile(
          key: const Key('settings_keep_recordings_switch'),
          title: Text(l.keepRecordings),
          subtitle: Text(Platform.isIOS ? l.keepRecordingsIos : l.keepRecordingsAndroid(applicationId)),
          value: archive,
          onChanged: _archiveBusy ? null : _setArchive,
        ),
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
      groupCard(context, l.advanced, [
        ListTile(title: Text(l.processingProgress), trailing: next, onTap: widget.onProgress),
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
    ]);
  }
}
