// Application navigation and shared recording lifecycle; pages receive the live settings/status.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
// The pinned Android plugin exposes supportZoom but only its generated settings
// expose builtInZoomControls. Recheck this import when upgrading the plugin.
// ignore: implementation_imports
import 'package:webview_flutter_android/src/android_webkit.g.dart' as android;
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

export 'client_extensions.dart' show sameOrigin;

import 'account_auth.dart';
import 'account_page.dart';
import 'app_link.dart';
import 'action_prompt.dart';
import 'firmware.dart';
import 'audio_progress.dart';
import 'client_extensions.dart';
import 'consent.dart';
import 'connection.dart';
import 'debug_server.dart';
import 'device_command.dart';
import 'home_widget.dart';
import 'native_bridge.dart';
import 'qr_scan_page.dart';
import 'l10n/app_localizations.dart';
import 'live_summary_push.dart';
import 'page_widgets.dart';
import 'pairing.dart';
import 'add_recorder_page.dart';
import 'pause_button.dart';
import 'recorder.dart';
import 'recording_copies.dart';
import 'recording_shortcut.dart';
import 'shared_audio.dart';
import 'recorder_page.dart';
import 'recorder_status.dart';
import 'session_controller.dart';
import 'settings.dart';
import 'settings_page.dart';
import 'update.dart';
import 'ui_session.dart';
import 'upload_page.dart';
import 'web_perf.dart';
import 'web_skeleton.dart';

part 'bridge_controls.dart';

/// Debug builds: `--dart-define=FAKE_STATUS=recording` (or syncing, fetching, beanHeld, beanWaiting, beanFilling, beanWifi, paused, disconnected, pausedAway, low,
/// charging, mic, warning) shows that canned status instead of the recorder's, for screenshots of the chip and its panel.
const fakeStatus = kDebugMode ? String.fromEnvironment('FAKE_STATUS') : '';

/// A canned native status (Recorder.status) by name, as the BLE link or the microphone would report it.
Map cannedStatus(String name) {
  final now = DateTime.now().millisecondsSinceEpoch;
  final hw = {'name': 'LR-P3-0000', 'model': 'LR-P3', 'battery': 87, 'charge': 'battery', 'rssi': -62, 'store': 0,
    'free_kb': 25000000, 'total_kb': 31000000, 'backlog_kb': 0};
  // the sync summary (BeanSync.ledger()) with each, as native sends it
  Map sync(String phase, {num owed = 0, num? eta, String? held, num done = 0, num total = 0}) =>
      {'phase': phase, 'owed_s': owed, 'eta_s': eta, 'held': held, 'stuck_s': 0, 'done_kb': done, 'total_kb': total};
  final ble = {'running': true, 'source': 'ble', 'connected': true, 'link': {'code': 'connected'}, 'hw': hw, 'pending': 0, 'sync': sync('live')};
  final bean = {...ble, 'hw': {'name': 'D3200-0000', 'model': 'D3200', 'battery': 76, 'charge': 'battery', 'recording': true, 'rssi': -58}};
  return switch (name) {
    'recording' => ble,
    'syncing' => {...ble, 'syncDone': 790500, 'syncTotal': 1254000, 'hw': {...hw, 'backlog_kb': 464000, 'backlog_eta_s': 1200},
      'sync': sync('catching', eta: 1200, done: 790500, total: 1254000)},
    'fetching' => {...cannedStatus('syncing'), 'connected': false, 'link': {'code': 'joining'}},  // the file being recorded, before LIVE
    'beanHeld' => {...bean, 'hw': {...bean['hw'] as Map, 'backlog_s': 2529, 'backlog_held': 'live', 'backlog_eta_s': null},
      'sync': sync('catching', owed: 2529, held: 'live')},
    'beanWaiting' => {...bean, 'hw': {...bean['hw'] as Map, 'backlog_s': 12843, 'backlog_held': 'recording'},
      'sync': sync('catching', owed: 12843, held: 'recording')},
    'beanFilling' => {...bean, 'hw': {...bean['hw'] as Map, 'backlog_s': 2160, 'backlog_eta_s': 1080}, 'sync': sync('catching', owed: 2160, eta: 1080)},
    'beanWifi' => {...bean, 'connected': false, 'link': {'code': 'beanWifi'}, 'wifiStep': {'step': 'transfer', 'reopen': 0},
      'syncDone': 21811, 'syncTotal': 67891, 'hw': {...bean['hw'] as Map, 'recording': false, 'backlog_s': 4620},
      'sync': sync('wifi', owed: 4620, done: 21811, total: 67891)},
    'paused' => {...ble, 'pausedUntil': now + 12 * 60000 - 1000},
    'disconnected' => {...ble, 'connected': false, 'link': {'code': 'away', 'lastSeen': now - 47 * 60000}},
    'pausedAway' => {...cannedStatus('disconnected'), 'pausedUntil': now + 12 * 60000 - 1000},
    'low' => {...ble, 'hw': {...hw, 'battery': 14, 'rssi': -84}},
    'charging' => {...ble, 'hw': {...hw, 'battery': 62, 'charge': 'charging'}},
    'mic' => {'running': true, 'source': 'mic', 'pending': 2, 'pendingBytes': 61000, 'sent': 312, 'slice': 10},
    'warning' => {...ble, 'note': {'code': 'uploadFailed', 'detail': 'HTTP 502'}, 'pending': 14, 'pendingBytes': 2400000},
    _ => {},
  };
}

// Inline documents may navigate, but never qualify for the bridge or microphone.
bool _inlineDocument(String url) => const {'about', 'data', 'blob'}.contains(Uri.tryParse(url)?.scheme);

/// The WebViews' navigations: the server's pages, and what is no other site (about:blank, data:, blob:), load in the app;
/// a link anywhere else opens in the system browser. Any frame: iOS asks for a target=_blank link with no target frame
/// (isMainFrame false); the server's pages frame no other site.
/// - A tab whose page never [loaded] sent elsewhere (the server redirects off itself): [failed], its 加载失败 cover, and
///   not the browser, which coming back to the front would open again and again.
/// - Only web, mail and phone links go to the browser, and never an address with the sign-in token.
NavigationDecision navigation(NavigationRequest r, String server, void Function(String url) open,
    {bool loaded = true, void Function()? failed}) {
  if (sameOrigin(r.url, server) || _inlineDocument(r.url)) return NavigationDecision.navigate;
  final scheme = Uri.tryParse(r.url)?.scheme;
  if (!loaded && r.isMainFrame) {
    failed?.call();
  } else if (const {'http', 'https', 'mailto', 'tel'}.contains(scheme) && !r.url.contains('token=')) {
    open(r.url);
  }
  return NavigationDecision.prevent;
}

/// Why WebView cache, cookies and localStorage snapshots must be cleared before loading.
enum WebCleanupReason { none, serverChanged, accountChanged, signedOut }

String _normalizeServer(String server) => server.trim().replaceFirst(RegExp(r'/+$'), '');

/// Decide whether changing from (previousServer, previousToken) to (nextServer, nextToken) requires
/// clearing WebView HTTP cache, cookies and localStorage snapshots to prevent cross-account contamination.
WebCleanupReason webCleanupReason({
  required String previousServer,
  required String previousToken,
  required String nextServer,
  required String nextToken,
}) {
  final prevServer = _normalizeServer(previousServer);
  final currServer = _normalizeServer(nextServer);
  final prevToken = previousToken.trim();
  final currToken = nextToken.trim();
  final hadSession = prevServer.isNotEmpty && prevToken.isNotEmpty;
  final hasSession = currServer.isNotEmpty && currToken.isNotEmpty;
  if (hadSession && !hasSession) return WebCleanupReason.signedOut;
  if (!hadSession) return WebCleanupReason.none;
  if (prevServer != currServer) return WebCleanupReason.serverChanged;
  if (prevToken != currToken) return WebCleanupReason.accountChanged;
  return WebCleanupReason.none;
}

/// Decides which web tab to load on cold start, tab switch, or idle prewarm.
/// Cold start only loads the currently visible tab. Once that tab finishes, passive background tabs
/// (People / tab 2) may prewarm on idle, while Live (tab 1) loads on demand or deep link so sitting
/// on Timeline does not activate live-watch short-slice mode on the server.
class TabLoadPolicy {
  static const int tabCount = 3;
  static const List<int> idlePrewarmTabs = [2];

  /// Tab to load immediately on startup; null if the active tab is native (Me).
  static int? initialTab(int currentPage) => currentPage >= 0 && currentPage < tabCount ? currentPage : null;

  /// Next unloaded passive tab eligible for idle prewarm after the primary tab is ready.
  static int? nextPrewarmTab(List<bool> requested, {required int activePage, required bool inForeground}) {
    if (!inForeground) return null;
    for (final i in idlePrewarmTabs) {
      if (i != activePage && i >= 0 && i < requested.length && !requested[i]) return i;
    }
    return null;
  }
}

/// Conditional `GET /` with `If-None-Match` to detect a server frontend deploy when returning to the app.
/// Returns the new ETag when entry HTML changed, or null when unchanged (304) or unreachable.
Future<String?> probePageEtag(String server, String token, {String? currentEtag, http.Client? client}) async {
  final base = _normalizeServer(server);
  if (base.isEmpty || token.trim().isEmpty) return null;
  final owned = client == null;
  final c = client ?? http.Client();
  try {
    final req = http.Request('GET', Uri.parse('$base/'))
      ..headers['Authorization'] = 'Bearer ${token.trim()}'
      ..followRedirects = false;
    if (currentEtag != null && currentEtag.isNotEmpty) {
      req.headers['If-None-Match'] = currentEtag;
    }
    final res = await c.send(req).timeout(const Duration(seconds: 5));
    await res.stream.drain<void>();
    if (res.statusCode == 304 || res.statusCode != 200) return null;
    final etag = res.headers['etag']?.trim();
    if (etag == null || etag.isEmpty || etag == currentEtag) return null;
    return etag;
  } catch (_) {
    return null;
  } finally {
    if (owned) c.close();
  }
}

/// A tab's page load. All three tabs stayed blank after a first sign-in, most likely their first loads failed under a
/// system prompt (国行 「允许使用无线数据」), and refresh's reload() does nothing for a page never loaded: such a tab is
/// loaded again from its address, by itself with a backoff, on coming back to the front, or by a tap on its cover.
class WebLoad {
  bool loaded = false;  // its page finished once: reload() works from here on
  bool failed = false;  // the last main-frame load failed: the 「加载失败，点重试」 cover shows
  bool recovering = false;  // reloading after webContentProcessTerminated or an explicit user retry
  bool authErrored = false;  // a main-frame document load returned HTTP 401 and has not yet completed cleanly
  Uri? authErrorTarget;  // target document URI from the last main-frame HTTP 401
  String? loadedToken;  // access token active when the tab's last loadRequest was issued
  String? autoReloadedToken;  // access token already used for an automatic 401/refresh reload (at most once per token)
  int loadSeq = 0;  // increments on each main-frame navigation start to reject stale async callbacks
  Uri? _provisionalRefreshTarget;  // guards at-most-once refresh when iOS WKWebView 401 arrives before URL commit
  bool _error = false;  // an error in the load under way (Android still calls onPageFinished after one)
  bool _authErrorInLoad = false;  // a 401 in the load under way (WebView still calls onPageFinished for the 401 body)
  int _inPageRefreshDepth = 0;  // active in-page AllDayRecSession JS refresh calls on this tab
  int attempts = 0;  // retries by itself since the last success, return to the front or tap
  Timer? timer;  // the next of those
  static const maxAttempts = 6;  // 2+4+...+64 s ≈ 2 min, then only coming back to the front or a tap

  bool get inPageRefreshing => _inPageRefreshDepth > 0;

  void beginInPageRefresh() => _inPageRefreshDepth++;

  void endInPageRefresh() {
    if (_inPageRefreshDepth > 0) _inPageRefreshDepth--;
  }

  void started([String? url]) {
    loadSeq++;
    _error = false;
    _authErrorInLoad = false;
    if (url != null && _provisionalRefreshTarget != Uri.tryParse(url)) {
      _provisionalRefreshTarget = null;
    }
  }

  /// Main-frame document received HTTP 401: keep authErrored across the 401 body's own onPageFinished.
  void httpAuthError(Uri target) {
    authErrored = true;
    authErrorTarget = target;
    _authErrorInLoad = true;
    recovering = false;
  }

  /// Reserve the single automatic recovery reload allowed for [token] to prevent infinite 401 loops.
  bool claimAutoReload(String token) {
    if (token.isEmpty || autoReloadedToken == token) return false;
    autoReloadedToken = token;
    loadedToken = token;
    return true;
  }

  /// Reserve a single provisional refresh attempt for [target] when iOS WKWebView has no committed currentUrl yet.
  bool claimProvisionalRefresh(Uri target) {
    if (_provisionalRefreshTarget == target) return false;
    _provisionalRefreshTarget = target;
    return true;
  }

  /// Its load was sent off the server (navigation()): failed, as a load error.
  void blocked() {
    _error = failed = true;
    recovering = false;
  }

  /// A main-frame error; false for one that is no failed load: a navigation cut short by another (iOS -999 cancelled,
  /// WebKit 102 interrupted) or iOS ending the web process (handled on its own).
  bool error(WebResourceError e) {
    if (e.isForMainFrame == false || e.errorType == WebResourceErrorType.webContentProcessTerminated) return false;
    if (e.errorCode == -999 || e.errorCode == 102) return false;
    recovering = false;
    return _error = failed = true;
  }

  /// iOS reclaimed the WebView content process: cover with native skeleton until the reload finishes.
  void terminated() {
    recovering = true;
    failed = false;
    _error = false;
  }

  /// Explicit tap on retry/refresh: clear the error cover and show the skeleton while reloading.
  void retrying() {
    failed = false;
    recovering = true;
    _error = false;
  }

  void finished() {
    if (_error || _authErrorInLoad) return;
    loaded = true;
    failed = false;
    recovering = false;
    authErrored = false;
    authErrorTarget = null;
    _provisionalRefreshTarget = null;
    attempts = 0;
  }

  /// Native skeleton covers initial load and WebContent process recovery, never the error/offline cover.
  bool get showSkeleton => !failed && (!loaded || recovering);

  /// Retried on coming back to the front: not loaded yet (a load may hang without an error), or failed.
  bool get unsettled => !loaded || failed;

  /// A retry by itself goes now: still failed, and the app in front (in the background or under a system prompt it
  /// waits for coming back to the front).
  bool due(AppLifecycleState? state) => failed && state == AppLifecycleState.resumed;

  /// Loads the page again: from its address if it never loaded (reload() does nothing for it on iOS) or hit 401, else reload.
  void load({required VoidCallback reload, required VoidCallback fromStart}) =>
      loaded && !authErrored ? reload() : fromStart();

  /// The wait before the next retry by itself; null once they are used up.
  Duration? nextRetry() => attempts < maxAttempts ? Duration(seconds: 2 << attempts++) : null;
}

class Home extends StatefulWidget {
  final AccountAuthAdapter? authAdapter;
  const Home({super.key, this.authAdapter});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver, FastProgress {
  @override
  Map get fastStatus => status;
  @override
  set fastStatus(Map s) => status = s;
  @override
  void fastOver() {
    final generation = _sessionGen;
    Recorder.status().then((s) {
      if (mounted && generation == _sessionGen) setState(() => status = s);
    });
  }
  Settings? settings;
  Map status = fakeStatus.isEmpty ? {} : cannedStatus(fakeStatus);
  String note = '';
  bool stopping = false;
  bool _repairing = false;
  int page = 0;
  List<String> paths = defaultPaths;
  var webs = List<WebViewController?>.filled(defaultPaths.length, null);
  var _tabRequested = List<bool>.filled(defaultPaths.length, false);
  var _tabPaths = List<String>.of(defaultPaths);
  UiSession? _ui;
  UiLayout get _layout => _ui?.layout ?? const UiLayout();
  WebViewController? _full;
  WebHealth? _health;
  bool get _webAvailable => WebViewPlatform.instance != null &&
      NativeBridge.methods.contains('recording_control') && _layout.fullscreen != null;
  // WebViews whose page iOS took away while the app was in the background (it reclaims web processes idle for hours:
  // the three tabs stayed blank, 10-25): loaded again when visible / resumed
  final dropped = <WebViewController>{};
  final _modalReloads = <WebViewController, VoidCallback>{};  // non-tab modal WebViews (/me) awaiting foreground recovery
  var loads = List.generate(defaultPaths.length, (_) => WebLoad());
  final webPerf = WebPerfTracker();  // opt-in WebView profiling bridge (web_perf.dart, off by default)
  final _homeWidget = HomeWidgetController();  // home & lock-screen widget snapshots
  String? _boundRecorderName;
  Timer? ticker;
  Timer? _prewarmTimer;
  int ticks = 0;
  String version = '';
  final updates = GlobalKey<UpdateBannerState>();  // 设置 › 检查更新 asks the banner
  // the WebViews' user agent: the system's with AllDayRecApp/<version> (android|ios), so a page knows it is in the app
  // (web lib/app.ts; iOS's WebView says nothing of it by itself); set before their first load
  String? ua;
  Future<void>? _uaFuture;
  String? _pendingLink;  // a Live Activity tap waiting for settings to load
  final _sessions = SessionController();
  final _managedModals = <WebViewController>{};
  String get _activeServer => _sessions.server;
  String get _activeToken => _sessions.token;
  String? _pageEtag;  // entry HTML ETag for detecting frontend deploys on app resume
  String? _lastWrittenCookieToken;  // last accessToken written into WebView cookies
  int get _sessionGen => _sessions.generation;

  static const prewarmDelay = Duration(seconds: 2);

  final SelfHostedAuthAdapter _selfHostedFallback = SelfHostedAuthAdapter();
  late AuthMode _activeMode = _installedAdapter.mode;

  AccountAuthAdapter get _installedAdapter => widget.authAdapter ?? AccountAuthRegistry.instance;
  bool get _hasManagedPlugin => _installedAdapter.mode == AuthMode.managed;
  AccountAuthAdapter get _adapter =>
      (_hasManagedPlugin && _activeMode == AuthMode.managed) ? _installedAdapter : _selfHostedFallback;

  bool get _signedIn => settings != null && validServer(_activeServer) && _activeToken.trim().isNotEmpty;

  AccountSession _currentSession() {
    final s = settings!;
    final cur = _adapter.currentSession;
    return AccountSession(
      server: s.server,
      accessToken: s.token,
      uploadToken: s.uploadToken,
      accountId: _activeMode == AuthMode.managed ? cur?.accountId : null,
      displayLabel: cur?.displayLabel,
      metadata: cur?.metadata ?? const {},
    );
  }

  AccountUiHost _uiHost({Widget? form}) => AccountUiHost(
        selfHostedForm: form,
        onSessionChanged: _applyAdapterSession,
        onSignedOut: _handleAdapterSignedOut,
        openExternalUrl: (u) => Recorder.open(u).ignore(),
        deviceName: settings?.device ?? 'phone',
        onStopRecording: running ? _stop : null,
        onSwitchToSelfHosted: _hasManagedPlugin ? _switchToSelfHostedMode : null,
      );

  bool _handlingSessionExpired = false;

  bool _isTrustedDocumentUri(Uri? uri) =>
      uri != null &&
      _sessions.trusts(uri.toString()) &&
      !uri.path.startsWith('/api/') &&
      !uri.path.startsWith('/assets/');

  Future<void> _onAdapterSessionRefreshed(AccountSession next) => _sessions.serialize(() async {
    final s = settings;
    if (!mounted || s == null || _activeMode != AuthMode.managed ||
        !_sessions.rotate(s, next, _adapter.currentSession)) {
      return;
    }
    webPerf.configure(server: s.server, auth: s.token, appVer: version);
    await _writeCookies(next);
    if (!mounted || !_signedIn || !_sessions.owns(next)) return;
    final headers = _adapter.webViewHeaders(next);
    for (var i = 0; i < webs.length; i++) {
      final w = webs[i];
      if (w == null || !_tabRequested[i]) continue;
      final load = loads[i];
      if (load.inPageRefreshing) continue;
      final staleVisibleColdLoad = i == page && !load.loaded &&
          load.loadedToken != null && load.loadedToken != next.accessToken;
      if (!load.authErrored && !staleVisibleColdLoad) continue;
      if (!load.claimAutoReload(next.accessToken)) continue;
      final target = _isTrustedDocumentUri(load.authErrorTarget) ? load.authErrorTarget! : _url(_tabPaths[i]);
      if (!strictOrigin(target.toString(), _activeServer)) continue;
      if (headers.isEmpty) {
        unawaited(w.loadRequest(target));
      } else {
        unawaited(w.loadRequest(target, headers: headers));
      }
    }
  });

  void _onAdapterSessionExpired() {
    if (!mounted || _handlingSessionExpired || _activeMode != AuthMode.managed) return;
    final generation = _sessionGen;
    _handlingSessionExpired = true;
    unawaited(_sessions.serialize(() async {
      if (mounted && generation == _sessionGen && _activeMode == AuthMode.managed &&
          _adapter.currentSession?.isSignedIn != true) {
        await _clearAccount();
      }
    }).whenComplete(() {
      _handlingSessionExpired = false;
    }));
  }

  void _switchToSelfHostedMode() {
    if (_hasManagedPlugin && !_signedIn) {
      _sessions.bind(null);
      setState(() => _activeMode = AuthMode.selfHosted);
    }
  }

  void _switchToManagedMode() {
    if (_hasManagedPlugin && !_signedIn) setState(() => _activeMode = AuthMode.managed);
  }

  /// 账号's 退出登录 and its switch to the other mode: signed out, then [next]'s sign-in page.
  Future<void> _leave(AuthMode next) async {
    await _homeWidget.freezeAndClear();
    if (running) await _stop();  // while the account's credentials still work
    await _adapter.signOut();
    await _handleAdapterSignedOut();
    if (mounted && next == AuthMode.selfHosted) _switchToSelfHostedMode();
  }

  @override
  void initState() {
    super.initState();
    _installedAdapter.addSessionExpiredListener(_onAdapterSessionExpired);
    _installedAdapter.addSessionRefreshedListener(_onAdapterSessionRefreshed);
    debugServer.onUnbound = () => _setSource('mic');  // as the recorder page's unbinding
    WidgetsBinding.instance.addObserver(this);
    BeanSlowDismissed.load();
    unawaited(_loadAliases());
    _entries.setMethodCallHandler((call) async {
      if (call.method == 'ready') await _readEntries();
    });
    Recorder.listenLinks(_onDeepLink);
    _consumePendingLink();
    final installed = _installedAdapter;
    Settings.load().then((s) async {
      if (!mounted || !identical(installed, _installedAdapter)) return;
      final mode = await _sessions.restore(s, installed, _selfHostedFallback);
      if (!mounted || !identical(installed, _installedAdapter)) return;
      _activeMode = mode;
      if (localServer(s.server) && !await Recorder.localNetwork() && mounted) {
        _showSnack(AppLocalizations.of(context).localNetworkDenied);
      }
      if (!mounted || !identical(installed, _installedAdapter)) return;
      webPerf.configure(server: s.server, auth: s.token);
      await webPerf.loadCached();
      if (!mounted || !identical(installed, _installedAdapter)) return;
      final pendingSwitch = await PendingCredentialSwitch.read();
      PendingSwitchOutcome? switchOutcome;
      if (pendingSwitch != null && mode == AuthMode.selfHosted) {
        final prefsForRecovery = await SharedPreferences.getInstance();
        switchOutcome = await pendingSwitch.reconcile(s, prefsForRecovery);
        if (!mounted || !identical(installed, _installedAdapter)) return;
      }
      if (!validServer(s.server) || s.token.trim().isEmpty) {
        s.glance = false;
        s.glanceOwner = null;
        await _homeWidget.freezeAndClear();
        if (switchOutcome == PendingSwitchOutcome.missingToken) {
          // Interrupted mid-server-change after removing old token: keep native queue paused safely AND
          // retain PendingCredentialSwitch across consecutive cold starts until explicit sign-in or sign-out.
          await Recorder.pauseUpload(reason: 'auth');
          await Recorder.resumeSwitch();
        } else {
          final previous = await Recorder.status();
          if (mounted && (previous['running'] == true || previous['micRecovery'] != null)) await _stop();
          await Recorder.account('', '', uploadToken: '', pollTalk: false);
          await Recorder.glance(false, pollTalk: false);
          await Recorder.clearLiveSummary();
          unawaited(LiveSummaryPushBridge.instance.notifyAccountCleared());
        }
      } else {
        final restoredSession = mode == AuthMode.managed
            ? installed.currentSession
            : AccountSession(server: s.server, accessToken: s.token);
        final ownerKey = _ownerKeyFor(s, mode, restoredSession);
        s.glance = await Settings.resolveGlanceForOwner(ownerKey);
        s.glanceOwner = ownerKey;
        if (!mounted || !identical(installed, _installedAdapter)) return;
        _sessions.bind(restoredSession);
        final generation = _sessionGen;
        if (switchOutcome == PendingSwitchOutcome.mismatched) {
          // Token digest matches neither previous nor target switch entry: keep uploads safely paused
          // and preserve the recovery marker until the user explicitly signs in again to confirm.
          _identityMismatch = true;
          await Recorder.pauseUpload(reason: 'identityChanged');
          await _sessions.syncRecorder(s, clearHalt: false);
        } else {
          // A cold start can follow a kill between saving credentials and selecting the native queue.
          // Rebind native with the fully reconciled state BEFORE clearing PendingCredentialSwitch or resuming uploads.
          await _sessions.syncRecorder(s, clearHalt: switchOutcome == PendingSwitchOutcome.restoredTarget);
          if (pendingSwitch != null) {
            await PendingCredentialSwitch.clear();
            await Recorder.resumeSwitch();
          }
        }
        await Recorder.setSource(s.source, restore: true);
        await _homeWidget.activateSession(ownerKey);
        await _syncLiveSummaryAndTokens(s, generation, forceClear: true);
      }
      if (!mounted || !identical(installed, _installedAdapter)) return;
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || !identical(installed, _installedAdapter)) return;
      setState(() {
        settings = s;
        _ui = UiSession(prefs, _signedIn ? _owner : '', _activeServer);
        _config = _ui!.entries;
        _extensionsGeneration = _sessionGen;
        _resetTabs();
      });
      _syncInterface();
      if (_signedIn) unawaited(_checkStorage());
      unawaited(_readEntries());
      // Apply any cold-start deep link (e.g. alldayrec://live) before deciding which tab to load first.
      await _consumePendingLink();
      if (!mounted) return;
      _loadActiveTab();
      _slices();
      if (_signedIn) {
        unawaited(_refreshBoundRecorderName().then((_) => _refreshWidgetData(force: true)));
      }
    });
    Recorder.version().then((v) {
      if (!mounted) return;
      if (settings != null) webPerf.configure(server: settings!.server, auth: settings!.token, appVer: v);
      setState(() => version = v);
    });
    if (defaultTargetPlatform == TargetPlatform.android) Recorder.cleaned().then((at) => at != null && mounted ? _cleaned(at) : null);
    ticker = Timer.periodic(const Duration(seconds: 2), (_) async {  // the service may be running from before this UI opened
      if (fakeStatus.isNotEmpty) return setState(() => status = cannedStatus(fakeStatus));
      final generation = _sessionGen;
      // Keep checking a paired LAN server while the engine is alive, including background capture.
      if (++ticks % 150 == 0 || (ticks % 15 == 0 && settings?.serverId != null && canRediscover(_activeServer))) {
        _slices();
      }
      final s = await Recorder.status();
      if (!mounted || generation != _sessionGen) return;
      // uploading does not wait for recording: pieces left over (a stop, a kill, a lost network) go now. Not in a store
      // build: its data-sync service must be one the person starts (Play's foreground-service rules), 上传's 立即上传
      final statusNoteCode = s['note'] is Map ? (s['note'] as Map)['code'] as String? : null;
      final uploadPaused = s['uploadPaused'] == true ||
          ((s['uploadHaltedAt'] as num?)?.toInt() ?? 0) > 0 ||
          const {'uploadUnauthorized', 'uploadForbidden', 'uploadRefused', 'uploadIdentityChanged'}.contains(statusNoteCode);
      if (!store && !uploadPaused && s['running'] != true && s['uploading'] != true && (s['pending'] ?? 0) > 0 && _signedIn && settings?.hasUploadCredentials == true) {
        await Recorder.upload();
        if (!mounted || generation != _sessionGen) return;
      }
      setState(() => status = s);
      if (_signedIn && ticks % 15 == 0) unawaited(_checkStorage());
      fastFor(s);  // a fast transfer: the chip and the panel every [fastEvery], as the device page
      if (_signedIn) {
        unawaited(_syncWidgetStatus());
        if (ticks % 30 == 0) unawaited(_refreshWidgetData());
      }
      // Enabled hardware devices reconnect independently without touching phone mic.
      final dfuBusy = s['dfuBusy'] == true;
      final dfuJustFinished = _wasDfuBusy && !dfuBusy;
      _wasDfuBusy = dfuBusy;
      final boundDevices = boundDeviceList(s);
      final needsDeviceSync = boundDevices.any((d) => d['enabled'] != false && d['running'] != true);
      if (dfuJustFinished && boundDevices.any((d) => d['enabled'] != false) && !Recorder.hold && _signedIn && settings?.hasUploadCredentials == true) {
        autoStarted = DateTime.now();
        await _syncDevices();
      } else if (needsDeviceSync && !Recorder.hold && !dfuBusy && _signedIn && settings?.hasUploadCredentials == true &&
          DateTime.now().difference(autoStarted).inSeconds >= 30) {
        autoStarted = DateTime.now();
        await _syncDevices();
      } else if (ble && s['devices'] == null && boundDevices.isEmpty && !Recorder.hold && !dfuBusy && s['running'] != true && _signedIn && settings?.hasUploadCredentials == true &&
          DateTime.now().difference(autoStarted).inSeconds >= 30) {
        autoStarted = DateTime.now();
        await _start();
      }
    });
  }

  @override
  void didUpdateWidget(covariant Home oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldAdapter = oldWidget.authAdapter ?? AccountAuthRegistry.instance;
    if (!identical(oldAdapter, _installedAdapter)) {
      oldAdapter.removeSessionExpiredListener(_onAdapterSessionExpired);
      oldAdapter.removeSessionRefreshedListener(_onAdapterSessionRefreshed);
      _installedAdapter.addSessionExpiredListener(_onAdapterSessionExpired);
      _installedAdapter.addSessionRefreshedListener(_onAdapterSessionRefreshed);
      if (_signedIn) unawaited(_handleAdapterSignedOut());
    }
  }

  @override
  void dispose() {
    _cancelPause();
    _installedAdapter.removeSessionExpiredListener(_onAdapterSessionExpired);
    _installedAdapter.removeSessionRefreshedListener(_onAdapterSessionRefreshed);
    _sessions.bind(null);
    _entries.setMethodCallHandler(null);
    _incoming.dispose();
    _dropFull();
    ticker?.cancel();
    _prewarmTimer?.cancel();
    _cancelShare();
    for (final w in loads) {
      w.timer?.cancel();
    }
    webPerf.dispose();
    rev.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  DateTime autoStarted = DateTime(2000);
  bool _wasDfuBusy = false;
  Map<String, String> _aliases = {};
  List<Map> get _boundDevices => boundDeviceList(status);
  Map get _micStatus => micStatusMap(status);
  bool get _micRunning => _micStatus['running'] == true;
  bool get _hasEnabledDevice => _boundDevices.any((d) => d['enabled'] != false);
  bool get ble => fakeStatus.isNotEmpty
      ? status['source'] == 'ble'
      : status['devices'] is List
          ? _hasEnabledDevice
          : (settings?.source == 'ble' || _hasEnabledDevice);

  Future<void> _loadAliases() async {
    try {
      final al = await RecorderAliases.load();
      if (mounted) setState(() => _aliases = al);
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    Recorder.foreground(state == AppLifecycleState.resumed);
    webPerf.onLifecycle(state);
    _health?.foreground(state == AppLifecycleState.resumed);
    if (state == AppLifecycleState.resumed) {
      unawaited(_readEntries());
      _consumePendingLink();
      _slices();
      debugServer.resume();
      if (_signedIn) {
        unawaited(_refreshBoundRecorderName().then((_) => _refreshWidgetData(force: true)));
      }
      // Reload only the currently visible tab right away if iOS dropped it or its load was unsettled;
      // background tabs reload lazily when the user switches to them.
      if (page < webs.length && _signedIn) {
        final w = webs[page];
        if (w != null && dropped.remove(w)) {
          setState(() => loads[page].terminated());
          _load(page, trigger: 'resume_reload');
        } else if (w != null && loads[page].unsettled) {
          _retry(page);
        }
      }
      // Also reload any active non-tab modal WebViews (e.g. /me opened from Me tab) reclaimed in the background.
      final modalDropped = dropped.where((c) => !webs.contains(c)).toList();
      for (final c in modalDropped) {
        dropped.remove(c);
        final reload = _modalReloads.remove(c);
        if (reload != null) {
          reload();
        } else {
          c.reload();
        }
      }
      if (_signedIn && loads.any((w) => w.loaded)) {
        unawaited(_syncPageEtag(reloadOnChange: true));
      }
    }
    if (state == AppLifecycleState.paused) {
      _prewarmTimer?.cancel();
      Recorder.listen(false);  // listening is for the app in front only
    }
  }

  /// Drop the previous account's cached recorder details and any outstanding fast-transfer timer.
  void resetRecorderView() {
    _cancelPause();
    _pauseSeconds = 300;
    fast?.cancel();
    fast = null;
    if (!mounted) return;
    setState(() {
      status = fakeStatus.isEmpty ? {} : cannedStatus(fakeStatus);
      stopping = false;
      note = '';
      autoStarted = DateTime(2000);
    });
  }

  /// The views of /me the server says its pages know, for the session that asked. Not known: `records`, which every
  /// server shows (the whole page where even that is unknown).
  (int, Set<String>) _webViews = (-1, const {});
  final _commands = DeviceCommands();
  final _bridges = Expando<NativeBridge>();
  Timer? _micPause;
  int _micPauseUntil = 0, _pauseSeconds = 300;

  void _cancelPause() {
    _micPause?.cancel();
    _micPause = null;
  }

  Widget _webSurface(WebViewController controller) => Listener(
    onPointerUp: (_) => _bridges[controller]?.tap(_boundRecorderName),
    child: WebViewWidget(controller: controller),
  );
  String get _owner => settings == null ? '' : _ownerKeyFor(settings!, _activeMode, _currentSession()) ?? '';
  int _extensionsGeneration = -1;
  ClientExtensions _config = const ClientExtensions();
  ClientExtensions get _extensions => _extensionsGeneration == _sessionGen && _signedIn ? _config : const ClientExtensions();
  (int, String)? _dismissed;
  bool _knowsView(String view) => _webViews.$1 == _sessionGen && _webViews.$2.contains(view);

  int? _fetchingConfig;
  bool _identityMismatch = false;

  /// Ask the server for piece lengths; a running recorder switches to them at its next piece.
  Future<void> _slices() async {
    final s = settings;
    if (s == null || !_signedIn) return;
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen && identical(settings, s) && _signedIn;
    webPerf.configure(server: s.server, auth: s.token, appVer: version);
    if (_fetchingConfig == generation) return;
    _fetchingConfig = generation;
    try {
      var offline = false;
      (Map<String, dynamic>?, int)? pendingCaptureUpload;
      final got = await Slices.fetch(s, stillCurrent: current, onUnreachable: () => offline = true,
          onIdentity: (_) {
            if (current()) unawaited(_sessions.syncRecorder(s));
          },
          onIdentityMismatch: () {
            if (current()) {
              unawaited(Recorder.pauseUpload(reason: 'identityChanged'));
              if (mounted) {
                setState(() {
                  _identityMismatch = true;
                  status = {
                    ...status,
                    'uploading': false,
                    'uploadPaused': true,
                    'note': {'code': 'uploadIdentityChanged', 'pending': status['pending'] ?? 0},
                  };
                });
              }
            }
          },
          onClientPerf: (on) => webPerf.setEnabled(on),
          onExtensions: (body) {
            final capture = body['capture_upload'];
            final pause = capture is Map ? capture['pause_s'] : null;
            if (generation == _sessionGen) _pauseSeconds = pause is int ? pause.clamp(1, 86400) : 300;
            setState(() {
              _extensionsGeneration = generation;
              _config = ClientExtensions.parse(body);
              final next = UiLayout.parse(body, _activeServer);
              final changed = !listEquals(_layout.tabs.map((t) => (t.id,t.path)).toList(),
                  next.tabs.map((t) => (t.id,t.path)).toList());
              final wasMe = page == webs.length;
              final selected = !wasMe && _layout.tabs.isNotEmpty ? _layout.tabs[page].id : null;
              _ui?.entries = _config;
              _ui?.layout = next;
              _ui?.save();
              if (changed) {
                _resetTabs();
                final index = next.tabs.indexWhere((t) => t.id == selected);
                page = wasMe ? webs.length : index < 0 ? 0 : index;
              }
            });
            _syncInterface();
            _loadActiveTab();
          },
          onCaptureUpload: (raw, reqAt) => pendingCaptureUpload = (raw, reqAt),
          onWebViews: (views) => setState(() => _webViews = (generation, views)));
      if (!current()) return;
      if (pendingCaptureUpload != null) {
        await Recorder.captureUpload(pendingCaptureUpload!.$1, requestedAtMs: pendingCaptureUpload!.$2);
      }
      if (!current()) return;
      if (got != null && running) await Recorder.slices(got);
      if (!current()) return;
      await _sessions.checkAddress(s, offline: offline, current: current,
          rebind: () => _saved(recovered: true));
    } finally {
      if (_fetchingConfig == generation) _fetchingConfig = null;
    }
  }

  bool get running => status['running'] == true;
  bool get connected => status['connected'] == true;  // the BLE recorder's link

  /// Bumped by every setState: the status sheet is a route of its own, outside this build, and rebuilds on it.
  final rev = ValueNotifier(0);
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    rev.value++;
  }

  String? _fullPath;

  void _dropFull() {
    _health?.dispose();
    _health = null;
    final previous = _full;
    _full = null;
    _fullPath = null;
    if (previous == null) return;
    _managedModals.remove(previous);
    previous.runJavaScript("window.dispatchEvent(new Event('app-hidden'))").ignore();
  }

  void _chooseInterface(bool web, [WebFailure? reason]) {
    _ui?.choice = web;
    _ui?.save();
    _syncInterface();
    _loadActiveTab();
    if (reason != null) {
      final l = AppLocalizations.of(context);
      _showSnack(switch (reason) {
        WebFailure.timeout => l.webTimeout,
        WebFailure.outside => l.webOutOfScope,
        WebFailure.load => l.webLoadFailed,
      });
    }
  }

  void _syncInterface() {
    final path = _ui?.web(_webAvailable) == true ? _layout.fullscreen : null;
    if (path == _fullPath) return;
    _dropFull();
    if (path == null) {
      setState(() {});
      return;
    }
    final selected = page;
    _resetTabs();
    page = selected;
    final generation = _sessionGen;
    final uri = _url(path);
    late final WebHealth health;
    bool current() => mounted && _signedIn && generation == _sessionGen && identical(health, _health);
    health = WebHealth(() async {
      final web = _full;
      if (!current() || web == null) return false;
      final url = await web.currentUrl();
      if (!current() || url == null || url.isEmpty) return false;
      if (!strictOrigin(url, _activeServer) && !_inlineDocument(url)) {
        health.fail(WebFailure.outside);
        return false;
      }
      return await web.runJavaScriptReturningResult(visibleDocument) == true;
    }, (reason) {
      if (current()) _chooseInterface(false, reason);
    });
    _health = health;
    _fullPath = path;
    health.started(uri);
    health.foreground(WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);
    if (!strictOrigin(uri.toString(), _activeServer)) return health.fail(WebFailure.outside);
    try {
      final web = _web(modalLoad: WebLoad(), modalUrl: uri, modalActive: current,
          modalVisible: () => current() && ModalRoute.of(context)?.isCurrent == true,
          serverOnly: true, health: health);
      setState(() => _full = web);
      unawaited(() async {
        try {
          await _ensureUa(web);
          if (!current()) return;
          if (ua != null) await web.setUserAgent('$ua AllDayRecFullscreen/1');
          if (!current()) return;
          await _applyWebViewCookies(_currentSession());
          if (!current()) return;
          final target = _url(path);
          if (!strictOrigin(target.toString(), _activeServer)) return health.fail(WebFailure.outside);
          health.started(target);
          await web.loadRequest(target, headers: _adapter.webViewHeaders(_currentSession()));
        } catch (_) {
          health.fail(WebFailure.load);
        }
      }());
    } catch (_) {
      health.fail(WebFailure.load);
    }
  }

  bool get _recordingWarning =>
      status['error'] != null || status['note'] != null || status['micRecovery'] != null || note.isNotEmpty ||
      (ble && bleRepairCandidate(status, boundName: _boundRecorderName) != null);

  Widget _webInterface(BuildContext context, WebViewController web) {
    final l = AppLocalizations.of(context);
    final action = recordingAction('stop', ble ? 'ble' : 'mic', status);
    final canStop = !stopping && (action == RecordingAction.stopMic || action == RecordingAction.stopBean);
    final board = ble && ((status['hw'] as Map?)?['name'] ?? status['tag'] ?? '').toString().startsWith('LR-');
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && web == _full) _chooseInterface(false);
      },
      child: Scaffold(body: SafeArea(child: Column(children: [
        Material(child: Row(children: [
          Expanded(child: Align(alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(onPressed: () => _chooseInterface(false),
              icon: const Icon(Icons.arrow_back), label: Text(l.backToApp)))),
          StatusChip(status: status, ble: ble, stopping: stopping, onPressed: _statusSheet,
              warn: _recordingWarning),
          if (board && connected)
            PauseButton(paused: pauseLeftMin(status) > 0, onDone: _pauseNote)
          else if (canStop || stopping)  // idle, a stop button reads as "recording"
            IconButton(tooltip: l.stop, icon: const Icon(Icons.stop_circle_outlined),
              color: Theme.of(context).colorScheme.error, onPressed: canStop ? () => _shortcut('stop') : null),
        ])),
        Expanded(child: KeyedSubtree(key: ObjectKey(web), child: _webSurface(web))),
      ]))),
    );
  }

  void _resetTabs() {
    _prewarmTimer?.cancel();
    for (final load in loads) {
      load.timer?.cancel();
    }
    for (final web in webs.nonNulls) {
      dropped.remove(web);
      web.runJavaScript("window.dispatchEvent(new Event('app-hidden'))").ignore();
    }
    paths = _layout.tabs.isEmpty ? defaultPaths : [for (final tab in _layout.tabs) tab.path!];
    webs = List.filled(paths.length, null);
    _tabRequested = List.filled(paths.length, false);
    _tabPaths = List.of(paths);
    loads = List.generate(paths.length, (_) => WebLoad());
    page = 0;
  }

  void _changeUiOwner(String? owner, String server) {
    final ui = _ui;
    if (ui == null) return;
    final sameOwner = owner != null && ui.owner == Settings.ownerTag(owner);
    final previous = _full;
    _dropFull();
    if (previous != null) _managedModals.add(previous);
    _managedModals.addAll(webs.nonNulls);
    if (!sameOwner) ui.clear();
    _ui = UiSession(ui.prefs, owner ?? '', server);
    _config = const ClientExtensions();
    _resetTabs();
  }

  void _deepPage(String target, String title) {
    final tab = _full == null ? tabForPath(paths, target) : null;
    if (tab == null) {
      _openWeb(title, target, serverOnly: true);
      return;
    }
    unawaited(_ensureTabLoaded(tab, path: target, trigger: 'deep_link'));
    _show(tab);
  }

  /// A tab's WebView went to another tab's page (实时's last conversation opens in 时间线): that tab shows it, and this one
  /// steps back to where it was. A page is a tab, not a place inside one.
  void _follow(int tab, String url) {
    if (!strictOrigin(url, _activeServer)) return;
    final uri = Uri.parse(url);
    final base = Uri.parse(_normalizeServer(_activeServer)).path;
    final path = uri.path.substring(base.length);
    final query = Map.of(uri.queryParameters)..remove('token');
    final target = Uri(path: path.isEmpty ? '/' : path, queryParameters: query.isEmpty ? null : query,
        fragment: uri.hasFragment ? uri.fragment : null).toString();
    if (target == paths[tab]) return;
    final to = tabForPath(paths, target) ?? (path == '/me' ? webs.length : null);
    if (to == null || to == tab) return;
    if (to < webs.length) {
      unawaited(_ensureTabLoaded(to, path: target));
    }
    _show(to);
    final c = webs[tab]!;
    c.canGoBack().then((back) {
      if (tab < webs.length && webs[tab] == c) back ? c.goBack() : c.loadRequest(_url(paths[tab]));
    });
  }

  // Also protect older servers and inline documents. WKWebView runs this in each
  // frame at document start, before a head exists. Page completion reapplies the
  // viewport after parsing (including the plugin's own document-end meta).
  static const _lockZoom = r'''
    (function lockZoom() {
      if (!document.head && document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', lockZoom, { once: true });
      }
      const root = document.documentElement;
      if (root?.style) root.style.touchAction = 'manipulation';
      if (document.head) {
        const viewport = document.querySelector('meta[name="viewport"]') ??
          document.head.appendChild(document.createElement('meta'));
        viewport.name = 'viewport';
        viewport.content = 'width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no';
      }
      if (window.__alldayrecZoomLocked) return;
      window.__alldayrecZoomLocked = true;
      const options = { capture: true, passive: false };
      for (const type of ['gesturestart', 'gesturechange', 'gestureend']) {
        document.addEventListener(type, e => e.preventDefault(), options);
      }
      document.addEventListener('touchmove', e => {
        if (e.touches.length > 1) e.preventDefault();
      }, options);
    })();
  ''';

  WebViewController _web({
    int? tab,
    WebLoad? modalLoad,
    Uri? modalUrl,
    bool serverOnly = false,
    WebHealth? health,
    VoidCallback? onModalChanged,
    ValueChanged<String>? onModalTitle,
    VoidCallback? onModalReload,
    bool Function()? modalActive,
    bool Function()? modalVisible,
  }) {
    // the web pages play audio from script (the conversation player's next window, a seek): no tap needed for that
    // the microphone for a page's getUserMedia (问 AI's hold-to-talk, /record) once the app has it: Android's WebView
    // refuses without this, iOS's would ask again for each page on top of the app's own prompt
    late final WebViewController c;
    final generation = _sessionGen;
    final adapter = _adapter;
    bool active() => mounted && generation == _sessionGen && _signedIn && identical(adapter, _adapter) &&
        (tab != null ? _full == null && tab < webs.length && identical(webs[tab], c) : modalActive?.call() == true);
    WebLoad? currentLoad() => tab != null ? (active() ? loads[tab] : null) : modalLoad;
    c = WebViewController.fromPlatformCreationParams(
        WebViewPlatform.instance is WebKitWebViewPlatform
            ? WebKitWebViewControllerCreationParams(allowsInlineMediaPlayback: true, mediaTypesRequiringUserAction: const {})
            : const PlatformWebViewControllerCreationParams(),
        onPermissionRequest: (r) async {
          final own = strictOrigin(await c.currentUrl(), settings?.server ?? '');
          final ok = own && active() && r.types.difference({WebViewPermissionResourceType.microphone}).isEmpty && mounted && await micPermission(context);
          ok && active() && strictOrigin(await c.currentUrl(), settings?.server ?? '') && active() ? r.grant() : r.deny();
        });
    c.enableZoom(false);
    c.setBackgroundColor(Colors.transparent);  // the scaffold/skeleton shows through until the page paints (no white flash)
    final p = c.platform;
    if (p is AndroidWebViewController) {
      // 4.14.1 enables built-in controls even though it hides their buttons.
      final view = android.PigeonInstanceManager.instance
          .getInstanceWithWeakReference<android.WebView>(p.webViewIdentifier)!;
      view.settings.setBuiltInZoomControls(false);
      view.settings.setDisplayZoomControls(false);
      p.setMediaPlaybackRequiresUserGesture(false);
      // a page's <input type=file> (导入录音): Android's WebView opens no picker by itself (iOS's does)
      p.setOnShowFileSelector((s) => Recorder.pickFiles(s.mode == FileSelectorMode.openMultiple, s.acceptTypes));
    }
    if (p is WebKitWebViewController) {
      const MethodChannel('live_record/webview').invokeMethod<void>('lockZoom', [p.webViewIdentifier, _lockZoom]);
      p.setInspectable(true);  // Safari's Develop menu on a Mac the phone trusts
      p.setAllowsBackForwardNavigationGestures(true);  // iOS: swipe from the left edge = back
    }
    if (ua != null) c.setUserAgent(ua);
    final owner = _owner;
    bool visible() => active() && owner == _owner && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
        (tab == null ? modalVisible?.call() == true : page == tab && ModalRoute.of(context)?.isCurrent == true);
    final native = NativeBridge(
      visible: visible, state: _bridgeState, control: _control,
      server: _activeServer, owner: owner, active: () => active() && owner == _owner, currentUrl: c.currentUrl,
      evaluate: c.runJavaScriptReturningResult, reply: c.runJavaScript, commands: _commands,
      confirm: (device, op, args) => confirmCommand(context, device, op, args),
      offline: () => _showSnack(AppLocalizations.of(context).commandOffline),
      scan: (hint) async {
        String? cameraError;
        final result = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => QrScanPage(
          returnText: true, hint: hint, onCameraError: (error) => cameraError = error,
        )));
        // Album decoding is still available if camera access was denied.
        if (result == null && cameraError != null) throw PlatformException(code: cameraError!);
        return result;
      },
    );
    _bridges[c] = native;
    WebSessionBridge? bridge;
    if (adapter.mode == AuthMode.managed && _signedIn && (tab != null || modalLoad != null)) {
      if (modalLoad != null) _managedModals.add(c);
      bridge = WebSessionBridge(
        sessions: _sessions,
        adapter: adapter,
        active: active,
        currentUrl: c.currentUrl,
        evaluate: c.runJavaScriptReturningResult,
        reply: c.runJavaScript,
      );
      c.addJavaScriptChannel('AllDayRecSession', onMessageReceived: (m) {
        final load = currentLoad();
        load?.beginInPageRefresh();
        bridge!.receive(m.message).whenComplete(() => load?.endInPageRefresh()).ignore();
      });
    }
    return c
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      // Keep the WebView HTTP cache intact across launches: index.html uses no-cache + ETag (304) and
      // hashed /assets/* are immutable. Cache, cookies and snapshots are cleared only on server/account switch or logout.
      // the app's own pages from a page's button (web lib/app.ts openNative)
      ..addJavaScriptChannel('AllDayRecBridge', onMessageReceived: (m) => native.receive(m.message).ignore())
      ..addJavaScriptChannel('AllDayRec', onMessageReceived: (m) async {
        if (!strictOrigin(await c.currentUrl(), settings?.server ?? '') || !active()) return;
        if (m.message.startsWith('title:')) {
          if (onModalTitle != null) {
            onModalTitle(m.message.substring(6));
            c.runJavaScript("document.documentElement.classList.add('native-title')").ignore();
          }
          return;
        }
        if (visible()) _native(m.message);
      })
      ..addJavaScriptChannel('AllDayRecPerf', onMessageReceived: (m) async {
        if (tab != null && strictOrigin(await c.currentUrl(), settings?.server ?? '') && active()) {
          webPerf.onWebMessage(tab, _tabPaths[tab], m.message);
        }
      })
      // the web page hides its own navigation in the app: it reads ua; an older server's page only Android's own mark
      ..setNavigationDelegate(NavigationDelegate(
          onHttpError: bridge == null && health == null ? null : (error) async {
            if (health != null) {
              if (active()) health.httpError(error.response?.statusCode, error.request?.uri ?? error.response?.uri);
              return;
            }
            if (error.response?.statusCode != 401 || !active()) return;
            final rawTarget = error.request?.uri ?? error.response?.uri;
            // Android's onReceivedHttpError fires for subresources without isForMainFrame:
            // reject /api/ and /assets/ before touching WebLoad.
            if (rawTarget != null && !_isTrustedDocumentUri(rawTarget)) return;
            final wLoad = currentLoad();
            final loadSeq = wLoad?.loadSeq;
            final fallbackDoc = tab != null ? _url(_tabPaths[tab]) : modalUrl;
            final currentStr = await c.currentUrl();
            if (!active() || !identical(currentLoad(), wLoad) || (wLoad != null && wLoad.loadSeq != loadSeq)) return;
            final currentUri = (currentStr != null && currentStr.isNotEmpty) ? Uri.tryParse(currentStr) : null;
            final Uri? target;
            if (rawTarget != null) {
              // Require non-null URI to match the current main document so subresources can never hijack the tab.
              // A request carries no fragment (/connect#ai): compare without, reload with it.
              final doc = currentUri ?? fallbackDoc;
              if (!_isTrustedDocumentUri(doc) || rawTarget.removeFragment() != doc!.removeFragment()) return;
              target = doc;
            } else {
              // iOS WKWebView 3.27.0 omits both request and response.uri on HTTP errors:
              // fall back to the tab's trusted main document URL, or its tab path if uncommitted.
              if (_isTrustedDocumentUri(currentUri)) {
                target = currentUri;
              } else if (_isTrustedDocumentUri(fallbackDoc)) {
                target = fallbackDoc;
              } else {
                return;
              }
            }
            if (target == null) return;
            final tokenBefore = wLoad?.loadedToken ?? _lastWrittenCookieToken;
            wLoad?.httpAuthError(target);
            final before = _currentSession();
            final alreadyRenewed = tokenBefore != null &&
                before.accessToken.isNotEmpty &&
                before.accessToken != tokenBefore;
            var retried = alreadyRenewed ? true : await bridge!.retryDocument(target);
            if (!active() || !identical(currentLoad(), wLoad) || (wLoad != null && wLoad.loadSeq != loadSeq)) return;
            if (!retried && currentUri == null && rawTarget == null &&
                (wLoad == null || wLoad.claimProvisionalRefresh(target))) {
              retried = await _sessions.refreshWeb(adapter, generation, target.toString());
              if (!active() || !identical(currentLoad(), wLoad) || (wLoad != null && wLoad.loadSeq != loadSeq)) return;
            }
            final latest = _currentSession();
            final renewed = retried ||
                (tokenBefore != null &&
                    latest.accessToken.isNotEmpty &&
                    latest.accessToken != tokenBefore);
            if (!renewed || latest.accessToken.isEmpty) return;
            if (wLoad != null && !wLoad.claimAutoReload(latest.accessToken)) return;
            await _applyWebViewCookies(latest).catchError((Object _) {});
            if (!active() || !identical(currentLoad(), wLoad) || (wLoad != null && wLoad.loadSeq != loadSeq)) return;
            final current = _currentSession();
            final headers = adapter.webViewHeaders(current);
            if (headers.isEmpty) {
              await c.loadRequest(target);
            } else {
              await c.loadRequest(target, headers: headers);
            }
          },
          onNavigationRequest: (r) {
            final wLoad = currentLoad();
            if (!active()) return NavigationDecision.prevent;
            void blocked() {
              wLoad?.blocked();
              if (tab != null && mounted) {
                _failed(tab);
              } else {
                onModalChanged?.call();
              }
            }

            if (_inlineDocument(r.url)) return NavigationDecision.navigate;
            if (serverOnly && !strictOrigin(r.url, _activeServer)) {
              if (health != null) {
                if (r.isMainFrame) health.fail(WebFailure.outside);
                return NavigationDecision.prevent;
              }
              if (active() && wLoad?.loaded == true) {
                navigation(r, _activeServer, (u) async {
                  // NavigationRequest has no gesture flag. Match a trusted link tap
                  // in the top document, never a redirect or a frame navigation.
                  try {
                    final tapped = await c.runJavaScriptReturningResult(
                        'window.__alldayrecLinkTap?.(${jsonEncode(u)}) === true');
                    if (tapped == true && active() && strictOrigin(await c.currentUrl(), settings?.server ?? '') && active()) {
                      await Recorder.open(u);
                    }
                  } catch (_) {
                    // The document may already have gone away.
                  }
                });
              } else if (r.isMainFrame && wLoad != null) {
                blocked();
              }
              return NavigationDecision.prevent;
            }
            // A redirect can fail before the next onPageStarted.
            if (health != null && r.isMainFrame) health.started(Uri.parse(r.url));
            return navigation(r, settings?.server ?? '', (u) => Recorder.open(u).ignore(),
                loaded: wLoad == null || wLoad.loaded, failed: blocked);
          },
          onPageStarted: (tab == null && modalLoad == null)
              ? null
              : (u) {
                  if (!active()) return;
                  if (health != null) {
                    if (!_inlineDocument(u) && !strictOrigin(u, _activeServer)) return health.fail(WebFailure.outside);
                    health.started(Uri.parse(u));
                  }
                  native.started();
                  bridge?.started(u);
                  currentLoad()?.started(u);
                  if (tab != null) {
                    webPerf.onPageStarted(tab, u.isEmpty ? _tabPaths[tab] : u,
                        evalJs: (js) => c.runJavaScript(js).ignore());
                  }
                },
          onPageFinished: (u) {
            if (!active()) return;
            c.runJavaScript(_lockZoom).ignore();
            if (strictOrigin(u, _activeServer)) c.runJavaScript(native.installClick()).ignore();
            if (health != null && !_inlineDocument(u) && !strictOrigin(u, _activeServer)) return health.fail(WebFailure.outside);
            c.runJavaScript(health == null ? "document.documentElement.classList.add('in-app')"
                : "document.documentElement.classList.remove('in-app')").ignore();
            if (serverOnly && strictOrigin(u, _activeServer)) {
              c.runJavaScript('''
                (() => {
                  if (window.__alldayrecLinkTap) return;
                  let href, until;
                  document.addEventListener('click', e => {
                    if (!e.isTrusted) return;
                    href = e.target.closest?.('a[href]')?.href;
                    until = performance.now() + 2000;
                  }, true);
                  window.__alldayrecLinkTap = url => {
                    if (href !== url || performance.now() > until) return false;
                    href = null;
                    return true;
                  };
                })();
              ''').ignore();
            }
            if (tab != null) {
              webPerf.onPageFinished(tab, u.isEmpty ? _tabPaths[tab] : u,
                  failed: loads[tab].failed, evalJs: (js) => c.runJavaScript(js).ignore());
              if (mounted) {
                setState(() => loads[tab].finished());
                _onTabFinished(tab);
              }
            } else if (modalLoad != null) {
              modalLoad.finished();
              onModalChanged?.call();
            }
          },
          onWebResourceError: (e) {
            if (!active()) return;
            final wLoad = currentLoad();
            final mainFailed = wLoad != null && wLoad.error(e);
            if (health != null && (mainFailed || e.errorType == WebResourceErrorType.webContentProcessTerminated)) {
              return health.fail(WebFailure.load);
            }
            if (tab != null) {
              webPerf.onWebResourceError(tab, _tabPaths[tab], e, mainFrameFailed: mainFailed && mounted);
            }
            if (mainFailed) {
              if (tab != null && mounted) return _failed(tab);
              onModalChanged?.call();
              return;
            }
            // iOS ended the page's web process (memory, or idle for hours): show native skeleton and
            // reload immediately if visible in front, else defer until visible / resumed.
            if (e.errorType != WebResourceErrorType.webContentProcessTerminated) return;
            final fg = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
            if (tab != null) webPerf.onProcessTerminated(tab, _tabPaths[tab], inForeground: fg && page == tab);
            if (tab != null && mounted) {
              setState(() => loads[tab].terminated());
              if (fg && page == tab) {
                _load(tab, trigger: 'reload');
              } else {
                dropped.add(c);
              }
              return;
            }
            if (modalLoad != null) {
              modalLoad.terminated();
              onModalChanged?.call();
            }
            if (fg) {
              if (onModalReload != null) {
                onModalReload();
              } else {
                c.reload();
              }
            } else {
              dropped.add(c);
              if (onModalReload != null) _modalReloads[c] = onModalReload;
            }
          },
          onUrlChange: (u) {
            if (!active() || u.url == null || _inlineDocument(u.url!)) return;
            if (serverOnly && !strictOrigin(u.url, _activeServer)) {
              health?.fail(WebFailure.outside);
              return;
            }
            if (tab != null) _follow(tab, u.url!);
          }));
  }

  Uri _url(String path) {
    final session = _currentSession();
    return _adapter.webViewUri(session.copyWith(server: _normalizeServer(session.server)), path);
  }

  Future<void> _applyWebViewCookies(AccountSession session) => _sessions.serialize(() async {
    if (_sessions.owns(session)) await _writeCookies(session);
  });

  Future<void> _writeCookies(AccountSession session) async {
    if (WebViewPlatform.instance == null) return;
    final cookies = _adapter.webViewCookies(session);
    if (cookies.isEmpty) return;
    final mgr = WebViewCookieManager();
    for (final c in cookies) {
      await mgr.setCookie(WebViewCookie(name: c.name, value: c.value, domain: c.domain, path: c.path));
    }
    _lastWrittenCookieToken = session.accessToken;
  }

  Future<void> _ensureUa(WebViewController probe) {
    if (ua != null) return Future.value();
    return _uaFuture ??= () async {
      // the system's own (iOS reads it from a script in the page): without it, no mark rather than tabs that never load.
      // '' not null on a timeout: Android's future is a Future<String>, so a null from catchError throws (and no tab loads)
      final base = await probe.getUserAgent().timeout(const Duration(seconds: 3)).catchError((_) => '');
      if (base != null && base.isNotEmpty) {
        ua = '$base AllDayRecApp/${await Recorder.version()} (${defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android'})'
            '${reportEmail.isEmpty ? '' : ' AllDayRecReport/${Uri.encodeComponent(reportEmail)}'}';  // web lib/app.ts reportOf
      }
    }().whenComplete(() => _uaFuture = null);
  }

  void _loadActiveTab() {
    if (!_signedIn) return;
    if (_full != null) return;
    final initial = page < paths.length ? page : null;
    if (initial != null) unawaited(_ensureTabLoaded(initial, trigger: 'cold_start'));
  }

  Future<void> _ensureTabLoaded(int tab, {String? path, String trigger = 'tab_switch'}) async {
    if (!_signedIn || tab < 0 || tab >= webs.length || WebViewPlatform.instance == null) return;
    if (path == null && _tabRequested[tab]) return;
    final gen = _sessionGen;
    final targetPath = path ?? paths[tab];
    _tabRequested[tab] = true;
    _tabPaths[tab] = targetPath;
    final w = webs[tab] ??= _web(tab: tab, serverOnly: true);
    dropped.remove(w);  // explicit navigation supersedes any deferred reload
    if (mounted) setState(() {});
    await _ensureUa(w);
    if (!mounted || gen != _sessionGen || tab >= webs.length || webs[tab] != w || _tabPaths[tab] != targetPath) return;
    if (ua != null) w.setUserAgent(ua);
    loads[tab].timer?.cancel();
    if (path == null || !loads[tab].loaded) {
      loads[tab] = WebLoad();
    } else {
      loads[tab].authErrorTarget = null;
    }
    webPerf.onTrigger(tab, targetPath, trigger, visible: tab == page && trigger != 'prewarm');
    final session = _currentSession();
    await _applyWebViewCookies(session).catchError((Object _) {});
    if (!mounted || gen != _sessionGen || tab >= webs.length || webs[tab] != w || _tabPaths[tab] != targetPath) return;
    final current = _currentSession();
    loads[tab].loadedToken = current.accessToken;
    final target = _url(targetPath);
    if (!strictOrigin(target.toString(), _activeServer)) return _failed(tab);
    w.loadRequest(target, headers: _adapter.webViewHeaders(current));
    if (mounted) setState(() {});
  }

  void _onTabFinished(int tab) {
    if (_pageEtag == null) unawaited(_syncPageEtag(reloadOnChange: false));
    _schedulePrewarm();
  }

  void _schedulePrewarm() {
    if (!_signedIn || _layout.tabs.isNotEmpty || _full != null || _prewarmTimer?.isActive == true) return;
    final inFront = WidgetsBinding.instance.lifecycleState != AppLifecycleState.paused;
    final next = TabLoadPolicy.nextPrewarmTab(_tabRequested, activePage: page, inForeground: inFront);
    if (next == null) return;
    final gen = _sessionGen;
    _prewarmTimer = Timer(prewarmDelay, () {
      if (!mounted || gen != _sessionGen || !_signedIn) return;
      final stillFront = WidgetsBinding.instance.lifecycleState != AppLifecycleState.paused;
      final target = TabLoadPolicy.nextPrewarmTab(_tabRequested, activePage: page, inForeground: stillFront);
      if (target != null) unawaited(_ensureTabLoaded(target, trigger: 'prewarm'));
    });
  }

  Future<void> _syncPageEtag({required bool reloadOnChange}) async {
    final s = settings;
    if (s == null || !_signedIn) return;
    final gen = _sessionGen;
    final next = await probePageEtag(s.server, s.token, currentEtag: _pageEtag);
    if (!mounted || gen != _sessionGen || next == null) return;
    final had = _pageEtag != null;
    _pageEtag = next;
    if (!reloadOnChange || !had) return;
    // Server deployed a new frontend: reload the visible tab now and mark other loaded tabs to reload on visit.
    for (var i = 0; i < webs.length; i++) {
      final w = webs[i];
      if (w == null || !loads[i].loaded) continue;
      loads[i].terminated();
      if (i == page) {
        _load(i, trigger: 'etag_reload');
      } else {
        dropped.add(w);
      }
    }
    if (mounted) setState(() {});
  }

  /// Clear WebView HTTP cache, cookies, localStorage and web snapshots on server change, account switch, or logout.
  Future<void> _clearWebSession() async {
    _prewarmTimer?.cancel();
    _prewarmTimer = null;
    _pageEtag = null;
    _lastWrittenCookieToken = null;
    dropped.clear();
    _modalReloads.clear();
    Future<void> disconnect(WebViewController w) => w
        .runJavaScript("try{window.__alldayrecDisconnectSession?.();window.__alldayrecClearSnapshots?.();localStorage.clear();sessionStorage.clear();}catch(_){}")
        .timeout(const Duration(milliseconds: 300))
        .catchError((_) {});
    final pages = <WebViewController>{..._managedModals};
    _managedModals.clear();
    WebViewController? cleaner;
    for (var i = 0; i < webs.length; i++) {
      loads[i].timer?.cancel();
      loads[i] = WebLoad();
      _tabRequested[i] = false;
      _tabPaths[i] = paths[i];
      final w = webs[i];
      if (w != null) {
        cleaner ??= w;
        pages.add(w);
      }
      webs[i] = null;
    }
    if (WebViewPlatform.instance == null) return;
    await Future.wait(pages.map(disconnect));
    final target = cleaner ?? _web();
    await target.clearCache().catchError((_) {});
    await target.clearLocalStorage().catchError((_) {});
    await WebViewCookieManager().clearCookies().catchError((_) => false);
  }

  /// A page's button for one of the app's own pages (web lib/app.ts openNative): add-recorder, record (this phone's
  /// microphone starts, if it is the source, and the status panel opens on it), account, data or settings.
  Future<void> _native(String page) async {
    if (!mounted || settings == null) return;
    if (page == 'add-recorder') {
      final bound = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => const AddRecorderPage()));
      if (bound == true) {
        await _syncDevices();
        await _refreshBoundRecorderName();
      }
    } else if (page == 'record') {
      if (!_micRunning) await _startMic();
      if (mounted) _statusSheet();
    } else if (page.startsWith('share-audio:')) {  // share-audio:<conversation id>:<m4a|wav>
      final i = page.lastIndexOf(':');
      await _shareAudio(page.substring('share-audio:'.length, i), page.substring(i + 1));
    }
  }

  bool _sharing = false;  // one 导出音频 at a time: each starts by clearing the last one's file
  AudioProgress? _shareProgress;
  Timer? _shareTick;
  http.Client? _shareClient;

  /// Stops the 导出音频 under way: its wait, its request and the snack bar's state.
  void _cancelShare() {
    _shareTick?.cancel();
    _shareClient?.close();
    _shareProgress?.dispose();
    _shareTick = null;
    _shareClient = null;
    _shareProgress = null;
  }

  /// 导出音频 from a page that cannot share a file itself (web lib/export.ts audioWay: Android, iOS over http): the
  /// conversation's audio from the server with the app's token, into the cache under the server's name for it, then the
  /// system share sheet. A snack bar says it is coming: the seconds while the server generates the file, then the MB
  /// that came of the total; and when it failed, also after 15 minutes without the whole file. The sheet answers as it
  /// opens while the app shared to may still be reading the file: it goes at the next export.
  Future<void> _shareAudio(String id, String fmt) async {
    if (_sharing || !mounted || (fmt != 'm4a' && fmt != 'wav')) return;
    _sharing = true;
    final l = AppLocalizations.of(context), bar = ScaffoldMessenger.of(context), got = _shareProgress = AudioProgress();
    bar.showSnackBar(SnackBar(behavior: SnackBarBehavior.floating, duration: const Duration(minutes: 16), content: ListenableBuilder(
        listenable: got, builder: (_, _) => Text(got.text(l)))));
    final tick = _shareTick = Timer.periodic(const Duration(seconds: 1), (_) => got.tick());
    final client = _shareClient = http.Client();
    try {
      final dir = Directory('${await Recorder.cacheDir()}/share');
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      dir.createSync(recursive: true);
      final file = await () async {  // closing the client on a timeout ends the download under way
        final r = await client.send(http.Request('GET', Uri.parse('${settings!.server}/api/conversation/${Uri.encodeComponent(id)}/audio?fmt=$fmt'))
          ..headers['Authorization'] = 'Bearer ${settings!.token}');
        if (r.statusCode != 200) throw HttpException('${r.statusCode}');
        got.received(r.contentLength);
        tick.cancel();
        final name = RegExp(r'filename="([\w.-]+)"').firstMatch(r.headers['content-disposition'] ?? '')?.group(1) ?? 'AllDayRec.$fmt';
        final file = File('${dir.path}/$name'), sink = file.openWrite();
        try {
          await for (final x in r.stream) {
            sink.add(x);
            got.add(x.length);
          }
        } finally {
          await sink.close();
        }
        return file;
      }().timeout(const Duration(minutes: 15));  // web lib/export.ts AUDIO_TIMEOUT_MS
      if (!mounted) return;
      bar.hideCurrentSnackBar();
      await Recorder.share(file.path, fmt == 'wav' ? 'audio/wav' : 'audio/mp4');
    } catch (e) {
      if (!mounted) return;
      bar.hideCurrentSnackBar();
      bar.showSnackBar(SnackBar(behavior: SnackBarBehavior.floating,
          content: Text(e is HttpException && e.message == '413' ? l.audioTooLong : l.audioFailed)));
    } finally {
      tick.cancel();
      if (identical(_shareTick, tick)) _shareTick = null;
      if (identical(_shareClient, client)) {
        client.close();
        _shareClient = null;
      }
      if (identical(_shareProgress, got)) _shareProgress = null;
      got.dispose();
      _sharing = false;
    }
  }

  /// A tab's load failed: its cover shows, and it is tried again after a while (if still failed and in front then).
  void _failed(int i) {
    final w = loads[i];
    setState(() {});
    w.timer?.cancel();
    final wait = w.nextRetry();
    if (wait == null) return;
    w.timer = Timer(wait, () {
      if (mounted && w == loads[i] && w.due(WidgetsBinding.instance.lifecycleState)) _load(i);
    });
  }

  /// Refresh, a tap on the cover, coming back to the front: loaded again, the retries by itself afresh.
  void _retry(int i, {bool userInitiated = false}) {
    if (webs[i] == null) {
      unawaited(_ensureTabLoaded(i));
      return;
    }
    loads[i].timer?.cancel();
    loads[i].attempts = 0;
    if (userInitiated) setState(() => loads[i].retrying());
    unawaited(_load(i));
  }

  Future<void> _load(int i, {String trigger = 'retry'}) async {
    final w = webs[i];
    if (w == null || !_signedIn) return;
    final gen = _sessionGen;
    webPerf.onTrigger(i, _tabPaths[i], trigger);
    final session = _currentSession();
    await _applyWebViewCookies(session).catchError((Object _) {});
    if (!mounted || gen != _sessionGen || !_signedIn || i >= webs.length || !identical(webs[i], w)) return;
    final current = _currentSession();
    final headers = _adapter.webViewHeaders(current);
    final target = _url(_tabPaths[i]);
    if (!strictOrigin(target.toString(), _activeServer)) return _failed(i);
    void fromStart() {
      loads[i].loadedToken = current.accessToken;
      if (headers.isEmpty) {
        w.loadRequest(target);
      } else {
        w.loadRequest(target, headers: headers);
      }
    }
    if (loads[i].authErrored) {
      fromStart();
    } else {
      loads[i].load(reload: w.reload, fromStart: fromStart);
    }
  }

  /// One of 我的's entries, over the bottom bar; back (the key or the app bar's arrow) comes back to 我的.
  void _open(String title, Widget body) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => Scaffold(appBar: AppBar(title: Text(title)), body: body)));

  /// A web page (待办, 收藏与记忆, 处理进度...) in a WebView of its own, there while open;
  /// back (the key or the app bar's arrow) closes a dialog on the page, then goes through its history, as in the tabs' WebViews.
  Future<void> _openWeb(String title, String path, {bool serverOnly = false}) async {
    final generation = _sessionGen;
    await _applyWebViewCookies(_currentSession()).catchError((Object _) {});
    if (!mounted || !_signedIn || generation != _sessionGen) return;
    final modalUri = _url(path);
    if (serverOnly && (!localPath(path) || !strictOrigin(modalUri.toString(), _activeServer))) return;
    var open = true;
    final label = ValueNotifier(title);
    await Navigator.push<void>(context, MaterialPageRoute(builder: (routeContext) => Scaffold(
      appBar: AppBar(title: ValueListenableBuilder<String>(
        valueListenable: label,
        builder: (_, value, _) => Text(value),
      )),
      body: _ModalWebPage(
        surface: _webSurface,
        createController: (load, onChanged, onReload) => _web(
          onModalTitle: (value) => label.value = value.isEmpty || reservedTitle(value) ? title : value,
          modalLoad: load,
          modalUrl: modalUri,
          serverOnly: serverOnly,
          modalActive: () => open,
          modalVisible: () => open && routeContext.mounted && ModalRoute.of(routeContext)?.isCurrent == true,
          onModalChanged: onChanged,
          onModalReload: onReload,
        ),
        url: modalUri,
        headers: () => mounted && _signedIn && generation == _sessionGen ? _adapter.webViewHeaders(_currentSession()) : null,
        closeDialog: _closeDialog,
        onDisposeController: (c) {
          open = false;
          _managedModals.remove(c);
          dropped.remove(c);
          _modalReloads.remove(c);
        },
      ),
    )));
    open = false;
    label.dispose();
  }

  String? _ownerKeyFor(Settings s, AuthMode mode, AccountSession? session) => Settings.glanceOwnerKey(
        server: s.server,
        accountId: mode == AuthMode.managed ? session?.accountId : null,
        token: mode == AuthMode.selfHosted ? s.token : null,
        authMode: mode.name,
      );

  /// Synchronizes native `glance` permission and clears stale live summaries before kicking off
  /// plugin callbacks and push-token pulls asynchronously. Slow or hanging plugin listeners never
  /// block first-frame rendering or account switches, while still running strictly after native
  /// privacy sync and guarded by [generation].
  Future<void> _syncLiveSummaryAndTokens(Settings s, int generation, {required bool forceClear}) async {
    bool current() => mounted && generation == _sessionGen;
    if (!current()) return;
    final hasOwner = s.glanceOwner?.trim().isNotEmpty ?? false;
    final glanceEnabled = s.glance && hasOwner;
    if (s.glance != glanceEnabled) s.glance = glanceEnabled;
    // Managed uploads are write-only. Lock-screen summaries arrive by push.
    await Recorder.glance(glanceEnabled, pollTalk: _activeMode == AuthMode.selfHosted);
    if (!current()) return;
    if (forceClear || !glanceEnabled) {
      await Recorder.clearLiveSummary();
      if (!current()) return;
    }
    final deviceId = s.device;
    final appVer = version;
    unawaited(() async {
      if (!current()) return;
      await LiveSummaryPushBridge.instance.notifyGlanceChanged(glanceEnabled, stillCurrent: current);
      if (!current()) return;
      await LiveSummaryPushBridge.instance.syncFromNative(
        deviceId: deviceId,
        appVersion: appVer,
        stillCurrent: current,
      );
    }());
  }

  Future<void> _applyAdapterSession(AccountSession session) => _sessions.serialize(() async {
    final s = settings;
    final current = _adapter.currentSession;
    if (!mounted || s == null || _activeMode != AuthMode.managed || current?.accountId != session.accountId ||
        current?.server != session.server || current?.accessToken != session.accessToken ||
        current?.uploadToken != session.uploadToken) {
      return;
    }
    if (!validServer(session.server) || !session.isSignedIn) throw const FormatException('Invalid session');
    final reason = webCleanupReason(
      previousServer: _activeServer,
      previousToken: _activeToken,
      nextServer: session.server,
      nextToken: session.accessToken,
    );
    final sessionChanged = reason != WebCleanupReason.none || _sessions.accountId != session.accountId ||
        _normalizeServer(_activeServer) != _normalizeServer(session.server) ||
        _activeToken.trim() != session.accessToken.trim();
    final ownerKey = Settings.glanceOwnerKey(
      server: session.server,
      accountId: session.accountId,
      authMode: AuthMode.managed.name,
    );
    // Invalidate in-flight starts before mutating shared settings or yielding to storage.
    final ownerChanged = !_signedIn || _sessions.accountId != session.accountId || _activeServer != session.server ||
        s.glanceOwner != ownerKey;
    s.glance = ownerKey != null;
    _incoming.value = [];
    if (sessionChanged || reason != WebCleanupReason.none) {
      await _homeWidget.freezeAndClear();
    }
    _sessions.bind(null);
    resetRecorderView();
    _changeUiOwner(ownerKey, session.server);
    _activeMode = AuthMode.managed;
    s.authMode = 'managed';
    s.server = session.server;
    s.token = session.accessToken;
    s.uploadToken = session.uploadToken;
    s.glanceOwner = ownerKey;
    await s.save(persistToken: false, glanceOwner: ownerKey);
    webPerf.configure(server: s.server, auth: s.token, appVer: version);
    _sessions.bind(session);
    final generation = _sessionGen;
    if (!_sessions.owns(_adapter.currentSession)) return _clearAccount();
    await _sessions.syncRecorder(s);
    await Recorder.setSource(s.source, restore: true);
    await _homeWidget.activateSession(ownerKey);
    await _syncLiveSummaryAndTokens(s, generation, forceClear: !s.glance || ownerChanged || sessionChanged || reason != WebCleanupReason.none);
    if (!mounted || generation != _sessionGen) return;
    if (reason != WebCleanupReason.none || sessionChanged && _managedModals.isNotEmpty) {
      webPerf.setEnabled(false, persist: true);
      await _clearWebSession();
    }
    await _writeCookies(session).catchError((Object _) {});
    autoStarted = DateTime(2000);
    if (!mounted) return;
    Navigator.popUntil(context, (r) => r.isFirst);
    setState(() => page = 0);
    if (sessionChanged && _signedIn) unawaited(_checkStorage());
    unawaited(_readEntries());
    if (_signedIn && _full == null && (sessionChanged || !_tabRequested[0])) {
      unawaited(_ensureTabLoaded(0));
    }
    _slices();
    if (_signedIn) {
      unawaited(_refreshBoundRecorderName().then((_) => _refreshWidgetData(force: true)));
    }
  });

  Future<void> _handleAdapterSignedOut() => _sessions.serialize(_clearAccount);

  Future<void> _clearAccount() async {
    final s = settings;
    if (s == null) return;
    _incoming.value = [];
    _sessions.bind(null);
    _changeUiOwner(null, '');
    _boundRecorderName = null;
    await _homeWidget.freezeAndClear();
    // Detach even if the host cannot report progress or has a stuck microphone.
    try {
      final previous = await Recorder.status().timeout(const Duration(seconds: 2));
      if (running || previous['running'] == true || previous['micRecovery'] != null) {
        await Recorder.stop().timeout(const Duration(seconds: 2));
      }
    } on Exception {
      // Changing the native account below also stops any producer for the old owner.
    }
    resetRecorderView();
    await PendingCredentialSwitch.clear();
    await Recorder.account('', '', uploadToken: '');
    await Recorder.glance(false, pollTalk: false);
    await Recorder.clearLiveSummary();
    unawaited(LiveSummaryPushBridge.instance.notifyAccountCleared());
    s.server = '';
    s.token = '';
    s.uploadToken = '';
    s.serverId = null;
    s.queueOwner = null;
    s.instanceId = null;
    s.serverVerifyPub = null;
    s.glance = false;
    s.glanceOwner = null;
    _identityMismatch = false;
    _activeMode = _installedAdapter.mode;
    s.authMode = _activeMode.name;
    await s.save(persistToken: _adapter.mode == AuthMode.selfHosted);
    webPerf.configure(server: '', auth: '', appVer: version);
    webPerf.setEnabled(false, persist: true);
    await _clearWebSession();
    if (!mounted) return;
    Navigator.popUntil(context, (r) => r.isFirst);
    setState(() => page = 0);
  }

  Future<void> _saved({bool recovered = false, bool clearHalt = false}) async {
    if (!mounted) return;
    final s = settings!;
    final reason = webCleanupReason(
      previousServer: _activeServer,
      previousToken: _activeToken,
      nextServer: s.server,
      nextToken: s.token,
    );
    final sessionChanged = reason != WebCleanupReason.none ||
        _normalizeServer(_activeServer) != _normalizeServer(s.server) ||
        _activeToken.trim() != s.token.trim();
    if (_activeMode == AuthMode.selfHosted) {
      s.authMode = 'selfHosted';
    }
    if (clearHalt || recovered || sessionChanged) {
      _identityMismatch = false;
    }
    if (!validServer(s.server) || s.token.trim().isEmpty) {
      await _clearAccount();
      return;
    }
    final ownerKey = _ownerKeyFor(
      s,
      _activeMode,
      _activeMode == AuthMode.managed ? _adapter.currentSession : null,
    );
    final ownerChanged = sessionChanged || s.glanceOwner != ownerKey;
    s.glance = ownerKey != null;
    if (sessionChanged) {
      _incoming.value = [];
      _boundRecorderName = null;
      await _homeWidget.freezeAndClear();
      _sessions.bind(null);
      _changeUiOwner(ownerKey, s.server);
      resetRecorderView();
    }
    s.glanceOwner = ownerKey;
    final persist = _adapter.mode == AuthMode.selfHosted;
    await s.save(persistToken: persist, glanceOwner: ownerKey);
    webPerf.configure(server: s.server, auth: s.token, appVer: version);
    if (sessionChanged) _sessions.bind(_currentSession());
    final generation = _sessionGen;
    await _sessions.syncRecorder(s, clearHalt: clearHalt || recovered);
    await Recorder.setSource(s.source, restore: true);
    await _homeWidget.activateSession(ownerKey);
    await _syncLiveSummaryAndTokens(s, generation, forceClear: !s.glance || ownerChanged);
    if (!mounted || generation != _sessionGen) return;
    if (reason != WebCleanupReason.none || sessionChanged && _managedModals.isNotEmpty) {
      webPerf.setEnabled(false, persist: true);
      await _clearWebSession();
    }
    // Never stop running phone mic or hardware on settings save / LAN rediscovery:
    // multi-source status reports 'both' which must not be treated as a source mismatch.
    autoStarted = DateTime(2000);
    if (!mounted) return;
    Navigator.popUntil(context, (r) => r.isFirst);
    final l = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(recovered ? l.serverFound : running ? l.savedNextRecording : l.saved),
        behavior: SnackBarBehavior.floating));
    setState(() => page = 0);
    if (sessionChanged && _signedIn) unawaited(_checkStorage());
    unawaited(_readEntries());
    if (_signedIn && _full == null && (sessionChanged || !_tabRequested[0])) {
      unawaited(_ensureTabLoaded(0));
    }
    _slices();
    if (_signedIn) {
      unawaited(_refreshBoundRecorderName().then((_) => _refreshWidgetData(force: true)));
    }
  }

  /// Starts phone microphone independently without stopping any bound hardware devices.
  Future<String?> _startMic({bool checkPermission = true, bool shortcut = false, Future<bool> Function()? trusted}) async {
    _cancelPause();
    final l = AppLocalizations.of(context);
    if (!_signedIn || !settings!.hasUploadCredentials) {
      _showSnack(l.connectionRequired);
      return l.connectionRequired;
    }
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen && _signedIn && settings!.hasUploadCredentials &&
        _sessions.owns(_currentSession()) && (_activeMode != AuthMode.managed || _sessions.owns(_adapter.currentSession));
    if (checkPermission && !await micPermission(context)) {
      if (mounted) setState(() => note = l.noMicPermission);
      return l.noMicPermission;
    }
    if (shortcut && current()) await waitForMicForeground();
    if (!current()) return l.connectionRequired;
    if (shortcut && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return l.shortcutForeground;
    note = '';
    try {
      final s = settings!;
      (Map<String, dynamic>?, int)? pendingCaptureUpload;
      final slices = shortcut
          ? await Slices.cached()
          : await Slices.fetch(
              s,
              stillCurrent: current,
              onCaptureUpload: (raw, reqAt) => pendingCaptureUpload = (raw, reqAt),
            ) ?? await Slices.cached();
      if (!current()) return l.connectionRequired;
      if (pendingCaptureUpload != null) {
        await Recorder.captureUpload(pendingCaptureUpload!.$1, requestedAtMs: pendingCaptureUpload!.$2);
        if (!current()) return l.connectionRequired;
      }
      if (trusted != null && !await trusted()) return l.shortcutUnavailable;
      final selfHosted = _activeMode == AuthMode.selfHosted && s.uploadToken.trim().isEmpty;
      await Recorder.startMic(
        server: s.server,
        token: s.token,
        uploadToken: s.uploadToken,
        accountId: _sessions.accountId,
        queueOwner: selfHosted ? s.queueOwner : null,
        instanceId: selfHosted ? s.instanceId : null,
        serverId: selfHosted ? s.serverId : null,
        pollTalk: selfHosted,
        device: s.device,
        slices: slices,
      );
      final latest = await Recorder.status();
      if (mounted && generation == _sessionGen) setState(() => status = latest);
      return null;
    } on PlatformException catch (e) {
      if (!mounted) return null;
      final msg = l.cannotStartRecording(platformText(context, e));
      setState(() => note = msg);
      return msg;
    }
  }

  /// Stops phone microphone independently without stopping any bound hardware devices.
  Future<void> _stopMic() async {
    _cancelPause();
    setState(() => stopping = true);
    try {
      await Recorder.stopMic();
      final latest = await Recorder.status();
      if (mounted) setState(() => status = latest);
    } finally {
      if (mounted) setState(() => stopping = false);
    }
  }

  /// Ensures all enabled bound hardware devices are running without touching the phone microphone.
  Future<void> _syncDevices() async {
    if (!_signedIn || settings == null || !settings!.hasUploadCredentials) return;
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen && _signedIn && settings!.hasUploadCredentials &&
        _sessions.owns(_currentSession()) && (_activeMode != AuthMode.managed || _sessions.owns(_adapter.currentSession));
    try {
      final s = settings!;
      final slices = await Slices.cached();
      if (!current()) return;
      final selfHosted = _activeMode == AuthMode.selfHosted && s.uploadToken.trim().isEmpty;
      await Recorder.syncDevices(
        server: s.server,
        token: s.token,
        uploadToken: s.uploadToken,
        accountId: _sessions.accountId,
        queueOwner: selfHosted ? s.queueOwner : null,
        instanceId: selfHosted ? s.instanceId : null,
        serverId: selfHosted ? s.serverId : null,
        pollTalk: selfHosted,
        device: s.device,
        slices: slices,
      );
      await _refreshBoundRecorderName();
      final latest = await Recorder.status();
      if (!mounted || generation != _sessionGen) return;
      // Keep legacy settings.source aligned with bound-device presence (so removing the last device
      // cleanly returns legacy callers/widgets to 'mic' and adding the first hardware aligns to 'ble').
      final rec = await Recorder.recorder();
      if (!mounted || generation != _sessionGen) return;
      final remaining = boundDeviceList(latest, rec);
      final targetLegacySource = remaining.any((d) => d['enabled'] != false) ? 'ble' : 'mic';
      if (s.source != targetLegacySource) {
        s.source = targetLegacySource;
        await s.save();
        await Recorder.setSource(targetLegacySource);
      }
      if (mounted && generation == _sessionGen) setState(() => status = latest);
      unawaited(_syncWidgetStatus(forcePush: true));
    } on PlatformException catch (e) {
      if (mounted) _showSnack(platformText(context, e));
    }
  }

  /// Toggles one bound hardware device on/off independently without stopping phone mic or other devices.
  Future<void> _setDeviceEnabled(String device, bool enabled) async {
    await Recorder.setDeviceEnabled(device, enabled);
    await _syncDevices();
  }

  /// Legacy source switch: stops only the stream being turned off, never killing both streams unconditionally.
  Future<void> _setSource(String source) async {
    _cancelPause();
    final account = settings!, generation = _sessionGen;
    await Recorder.setSource(source);
    if (!mounted || generation != _sessionGen) return;
    account.source = source;
    await account.save();
    final actual = await Recorder.status();
    if (!mounted || generation != _sessionGen) return;
    final actualSource = actual['source'];
    if (source == 'ble' && (actualSource == 'mic' || actualSource == 'both' || actual['micRecovery'] != null)) {
      await _stopMic();
    } else if (source == 'mic' && actual['running'] == true && actualSource == 'ble') {
      await _stop();
    }
    autoStarted = DateTime(2000);
    await _refreshBoundRecorderName();
    if (mounted) setState(() {});
    unawaited(_syncWidgetStatus(forcePush: true));
  }

  Future<void> _refreshBoundRecorderName() async {
    try {
      final info = await Recorder.recorder();
      _boundRecorderName = (info['name'] as String?)?.trim();
    } catch (_) {
      // Recorder info unavailable in unit test hosts without full native bridge.
    }
  }

  String _effectiveWidgetSource(Settings s) {
    if (_micRunning) return 'mic';
    if (_hasEnabledDevice) return 'ble';
    return status['devices'] is List ? 'mic' : s.source;
  }

  Future<void> _syncWidgetStatus({String? actionFeedback, bool forcePush = false}) {
    final s = settings;
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen && identical(settings, s);
    if (s == null) return Future.value();
    return _homeWidget.syncStatus(
      signedIn: _signedIn,
      source: _effectiveWidgetSource(s),
      boundName: _boundRecorderName,
      status: status,
      stillCurrent: current,
      actionFeedback: actionFeedback,
      forcePush: forcePush,
    );
  }

  Future<void> _refreshWidgetData({bool force = false}) {
    final s = settings;
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen && identical(settings, s) && _signedIn;
    if (s == null || !_signedIn) return Future.value();
    return _homeWidget.refreshFromServer(
      settings: s,
      status: status,
      boundName: _boundRecorderName,
      stillCurrent: current,
      force: force,
    );
  }

  Future<void> _handleWidgetToggle() async {
    final s = settings;
    if (s == null || !mounted) return;
    final l = AppLocalizations.of(context);
    await _refreshBoundRecorderName();
    if (!mounted) return;
    try {
      final latest = await Recorder.status();
      if (mounted) setState(() => status = latest);
    } catch (_) {}
    if (!mounted) return;
    final hw = status['hw'] is Map ? status['hw'] as Map : const {};
    final effectiveBound = (status['tag'] as String?) ?? (hw['name'] as String?) ?? _boundRecorderName;
    final effectiveSource = _effectiveWidgetSource(s);
    final decision = decideWidgetToggle(
      signedIn: _signedIn,
      source: effectiveSource,
      boundName: effectiveBound,
      connected: status['connected'] == true,
      running: effectiveSource == 'mic' ? _micRunning : status['running'] == true,
      hwRecording: hw['recording'] == true,
      paused: pauseLeftMin(status) > 0,
      snapshotSource: _homeWidget.lastSnapshot?.source,
      activeSource: status['source'] as String?,
    );
    switch (decision.kind) {
      case WidgetToggleKind.needSignIn:
        _showSnack(l.connectionRequired);
      case WidgetToggleKind.startMic:
        final err = _boundDevices.isNotEmpty ? await _startMic() : await _start();
        if (err != null) unawaited(_syncWidgetStatus(actionFeedback: err, forcePush: true));
      case WidgetToggleKind.stopMic:
        if (_boundDevices.isNotEmpty) {
          await _stopMic();
        } else {
          await _stop();
        }
        unawaited(_syncWidgetStatus(forcePush: true));
      case WidgetToggleKind.beanStart:
        try {
          await Recorder.beanControl('start', 0);
        } on PlatformException catch (e) {
          if (!mounted) return;
          final msg = platformText(context, e);
          _showSnack(msg);
          unawaited(_syncWidgetStatus(actionFeedback: msg, forcePush: true));
          return;
        }
        if (mounted) unawaited(_syncWidgetStatus(forcePush: true));
      case WidgetToggleKind.beanStop:
        try {
          await Recorder.beanControl('stop', 0);
        } on PlatformException catch (e) {
          if (!mounted) return;
          final msg = platformText(context, e);
          _showSnack(msg);
          unawaited(_syncWidgetStatus(actionFeedback: msg, forcePush: true));
          return;
        }
        if (mounted) unawaited(_syncWidgetStatus(forcePush: true));
      case WidgetToggleKind.beanResume:
        try {
          await Recorder.beanControl('resume', 0);
        } on PlatformException catch (e) {
          if (!mounted) return;
          final msg = platformText(context, e);
          _showSnack(msg);
          unawaited(_syncWidgetStatus(actionFeedback: msg, forcePush: true));
          return;
        }
        if (mounted) unawaited(_syncWidgetStatus(forcePush: true));
      case WidgetToggleKind.bleStartLink:
        final err = await _start(checkPermission: false);
        if (err != null && mounted) unawaited(_syncWidgetStatus(actionFeedback: err, forcePush: true));
      case WidgetToggleKind.blePause:
        try {
          final cu = status['captureUpload'] is Map ? status['captureUpload'] as Map : null;
          final eff = cu?['effective'] is Map ? cu!['effective'] as Map : null;
          final pauseS = (eff?['pause_s'] as num?)?.toInt() ?? 300;
          await Recorder.pause(pauseS);
        } on PlatformException catch (e) {
          if (!mounted) return;
          final msg = platformText(context, e);
          _showSnack(msg);
          unawaited(_syncWidgetStatus(actionFeedback: msg, forcePush: true));
          return;
        }
        if (mounted) unawaited(_syncWidgetStatus(forcePush: true));
      case WidgetToggleKind.bleResume:
        try {
          await Recorder.pause(0);
        } on PlatformException catch (e) {
          if (!mounted) return;
          final msg = platformText(context, e);
          _showSnack(msg);
          unawaited(_syncWidgetStatus(actionFeedback: msg, forcePush: true));
          return;
        }
        if (mounted) unawaited(_syncWidgetStatus(forcePush: true));
      case WidgetToggleKind.reject:
        final msg = switch (decision.reasonCode) {
          'beanNotConnected' => l.widgetBeanNotConnected,
          'noRecorderBound' => l.widgetNoRecorderBound,
          _ => l.widgetRecorderNotConnected,
        };
        _showSnack(msg);
        unawaited(_syncWidgetStatus(actionFeedback: msg, forcePush: true));
    }
  }

  /// Shows a tab. The page leaving stays alive and, to the browser, visible: it is told so its sound stops.
  /// Lazily loads unloaded tabs, reloads dropped tabs, or retries failed tabs without interrupting in-flight loads.
  void _show(int to) {
    if (to == page) return;
    if (page < webs.length) {
      webPerf.onTabHidden(page);
      webs[page]?.runJavaScript("window.dispatchEvent(new Event('app-hidden'))");
    }
    setState(() => page = to);
    if (to < webs.length && _signedIn) {
      final w = webs[to];
      if (w == null || !_tabRequested[to]) {
        unawaited(_ensureTabLoaded(to));
      } else if (dropped.remove(w)) {
        setState(() => loads[to].terminated());
        _load(to, trigger: 'tab_switch');
      } else if (loads[to].failed) {
        _retry(to);
      } else {
        webPerf.onTabVisible(to);
      }
    }
  }

  /// Back with a sheet or dialog open on the page (a `<dialog>`: 问 AI, a sentence's menu, /record's 离开吗) closes it, as
  /// back does in Chrome: its cancel event, then close; also one in an embedded page (/record's captions). True if one
  /// was open; a page that cannot answer within a second has none.
  Future<bool> _closeDialog(WebViewController c) async {
    try {
      final r = await c
          .runJavaScriptReturningResult("(d=>d?(d.dispatchEvent(new Event('cancel')),d.open&&d.close(),1):0)"
              "(document.querySelector('dialog[open]')||document.querySelector('iframe')?.contentDocument?.querySelector('dialog[open]'))")
          .timeout(const Duration(seconds: 1));  // a hung page must not swallow back: the arrow is the only way out
      return r == 1 || r == '1' || r == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _back() async {  // back key: a dialog on the page, then history inside its WebView, then 时间线, then leave
    final w = page < webs.length ? webs[page] : null;
    if (w != null && await _closeDialog(w)) return;
    if (w != null && await w.canGoBack()) return w.goBack();
    if (page != 0) return _show(0);
    SystemNavigator.pop();
  }

  static const _entries = MethodChannel('live_record/entries');
  final _incoming = ValueNotifier<List<SharedAudio>>([]);
  int _unclaimedCount = 0;
  bool _readingEntries = false, _readAgain = false, _showingAudio = false;

  // A ready notification is only a wakeup. Pull once after account restore
  // and on resume too, including when the engine missed the cold-start event.
  Future<void> _readEntries() async {
    if (!mounted || settings == null || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    if (_readingEntries) {
      _readAgain = true;
      return;
    }
    _readingEntries = true;
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen;
    try {
      final packet = await _entries.invokeMapMethod<String, dynamic>('take');
      if (!current() || packet == null) return;
      final command = packet['command'] as String?;
      if (command != null) await _shortcut(command);
      if (!mounted || !current()) return;
      final l = AppLocalizations.of(context);
      final failed = packet['failed'] == true;
      final directory = packet['directory'] as String?;
      if (directory == null) {
        if (failed) _showSnack(l.incomingFailed);
        return;
      }
      final owner = _signedIn ? _ownerKeyFor(settings!, _activeMode, _currentSession()) : null;
      final items = await pendingAudio(Directory(directory), owner == null ? null : Settings.importScope(owner));
      if (!current()) return;
      if (owner == null) {
        // Native providers may deliver multiple ready notifications for one share.
        // A later successful copy must not dismiss a failure still on screen.
        final message = incomingMessage(l, failed: failed, saved: items.isNotEmpty);
        if (failed) {
          _showSnack(message);
        } else if (mounted && items.length > _unclaimedCount) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message), behavior: SnackBarBehavior.floating));
        }
        _unclaimedCount = items.length;
        return;
      }
      _unclaimedCount = 0;
      if (failed) _showSnack(l.incomingFailed);
      final added = items.any((item) => !_incoming.value.any((x) => x.file.path == item.file.path));
      _incoming.value = items;
      if (added) _openIncoming();
    } on MissingPluginException {
      // A host without system entries.
    } on Exception {
      if (mounted && current()) _showSnack(AppLocalizations.of(context).incomingFailed);
    } finally {
      _readingEntries = false;
      if (_readAgain) {
        _readAgain = false;
        unawaited(_readEntries());
      }
    }
  }

  Future<void> _openIncoming() async {
    if (!_signedIn || _showingAudio || _incoming.value.isEmpty) return;
    _showingAudio = true;
    final generation = _sessionGen;
    final page = SharedAudioPage(items: _incoming, server: _activeServer, credential: () => _activeToken,
        current: () => mounted && generation == _sessionGen && _signedIn);
    try {
      await Navigator.push<void>(context, MaterialPageRoute(builder: (_) => page));
    } finally {
      _showingAudio = false;
    }
  }

  Future<void> _shortcut(String command) async {
    final l = AppLocalizations.of(context);
    if (!_signedIn) return _showSnack(l.connectionRequired);
    final generation = _sessionGen, source = settings!.source;
    bool current() => mounted && generation == _sessionGen && source == settings?.source &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    try {
      final snapshot = await Recorder.status();
      if (!current() || stopping || Recorder.hold) return _showSnack(l.shortcutUnavailable);
      final hasDevices = boundDeviceList(snapshot).isNotEmpty;
      final micActive = micStatusMap(snapshot)['running'] == true;
      final effectiveSource = micActive ? 'mic' : (boundDeviceList(snapshot).any((d) => d['enabled'] != false) ? 'ble' : source);
      switch (recordingAction(command, effectiveSource, snapshot)) {
        case RecordingAction.startMic:
          final error = hasDevices ? await _startMic(shortcut: true) : await _start(shortcut: true);
          if (error != null) _showSnack(error);
        case RecordingAction.stopMic:
          if (hasDevices) {
            await _stopMic();
            if (current() && _micRunning) _showSnack(l.shortcutUnavailable);
          } else {
            await _stop();
            if (current() && running) _showSnack(l.shortcutUnavailable);
          }
        case RecordingAction.startBean:
          await Recorder.beanControl('start', 0);
        case RecordingAction.stopBean:
          setState(() => stopping = true);
          try {
            await Recorder.beanControl('stop', 0);
          } finally {
            if (mounted) setState(() => stopping = false);
          }
        case RecordingAction.resumeBean:
          await Recorder.beanControl('resume', 0);
        case RecordingAction.resumeBoard:
          await Recorder.pause(0);
        case RecordingAction.disconnected:
          _showSnack(l.shortcutConnect);
        case RecordingAction.unsupported:
          _showSnack(l.shortcutBoard);
        case RecordingAction.unavailable:
          _showSnack(l.shortcutUnavailable);
        case RecordingAction.unchanged:
          _showSnack(command == 'start' ? l.recordingNow : l.notRecording);
      }
    } on PlatformException catch (e) {
      if (mounted && current()) _showSnack(e.code == 'notConnected' ? l.shortcutConnect : platformText(context, e));
    }
  }

  Future<String?> _start({bool checkPermission = true, bool shortcut = false, Future<bool> Function()? trusted}) async {
    _cancelPause();
    final l = AppLocalizations.of(context);
    if (!_signedIn || !settings!.hasUploadCredentials) {
      _showSnack(l.connectionRequired);
      return l.connectionRequired;
    }
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen && _signedIn && settings!.hasUploadCredentials &&
        _sessions.owns(_currentSession()) && (_activeMode != AuthMode.managed || _sessions.owns(_adapter.currentSession));
    String? blocked() {
      if (!current()) return l.connectionRequired;
      if (shortcut && settings!.source != 'mic') return l.shortcutUnavailable;
      if (shortcut && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return l.shortcutForeground;
      return null;
    }
    if (checkPermission && settings!.source == 'mic' && !await micPermission(context)) {
      if (mounted) setState(() => note = l.noMicPermission);
      return l.noMicPermission;
    }
    if (shortcut && current()) await waitForMicForeground();
    if (blocked() case final String reason) return reason;
    note = '';
    try {
      final s = settings!;
      (Map<String, dynamic>?, int)? pendingCaptureUpload;
      final slices = shortcut
          ? await Slices.cached()
          : await Slices.fetch(
              s,
              stillCurrent: current,
              onCaptureUpload: (raw, reqAt) => pendingCaptureUpload = (raw, reqAt),
            ) ?? await Slices.cached();
      if (blocked() case final String reason) return reason;
      if (pendingCaptureUpload != null) {
        await Recorder.captureUpload(pendingCaptureUpload!.$1, requestedAtMs: pendingCaptureUpload!.$2);
        if (blocked() case final String reason) return reason;
      }
      if (trusted != null && !await trusted()) return l.shortcutUnavailable;
      final selfHosted = _activeMode == AuthMode.selfHosted && s.uploadToken.trim().isEmpty;
      await Recorder.start(server: s.server, token: s.token, uploadToken: s.uploadToken, accountId: _sessions.accountId,
          queueOwner: selfHosted ? s.queueOwner : null,
          instanceId: selfHosted ? s.instanceId : null,
          serverId: selfHosted ? s.serverId : null,
          pollTalk: selfHosted,
          device: s.device, source: s.source, slices: slices);
      return null;
    } on PlatformException catch (e) {
      if (!mounted) return null;
      final msg = l.cannotStartRecording(platformText(context, e));
      setState(() => note = msg);
      return msg;
    }
  }

  void _showSnack(String message) {
    if (!mounted || message.isEmpty) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message), behavior: SnackBarBehavior.floating));
  }

  Future<void> _resumeMic() async {
    final l = AppLocalizations.of(context);
    final generation = _sessionGen;
    bool current() => mounted && _signedIn && settings!.hasUploadCredentials && generation == _sessionGen;
    if (!current()) return _showSnack(l.connectionRequired);
    if (running) {
      final ok = await Recorder.resume();
      final s = await Recorder.status();
      if (!mounted || !current()) return;
      setState(() => status = s);
      if (!ok && s['error'] != null && s['micRetrying'] != true) {
        _showSnack(l.cannotStartRecording(nativeText(context, s['error'])));
      }
      return;
    }
    if (!await micPermission(context)) {
      if (!mounted || !current()) return;
      setState(() => note = l.noMicPermission);
      _showSnack(l.noMicPermission);
      return;
    }
    if (!mounted || !current()) return;
    final resumed = await Recorder.resume();
    var s = await Recorder.status();
    if (!mounted || !current()) return;
    String? err;
    if (!resumed && s['running'] != true && s['micRetrying'] != true) {
      err = await _start(checkPermission: false);
      s = await Recorder.status();
      if (!mounted || !current()) return;
    }
    setState(() => status = s);
    if (err != null) _showSnack(err);
  }

  /// Stops the recorder and waits for it. A host that hangs or stays running is given up on after 10 s: the button can
  /// be tried again, and an account being left goes on to _clearAccount, which detaches its recorder.
  Future<void> _stop() async {
    _cancelPause();
    setState(() => stopping = true);
    var waiting = true;
    Future<void> stopped() async {
      await Recorder.stop();
      while (waiting) {
        final s = await Recorder.status();
        if (!waiting) return;
        if (mounted) setState(() => status = s);
        if (s['running'] != true) return;
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }
    try {
      await stopped().timeout(const Duration(seconds: 10));
    } on TimeoutException {
      // still running: status says so
    } finally {
      waiting = false;
      if (mounted) setState(() => stopping = false);
    }
  }

  bool _checkingStorage = false, _low = false, _failedCopy = false;
  int? _prompted;

  Future<void> _checkStorage() async {
    if (_checkingStorage) return;
    _checkingStorage = true;
    final generation = _sessionGen;
    try {
      final state = await recordingCopies();
      if (!mounted || generation != _sessionGen || state == null) return;
      final l = AppLocalizations.of(context);
      final low = lowStorage(state['free'] as int?), failed = state['failed'] == true;
      final warnings = [if (low && !_low) l.copiesLow, if (failed && !_failedCopy) l.copiesFailed];
      if (warnings.isNotEmpty) _showSnack(warnings.join(' '));
      _low = low;
      _failedCopy = failed;
      if (state['prompt'] == true && _prompted != generation && ModalRoute.of(context)?.isCurrent == true) {
        _prompted = generation;
        await chooseCopies(context, -1, upgrade: true);
      }
    } on PlatformException {
      if (mounted) _showSnack(AppLocalizations.of(context).settingNotSaved);
    } finally {
      _checkingStorage = false;
    }
  }

  Future<void> _connect(
    String server,
    String token, {
    String? serverId,
    String? instanceId,
    String? serverVerifyPub,
    String? queueOwner,
  }) =>
      _sessions.serialize(() async {
        if (localServer(server) && !await Recorder.localNetwork()) {
          if (mounted) _showSnack(AppLocalizations.of(context).localNetworkDenied);
          return;
        }
        if (!mounted) return;
        final s = settings!;
        var resolvedServerId = serverId;
        var resolvedInstanceId = instanceId;
        var resolvedVerifyPub = serverVerifyPub;
        var resolvedQueueOwner = queueOwner;

        final switchingExisting = _signedIn && _activeMode == AuthMode.selfHosted;

        // Pre-commit isolated credential verification: confirms the new credential and reads
        // (instance_id, queue_owner, server_verify_pub) before mutating local settings or queues.
        // When re-signing in over an existing self-hosted session, only HTTP 200 (or explicit 404
        // on a legacy server without prior pinned identity) may overwrite credentials.
        if (validServer(server) && token.trim().isNotEmpty) {
          final probe = await probeServerIdentity(server, token);
          if (!mounted) return;
          final l = AppLocalizations.of(context);
          switch (probe.status) {
            case ServerProbeStatus.unauthorized:
              _showSnack(l.reSignInInvalidCredential);
              return;
            case ServerProbeStatus.forbidden:
              _showSnack(l.reSignInForbidden);
              return;
            case ServerProbeStatus.serverError:
            case ServerProbeStatus.unreachable:
              if (switchingExisting) {
                _showSnack(l.reSignInRetryLater);
                return;
              }
            case ServerProbeStatus.legacyNotFound:
              final samePinnedServer = switchingExisting &&
                  _normalizeServer(s.server) == _normalizeServer(server) &&
                  (s.instanceId != null || s.queueOwner != null);
              if (samePinnedServer) {
                _showSnack(l.reSignInRetryLater);
                return;
              }
            case ServerProbeStatus.ok:
              if (probe.identity != null) {
                final info = probe.identity!;
                resolvedServerId = info.serverId ?? resolvedServerId;
                resolvedInstanceId = info.instanceId ?? resolvedInstanceId;
                resolvedVerifyPub = info.serverVerifyPub ?? resolvedVerifyPub;
                resolvedQueueOwner = info.queueOwner ?? resolvedQueueOwner;
              }
              // When the active session already pinned queueOwner/instanceId on this server, a 200 lacking
              // those identity fields must never clear the pinned owner or switch queue directories.
              final sameServer = switchingExisting &&
                  _normalizeServer(s.server) == _normalizeServer(server);
              final missingPinnedIdentity = (s.queueOwner != null && resolvedQueueOwner == null) ||
                  (s.instanceId != null && resolvedInstanceId == null);
              if (sameServer && missingPinnedIdentity) {
                _showSnack(l.reSignInRetryLater);
                return;
              }
          }
        }

        final prevServer = s.server;
        final prevToken = s.token;
        final prevServerId = s.serverId;
        final prevInstanceId = s.instanceId;
        final prevVerifyPub = s.serverVerifyPub;
        final prevQueueOwner = s.queueOwner;
        if (switchingExisting) {
          await PendingCredentialSwitch.write(PendingCredentialSwitch(
            prevServer: prevServer,
            prevTokenHash: PendingCredentialSwitch.tokenDigest(prevToken),
            prevServerId: prevServerId,
            prevInstanceId: prevInstanceId,
            prevQueueOwner: prevQueueOwner,
            prevServerVerifyPub: prevVerifyPub,
            targetServer: server,
            targetTokenHash: PendingCredentialSwitch.tokenDigest(token),
            queueOwner: resolvedQueueOwner,
            instanceId: resolvedInstanceId,
            serverId: resolvedServerId,
            serverVerifyPub: resolvedVerifyPub,
            startedAtMs: DateTime.now().millisecondsSinceEpoch,
          ));
          await Recorder.prepareSwitch();
        }
        var committed = false;
        try {
          s.serverId = resolvedServerId;
          s.instanceId = resolvedInstanceId;
          s.serverVerifyPub = resolvedVerifyPub;
          s.queueOwner = resolvedQueueOwner;
          _activeMode = AuthMode.selfHosted;
          s.server = server;
          s.token = token;
          s.uploadToken = '';
          await _saved(clearHalt: true);
          committed = true;
        } finally {
          if (committed) {
            await PendingCredentialSwitch.clear();
            if (switchingExisting) await Recorder.resumeSwitch();
          }
        }
      });

  @override
  Widget build(BuildContext context) {
    final s = settings;
    if (s == null) return const Scaffold();
    // Replace the entire subtree, including back handling. Never retain an
    // outgoing WebView or active recorder control behind the connection screen.
    if (!_signedIn) {
      final form = ConnectionForm(initialServer: s.server, onConnect: _connect);
      return Scaffold(key: const Key('connection_page'), body: SafeArea(child: Column(children: [
        if ((status['pending'] ?? 0) > 0)
          Padding(padding: const EdgeInsets.all(12), child: Text(AppLocalizations.of(context).uploadsPaused)),
        Expanded(child: _adapter.buildSignInPage(context, _uiHost(form: form)) ??
            ConnectionPage(form: form, onSwitch: _hasManagedPlugin ? _switchToManagedMode : null)),
      ])));
    }
    if (_full case final web?) return _webInterface(context, web);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
      builder: (_, value, child) => Opacity(opacity: value, child: child),
      child: _tabs(context),
    );
  }

  Widget _tabs(BuildContext context) {
    final l = AppLocalizations.of(context);
    final tabs = _layout.tabs;
    final titles = tabs.isEmpty ? [l.tabTimeline, l.tabLive, l.tabPeople, l.tabMe]
        : [for (final tab in tabs) tab.label(context), l.tabMe];
    return PopScope(canPop: false, onPopInvokedWithResult: (didPop, _) => didPop ? null : _back(), child: Scaffold(
      appBar: AppBar(
        title: Text(titles[page], maxLines: 1, overflow: TextOverflow.ellipsis),
        actionsPadding: const EdgeInsets.only(right: 8),  // the chip alone (我的) off the edge
        actions: [
          if (settings != null)
            StatusChip(status: status, ble: ble, stopping: stopping, onPressed: _statusSheet,
                warn: _recordingWarning),
          if (page < webs.length && _signedIn)  // the WebView can get stuck
            IconButton(icon: const Icon(Icons.refresh), tooltip: l.refresh, visualDensity: VisualDensity.compact,
                onPressed: () => _retry(page, userInitiated: true)),
        ],
      ),
      body: Column(children: [
              UpdateBanner(key: updates),
              UploadAuthPausedBanner(
                status: status,
                identityMismatch: _identityMismatch,
                onReSignIn: _openAccount,
                onViewPending: () => _open(l.upload, UploadPage(settings: settings!, onReSignIn: _openAccount)),
              ),
              if (_extensions.notice case final notice? when notice.applies(version) && _dismissed != (_sessionGen, notice.minimum))
                NoticeTile(notice, () => setState(() => _dismissed = (_sessionGen, notice.minimum))),
              if (showMicWarning(status)) const MicWarning(),
              if (ble || _boundDevices.isNotEmpty) BeanSlowBanner(status: status, onWifi: _askBeanWifi, onReconnect: status['dfuBusy'] != true ? _askBeanReconnect : null),
              if (ble || _boundDevices.isNotEmpty) BleRepairBanner(status: status, boundName: _boundRecorderName, busy: _repairing, onRepair: _repairBle),
              MicRecoveryBanner(status: status, stopping: stopping, onResume: _resumeMic, onStop: _boundDevices.isNotEmpty ? _stopMic : _stop),
              Expanded(child: IndexedStack(index: page, children: [  // keeps the WebView alive across pages
              for (final (i, w) in webs.indexed)
                  w == null
                        ? WebTabSkeleton(tab: defaultPaths.indexOf(paths[i]), active: page == i && _tabRequested[i])
                        : Stack(key: ObjectKey(w), children: [
                            _webSurface(w),
                            Positioned.fill(
                              child: IgnorePointer(
                                ignoring: !loads[i].showSkeleton,
                                child: AnimatedOpacity(
                                  opacity: loads[i].showSkeleton ? 1 : 0,
                                  duration: const Duration(milliseconds: 200),
                                  curve: Curves.easeOut,
                                  child: WebTabSkeleton(tab: defaultPaths.indexOf(paths[i]), active: page == i && loads[i].showSkeleton),
                                ),
                              ),
                            ),
                            if (loads[i].failed)
                              Positioned.fill(child: LoadFailed(onRetry: () => _retry(i, userInitiated: true))),  // over Android's error page too
                          ]),
              _me(),
            ]))]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: page,
        onDestinationSelected: _show,
        destinations: [
          if (tabs.isNotEmpty)
            for (final (index, tab) in tabs.indexed)
              NavigationDestination(icon: Icon(ServerEntry.icons[tab.icon] ?? Icons.language), label: titles[index])
          else ...[
          NavigationDestination(icon: const Icon(Icons.view_agenda_outlined), selectedIcon: const Icon(Icons.view_agenda), label: titles[0]),
          NavigationDestination(icon: const Icon(Icons.subtitles_outlined), selectedIcon: const Icon(Icons.subtitles), label: titles[1]),
          NavigationDestination(icon: const Icon(Icons.people_outline), selectedIcon: const Icon(Icons.people), label: titles[2]),
          ],
          NavigationDestination(icon: const Icon(Icons.person_outline), selectedIcon: const Icon(Icons.person), label: titles.last),
        ],
      ),
    ));
  }

  void _openAccount() => _open(
      AppLocalizations.of(context).account,
      AccountPage(
        adapter: _adapter,
        session: _currentSession(),
        host: _uiHost(),
        onConnect: _connect,
        onSignOut: _leave,
        bothModes: _hasManagedPlugin,
      ));
  void _openSettings() {
    final generation = _sessionGen;
    _open(
      AppLocalizations.of(context).settings,
      ListenableBuilder(listenable: rev, builder: (_, _) => SettingsPage(
        layout: _layout, webAvailable: _webAvailable, useWeb: _full != null,
        onInterface: (web) {
          if (generation != _sessionGen || !_signedIn || web && !_webAvailable) return;
          Navigator.popUntil(context, (r) => r.isFirst);
          _chooseInterface(web);
        },
        entries: _extensions.settings,
        onEntry: (title, path) {
          if (generation == _sessionGen) _openWeb(title, path, serverOnly: true);
        },
        settings: settings!,
        adapter: _adapter,
        version: version,
        onLanguage: (lang) {
          if (!mounted || generation != _sessionGen || !_signedIn) return;
          // All tabs share storage, but each has its own running Vue app. Older web
          // bundles have no listener and need a reload to read the new preference.
          final origin = jsonEncode(Uri.parse(settings!.server).origin);
          final script = """
            if (location.origin === $origin) {
              localStorage.lang = ${jsonEncode(lang)};
              if (window.dispatchEvent(new Event('app-language', {cancelable: true}))) location.reload();
            }
          """;
          for (final tab in webs) {
            tab?.runJavaScript(script).ignore();
          }
        },
        onCheckUpdate: () => updates.currentState?.checkNow(version),
        onWeb: _openWeb,
        privacyExtra: _adapter.buildPrivacySettings(context, _uiHost()),
      )),
    );
  }

  void _openRecorder() {
    final l = AppLocalizations.of(context);
    _open(l.recorder, ListenableBuilder(  // the server's views may come while the page is open
        listenable: rev,
        builder: (_, _) => RecorderPage(
            onSource: _setSource,
            onSyncDevices: _syncDevices,
            onToggleDevice: _setDeviceEnabled,
            account: settings,
            onDevices: _knowsView('devices') ? () => _openWeb(l.otherDevices, '/me?view=devices') : null)));
  }

  Future<void> _askBeanWifi() async {
    final l = AppLocalizations.of(context), m = ScaffoldMessenger.of(context);
    try {
      final r = await Recorder.beanWifi();
      if (!mounted) return;
      m.clearSnackBars();
      m.showSnackBar(SnackBar(content: Text(beanWifiAskedText(l, r)), behavior: SnackBarBehavior.floating));
      if (r != 'recording' && r != 'wifiOff') _openRecorder();
    } on PlatformException catch (e) {
      if (!mounted) return;
      m.clearSnackBars();
      m.showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
    }
  }

  Future<void> _askBeanReconnect() async {
    final l = AppLocalizations.of(context), m = ScaffoldMessenger.of(context);
    try {
      final r = await requestBeanSlowReconnect();
      if (!mounted || r == null) return;
      m.clearSnackBars();
      m.showSnackBar(SnackBar(content: Text(beanSlowReconnectText(l, r)), behavior: SnackBarBehavior.floating));
    } on PlatformException catch (e) {
      if (!mounted) return;
      m.clearSnackBars();
      m.showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
    }
  }

  Future<void> _repairBle(String name, String id) async {
    if (_repairing) return;
    final m = ScaffoldMessenger.of(context);
    setState(() => _repairing = true);
    try {
      await Recorder.repair(name, id);
      final latest = await Recorder.status();
      if (mounted) setState(() => status = latest);
    } on PlatformException catch (e) {
      if (!mounted) return;
      m.clearSnackBars();
      m.showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => _repairing = false);
    }
  }

  /// A Live Activity tap (alldayrec://live|device|upload): open the most relevant page. The card's deep link picks
  /// the upload page while a transfer is in trouble, the recorder page for a recorder, else the live page.
  void _onDeepLink(String raw) {
    if (raw.startsWith('local:') && mounted) {
      if (settings == null) {
        _pendingLink = raw;
      } else if (_signedIn && _owner.isNotEmpty) {
        final prefix = 'local:${Settings.ownerTag(_owner)}:';
        if (raw.startsWith(prefix) && localPath(raw.substring(prefix.length))) {
          _openWeb('AllDayRec', raw.substring(prefix.length), serverOnly: true);
        }
      }
      return;
    }
    final target = appLinkTarget(raw);
    if (target == null || !mounted) return;
    if (settings == null) {
      _pendingLink = raw;
      return;
    }
    final l = AppLocalizations.of(context);
    final s = settings!;
    if (!_signedIn) return;
    switch (target) {
      case AppLink.live:
        Navigator.popUntil(context, (r) => r.isFirst);
        _deepPage('/live', l.tabLive);
      case AppLink.device:
        Navigator.popUntil(context, (r) => r.isFirst);
        _openRecorder();
      case AppLink.upload:
        Navigator.popUntil(context, (r) => r.isFirst);
        _open(l.upload, UploadPage(settings: s, onReSignIn: _openAccount));
      case AppLink.conversation:
        final convId = appLinkConversationId(raw);
        if (convId == null) return;
        Navigator.popUntil(context, (r) => r.isFirst);
        _deepPage('/c/${Uri.encodeComponent(convId)}', l.tabTimeline);
      case AppLink.widgetToggle:
        unawaited(_handleWidgetToggle());
    }
  }

  Future<void> _consumePendingLink() async {
    String? link;
    try {
      link = await Recorder.takeLink();
    } on Object {
      link = null;
    }
    if (!mounted) return;
    if (link != null && link.isNotEmpty) {
      _onDeepLink(link);
      return;
    }
    final pending = _pendingLink;
    if (pending != null && settings != null) {
      _pendingLink = null;
      _onDeepLink(pending);
    }
  }

  /// 我的: the account, recording, what was recorded, and the settings.
  Widget _me() {
    final l = AppLocalizations.of(context), cs = Theme.of(context).colorScheme;
    Widget entry(IconData icon, String title, VoidCallback onTap, [String? sub]) => ListTile(
        leading: Icon(icon), title: Text(title), subtitle: sub == null ? null : Text(sub), onTap: onTap,
        trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant));
    bool shown(String id) => _layout.me[id]?.hidden != true;
    Widget item(String id, IconData icon, String title, VoidCallback onTap) {
      final override = _layout.me[id];
      final label = override?.label(context, title) ?? title;
      return entry(icon, label, override?.path == null ? onTap : () => _openWeb(label, override!.path!, serverOnly: true));
    }
    // The bottom leaves room to scroll the last row clear of a floating SnackBar.
    return ListView(padding: const EdgeInsets.fromLTRB(16, 0, 16, 88), children: [
      accountCard(context, _adapter, _currentSession(), onTap: _openAccount),
      for (final extra in _adapter.buildMeEntries(context, _uiHost())) if (!reservedTitle(extra.title)) entry(extra.icon, extra.title, extra.onTap, extra.subtitle),
      groupCard(context, l.recordingSection, [
        entry(Icons.bluetooth_outlined, l.recorder, _openRecorder),
        if (shown('upload')) item('upload', Icons.cloud_upload_outlined, l.upload, () => _open(l.upload, UploadPage(settings: settings!, onReSignIn: _openAccount))),
      ]),
      if (['todos','saved','incoming','import'].any(shown) || _extensions.me.isNotEmpty)
        groupCard(context, l.myContent, [
        if (shown('todos')) item('todos', Icons.check_circle_outline_rounded, l.todos, () => _openWeb(l.todos, '/todos')),
        if (shown('saved')) item('saved', Icons.star_outline_rounded, l.savedAndMemory,
            () => _openWeb(l.savedAndMemory, _knowsView('saved') ? '/me?view=saved' : '/me?view=records')),
        if (shown('incoming')) ValueListenableBuilder(valueListenable: _incoming, builder: (_, items, _) => items.isEmpty
            ? const SizedBox.shrink() : item('incoming', Icons.inbox_outlined, '${l.pendingAudio} · ${items.length}', _openIncoming)),
        if (shown('import')) item('import', Icons.file_upload_outlined, l.importRecordings, () => _openWeb(l.importRecordings, '/import')),
        for (final e in _extensions.me) e.tile(context, (title, path) => _openWeb(title, path, serverOnly: true)),
      ]),
      groupCard(context, l.groupGeneral, [entry(Icons.settings_outlined, l.settings, _openSettings, l.settingsSub)]),
    ]);
  }

  /// Xiaomi's cleanup force-stopped the app, and the link with it, until it was opened now: told once, with how to keep
  /// it from happening again.
  void _cleaned(int at) => showDialog(context: context, builder: (c) {
        final l = AppLocalizations.of(c);
        return AlertDialog(
          title: Text(l.cleanedTitle),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l.cleanedBody(TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(at)).format(c))),
            const SizedBox(height: 12),
            Text(l.xiaomiLockHow),
            const SizedBox(height: 16),
            xiaomiButtons(l),
          ]),
          actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(l.gotIt))],
        );
      });

  /// The recording's status panel, from the top bar's chip: what goes on in words, the recorder's battery, what is
  /// left to catch up and its signal, pause or start/stop, independent phone mic toggle, and the recorder page.
  void _statusSheet() {
    unawaited(_loadAliases());
    showModalBottomSheet(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        backgroundColor: Theme.of(context).colorScheme.surface,  // the tiles' cards (surfaceContainerLow) stand out on it
        builder: (sheet) => ListenableBuilder(
          listenable: rev,
          builder: (_, _) {
            final devices = _boundDevices;
            final multi = devices.length >= 2;
            final hasHardware = ble || devices.isNotEmpty;
            final l = AppLocalizations.of(sheet), cs = Theme.of(sheet).colorScheme;
            return SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _panelHeader(sheet),
                  if (multi) ..._multiDeviceBody(sheet, devices)
                  else if (hasHardware) ..._bleBody(sheet)
                  else ..._micBody(sheet),
                  if (hasHardware) ...[
                    const SizedBox(height: 8),
                    SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      secondary: Icon(
                        _micRunning ? Icons.mic_rounded : Icons.mic_none_rounded,
                        color: _micRunning ? recordingRed : cs.onSurfaceVariant,
                      ),
                      title: Text(l.phoneMic),
                      subtitle: Text(_micRunning ? l.recordingNow : l.phoneMicToggleSub),
                      value: _micRunning,
                      onChanged: stopping ? null : (v) => v ? _startMic() : _stopMic(),
                    ),
                  ],
                  const SizedBox(height: 4),
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: const Icon(Icons.bluetooth_outlined),
                    title: Text(l.deviceDetails),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () {
                      Navigator.pop(sheet);
                      _openRecorder();
                    },
                  ),
                ]),
              ),
            );
          },
        ),
      );
  }

  /// Compact list of bound devices inside the status sheet when 2 or more hardware devices are configured.
  List<Widget> _multiDeviceBody(BuildContext context, List<Map> devices) {
    final l = AppLocalizations.of(context), t = Theme.of(context), cs = t.colorScheme;
    return [
      const SizedBox(height: 12),
      for (final d in devices) () {
        final name = d['name'] as String;
        final enabled = d['enabled'] != false;
        final live = d['connected'] == true;
        final runningDev = d['running'] == true;
        final hw = (d['hw'] as Map?) ?? const {};
        final battery = hw['battery'] as int?;
        final y = syncSpec(d);
        final pausedMin = pauseLeftMin(d);
        final bean = name.startsWith('D3200-');
        final statusText = d['kicked'] == true
            ? l.kickedChip
            : !enabled
                ? l.deviceDisabled
                : !runningDev
                    ? l.notConnected
                    : y.reading
                        ? (live ? l.connectedCatchingUp : l.syncing)
                        : live
                            ? (pausedMin > 0 ? l.pausedResumesIn(pausedMin) : bean && hw['recording'] == false ? l.notRecording : l.connected)
                            : l.connecting;
        return Card.outlined(
          margin: const EdgeInsets.only(bottom: 8),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
            child: Row(children: [
              Icon(
                Icons.mic_external_on_rounded,
                color: !enabled || !runningDev ? cs.outline : live ? Colors.green.shade600 : cs.secondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(RecorderAliases.display(_aliases, name), style: t.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                  Text(
                    [if (_aliases[name] != null) name, statusText, if (live && battery != null) '$battery%'].join(' · '),
                    style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ]),
              ),
              Switch(
                value: enabled,
                onChanged: stopping ? null : (v) => _setDeviceEnabled(name, v),
              ),
            ]),
          ),
        );
      }(),
    ];
  }

  /// What records, what it does in a few words (the chip's line), and what went wrong.
  Widget _panelHeader(BuildContext context) {
    final s = status, hw = (s['hw'] as Map?) ?? {}, l = AppLocalizations.of(context), t = Theme.of(context), cs = t.colorScheme;
    final c = chipSpec(context, s, ble: ble, stopping: stopping), y = syncSpec(s);
    final activeCount = activeSourceCount(s);
    final preferMic = preferPhoneMicChip(s);
    final away = ble && activeCount < 2 && !preferMic && !connected && (s['link'] as Map?)?['code'] == 'away';
    final warn = [
      if (s['error'] != null) l.recordingError(nativeText(context, s['error'])),
      if (s['note'] != null) nativeText(context, s['note'], managed: _activeMode == AuthMode.managed),  // also when stopped: iOS reports leftovers sent after a kill
      if ((!ble || _micRunning) && running && s['interruptedAt'] != null)
        l.interruptedRecovered(TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(s['interruptedAt'])).format(context)),
      if (note.isNotEmpty) note,
    ];
    final small = t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final rawHwName = (hw['name'] ?? hw['model']) as String?;
    final title = activeCount >= 2
        ? l.multiSourcesRecording(activeCount)
        : (ble && !preferMic)
            ? (rawHwName != null ? RecorderAliases.display(_aliases, rawHwName) : l.recorder)
            : l.phoneMic;
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      CircleAvatar(radius: 22, backgroundColor: c.color.withValues(alpha: 0.14), child: Icon(c.icon, color: c.color)),
      const SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
          if (c.line != title) Text(c.line, style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
          if (away && pauseLeftMin(s) == 0) Text(l.awayHelp, style: small),  // it records to its card meanwhile (not while paused)
          if (ble && activeCount < 2 && y.totalKb > 0) ...[  // LIVE goes on while the backlog is read; before LIVE only the file being recorded
            const SizedBox(height: 8),
            LinearProgressIndicator(value: connected || y.phase == 'wifi' ? y.doneKb / y.totalKb : null, borderRadius: BorderRadius.circular(2)),
          ],
          for (final w in warn) Text(w, style: small?.copyWith(color: cs.error), maxLines: 2, overflow: TextOverflow.ellipsis),
        ]),
      ),
    ]);
  }

  /// The BLE recorder as the source: nothing to start or stop; its battery, what is left to catch up, its signal (each
  /// when known: the link keeps the last read, greyed while away), and its pause.
  List<Widget> _bleBody(BuildContext context) {
    final s = status, hw = (s['hw'] as Map?) ?? {}, l = AppLocalizations.of(context), cs = Theme.of(context).colorScheme;
    final battery = hw['battery'] as int?, rssi = hw['rssi'] as int?, y = syncSpec(s), eta = y.etaS;
    final left = y.totalKb - y.doneKb, pending = shouldShowPendingBacklog(s) ? s['pending'] as num : 0;
    final owed = y.owedS > 0 ? y.owedS : y.stuckS;  // a bean's recording not on the phone yet (beanOwed)
    final syncing = const ['catching', 'wifi', 'stuck'].contains(y.phase);  // as the top bar's chip
    final pausedMin = pauseLeftMin(s);
    final bean = ((hw['name'] ?? s['tag']) as String?)?.startsWith('D3200-') == true;
    final tiles = [
      if (battery != null)
        statTile(context,
            icon: hwBatteryIcon(hw),
            color: connected ? hwBatteryColor(cs, hw) : cs.outline, label: l.battery, value: '$battery%',
            sub: connected ? powerText(l, hw) : null),
      if (connected || syncing)
        statTile(context,
            icon: Icons.cloud_upload_rounded, color: syncing || owed > 0 || pending > 0 ? cs.primary : Colors.green.shade600,
            label: l.backlog,
            value: y.totalKb > 0 ? sizeText(left) : owed > 0 || y.phase == 'stuck' ? beanDuration(l, owed)
                : pending > 0 ? sizeText(((s['pendingBytes'] as num?) ?? 0) ~/ 1024) : l.allSynced,
            sub: [
              if (y.held == 'recording') l.beanHeldRecording,  // on the bean till it stops (BeanSync.ledger())
              if (y.held == 'live') l.beanHeldLive,
              if (y.phase == 'stuck') l.beanStuck,
              if (syncing && eta != null && eta > 0) l.aboutTime(durationText(l, eta)),
              if (pending > 0) l.piecesPending(pending),
            ].join(' · ')),
      if (connected && rssi != null)
        statTile(context,
            icon: [Icons.signal_cellular_alt_1_bar_rounded, Icons.signal_cellular_alt_2_bar_rounded, Icons.signal_cellular_alt_rounded][signalLevel(rssi)],
            color: signalLevel(rssi) == 0 ? Colors.orange.shade700 : cs.primary, label: l.signal,
            value: [l.signalWeak, l.signalFair, l.signalStrong][signalLevel(rssi)], sub: '$rssi dBm'),
    ];
    return [
      ..._tileRow(tiles),
      if (!bean)
        BleRepairBanner(
          status: s,
          boundName: _boundRecorderName,
          busy: _repairing,
          margin: const EdgeInsets.only(top: 12),
          onRepair: _repairBle,
        ),
      if (bean) ...[
        const SizedBox(height: 12),
        BeanControls(connected: connected, recording: hw['recording'] == true, noStorage: beanNoStorage(hw), pausedMin: pausedMin, onDone: _pauseNote),
      ] else if (connected) ...[
        const SizedBox(height: 12),
        Align(alignment: AlignmentDirectional.centerStart, child: PauseButton(paused: pausedMin > 0, onDone: _pauseNote, labels: true)),
      ],
    ];
  }

  /// The panel's tiles, padded to [minSlots] so BLE tiles keep their width when another is absent.
  static List<Widget> _tileRow(List<Widget> tiles, {int minSlots = 3}) => [
        if (tiles.isNotEmpty) ...[
          const SizedBox(height: 16),
          IntrinsicHeight(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            for (final (i, w) in tiles.indexed) ...[if (i > 0) const SizedBox(width: 8), w],
            for (var i = tiles.length; i < minSlots; i++) ...[const SizedBox(width: 8), const Spacer()],
          ])),
        ],
      ];

  void _pauseNote(PlatformException? e) {
    if (e != null && mounted) setState(() => note = platformText(context, e));
  }

  /// This phone's microphone as the source: what waits to be uploaded, and start/stop here.
  List<Widget> _micBody(BuildContext context) {
    final s = status, l = AppLocalizations.of(context), cs = Theme.of(context).colorScheme, n = (s['pending'] as num?) ?? 0;
    final interrupted = running && micBannerKind(s, ble: false) == MicBannerKind.interrupted;
    return [
      ..._tileRow([
        if (shouldShowPendingBacklog(s))
          statTile(context, icon: Icons.cloud_upload_rounded, color: cs.primary, label: l.toUpload,
              value: sizeText(((s['pendingBytes'] as num?) ?? 0) ~/ 1024),
              sub: s['uploading'] == true && !running ? l.uploadingLeftover(n) : l.piecesPending(n)),
      ], minSlots: 1),
      if (interrupted) ...[
        const SizedBox(height: 12),
        FilledButton.tonalIcon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
          onPressed: stopping ? null : _resumeMic,
          icon: const Icon(Icons.mic_rounded),
          label: Text(l.micResumeNow),
        ),
      ],
      const SizedBox(height: 12),
      FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: running ? recordingRed : null, minimumSize: const Size.fromHeight(48)),
        onPressed: stopping ? null : (running ? _stop : _start),
        icon: Icon(running ? Icons.stop_rounded : Icons.mic_rounded),
        label: Text(running ? l.stop : l.startRecording),
      ),
    ];
  }
}

/// A tab whose page did not load: 「加载失败，点重试」 instead of a blank page.
class LoadFailed extends StatelessWidget {
  final VoidCallback onRetry;
  const LoadFailed({super.key, required this.onRetry});
  @override
  Widget build(BuildContext context) => Material(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: InkWell(
          onTap: onRetry,
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.cloud_off_outlined, size: 40, color: Theme.of(context).colorScheme.outline),
              const SizedBox(height: 12),
              Text(AppLocalizations.of(context).pageLoadFailed),
            ]),
          ),
        ),
      );
}

/// A standalone modal web page (e.g. /me) with native skeleton, error/retry cover, WebContent process
/// recovery, and cleanup of deferred reload state on pop.
class _ModalWebPage extends StatefulWidget {
  final WebViewController Function(WebLoad load, VoidCallback onChanged, VoidCallback onReload) createController;
  final Uri url;
  final Map<String, String>? Function() headers;
  final Future<bool> Function(WebViewController c) closeDialog;
  final void Function(WebViewController c) onDisposeController;

  final Widget Function(WebViewController) surface;
  const _ModalWebPage({
    required this.surface,
    required this.createController,
    required this.url,
    required this.headers,
    required this.closeDialog,
    required this.onDisposeController,
  });

  @override
  State<_ModalWebPage> createState() => _ModalWebPageState();
}

class _ModalWebPageState extends State<_ModalWebPage> {
  final WebLoad _load = WebLoad();
  late final WebViewController _controller;

  void _loadFromStart() {
    final headers = widget.headers();
    if (headers != null) _controller.loadRequest(widget.url, headers: headers);
  }

  void _reloadFromState() {
    if (!mounted || ModalRoute.of(context)?.isActive != true) return;
    setState(() {});
    _load.load(reload: _controller.reload, fromStart: _loadFromStart);
  }

  void _retry() {
    if (!mounted) return;
    setState(() => _load.retrying());
    _load.load(reload: _controller.reload, fromStart: _loadFromStart);
  }

  @override
  void initState() {
    super.initState();
    _controller = widget.createController(
      _load,
      () {
        if (mounted) setState(() {});
      },
      _reloadFromState,
    );
    _loadFromStart();
  }

  @override
  void dispose() {
    _load.timer?.cancel();
    widget.onDisposeController(_controller);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          if (await widget.closeDialog(_controller)) return;
          if (await _controller.canGoBack()) return _controller.goBack();
          if (context.mounted) Navigator.pop(context);
        },
        child: Stack(children: [
          widget.surface(_controller),
          Positioned.fill(
            child: IgnorePointer(
              ignoring: !_load.showSkeleton,
              child: AnimatedOpacity(
                opacity: _load.showSkeleton ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                child: WebTabSkeleton(tab: -1, active: _load.showSkeleton),
              ),
            ),
          ),
          if (_load.failed) Positioned.fill(child: LoadFailed(onRetry: _retry)),
        ]),
      );
}
