// 我的 › the account card: which server or account this phone is connected to, changing it, signing out, and (from a
// managed provider) deleting the account.
import 'package:flutter/material.dart';

import 'account_auth.dart';
import 'connection.dart';
import 'l10n/app_localizations.dart';
import 'page_widgets.dart';

/// The account or server in use and how it is connected; on 我的 a tap opens [AccountPage].
Widget accountCard(BuildContext context, AccountAuthAdapter adapter, AccountSession session, {VoidCallback? onTap}) {
  final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
  final managed = adapter.mode == AuthMode.managed;
  return Card.filled(
    key: const Key('account_card'),
    margin: const EdgeInsets.only(top: 8),
    color: cs.primaryContainer,
    clipBehavior: Clip.antiAlias,
    child: ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      leading: CircleAvatar(
          radius: 24, backgroundColor: cs.primary, child: Icon(managed ? Icons.person_rounded : Icons.dns_rounded, color: cs.onPrimary)),
      title: Text(adapter.accountSubtitle(session, notSignedInLabel: l.notSignedIn),
          maxLines: 2, overflow: TextOverflow.ellipsis,
          style: t.textTheme.titleMedium?.copyWith(color: cs.onPrimaryContainer, fontWeight: FontWeight.w600)),
      subtitle: Text([managed ? l.modeManaged : l.modeSelfHosted, ?adapter.signInMethodLabel(session)].join(' · '),
          style: t.textTheme.bodyMedium?.copyWith(color: cs.onPrimaryContainer)),
      trailing: onTap == null ? null : Icon(Icons.chevron_right_rounded, color: cs.onPrimaryContainer),
      onTap: onTap,
    ),
  );
}

class AccountPage extends StatefulWidget {
  final AccountAuthAdapter adapter;
  final AccountSession session;
  final AccountUiHost host;

  /// Another self-hosted server or token.
  final Future<void> Function(
    String server,
    String token, {
    String? serverId,
    String? instanceId,
    String? serverVerifyPub,
    String? queueOwner,
  }) onConnect;

  /// Signs out; the sign-in page of [next] follows.
  final Future<void> Function(AuthMode next) onSignOut;

  /// This build has a managed provider besides self-hosted servers.
  final bool bothModes;

  const AccountPage({
    super.key,
    required this.adapter,
    required this.session,
    required this.host,
    required this.onConnect,
    required this.onSignOut,
    this.bothModes = false,
  });
  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  bool _leaving = false;

  Future<void> _leave(AuthMode next, String action) async {
    if (_leaving) return;
    final l = AppLocalizations.of(context), messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(l.signOutConfirmTitle),
        content: Text(l.signOutConfirmBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(l.cancel)),
          FilledButton(key: const Key('account_leave_confirm'), onPressed: () => Navigator.pop(c, true), child: Text(action)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _leaving = true);
    try {
      await widget.onSignOut(next);
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(l.signOutFailed), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _leaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context), cs = Theme.of(context).colorScheme;
    final mode = widget.adapter.mode, managed = mode == AuthMode.managed;
    final account = managed ? widget.adapter.buildAccountSettingsSection(context, widget.host) : null;
    final privacy = managed ? widget.adapter.buildPrivacyExtension(context, widget.host) : null;
    return SingleChildScrollView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 32), child: Column(children: [
      account ?? accountCard(context, widget.adapter, widget.session),
      if (!managed)
        groupCard(context, l.server, [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
            child: ConnectionForm(
                initialServer: widget.session.server, initialToken: widget.session.accessToken, onConnect: widget.onConnect),
          ),
        ]),
      if (privacy != null) ...[const SizedBox(height: 12), privacy],
      if (widget.bothModes || account == null)
        groupCard(context, widget.bothModes ? l.connectionMode : l.account, [
          if (widget.bothModes)
            ListTile(
              key: const Key('account_switch_mode'),
              leading: const Icon(Icons.swap_horiz_rounded),
              title: Text(managed ? l.switchToSelfHosted : l.switchToManagedAccount),
              enabled: !_leaving,
              onTap: () => _leave(managed ? AuthMode.selfHosted : AuthMode.managed, managed ? l.switchToSelfHosted : l.switchToManagedAccount),
            ),
          if (account == null)
            ListTile(
              key: const Key('account_sign_out'),
              leading: Icon(Icons.logout_rounded, color: cs.error),
              title: Text(l.signOut, style: TextStyle(color: cs.error)),
              enabled: !_leaving,
              onTap: () => _leave(mode, l.signOut),
            ),
        ]),
    ]));
  }
}
