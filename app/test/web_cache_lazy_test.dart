import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings_page.dart';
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
  Completer<void>? cookieWriteHold;
  bool waitingOnCookieWrite = false;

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
  Future<void> setCookie(WebViewCookie cookie) async {
    final hold = views.cookieWriteHold;
    if (hold != null) {
      views.waitingOnCookieWrite = true;
      await hold.future;
    }
    views.cookies.add(cookie);
  }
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
  bool? zoomEnabled;
  final zoomAtLoad = <bool?>[];
  final zoomScripts = <String>[];

  @override
  Future<void> enableZoom(bool enabled) async => zoomEnabled = enabled;

  void expectZoomLocked() {
    expect(zoomEnabled, isFalse);
    expect(zoomAtLoad, isNotEmpty);
    expect(zoomAtLoad, everyElement(isFalse));
    expect(zoomScripts, isNotEmpty);
    for (final script in zoomScripts) {
      for (final guard in ['maximum-scale=1.0', 'user-scalable=no', 'manipulation',
          'gesturestart', 'gesturechange', 'gestureend', 'touchmove', 'touches.length > 1', 'passive: false']) {
        expect(script, contains(guard));
      }
    }
  }

  Uri? lastUri;
  bool forceNullCurrentUrl = false;
  Completer<String?>? currentUrlCompleter;
  final channels = <String, JavaScriptChannelParams>{};

  @override
  Future<String?> currentUrl() async {
    if (currentUrlCompleter != null) return currentUrlCompleter!.future;
    if (forceNullCurrentUrl) return null;
    return lastUri?.toString();
  }

  @override
  Future<String?> getUserAgent() => views.uaCompleter?.future ?? Future.value('Mozilla/5.0 Test');
  @override
  Future<void> setUserAgent(String? userAgent) async {}
  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    zoomAtLoad.add(zoomEnabled);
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
  Future<void> runJavaScript(String javaScript) async {
    if (javaScript.contains('gesturestart')) zoomScripts.add(javaScript);
    views.jsCalls.add(javaScript);
  }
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
  NavigationRequestCallback? onNavigationRequest;
  PageEventCallback? onPageStarted;
  PageEventCallback? onPageFinished;
  WebResourceErrorCallback? onWebResourceError;
  HttpResponseErrorCallback? onHttpError;
  UrlChangeCallback? onUrlChange;

  @override
  Future<void> setOnNavigationRequest(NavigationRequestCallback cb) async => onNavigationRequest = cb;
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
  bool failRefresh = false;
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
    if (failRefresh) return null;
    rotations++;
    session = session!.copyWith(accessToken: 'new-$rotations');
    await notifySessionRefreshed(session!);
    return session;
  }

  Future<void> pushRefreshedToken(String token) async {
    session = session!.copyWith(accessToken: token);
    await notifySessionRefreshed(session!);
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
    expect(views.controllers.first.zoomScripts, hasLength(2));  // initial load and process recovery
    for (final controller in views.controllers) {
      if (controller != views.controllers.first) {
        controller.delegate!.onPageFinished!(controller.lastUri.toString());
      }
      controller.expectZoomLocked();
    }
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
    final prevHttp = HttpOverrides.current;
    HttpOverrides.global = null;
    final srv = await tester.runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    srv!.listen((req) async {
      req.response.statusCode = 200;
      req.response.write('{"slice":{"foreground":1,"background":20,"screenOff":60}}');
      await req.response.close();
    });
    addTearDown(() async {
      await srv.close(force: true);
      HttpOverrides.global = prevHttp;
    });
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:${srv.port}', 'token': 'tok-a'});
    _mockRecorder(tester);

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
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
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 60));
      }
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

  testWidgets('Native preferences notify loaded tabs and Settings opens the progress page', (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'tok-a'});
    _mockRecorder(tester);
    tester.view.physicalSize = const Size(390, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    Future<void> tap(String label) async {
      await tester.tap(find.text(label).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tap('Live');
    await tap('Me');
    await tap('Settings');
    final notify = tester.widget<SettingsPage>(find.byType(SettingsPage)).onLanguage;
    notify('zh');
    await tester.pump();
    final scripts = views.jsCalls.where((s) => s.contains('app-language'));
    expect(scripts.length, greaterThanOrEqualTo(2));
    expect(scripts.every((s) => s.contains('localStorage.lang = "zh"')), isTrue);
    expect(views.loadedUris.any((url) => url.path == '/me'), isFalse);
    expect(find.text('Advanced'), findsOneWidget);
    await tap('Progress');
    expect(views.loadedUris.last.path, '/progress');
    expect(find.widgetWithText(AppBar, 'Progress'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a server that names its views: only the starred part of /me opens, and the recorder page leads to the devices',
      (tester) async {
    final views = RecordingWebViews();
    WebViewPlatform.instance = views;
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;  // real sockets: flutter_test answers every request with 400
    addTearDown(() => HttpOverrides.global = previous);
    final server = (await tester.runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0)))!;
    var asked = false;
    final answer = Completer<void>();
    server.listen((r) async {
      if (r.uri.path == '/api/client-config') {
        asked = true;
        await answer.future;
      }
      r.response.write(r.uri.path == '/api/client-config'
          ? '{"slice":{"foreground":1,"background":20,"screenOff":60},"web_views":["records","language","saved","devices"],'
            '"me_entries":[{"title":"Weekly digest","icon":"calendar","path":"/me?view=weekly"},{"title":"Outside","path":"//outside.invalid"}],'
            '"settings_entries":[{"title":"Profiles","icon":"tune","path":"/profiles"}],'
            '"app_update_notice":{"title":"New version","body":"Tap to learn more","url":"https://example.invalid","min_version":"1.10.0"}}' : '{}');
      await r.response.close();
    });
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:${server.port}', 'token': 'tok-a'});
    _mockRecorder(tester);
    tester.view.physicalSize = const Size(390, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump();
    for (var i = 0; i < 100 && !asked; i++) {  // the page's futures run on pumps, the sockets' outside
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(asked, isTrue);
    Future<void> tap(String label) async {
      await tester.tap(find.text(label).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }
    await tap('Me');
    await tap('Recorder');
    final devices = find.text('Other devices and logs');
    expect(devices, findsNothing);
    answer.complete();  // late, with the page open
    for (var i = 0; i < 100 && devices.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    await tap('Other devices and logs');
    expect(views.loadedUris.last.queryParameters['view'], 'devices');
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byType(BackButton).last);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('Outside'), findsNothing);
    expect(find.text('New version'), findsOneWidget);
    await tester.tap(find.byType(CloseButton));
    await tester.pump();
    expect(find.text('New version'), findsNothing);
    await tap('Weekly digest');
    expect(views.loadedUris.last.origin, 'http://127.0.0.1:${server.port}');
    expect(views.loadedUris.last.queryParameters['view'], 'weekly');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tap('Settings');
    await tap('Profiles');
    expect(views.loadedUris.last.path, '/profiles');
    for (var i = 0; i < 2; i++) {
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    await tap('Starred and memory');
    expect(views.loadedUris.last.queryParameters['view'], 'saved');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    await tester.runAsync(() => server.close(force: true));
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

    // Open Me -> Starred and memory (/me modal WebView; a server that names no views: 1.8.0's records)
    await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
    await tester.pump();
    await tester.tap(find.widgetWithText(ListTile, 'Starred and memory'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final meCtrl = views.controllers.last;
    expect(meCtrl.lastUri?.path, '/me');
    expect(meCtrl.lastUri?.queryParameters['view'], 'records');
    final channel = meCtrl.channels['AllDayRec']!;
    channel.onMessageReceived(const JavaScriptMessage(message: 'title:To-dos'));
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(AppBar, 'To-dos'), findsOneWidget);
    channel.onMessageReceived(const JavaScriptMessage(message: 'title:'));
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(AppBar, 'Starred and memory'), findsOneWidget);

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
    meCtrl.expectZoomLocked();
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

  testWidgets('cold start background refresh recovers authErrored and stale visible tabs once per token',
      (tester) async {
    final views = RecordingWebViews();
    final adapter = _TestProvider()..failRefresh = true;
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
    expect(views.loadedHeaders.single['Authorization'], 'Bearer old');

    // Timeline hits 401 while refresh transiently fails; WebView still fires onPageFinished for the 401 body.
    final error401 = HttpResponseError(response: WebResourceResponse(uri: target, statusCode: 401));
    c.delegate!.onHttpError!(error401);
    c.delegate!.onPageFinished!(target.toString());
    await tester.pump();
    expect(views.loadedUris, hasLength(1));

    // Background refresh rotates to new-1 -> _onAdapterSessionRefreshed writes cookies and auto-reloads Timeline ONCE.
    await adapter.pushRefreshedToken('new-1');
    await tester.pump();
    expect(views.cookies.last.value, 'new-1');
    expect(views.loadedUris, [target, target]);
    expect(views.loadedHeaders.last['Authorization'], 'Bearer new-1');

    // Repeated 401 or duplicate refresh for the SAME token must NOT trigger an infinite reload loop.
    c.delegate!.onHttpError!(error401);
    await adapter.pushRefreshedToken('new-1');
    await tester.pump();
    expect(views.loadedUris, hasLength(2));

    // Clean 200 completion clears authErrored; subsequent background refresh updates cookies without reloading healthy tab.
    c.delegate!.onPageStarted!(target.toString());
    c.delegate!.onPageFinished!(target.toString());
    await tester.pump();
    await adapter.pushRefreshedToken('new-2');
    await tester.pump();
    expect(views.cookies.last.value, 'new-2');
    expect(views.loadedUris, hasLength(2));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('onHttpError 401 reloads with synced cookies when token already rotated, and manual refresh recovers 401 without reload()',
      (tester) async {
    final views = RecordingWebViews();
    final adapter = _TestProvider()..failRefresh = true;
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
    // First mark the tab as previously loaded (200 OK).
    c.delegate!.onPageFinished!(target.toString());
    await tester.pump();

    // Background refresh rotates token to new-1 (healthy loaded tab does NOT auto-reload).
    await adapter.pushRefreshedToken('new-1');
    await tester.pump();
    expect(views.loadedUris, hasLength(1));

    // Later an in-flight navigation initiated with the old token receives 401 -> onHttpError sees token already rotated,
    // skips redundant refreshSession(), syncs cookies and navigates with loadRequest once.
    final cookiesBefore401 = views.cookies.length;
    final error401 = HttpResponseError(response: WebResourceResponse(uri: target, statusCode: 401));
    c.delegate!.onHttpError!(error401);
    await tester.pump();
    expect(adapter.rotations, 0);
    expect(views.cookies.length, greaterThan(cookiesBefore401));
    expect(views.cookies.last.value, 'new-1');
    expect(views.loadedUris, [target, target]);
    expect(views.loadedHeaders.last['Authorization'], 'Bearer new-1');
    expect(views.reloadCalls, 0);

    // Suppose that load also hits 401 (still on new-1, failRefresh=true -> no auto-loop) and finishes its 401 body.
    c.delegate!.onHttpError!(error401);
    c.delegate!.onPageFinished!(target.toString());
    await tester.pump();
    expect(views.loadedUris, hasLength(2));

    // User taps the AppBar Refresh button: must sync cookies and call loadRequest (not reload()) because tab is authErrored.
    final cookiesBeforeManual = views.cookies.length;
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pump();
    await tester.pump();
    expect(views.cookies.length, greaterThan(cookiesBeforeManual));
    expect(views.cookies.last.value, 'new-1');
    expect(views.reloadCalls, 0);
    expect(views.loadedUris, [target, target, target]);
    expect(views.loadedHeaders.last['Authorization'], 'Bearer new-1');

    // Manual refresh must NOT reset autoReloadedToken: another 401 + duplicate refresh for the SAME token stays at 3 loads.
    c.delegate!.onHttpError!(error401);
    await adapter.pushRefreshedToken('new-1');
    await tester.pump();
    expect(views.loadedUris, hasLength(3));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('iOS null-URI 401 recovers for both (401 -> onPageFinished -> refresh) and (401 -> refresh -> onPageFinished)',
      (tester) async {
    // Timing 1: /m -> 401 (request=null, response.uri=null) -> onPageFinished -> refresh completes -> auto loadRequest #2.
    final views1 = RecordingWebViews();
    final adapter1 = _TestProvider()..failRefresh = true;
    WebViewPlatform.instance = views1;
    SharedPreferences.setMockInitialValues({});
    _mockRecorder(tester);

    await tester.pumpWidget(MaterialApp(
      home: Home(authAdapter: adapter1),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final c1 = views1.controllers.single;
    final mUri = Uri.parse('https://example.invalid/m');
    c1.lastUri = mUri;
    const ios401 = HttpResponseError(response: WebResourceResponse(uri: null, statusCode: 401));
    c1.delegate!.onHttpError!(ios401);
    c1.delegate!.onPageFinished!(mUri.toString());
    await tester.pump();
    expect(views1.loadedUris, hasLength(1));

    // Refresh completes after onPageFinished -> writes new-1 cookie and automatically issues 2nd loadRequest to /m.
    await adapter1.pushRefreshedToken('new-1');
    await tester.pump();
    expect(views1.cookies.last.value, 'new-1');
    expect(views1.loadedUris, hasLength(2));
    expect(views1.loadedUris.last, mUri);
    expect(views1.loadedHeaders.last['Authorization'], 'Bearer new-1');

    // If the 2nd load also hits null-URI 401 and finishes, manual Refresh uses loadRequest (not reload()).
    c1.delegate!.onHttpError!(ios401);
    c1.delegate!.onPageFinished!(mUri.toString());
    await tester.pump();
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pump();
    await tester.pump();
    expect(views1.reloadCalls, 0);
    expect(views1.loadedUris, hasLength(3));
    expect(views1.loadedUris.last.path, '/');

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));

    // Timing 2: /m -> 401 (null URI, uncommitted null currentUrl) -> refresh completes -> onPageFinished -> recovers cleanly.
    final views2 = RecordingWebViews();
    final adapter2 = _TestProvider()..failRefresh = true;
    WebViewPlatform.instance = views2;
    SharedPreferences.setMockInitialValues({});
    _mockRecorder(tester);

    await tester.pumpWidget(MaterialApp(
      home: Home(authAdapter: adapter2),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final c2 = views2.controllers.single..forceNullCurrentUrl = true;
    c2.delegate!.onHttpError!(ios401);
    await adapter2.pushRefreshedToken('new-1');
    c2.delegate!.onPageFinished!(mUri.toString());
    await tester.pump();
    expect(views2.cookies.last.value, 'new-1');
    expect(views2.loadedUris, hasLength(2));
    expect(views2.loadedUris.last.path, '/');
    expect(views2.loadedHeaders.last['Authorization'], 'Bearer new-1');

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('Android subresource 401 and late async 401 callbacks never hijack or mark the tab authErrored',
      (tester) async {
    final views = RecordingWebViews();
    final adapter = _TestProvider()..failRefresh = true;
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
    final mUri = Uri.parse('https://example.invalid/m');
    c.lastUri = mUri;
    c.delegate!.onPageFinished!(mUri.toString());
    await tester.pump();

    // Same-origin subresources (/assets/preview.png and /media/thumb.png) return 401 via Android onHttpError.
    final asset401 = HttpResponseError(
      request: WebResourceRequest(uri: Uri.parse('https://example.invalid/assets/preview.png')),
      response: const WebResourceResponse(uri: null, statusCode: 401),
    );
    final media401 = HttpResponseError(
      request: WebResourceRequest(uri: Uri.parse('https://example.invalid/media/thumb.png')),
      response: const WebResourceResponse(uri: null, statusCode: 401),
    );
    c.delegate!.onHttpError!(asset401);
    c.delegate!.onHttpError!(media401);
    await tester.pump();

    // Background token rotation must NOT reload or navigate the healthy tab to the subresource image.
    await adapter.pushRefreshedToken('new-1');
    await tester.pump();
    expect(views.loadedUris, hasLength(1));
    expect(views.loadedUris.every((u) => !u.path.contains('preview.png') && !u.path.contains('thumb.png')), isTrue);

    // Manual Refresh uses reload() on the healthy tab and never navigates to the subresource image.
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pump();
    await tester.pump();
    expect(views.reloadCalls, 1);
    expect(views.loadedUris, hasLength(1));

    // Late async onHttpError callback from a previous navigation must be ignored once a newer navigation starts.
    final delayed = Completer<String?>();
    c.currentUrlCompleter = delayed;
    c.delegate!.onHttpError!(HttpResponseError(
      request: WebResourceRequest(uri: mUri),
      response: const WebResourceResponse(uri: null, statusCode: 401),
    ));
    // A newer main-frame navigation starts and finishes before the stale currentUrl() future resolves.
    c.currentUrlCompleter = null;
    c.delegate!.onPageStarted!('https://example.invalid/c/99');
    c.delegate!.onPageFinished!('https://example.invalid/c/99');
    delayed.complete(mUri.toString());
    await tester.pump();
    await adapter.pushRefreshedToken('new-2');
    await tester.pump();
    expect(views.loadedUris, hasLength(1));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('Android 401 on a page opened at an anchor: the request has none, the reload keeps it', (tester) async {
    final views = RecordingWebViews();
    final adapter = _TestProvider();
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({});
    _mockRecorder(tester);
    tester.view.physicalSize = const Size(390, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Home(authAdapter: adapter),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    for (final label in ['Me', 'Settings', 'Connect AI']) {
      await tester.tap(find.text(label).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }
    final page = Uri.parse('https://example.invalid/connect#ai');
    expect(views.loadedUris.last, page);
    final before = views.loadedUris.length;
    views.controllers.last.delegate!.onHttpError!(HttpResponseError(
      request: WebResourceRequest(uri: page.removeFragment()),
      response: const WebResourceResponse(uri: null, statusCode: 401),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(views.loadedUris.length, before + 1);
    expect(views.loadedUris.last, page);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('navigation during slow setCookie invalidates older 401 and never pulls tab back', (tester) async {
    final views = RecordingWebViews();
    final adapter = _TestProvider()..failRefresh = true;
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
    final old = c.lastUri!;
    c.delegate!.onPageFinished!(old.toString());
    await tester.pump();
    await adapter.pushRefreshedToken('new-1');
    await tester.pump();
    expect(views.loadedUris, [old]);

    // Pause setCookie inside onHttpError's _applyWebViewCookies, then navigate the tab to /c/99.
    views.cookieWriteHold = Completer<void>();
    c.delegate!.onHttpError!(HttpResponseError(
      request: WebResourceRequest(uri: old),
      response: const WebResourceResponse(uri: null, statusCode: 401),
    ));
    await tester.pump();
    expect(views.waitingOnCookieWrite, isTrue);

    final newer = old.resolve('/c/99');
    c.lastUri = newer;
    c.delegate!.onPageStarted!(newer.toString());
    c.delegate!.onPageFinished!(newer.toString());
    await tester.pump();
    expect(c.lastUri, newer);

    // Once setCookie finishes, the stale 401 must NOT call loadRequest('/') and pull /c/99 back to '/'.
    views.cookieWriteHold!.complete();
    await tester.pump();
    expect(c.lastUri, newer);
    expect(views.loadedUris, [old]);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
