// First launch: where the recordings go, and that the people around should know (App Store 5.1.2(i), 2.5.14). Shown
// until agreed, once; the home page, which starts recording and asks for the microphone, is built only after.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'l10n/app_localizations.dart';
import 'recorder.dart';
import 'telemetry.dart';

/// Build-time privacy policy URL overrides (`--dart-define`).
/// Open-source builds leave these empty and fall back to the localized docs site URL.
/// Store distributions can inject a general URL (`LR_PRIVACY_POLICY_URL`) and/or locale-specific
/// overrides (`LR_PRIVACY_POLICY_URL_ZH`, `LR_PRIVACY_POLICY_URL_EN`).
const _rawPrivacyPolicyUrl = String.fromEnvironment('LR_PRIVACY_POLICY_URL');
const _rawPrivacyPolicyUrlZh = String.fromEnvironment('LR_PRIVACY_POLICY_URL_ZH');
const _rawPrivacyPolicyUrlEn = String.fromEnvironment('LR_PRIVACY_POLICY_URL_EN');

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

/// Resolve the privacy policy URL for [l], honoring optional build-time overrides before falling back
/// to the open-source docs URL in [AppLocalizations.privacyPolicyUrl].
String privacyPolicyUrlFor(
  AppLocalizations l, {
  String overrideUrl = _rawPrivacyPolicyUrl,
  String overrideUrlZh = _rawPrivacyPolicyUrlZh,
  String overrideUrlEn = _rawPrivacyPolicyUrlEn,
}) {
  final isZh = l.localeName.toLowerCase().startsWith('zh');
  final localized = _validHttpUrl(isZh ? overrideUrlZh : overrideUrlEn);
  if (localized != null) return localized;
  final general = _validHttpUrl(overrideUrl);
  if (general != null) return general;
  return l.privacyPolicyUrl;
}

/// The privacy policy in the app's language (App Store 5.1.1(i): findable in the app), in the system browser:
/// its links lead on to other sites, and the app's WebViews show only the server's pages.
void openPrivacyPolicy(BuildContext context) =>
    Recorder.open(privacyPolicyUrlFor(AppLocalizations.of(context))).ignore();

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
    Widget point(IconData icon, String text) => ListTile(
        contentPadding: EdgeInsets.zero, leading: Icon(icon, color: t.colorScheme.primary), title: Text(text));
    return Scaffold(
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.fromLTRB(24, 48, 24, 24), children: [
          Text(l.consentTitle, style: t.textTheme.headlineSmall),
          const SizedBox(height: 24),
          point(Icons.dns_outlined, l.consentServer),
          point(Icons.graphic_eq_rounded, l.consentEngines),
          point(Icons.mic_none_rounded, l.consentBackground),
          point(Icons.record_voice_over_outlined, l.consentPeople),
          if (showTelemetry) ...[
            const SizedBox(height: 12),
            Card.outlined(
              margin: EdgeInsets.zero,
              child: CheckboxListTile(
                key: const Key('consent_telemetry_checkbox'),
                controlAffinity: ListTileControlAffinity.leading,
                value: telemetryOptIn,
                onChanged: _submitting ? null : (v) => setState(() => telemetryOptIn = v ?? false),
                title: Text(l.telemetryConsentTitle),
                subtitle: Text(l.telemetryConsentBody),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Align(alignment: AlignmentDirectional.centerStart,
              child: TextButton(onPressed: () => openPrivacyPolicy(context), child: Text(l.privacyPolicy))),
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('consent_agree_button'),
            onPressed: _submitting ? null : _agree,
            child: Text(l.consentAgree),
          ),
        ]),
      ),
    );
  }
}
