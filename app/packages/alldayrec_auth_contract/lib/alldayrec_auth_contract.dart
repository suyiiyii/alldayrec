import 'package:flutter/material.dart';

/// Authentication mode for the client.
///
/// - [selfHosted]: user-supplied server URL + static bearer token (default open-source behavior).
/// - [managed]: pluggable account provider with short-lived interactive session tokens and
///   a dedicated revocable background upload token.
enum AuthMode { selfHosted, managed }

/// Active account credentials and non-secret display metadata.
///
/// [toString] never includes bearer or upload tokens.
class AccountSession {
  final String server;
  final String accessToken;
  final String uploadToken;
  final String? accountId;
  final String? displayLabel;
  final Map<String, Object?> metadata;

  const AccountSession({
    required this.server,
    required this.accessToken,
    this.uploadToken = '',
    this.accountId,
    this.displayLabel,
    this.metadata = const {},
  });

  bool get isSignedIn => server.trim().isNotEmpty && accessToken.trim().isNotEmpty;

  /// Only a self-hosted session without an account ID can use its static credential for uploads.
  String get effectiveUploadToken {
    final up = uploadToken.trim();
    return up.isNotEmpty || accountId != null ? up : accessToken.trim();
  }

  bool get hasUploadCredentials => server.trim().isNotEmpty && effectiveUploadToken.isNotEmpty;

  AccountSession copyWith({
    String? server,
    String? accessToken,
    String? uploadToken,
    String? accountId,
    String? displayLabel,
    Map<String, Object?>? metadata,
  }) =>
      AccountSession(
        server: server ?? this.server,
        accessToken: accessToken ?? this.accessToken,
        uploadToken: uploadToken ?? this.uploadToken,
        accountId: accountId ?? this.accountId,
        displayLabel: displayLabel ?? this.displayLabel,
        metadata: metadata ?? this.metadata,
      );

  @override
  String toString() =>
      'AccountSession(server: $server, signedIn: $isSignedIn, hasUploadToken: ${uploadToken.trim().isNotEmpty}, accountId: $accountId)';
}

/// Cookie to inject into embedded WebViews for cookie-authenticated managed servers.
///
/// [toString] never includes [value].
class AccountWebViewCookie {
  final String name;
  final String value;
  final String domain;
  final String path;

  const AccountWebViewCookie({
    required this.name,
    required this.value,
    required this.domain,
    this.path = '/',
  });

  @override
  String toString() => 'AccountWebViewCookie(name: $name, domain: $domain, path: $path)';
}

/// Optional entry rendered in the Me tab by a pluggable [AccountAuthAdapter].
class AccountMeEntry {
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;

  const AccountMeEntry({
    required this.icon,
    required this.title,
    this.subtitle,
    required this.onTap,
  });
}

/// Host callbacks supplied to UI slots built by an [AccountAuthAdapter].
class AccountUiHost {
  final Future<void> Function(AccountSession session) onSessionChanged;
  final Future<void> Function() onSignedOut;
  final void Function(String url) openExternalUrl;
  final String deviceName;
  final Future<void> Function()? onStopRecording;

  /// Optional callback allowing a managed sign-in screen to switch to self-hosted server setup.
  final VoidCallback? onSwitchToSelfHosted;

  /// Inline connection fields, for providers that offer both modes on one screen.
  final Widget? selfHostedForm;

  const AccountUiHost({
    this.selfHostedForm,
    required this.onSessionChanged,
    required this.onSignedOut,
    required this.openExternalUrl,
    required this.deviceName,
    this.onStopRecording,
    this.onSwitchToSelfHosted,
  });
}

/// Pluggable authentication and account UI adapter contract.
abstract class AccountAuthAdapter {
  final Set<VoidCallback> _sessionExpiredListeners = <VoidCallback>{};
  final _rotations = <Future<void> Function(AccountSession)>{};

  /// Update the currently mounted account without navigating or reopening the recorder.
  void addSessionRefreshedListener(Future<void> Function(AccountSession) listener) => _rotations.add(listener);
  void removeSessionRefreshedListener(Future<void> Function(AccountSession) listener) => _rotations.remove(listener);

  /// Wait for the host to install the new access cookie before WebView requests replay.
  @protected
  Future<void> notifySessionRefreshed(AccountSession session) async {
    for (final listener in _rotations.toList()) {
      await listener(session);
    }
  }

  AuthMode get mode;

  AccountSession? get currentSession;

  /// Optional distribution policy, available before sign-in without restoring a session.
  String? get privacyPolicyUrl => null;

  /// Optional terms of service of the distribution, listed in Settings when set.
  String? get termsOfServiceUrl => null;

  /// Register a host callback invoked when a managed session is definitively rejected.
  void addSessionExpiredListener(VoidCallback listener) => _sessionExpiredListeners.add(listener);

  /// Unregister a previously registered session-expired callback.
  void removeSessionExpiredListener(VoidCallback listener) => _sessionExpiredListeners.remove(listener);

  /// Notify all registered host listeners that the current session is no longer valid.
  @protected
  void notifySessionExpired() {
    for (final listener in List<VoidCallback>.of(_sessionExpiredListeners)) {
      listener();
    }
  }

  /// Restore any persisted session at app startup.
  Future<AccountSession?> restoreSession({
    required String savedServer,
    required String savedToken,
    required String deviceName,
  });

  /// Attempt a single-flight session refresh after HTTP 401.
  /// Returns the updated session, or null when refresh is unavailable. Only a
  /// definitive rejection notifies expiration. Keep credentials after a transient failure.
  Future<AccountSession?> refreshSession();

  /// Revoke session / device upload credentials and clear local credential storage.
  Future<void> signOut();

  /// Build the WebView target URI for [path].
  Uri webViewUri(AccountSession session, String path);

  /// Optional cookies to apply to WebViews before loading [session.server].
  List<AccountWebViewCookie> webViewCookies(AccountSession session) => const [];

  /// Optional extra headers for WebView initial loads.
  Map<String, String> webViewHeaders(AccountSession session) => const {};

  /// The account's name on the Me tab's account card (an email, a server's host).
  String accountSubtitle(AccountSession? session, {required String notSignedInLabel});

  /// Optional sign-in method shown beside the connection mode on the account card (a provider's name).
  String? signInMethodLabel(AccountSession session) => null;

  /// Optional custom sign-in page shown when not signed in (null uses default self-hosted prompt).
  Widget? buildSignInPage(BuildContext context, AccountUiHost host) => null;

  /// Optional account card at the top of the Account page in managed mode, with its own sign-out.
  /// Without one the page offers a plain sign-out.
  Widget? buildAccountSettingsSection(BuildContext context, AccountUiHost host) => null;

  /// Optional account-deletion slot on the Account page, below the account card.
  Widget? buildPrivacyExtension(BuildContext context, AccountUiHost host) => null;

  /// True while a request that changes the voiceprints or the consent to them is out: Settings clearing them (which also
  /// resets the consent the server keeps), or the provider saving its [buildPrivacySettings]. One at a time: check it
  /// right before setting it, and set it before sending. Kept here, not on a page: a request outlives the page it is from.
  final consentBusy = ValueNotifier(false);

  /// Optional privacy settings of the provider (a region declaration) in Settings, below what the server keeps.
  /// What was read before [consentBusy] turned true must not be saved again. Ask the server anew when it turns false
  /// (also after a failed request: the server may have done it).
  Widget? buildPrivacySettings(BuildContext context, AccountUiHost host) => null;

  /// Optional extra entries under the Me tab's account card (empty in self-hosted mode).
  List<AccountMeEntry> buildMeEntries(BuildContext context, AccountUiHost host) => const [];
}

/// Default open-source self-hosted adapter (URL + static bearer token).
class SelfHostedAuthAdapter extends AccountAuthAdapter {
  AccountSession? _session;

  @override
  AuthMode get mode => AuthMode.selfHosted;

  @override
  AccountSession? get currentSession => _session;

  @override
  Future<AccountSession?> restoreSession({
    required String savedServer,
    required String savedToken,
    required String deviceName,
  }) async {
    _session = AccountSession(server: savedServer, accessToken: savedToken);
    return _session;
  }

  @override
  Future<AccountSession?> refreshSession() async => null;

  @override
  Future<void> signOut() async {
    _session = null;
  }

  @override
  Uri webViewUri(AccountSession session, String path) {
    final base = Uri.parse('${session.server}$path');
    return base.replace(queryParameters: {...base.queryParameters, 'token': session.accessToken});
  }

  @override
  String accountSubtitle(AccountSession? session, {required String notSignedInLabel}) {
    if (session == null || session.accessToken.trim().isEmpty) return notSignedInLabel;
    final host = Uri.tryParse(session.server)?.host;
    return (host != null && host.isNotEmpty) ? host : session.server;
  }
}
