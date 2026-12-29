import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/web_skeleton.dart';
import 'package:shared_preferences/shared_preferences.dart';
// webview_flutter's transitive platform interface (keeps pubspec.lock untouched)
// ignore: depend_on_referenced_packages
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

class RecordingWebViews extends WebViewPlatform {
  final controllers = <RecordingController>[];
  final loadedUris = <Uri>[];
  final loadedHeaders = <Map<String, String>>[];
  final cookies = <WebViewCookie>[];
  final jsCalls = <String>[];
  int clearCacheCalls = 0;
  int clearLocalStorageCalls = 0;
  int clearCookiesCalls = 0;
  int reloadCalls = 0;
  Completer<String?>? uaCompleter;

  @override
  PlatformWebViewController createPlatformWebViewController(PlatformWebViewControllerCreationParams params) {
    final c = RecordingController(this, params);
    controllers.add(c);
    return c;
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(PlatformNavigationDelegateCreationParams params) =>
      RecordingDelegate(params);

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(PlatformWebViewWidgetCreationParams params) =>
      RecordingWidget(params);

  @override
  PlatformWebViewCookieManager createPlatformCookieManager(PlatformWebViewCookieManagerCreationParams params) =>
      RecordingCookieManager(this, params);
}

class RecordingCookieManager extends PlatformWebViewCookieManager {
  RecordingCookieManager(this.views, super.params) : super.implementation();
  final RecordingWebViews views;
  @override
  Future<void> setCookie(WebViewCookie cookie) async => views.cookies.add(cookie);
  @override
  Future<bool> clearCookies() async {
    views.clearCookiesCalls++;
    return true;
  }
}

class RecordingController extends PlatformWebViewController {
  RecordingController(this.views, super.params) : super.implementation();
  final RecordingWebViews views;
  RecordingDelegate? delegate;
  Uri? lastUri;
  final channels = <String, JavaScriptChannelParams>{};

  @override
  Future<String?> currentUrl() async => lastUri?.toString();

  @override
  Future<String?> getUserAgent() => views.uaCompleter?.future ?? Future.value('Mozilla/5.0 Test');
  @override
  Future<void> setUserAgent(String? userAgent) async {}
  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    lastUri = params.uri;
    views.loadedUris.add(params.uri);
    views.loadedHeaders.add(params.headers);
    delegate?.onPageStarted?.call(params.uri.toString());
  }

  @override
  Future<void> reload() async {
    views.reloadCalls++;
    delegate?.onPageStarted?.call(lastUri?.toString() ?? '');
  }

  @override
  Future<bool> canGoBack() async => false;

  @override
  Future<void> setBackgroundColor(Color color) async {}
  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async {}
  @override
  Future<void> clearCache() async => views.clearCacheCalls++;
  @override
  Future<void> clearLocalStorage() async => views.clearLocalStorageCalls++;
  @override
  Future<void> runJavaScript(String javaScript) async => views.jsCalls.add(javaScript);
  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) async =>
      javaScript.contains('__alldayrecPendingRefresh') ? true : 0;
  @override
  Future<void> addJavaScriptChannel(JavaScriptChannelParams params) async => channels[params.name] = params;
  @override
  Future<void> setPlatformNavigationDelegate(PlatformNavigationDelegate handler) async {
    if (handler is RecordingDelegate) delegate = handler;
  }

  @override
  Future<void> setOnPlatformPermissionRequest(void Function(PlatformWebViewPermissionRequest request) onPermissionRequest) async {}
}

class RecordingDelegate extends PlatformNavigationDelegate {
  RecordingDelegate(super.params) : super.implementation();
  PageEventCallback? onPageStarted;
  PageEventCallback? onPageFinished;
  WebResourceErrorCallback? onWebResourceError;
  HttpResponseErrorCallback? onHttpError;
  UrlChangeCallback? onUrlChange;

  @override
  Future<void> setOnNavigationRequest(NavigationRequestCallback onNavigationRequest) async {}
  @override
  Future<void> setOnPageStarted(PageEventCallback cb) async => onPageStarted = cb;
  @override
  Future<void> setOnPageFinished(PageEventCallback cb) async => onPageFinished = cb;
  @override
  Future<void> setOnWebResourceError(WebResourceErrorCallback cb) async => onWebResourceError = cb;
  @override
  Future<void> setOnUrlChange(UrlChangeCallback cb) async => onUrlChange = cb;
  @override
  Future<void> setOnHttpError(HttpResponseErrorCallback cb) async => onHttpError = cb;
}

class RecordingWidget extends PlatformWebViewWidget {
  RecordingWidget(super.params) : super.implementation();
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void _mockRecorder(WidgetTester tester, {String? initialLink}) {
  var pendingLink = initialLink;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
    if (call.method == 'version') return '1.7.0+1';
    if (call.method == 'deviceName') return 'TestPhone';
    if (call.method == 'takeLink') {
      final link = pendingLink;
      pendingLink = null;
      return link;
    }
    if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
    if (call.method == 'nearby') return <Object>[];
    return null;
  });
}

class _TestProvider extends SelfHostedAuthAdapter {
  AccountSession? session = const AccountSession(
    server: 'https://example.invalid', accountId: 'a', accessToken: 'old', uploadToken: 'bg',
  );
  int rotations = 0;
  @override
  AuthMode get mode => AuthMode.managed;
  @override
  AccountSession? get currentSession => session;
  @override
  Future<AccountSession?> restoreSession({
    required String savedServer, required String savedToken, required String deviceName,
  }) async => session;
  @override
  Future<AccountSession?> refreshSession() async {
    rotations++;
    session = session!.copyWith(accessToken: 'new-$rotations');
    await notifySessionRefreshed(session!);
    return session;
  }
  @override
  Uri webViewUri(AccountSession session, String path) => Uri.parse('${session.server}$path');
  @override
  Map<String, String> webViewHeaders(AccountSession session) => {'Authorization': 'Bearer ${session.accessToken}'};
  @override
  List<AccountWebViewCookie> webViewCookies(AccountSession session) =>
      [AccountWebViewCookie(name: 'access', value: session.accessToken, domain: 'example.invalid')];

  void expire() {
    session = null;
    notifySessionExpired();
  }
}

void main() {
  testWidgets('Managed document and API 401s update cookies before replay; sign-out disconnects the old channel',
      (tester) async {
    final views = RecordingWebViews();
    final adapter = _TestProvider();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({});
    _mockRecorder(tester);
    await tester.pumpWidget(MaterialApp(
      home: Home(authAdapter: adapter),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final c = views.controllers.single;
    final target = c.lastUri!;
    expect(target.query, isEmpty);
    expect(views.cookies.single.value, 'old');
    final error = HttpResponseError(response: WebResourceResponse(uri: target, statusCode: 401));
    c.delegate!.onHttpError!(error);
    await tester.pump();
    expect(views.loadedUris, [target, target]);
    expect(views.loadedHeaders.last['Authorization'], 'Bearer new-1');
    expect(views.cookies.last.value, 'new-1');
    c.delegate!.onHttpError!(error);
    await tester.pump();
    expect(views.loadedUris, hasLength(2));
    final channel = c.channels['AllDayRecSession']!;
    channel.onMessageReceived(const JavaScriptMessage(message: '1-2-3-4'));
    await tester.pump();
    expect(views.cookies.last.value, 'new-2');
    expect(views.jsCalls.last, 'window.__alldayrecSessionResult?.("1-2-3-4", true)');
    expect(views.loadedUris, hasLength(2));
    adapter.expire();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    channel.onMessageReceived(const JavaScriptMessage(message: '1-2-3-4'));
    await tester.pump();
    expect(adapter.rotations, 2);
    expect(views.jsCalls.any((js) => js.contains("__alldayrecDisconnectSession")), isTrue);
    expect(views.clearCookiesCalls, 1);
    await tester.pumpWidget(const SizedBox());
  });

  test('webCleanupReason triggers only on server change, account change, or sign-out', () {
    expect(
      webCleanupReason(previousServer: '', previousToken: '', nextServer: 'https://a.example', nextToken: 't1'),
      WebCleanupReason.none,
    );
    expect(
      webCleanupReason(previousServer: 'https://a.example/', previousToken: 't1', nextServer: 'https://a.example', nextToken: 't1'),
      WebCleanupReason.none,
    );
    expect(
      webCleanupReason(previousServer: 'https://a.example', previousToken: 't1', nextServer: 'https://b.example', nextToken: 't1'),
      WebCleanupReason.serverChanged,
    );
    expect(
      webCleanupReason(previousServer: 'https://a.example', previousToken: 't1', nextServer: 'https://a.example', nextToken: 't2'),
      WebCleanupReason.accountChanged,
    );
    expect(
      webCleanupReason(previousServer: 'https://a.example', previousToken: 't1', nextServer: 'https://a.example', nextToken: ''),
      WebCleanupReason.signedOut,
    );
    expect(
      webCleanupReason(previousServer: 'https://a.example', previousToken: 't1', nextServer: '', nextToken: 't1'),
      WebCleanupReason.signedOut,
    );
  });

  test('TabLoadPolicy loads active tab first and prewarms only passive background tabs', () {
    expect(TabLoadPolicy.initialTab(0), 0);
    expect(TabLoadPolicy.initialTab(1), 1);
    expect(TabLoadPolicy.initialTab(2), 2);
    expect(TabLoadPolicy.initialTab(3), isNull);

    expect(TabLoadPolicy.nextPrewarmTab([true, false, false], activePage: 0, inForeground: true), 2);
    expect(TabLoadPolicy.nextPrewarmTab([true, false, true], activePage: 0, inForeground: true), isNull);
    expect(TabLoadPolicy.nextPrewarmTab([true, false, false], activePage: 0, inForeground: false), isNull);
    expect(TabLoadPolicy.nextPrewarmTab([false, false, true], activePage: 2, inForeground: true), isNull);
  });

  test('probePageEtag detects 304 unchanged vs 200 updated frontend ETag', () async {
    var currentEtag = '"v1-etag"';
    final client = MockClient((req) async {
      if (req.headers['Authorization'] != 'Bearer tok-1') {
        return http.Response('unauthorized', 401);
      }
      if (req.headers['If-None-Match'] == currentEtag) {
        return http.Response('', 304, headers: {'etag': currentEtag});
      }
      return http.Response('<html></html>', 200, headers: {'etag': currentEtag});
    });
    const base = 'http://127.0.0.1:8770';
    expect(await probePageEtag(base, 'tok-1', client: client), '"v1-etag"');
    expect(await probePageEtag(base, 'tok-1', currentEtag: '"v1-etag"', client: client), isNull);
    currentEtag = '"v2-etag"';
    expect(await probePageEtag(base, 'tok-1', currentEtag: '"v1-etag"', client: client), '"v2-etag"');
    expect(await probePageEtag(base, 'wrong-tok', currentEtag: '"v1-etag"', client: client), isNull);
  });

  testWidgets('cold start loads only active tab with skeleton, prewarms People on idle, loads Live on tap, recovers on process termination',
      (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester);

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(views.controllers.first.channels, isNot(contains('AllDayRecSession')));
    // Only Timeline loads at cold start; zero cache clearing
    expect(views.loadedUris.map((u) => u.path).toList(), ['/']);
    expect(views.clearCacheCalls, 0);
    expect(views.clearLocalStorageCalls, 0);
    expect(views.clearCookiesCalls, 0);

    // Native skeleton is visible before first paint
    double skelOpacity() => tester.widgetList<AnimatedOpacity>(find.byType(AnimatedOpacity)).first.opacity;
    expect(skelOpacity(), 1.0);
    expect(find.byType(WebTabSkeleton), findsWidgets);

    // Finish Timeline load -> skeleton fades out
    views.controllers.first.delegate!.onPageFinished!('http://127.0.0.1:1/');
    await tester.pump();
    expect(skelOpacity(), 0.0);

    // Simulate iOS webContentProcessTerminated in foreground -> skeleton reappears and reloads
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    views.controllers.first.delegate!.onWebResourceError!(const WebResourceError(
      errorCode: 2,
      description: 'terminated',
      errorType: WebResourceErrorType.webContentProcessTerminated,
      isForMainFrame: true,
    ));
    await tester.pump();
    expect(skelOpacity(), 1.0);
    expect(views.reloadCalls, 1);

    // Recovery finishes -> skeleton fades out again
    views.controllers.first.delegate!.onPageFinished!('http://127.0.0.1:1/');
    await tester.pump();
    expect(skelOpacity(), 0.0);

    // Idle prewarm loads People (/speakers), NOT Live (/live)
    await tester.pump(const Duration(seconds: 3));
    expect(views.loadedUris.map((u) => u.path).toList(), ['/', '/speakers']);

    // Tapping Live tab loads /live immediately on demand
    await tester.tap(find.widgetWithText(NavigationDestination, 'Live'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(views.loadedUris.map((u) => u.path).toList(), ['/', '/speakers', '/live']);
    expect(views.clearCacheCalls, 0);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('cold start deep link alldayrec://live opens and loads Live tab directly', (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester, initialLink: 'alldayrec://live');

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(views.loadedUris.map((u) => u.path).toList(), ['/live']);
    expect(views.clearCacheCalls, 0);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('switching account clears cache, cookies, localStorage and snapshots; non-account save does not', (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester);

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(views.loadedUris.length, 1);

    Future<void> openAccount() async {
      await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
      await tester.pump();
      await tester.tap(find.byKey(const Key('account_card')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    Future<void> tapConnect() async {
      await tester.ensureVisible(find.widgetWithText(FilledButton, 'Connect'));
      await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      // Dismiss the floating snack bar so the bottom NavigationBar is unobstructed for the next tap
      await tester.pump(const Duration(seconds: 5));
    }

    // Me -> the account card, connect without changing server or token -> NO cleanup
    await openAccount();
    await tapConnect();
    expect(views.clearCacheCalls, 0);
    expect(views.clearLocalStorageCalls, 0);
    expect(views.clearCookiesCalls, 0);

    // Me -> the account card, change token to tok-b -> full cleanup + reload with tok-b
    await openAccount();
    await tester.enterText(find.widgetWithText(TextField, 'tok-a'), 'tok-b');
    await tapConnect();
    expect(views.clearCacheCalls, 1);
    expect(views.clearLocalStorageCalls, 1);
    expect(views.clearCookiesCalls, 1);
    expect(views.jsCalls.any((s) => s.contains('__alldayrecClearSnapshots')), isTrue);
    expect(views.loadedUris.last.queryParameters['token'], 'tok-b');

    // Me -> the account card, sign out (cancelled first) -> full cleanup + connection page shown
    await openAccount();
    for (final answer in [find.text('Cancel'), find.byKey(const Key('account_leave_confirm'))]) {
      expect(views.clearCacheCalls, 1);
      await tester.ensureVisible(find.byKey(const Key('account_sign_out')));
      await tester.tap(find.byKey(const Key('account_sign_out')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(answer);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }
    expect(views.clearCacheCalls, 2);
    expect(views.clearLocalStorageCalls, 2);
    expect(views.clearCookiesCalls, 2);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byKey(const Key('connection_page')), findsOneWidget);
    expect(find.byType(ActionChip), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('_openWeb (/me) shows LoadFailed on offline error, retries, recovers after background termination, and cleans up on pop',
      (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester);

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Open Me -> Device status and more (/me modal WebView)
    await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
    await tester.pump();
    await tester.tap(find.widgetWithText(ListTile, 'Device status and records'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final meCtrl = views.controllers.last;
    expect(meCtrl.lastUri?.path, '/me');

    // 1. Offline error before first finish -> LoadFailed appears (not stuck on skeleton)
    meCtrl.delegate!.onWebResourceError!(const WebResourceError(
      errorCode: -1009,
      description: 'offline',
      isForMainFrame: true,
    ));
    await tester.pump();
    expect(find.byType(LoadFailed), findsOneWidget);

    // Tap LoadFailed -> retries from URL (since first load never finished), then finishes cleanly
    final loadsBeforeRetry = views.loadedUris.length;
    await tester.tap(find.byType(LoadFailed));
    await tester.pump();
    expect(views.loadedUris.length, loadsBeforeRetry + 1);
    expect(views.loadedUris.last.path, '/me');
    meCtrl.delegate!.onPageFinished!('http://127.0.0.1:1/me');
    await tester.pump();
    expect(find.byType(LoadFailed), findsNothing);

    // 2. Background webContentProcessTerminated -> reloads when app returns to foreground
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    meCtrl.delegate!.onWebResourceError!(const WebResourceError(
      errorCode: 2,
      description: 'terminated',
      errorType: WebResourceErrorType.webContentProcessTerminated,
      isForMainFrame: true,
    ));
    await tester.pump();
    final reloadsBeforeResume = views.reloadCalls;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(views.reloadCalls, reloadsBeforeResume + 1);
    meCtrl.delegate!.onPageFinished!('http://127.0.0.1:1/me');
    await tester.pump();

    // 3. Inactive/background termination followed by popping /me -> cleaned out of dropped, no reload on next resume
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    meCtrl.delegate!.onWebResourceError!(const WebResourceError(
      errorCode: 2,
      description: 'terminated',
      errorType: WebResourceErrorType.webContentProcessTerminated,
      isForMainFrame: true,
    ));
    await tester.pump();
    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.byType(BackButton), findsNothing);
    final reloadsAfterPop = views.reloadCalls;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(views.reloadCalls, reloadsAfterPop);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('switching to a prewarming tab does not interrupt it, and _follow on an unloaded tab loads only the target path',
      (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester);

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    views.controllers.first.delegate!.onPageFinished!('http://127.0.0.1:1/');
    await tester.pump();

    // Wait for idle prewarm to start loading People (/speakers), but DO NOT fire onPageFinished yet
    await tester.pump(const Duration(seconds: 3));
    expect(views.loadedUris.map((u) => u.path).toList(), ['/', '/speakers']);

    // Tap People while prewarm is still in flight -> must NOT double-load or restart it
    await tester.tap(find.widgetWithText(NavigationDestination, 'People'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(views.loadedUris.map((u) => u.path).toList(), ['/', '/speakers']);
    expect(views.reloadCalls, 0);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));

    // Part 2: cold start via alldayrec://live with pending UA -> _follow('/c/conv-42') loads ONLY /c/conv-42 on tab 0 (never '/')
    final views2 = RecordingWebViews()..uaCompleter = Completer<String?>();
    WebViewPlatform.instance = views2;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester, initialLink: 'alldayrec://live');

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final liveCtrl = views2.controllers.first;
    // Live triggers cross-tab _follow to /c/conv-42 while UA lookup is still pending
    liveCtrl.delegate!.onUrlChange!(const UrlChange(url: 'http://127.0.0.1:1/c/conv-42'));
    await tester.pump();
    views2.uaCompleter!.complete('Mozilla/5.0 Test');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final tab0Paths = views2.loadedUris.map((u) => u.path).where((p) => p != '/live').toList();
    expect(tab0Paths, ['/c/conv-42']);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('dropped tab that never committed first load reloads from URL instead of no-op reload()', (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester);

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(views.loadedUris.map((u) => u.path).toList(), ['/']);

    // Tab 0 never finished loading yet; background termination puts it in dropped
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    views.controllers.first.delegate!.onWebResourceError!(const WebResourceError(
      errorCode: 2,
      description: 'terminated',
      errorType: WebResourceErrorType.webContentProcessTerminated,
      isForMainFrame: true,
    ));
    await tester.pump();

    // Resuming must call loadRequest('/') (fromStart) rather than reload() on an uncommitted WKWebView
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(views.reloadCalls, 0);
    expect(views.loadedUris.map((u) => u.path).toList(), ['/', '/']);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
