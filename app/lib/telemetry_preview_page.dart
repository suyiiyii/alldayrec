// Live preview of the exact anonymous diagnostic heartbeat and whitelisted crash payload.
// Reads local state only; sends zero network traffic.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/app_localizations.dart';
import 'telemetry.dart';

class TelemetryPreviewPage extends StatefulWidget {
  const TelemetryPreviewPage({super.key});

  @override
  State<TelemetryPreviewPage> createState() => _TelemetryPreviewPageState();
}

class _TelemetryPreviewPageState extends State<TelemetryPreviewPage> {
  late Future<TelemetryPreviewSnapshot> _future;

  @override
  void initState() {
    super.initState();
    _future = Telemetry.instance.buildPreviewSnapshot();
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(AppLocalizations.of(context).telemetryCopied)),
    );
  }

  Widget _payloadCard(BuildContext context, String heading, String jsonText, Key copyKey) {
    final t = Theme.of(context), l = AppLocalizations.of(context);
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(heading, style: t.textTheme.titleSmall)),
                TextButton.icon(
                  key: copyKey,
                  onPressed: () => _copy(jsonText),
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: Text(l.telemetryCopy),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: t.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                jsonText,
                style: t.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context), t = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l.telemetryPreviewTitle)),
      body: FutureBuilder<TelemetryPreviewSnapshot>(
        future: _future,
        builder: (context, snap) {
          if (snap.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(l.telemetryPreviewLoadFailed, textAlign: TextAlign.center),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () => setState(() => _future = Telemetry.instance.buildPreviewSnapshot()),
                      child: Text(l.telemetryRetry),
                    ),
                  ],
                ),
              ),
            );
          }
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final s = snap.data!;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            children: [
              Card.outlined(
                margin: EdgeInsets.zero,
                child: Column(
                  children: [
                    ListTile(
                      title: Text(l.telemetryPreviewStatus),
                      trailing: Text(
                        s.enabled ? l.telemetryStatusOn : l.telemetryStatusOff,
                        style: t.textTheme.labelLarge?.copyWith(
                          color: s.enabled ? t.colorScheme.primary : t.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const Divider(height: 1),
                    ListTile(
                      title: Text(l.telemetryChannelLabel),
                      trailing: Text(s.channel, style: t.textTheme.bodyMedium?.copyWith(fontFamily: 'monospace')),
                    ),
                    if (s.endpointHost.isNotEmpty) ...[
                      const Divider(height: 1),
                      ListTile(
                        title: Text(l.telemetryEndpointLabel),
                        trailing: Text(s.endpointHost, style: t.textTheme.bodyMedium?.copyWith(fontFamily: 'monospace')),
                      ),
                    ],
                    const Divider(height: 1),
                    ListTile(
                      title: Text(l.telemetryLastSentLabel),
                      trailing: Text(s.lastHeartbeatDate ?? l.telemetryNotSentYet),
                    ),
                  ],
                ),
              ),
              if (s.channel == 'testflight') ...[
                const SizedBox(height: 12),
                Text(l.telemetryTestFlightNote, style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
              ],
              const SizedBox(height: 16),
              _payloadCard(context, l.telemetryHeartbeatHeading, s.heartbeatJson, const Key('copy_heartbeat_preview')),
              const SizedBox(height: 16),
              _payloadCard(context, l.telemetryCrashHeading, s.crashSampleJson, const Key('copy_crash_preview')),
            ],
          );
        },
      ),
    );
  }
}
