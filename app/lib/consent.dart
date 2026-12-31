// First launch: where the recordings go, and that the people around should know (App Store 5.1.2(i), 2.5.14). Shown
// until agreed, once; the home page, which starts recording and asks for the microphone, is built only after.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'account_auth.dart';
import 'l10n/app_localizations.dart';
import 'recorder.dart';
import 'telemetry.dart';

/// Optional single policy for a distribution. Other builds use the localized project docs.
const _rawPrivacyPolicyUrl = String.fromEnvironment('LR_PRIVACY_POLICY_URL');

final RegExp _privacyUrlWhitespaceRe = RegExp(r'\s');

String? _validHttpUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || _privacyUrlWhitespaceRe.hasMatch(trimmed)) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http') || uri.host.isEmpty) {
    return null;
  }
  return trimmed;
}

String privacyPolicyUrlFor(AppLocalizations l, {String overrideUrl = _rawPrivacyPolicyUrl}) =>
    _validHttpUrl(overrideUrl) ?? l.privacyPolicyUrl;

/// Open the distribution or project policy in the system browser.
void openPrivacyPolicy(BuildContext context) {
  final l = AppLocalizations.of(context);
  final policy = AccountAuthRegistry.instance.privacyPolicyUrl;
  Recorder.open(_validHttpUrl(policy ?? '') ?? privacyPolicyUrlFor(l)).ignore();
}

/// The distribution's terms of service; null when it has none.
String? termsOfServiceUrl() => _validHttpUrl(AccountAuthRegistry.instance.termsOfServiceUrl ?? '');

/// The microphone: when not granted yet, the system's prompt comes right after a page that says it records on and on,
/// in the background too (Google Play's prominent disclosure, which must immediately precede the request). True once
/// granted; false when the person declines here or at the system's prompt. Android only: iOS asks as before, its own
/// prompt carrying the purpose string (Apple's HIG allows no pre-alert page with a way to decline).
Future<bool> micPermission(BuildContext context) async {
  final rec = AudioRecorder();
  try {
    if (defaultTargetPlatform != TargetPlatform.android) return await rec.hasPermission();
    if (await rec.hasPermission(request: false)) return true;
    if (!context.mounted) return false;
    final go = await showDialog<bool>(context: context, barrierDismissible: false, builder: (_) => const MicDisclosure());
    return go == true && await rec.hasPermission();
  } finally {
    rec.dispose();
  }
}

/// What the microphone is for, before the system asks for it (micPermission): pops true to go on to that prompt.
class MicDisclosure extends StatelessWidget {
  const MicDisclosure({super.key});
  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return AlertDialog(
      icon: const Icon(Icons.mic_rounded),
      title: Text(l.micDisclosureTitle),
      content: Text(l.micDisclosureBody),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.notNow)),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.micDisclosureGo)),
      ],
    );
  }
}

class Consent extends StatefulWidget {
  const Consent({super.key, required this.child});
  final Widget child;
  @override
  State<Consent> createState() => _ConsentState();
}

class _ConsentState extends State<Consent> {
  bool? agreed;  // null: not read yet
  bool telemetryOptIn = true;  // default checked on onboarding; strictly zero init until user confirms
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) async {
      final hasConsented = p.getBool('consented') ?? false;
      if (hasConsented) {
        // Subsequent launch: apply previously confirmed choice (existing upgrades default to false).
        // Fail-open: telemetry errors must never wedge startup on a blank screen.
        try {
          await Telemetry.instance.applyStoredConsent(prefs: p);
        } catch (_) {}
      }
      if (mounted) setState(() => agreed = hasConsented);
    }).catchError((_) {
      if (mounted) setState(() => agreed = false);
    });
  }

  Future<void> _agree() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool('consented', true);
      if (Telemetry.instance.config.isConfigured) {
        // Fail-open: telemetry errors must never block entering the app.
        try {
          await Telemetry.instance.setEnabled(telemetryOptIn, prefs: p);
        } catch (_) {}
      }
      if (mounted) setState(() => agreed = true);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (agreed == true) return widget.child;
    if (agreed == null) return const Scaffold();
    final l = AppLocalizations.of(context), t = Theme.of(context);
    final showTelemetry = Telemetry.instance.config.isConfigured;
    final cs = t.colorScheme;
    Widget point(IconData icon, String text) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, size: 22, color: cs.primary),
        const SizedBox(width: 16),
        Expanded(child: Text(text, style: t.textTheme.bodyLarge?.copyWith(height: 1.4))),
      ]),
    );
    return Scaffold(body: SafeArea(child: Center(child: SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 420),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Icon(Icons.graphic_eq_rounded, color: cs.primary, size: 56),
          const SizedBox(height: 16),
          Text(l.consentTitle, textAlign: TextAlign.center,
            style: t.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -0.5)),
          const SizedBox(height: 28),
          point(Icons.code_rounded, l.consentOpenSource),
          if (!showTelemetry) point(Icons.shield_outlined, l.consentNoCollection),  // a build with a telemetry address asks below
          point(Icons.dns_outlined, l.consentServer),
          point(Icons.mic_none_rounded, l.consentBackground),
          point(Icons.people_outline, l.consentPeople),
          point(Icons.notes_rounded, l.consentEngines),
          if (showTelemetry) ...[
            const Divider(height: 36),
            CheckboxListTile(
              key: const Key('consent_telemetry_checkbox'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: telemetryOptIn,
              onChanged: _submitting ? null : (v) => setState(() => telemetryOptIn = v ?? false),
              title: Text(l.telemetryConsentTitle, style: t.textTheme.titleSmall),
              subtitle: Text(l.telemetryConsentBody, style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            ),
          ],
          const SizedBox(height: 20),
          FilledButton(
            key: const Key('consent_agree_button'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
            onPressed: _submitting ? null : _agree,
            child: Text(l.consentAgree),
          ),
          TextButton(onPressed: () => openPrivacyPolicy(context), child: Text(l.privacyPolicy)),
        ])),
    ))));
  }
}
