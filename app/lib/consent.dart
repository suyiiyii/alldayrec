// First launch: where the recordings go, and that the people around should know (App Store 5.1.2(i), 2.5.14). Shown
// until agreed, once; the home page, which starts recording and asks for the microphone, is built only after.
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'l10n/app_localizations.dart';

/// The docs site's privacy policy in the app's language (App Store 5.1.1(i): findable in the app), over the page.
void openPrivacyPolicy(BuildContext context) {
  final l = AppLocalizations.of(context);
  Navigator.push(context, MaterialPageRoute(builder: (_) => Scaffold(appBar: AppBar(title: Text(l.privacyPolicy)),
      body: WebViewWidget(controller: WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..loadRequest(Uri.parse(l.privacyPolicyUrl))))));
}

class Consent extends StatefulWidget {
  const Consent({super.key, required this.child});
  final Widget child;
  @override
  State<Consent> createState() => _ConsentState();
}

class _ConsentState extends State<Consent> {
  bool? agreed;  // null: not read yet

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) => mounted ? setState(() => agreed = p.getBool('consented') ?? false) : null);
  }

  Future<void> _agree() async {
    await (await SharedPreferences.getInstance()).setBool('consented', true);
    if (mounted) setState(() => agreed = true);
  }

  @override
  Widget build(BuildContext context) {
    if (agreed == true) return widget.child;
    if (agreed == null) return const Scaffold();
    final l = AppLocalizations.of(context), t = Theme.of(context);
    Widget point(IconData icon, String text) => ListTile(
        contentPadding: EdgeInsets.zero, leading: Icon(icon, color: t.colorScheme.primary), title: Text(text));
    return Scaffold(
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.fromLTRB(24, 48, 24, 24), children: [
          Text(l.consentTitle, style: t.textTheme.headlineSmall),
          const SizedBox(height: 24),
          point(Icons.dns_outlined, l.consentServer),
          point(Icons.graphic_eq_rounded, l.consentEngines),
          point(Icons.record_voice_over_outlined, l.consentPeople),
          const SizedBox(height: 16),
          Align(alignment: AlignmentDirectional.centerStart,
              child: TextButton(onPressed: () => openPrivacyPolicy(context), child: Text(l.privacyPolicy))),
          const SizedBox(height: 16),
          FilledButton(onPressed: _agree, child: Text(l.consentAgree)),
        ]),
      ),
    );
  }
}
