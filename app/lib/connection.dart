import 'package:flutter/material.dart';

import 'l10n/app_localizations.dart';
import 'pairing.dart';
import 'qr_scan_page.dart';
import 'recorder.dart';

// Both localized guides live under tutorial/ on the corresponding docs site.
String startUrl(AppLocalizations l) =>
    Uri.parse(l.setupGuideUrl).resolve('../start').toString();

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
              FilledButton.tonalIcon(
                icon: const Icon(Icons.open_in_new_rounded, size: 18),
                onPressed: () async {
                  final opened = await Recorder.open(startUrl(l))
                      .catchError((_) => false);
                  if (!opened && context.mounted) {
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(SnackBar(content: Text(l.startOpenFailed)));
                  }
                },
                label: Text(l.startServer),
              ),
              const SizedBox(height: 12),
              form,
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => Recorder.open(l.demoUrl).ignore(),
                    child: Text(l.viewDemo),
                  ),
                  TextButton(
                    onPressed: () => Recorder.open(l.setupGuideUrl).ignore(),
                    child: Text(l.setupGuide),
                  ),
                ],
              ),
              TextButton.icon(
                onPressed: () =>
                    Recorder.open('https://github.com/suyiiyii/alldayrec')
                        .ignore(),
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
  final Future<void> Function(
    String server,
    String token, {
    String? serverId,
    String? instanceId,
    String? serverVerifyPub,
    String? queueOwner,
  }) onConnect;

  @override
  State<ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends State<ConnectionForm> {
  late final server = TextEditingController(text: widget.initialServer);
  late final tokenController = TextEditingController(text: widget.initialToken);
  final form = GlobalKey<FormState>();
  bool busy = false, reveal = false;

  List<NearbyServer>? nearby;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    if (nearby != null) setState(() => nearby = null);
    List<NearbyServer> rows;
    try {
      rows = await discoverServers(prompt: true);
    } catch (_) {
      rows = [];
    }
    if (mounted) setState(() => nearby = rows);
  }

  Future<void> pair(NearbyServer item) async {
    if (busy) return;
    FocusScope.of(context).unfocus();
    setState(() => busy = true);
    try {
      final value = await showDialog<PairResult>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _PairDialog(item),
      );
      if (value != null &&
          mounted &&
          ModalRoute.of(context)?.isCurrent == true) {
        await widget.onConnect(
          item.url,
          value.token,
          serverId: value.serverId ?? item.id,
          instanceId: value.instanceId,
          serverVerifyPub: value.serverVerifyPub,
          queueOwner: value.queueOwner,
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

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
          FilledButton.icon(
            onPressed: busy ? null : scan,
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
            ),
            icon: const Icon(Icons.qr_code_scanner_rounded),
            label: Text(l.scanToSignIn),
          ),
          const SizedBox(height: 8),
          Text(
            l.scanHint,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  l.nearbyServers,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              IconButton(
                tooltip: l.refresh,
                onPressed: busy || nearby == null ? null : refresh,
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          if (nearby == null || nearby!.isEmpty)
            Text(
              nearby == null ? l.searchingServers : l.noServersFound,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: cs.onSurfaceVariant),
            )
          else
            for (final item in nearby!)
              Card.outlined(
                margin: const EdgeInsets.only(bottom: 6),
                child: ListTile(
                  leading: const Icon(Icons.computer_rounded),
                  title: Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(Uri.parse(item.url).authority),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: busy ? null : () => pair(item),
                ),
              ),
          const SizedBox(height: 20),
          Text(l.manualConnect, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 16),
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
              foregroundColor: cs.onSecondaryContainer,
              backgroundColor: cs.secondaryContainer,
              minimumSize: const Size.fromHeight(52),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            child: Text(l.connectAction),
          ),
        ],
      ),
    );
  }
}

class _PairDialog extends StatefulWidget {
  const _PairDialog(this.server);
  final NearbyServer server;

  @override
  State<_PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends State<_PairDialog> {
  String? code;
  PairFailure? failure;

  @override
  void initState() {
    super.initState();
    request();
  }

  Future<void> request() async {
    bool active() => mounted && ModalRoute.of(context)?.isCurrent == true;
    try {
      final version = await Recorder.version();
      if (!active()) return;
      final value = await pairWithDetails(
        widget.server,
        version: version,
        active: active,
        onCode: (digits) => setState(() => code = digits),
      );
      if (mounted && active()) Navigator.pop(context, value);
    } catch (error) {
      if (active()) {
        setState(
          () =>
              failure = error is PairFailure ? error : PairFailure.unavailable,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final message = switch (failure) {
      PairFailure.forbidden => l.pairForbidden,
      PairFailure.limited => l.pairLimited,
      PairFailure.rejected => l.pairRejected,
      PairFailure.expired => l.pairExpired,
      PairFailure.invalid => l.pairInvalid,
      PairFailure.unavailable => l.pairUnavailable,
      null => null,
    };
    return AlertDialog(
      scrollable: true,
      title: Text(message == null ? l.pairCheck : l.connectServer),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            widget.server.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 16),
          if (message != null)
            Text(message, style: TextStyle(color: theme.colorScheme.error))
          else if (code == null)
            const CircularProgressIndicator()
          else ...[
            FittedBox(
              child: Text(
                code!,
                style: theme.textTheme.displaySmall?.copyWith(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 5,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(l.pairPrompt),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
      ],
    );
  }
}
