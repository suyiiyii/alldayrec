import 'package:flutter/material.dart';

import 'l10n/app_localizations.dart';
import 'qr_scan_page.dart';
import 'recorder.dart';

class ConnectionPage extends StatelessWidget {
  const ConnectionPage({super.key, required this.form, this.onSwitch});
  final Widget form;
  final VoidCallback? onSwitch;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Icon(
                Icons.graphic_eq_rounded,
                color: theme.colorScheme.primary,
                size: 56,
              ),
              const SizedBox(height: 20),
              Text(
                l.connectServer,
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
              Text(l.connectIntro, textAlign: TextAlign.center, style: muted),
              const SizedBox(height: 20),
              Card.outlined(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(l.noServerYet, style: theme.textTheme.titleSmall),
                      const SizedBox(height: 8),
                      Text(l.setupMachine, style: muted),
                      const SizedBox(height: 6),
                      Text(l.setupKey, style: muted),
                      Wrap(
                        children: [
                          TextButton(
                            onPressed: () => Recorder.open(l.setupGuideUrl).ignore(),
                            child: Text(l.setupGuide),
                          ),
                          TextButton(
                            onPressed: () => Recorder.open(l.demoUrl).ignore(),
                            child: Text(l.viewDemo),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 24),
              form,
              Text(l.scanHint, textAlign: TextAlign.center, style: muted),
              const SizedBox(height: 20),
              TextButton.icon(
                onPressed: () => Recorder.open('https://github.com/suyiiyii/alldayrec').ignore(),
                icon: const Icon(Icons.code_rounded, size: 18),
                label: Text(l.viewSource),
              ),
              if (onSwitch != null)
                TextButton(
                  key: const Key('empty_switch_to_managed_button'),
                  onPressed: onSwitch,
                  child: Text(l.switchToManagedAccount),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class ConnectionForm extends StatefulWidget {
  const ConnectionForm({
    super.key,
    required this.initialServer,
    this.initialToken = '',
    required this.onConnect,
  });
  final String initialServer;
  final String initialToken;
  final Future<void> Function(String, String) onConnect;

  @override
  State<ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends State<ConnectionForm> {
  late final server = TextEditingController(text: widget.initialServer);
  late final tokenController = TextEditingController(text: widget.initialToken);
  final form = GlobalKey<FormState>();
  bool busy = false, reveal = false;

  @override
  void dispose() {
    server.dispose();
    tokenController.dispose();
    super.dispose();
  }

  String get address => server.text.trim().replaceFirst(RegExp(r'/+$'), '');

  Future<void> submit() async {
    if (busy || !form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() => busy = true);
    try {
      await widget.onConnect(address, tokenController.text.trim());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> scan() async {
    final result = await Navigator.push<Map<String, String>>(
      context,
      MaterialPageRoute(builder: (_) => const QrScanPage()),
    );
    if (!mounted || result == null) return;
    server.text = result['server']!;
    tokenController.text = result['token']!;
    await submit();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final border = OutlineInputBorder(borderRadius: BorderRadius.circular(14));
    InputDecoration field(String label) => InputDecoration(
      labelText: label,
      border: border,
      enabledBorder: border.copyWith(
        borderSide: BorderSide(color: cs.outlineVariant),
      ),
    );
    return Form(
      key: form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: server,
            autocorrect: false,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            decoration: field(l.serverAddress).copyWith(hintText: l.serverHint),
            validator: (_) => validServer(address) ? null : l.invalidServer,
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: tokenController,
            obscureText: !reveal,
            autocorrect: false,
            enableSuggestions: false,
            onFieldSubmitted: (_) => submit(),
            validator: (_) =>
                tokenController.text.trim().isEmpty ? l.tokenRequired : null,
            decoration: field('Token').copyWith(
              suffixIcon: IconButton(
                tooltip: reveal ? l.hideToken : l.showToken,
                icon: Icon(
                  reveal
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                ),
                onPressed: () => setState(() => reveal = !reveal),
              ),
            ),
          ),
          const SizedBox(height: 22),
          FilledButton(
            onPressed: busy ? null : submit,
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            child: Text(l.connectAction),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: busy ? null : scan,
            icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
            label: Text(l.scanToSignIn),
          ),
        ],
      ),
    );
  }
}
