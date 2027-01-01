import 'account_auth.dart';
import 'pairing.dart';
import 'recorder.dart';
import 'settings.dart';

/// The last session actually bound to the host. The adapter can already be on
/// another account while an old WebView or HTTP request is still in flight.
class SessionController {
  AccountSession? _session;
  int _generation = 0;
  Future<void> _pending = Future.value();

  int get generation => _generation;
  String? get accountId => _session?.accountId;
  String get server => _session?.server ?? '';
  String get token => _session?.accessToken ?? '';
  bool get signedIn => _session?.isSignedIn == true;

  /// Keep explicitly selected self-hosted credentials, including upgrades
  /// predating auth_mode. A managed access token never becomes a static token.
  Future<AuthMode> restore(Settings config, AccountAuthAdapter installed, SelfHostedAuthAdapter fallback) async {
    final selfHosted = validServer(config.server) && config.token.trim().isNotEmpty &&
        config.authMode != AuthMode.managed.name;
    if (installed.mode == AuthMode.managed && !(selfHosted && config.authMode == AuthMode.selfHosted.name)) {
      final session = await installed.restoreSession(
        savedServer: config.server,
        savedToken: config.token,
        deviceName: config.device,
      );
      if (session != null && session.isSignedIn && validServer(session.server)) {
        config.serverId = null;
        config.queueOwner = null;
        config.instanceId = null;
        config.serverVerifyPub = null;
        config.authMode = AuthMode.managed.name;
        config.server = session.server;
        config.token = session.accessToken;
        config.uploadToken = session.uploadToken;
        return AuthMode.managed;
      }
      if (!selfHosted) {
        config.server = config.token = config.uploadToken = '';
        return AuthMode.managed;
      }
    }
    if (config.authMode == AuthMode.managed.name) {
      config.server = config.token = config.uploadToken = '';
    }
    await fallback.restoreSession(
      savedServer: config.server,
      savedToken: config.token,
      deviceName: config.device,
    );
    return AuthMode.selfHosted;
  }

  /// Refreshing the interactive session never calls this method. A missing
  /// upload token on offline startup must not overwrite a working native one.
  Future<void> syncRecorder(Settings config, {bool clearHalt = false}) async {
    if (!signedIn || config.server != server ||
        config.uploadToken != _session?.uploadToken || config.token != token) {
      return;
    }
    if (!config.hasUploadCredentials) {
      if (config.authMode == AuthMode.managed.name) {
        await Recorder.verifyAccount(server, accountId);
      }
      return;
    }
    final selfHosted = config.authMode != AuthMode.managed.name && config.uploadToken.trim().isEmpty;
    await Recorder.account(
      server,
      token,
      uploadToken: config.uploadToken,
      accountId: accountId,
      queueOwner: selfHosted ? config.queueOwner : null,
      instanceId: selfHosted ? config.instanceId : null,
      serverId: selfHosted ? config.serverId : null,
      pollTalk: selfHosted,
      clearHalt: clearHalt,
    );
  }

  int? _offlineGeneration;

  /// Two consecutive transport failures in the same session. Authorization
  /// failures and old servers without client-config never trigger discovery.
  Future<void> checkAddress(Settings config, {required bool offline,
      Ed25519Verifier? verifyEd25519,
      DateTime Function()? now,
      required bool Function() current, required Future<void> Function() rebind}) async {
    final previous = _offlineGeneration;
    _offlineGeneration = offline ? generation : null;
    final id = config.serverId, old = server, credential = token;
    final inst = config.instanceId, pub = config.serverVerifyPub;
    if (!offline || previous != generation || id == null || config.authMode == 'managed') return;
    final started = generation;
    bool same() => current() && signedIn && started == generation && config.server == old &&
        config.effectiveUploadToken == credential && config.serverId == id &&
        config.instanceId == inst && config.serverVerifyPub == pub;
    if (!same()) return;
    final address = await verifiedMove(
      old,
      credential,
      id,
      instanceId: inst,
      serverVerifyPub: pub,
      verifyEd25519: verifyEd25519,
      now: now,
      current: same,
    );
    if (address == null || !same()) return;
    await serialize(() async {
      if (!same() || !await Recorder.rememberMove(old, address) || !same()) return;
      config.server = address;
      await rebind();
    });
  }

  /// Serialize changes to process-wide cookie, preferences and native account
  /// stores. Network refreshes never run under this queue.
  Future<T> serialize<T>(Future<T> Function() action) {
    final next = _pending.then((_) => action());
    _pending = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  void bind(AccountSession? session) {
    _generation++;
    _session = session;
  }

  bool _sameAccount(AccountSession? current) =>
      signedIn && current != null && current.server == server &&
      current.accountId == accountId && current.uploadToken == _session!.uploadToken;

  bool owns(AccountSession? current) => _sameAccount(current) && current!.accessToken == token;

  /// An interactive rotation never changes the owner, upload authorization
  /// or generation of the mounted session. Changing those requires a rebind.
  bool rotate(Settings settings, AccountSession next, AccountSession? current) {
    if (!next.isSignedIn || !_sameAccount(next) || !_sameAccount(current) ||
        settings.authMode != AuthMode.managed.name || settings.server != server ||
        current?.accessToken != next.accessToken || settings.uploadToken != next.uploadToken ||
        (settings.token != token && settings.token != next.accessToken)) {
      return false;
    }
    settings.token = next.accessToken;
    _session = next;
    return true;
  }

  /// Managed refresh is only available on the exact HTTPS origin we bound.
  /// Self-hosted HTTP/HTTPS redirect allowances do not apply to this channel.
  bool trusts(String? url) {
    final target = Uri.tryParse(url ?? '');
    final source = Uri.tryParse(server);
    return signedIn && source?.scheme == 'https' && source!.host.isNotEmpty &&
        target?.scheme == 'https' && target!.userInfo.isEmpty &&
        target.host == source.host && target.port == source.port;
  }

  /// The native adapter shares one rotating refresh credential among all
  /// tabs and native requests. It awaits the host's cookie write on success.
  Future<bool> refreshWeb(AccountAuthAdapter adapter, int generation, String? url) async {
    bool valid() => generation == _generation && adapter.mode == AuthMode.managed &&
        _sameAccount(adapter.currentSession) && trusts(url);
    if (!valid()) return false;
    try {
      final rotated = await adapter.refreshSession();
      return valid() && owns(rotated);
    } catch (_) {
      return false;
    }
  }
}

/// Binds one WebView to one account generation. Only a request pending in
/// the trusted main frame may rotate: JavaScript channels also see iframes.
class WebSessionBridge {
  final SessionController sessions;
  final AccountAuthAdapter adapter;
  final bool Function() active;
  final Future<String?> Function() currentUrl;
  final Future<Object> Function(String) evaluate;
  final Future<void> Function(String) reply;
  final int _generation;
  Uri? _attempted;

  WebSessionBridge({
    required this.sessions,
    required this.adapter,
    required this.active,
    required this.currentUrl,
    required this.evaluate,
    required this.reply,
  }) : _generation = sessions.generation;

  bool get _connected => active() && _generation == sessions.generation && sessions._sameAccount(adapter.currentSession);

  Future<void> receive(String id) async {
    if (!_connected || !RegExp(r'^\d{1,10}(-\d{1,10}){3}$').hasMatch(id)) return;
    final url = await currentUrl();
    if (!_connected || !sessions.trusts(url)) return;
    final pending = await evaluate('window.__alldayrecPendingRefresh === "$id"');
    if (pending != true || !_connected) return;
    final ok = await sessions.refreshWeb(adapter, _generation, url);
    if (await currentUrl() != url || !_connected) return;
    await reply('window.__alldayrecSessionResult?.("$id", $ok)');
  }

  void started(String url) {
    if (_attempted != Uri.tryParse(url)) _attempted = null;
  }

  /// A 401 for the opening document occurs before the web client can run.
  /// Other requests (including API 401s) must never reload the entire tab.
  Future<bool> retryDocument(Uri target) async {
    if (!_connected || _attempted == target || target.path.startsWith('/api/') ||
        !sessions.trusts(target.toString())) {
      return false;
    }
    final url = await currentUrl();
    if (!_connected || _attempted == target || url != target.toString()) return false;
    _attempted = target;
    final ok = await sessions.refreshWeb(adapter, _generation, url);
    if (!ok) _attempted = null;
    return ok && _attempted == target && await currentUrl() == url && _connected;
  }
}
