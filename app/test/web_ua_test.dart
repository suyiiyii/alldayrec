import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';
// webview_flutter's own (a transitive one: a dev_dependency would rewrite pubspec.lock); its fakes need the classes
// ignore: depend_on_referenced_packages
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

// A WebView platform that records the pages loaded. Its user agent never comes, as a Future<String> (not String?):
// Android's (WebSettings.getUserAgentString) is one, so the 3 s timeout's error handler has to give a String.
class FakeWebViews extends WebViewPlatform {
  final loaded = <String>[];
  final agents = <String>[];
  int clearCacheCalls = 0;
  @override
  PlatformWebViewController createPlatformWebViewController(PlatformWebViewControllerCreationParams params) => FakeController(this, params);
  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(PlatformNavigationDelegateCreationParams params) => FakeDelegate(params);
  @override
  PlatformWebViewWidget createPlatformWebViewWidget(PlatformWebViewWidgetCreationParams params) => FakeWidget(params);
  @override
  PlatformWebViewCookieManager createPlatformCookieManager(PlatformWebViewCookieManagerCreationParams params) => FakeCookieManager(params);
}

class FakeCookieManager extends PlatformWebViewCookieManager {
  FakeCookieManager(super.params) : super.implementation();
  @override
  Future<bool> clearCookies() async => true;
}

class FakeController extends PlatformWebViewController {
  FakeController(this.views, super.params) : super.implementation();
  final FakeWebViews views;
  @override
  Future<String?> getUserAgent() => Completer<String>().future;
  @override
  Future<void> setUserAgent(String? userAgent) async => views.agents.add(userAgent ?? '');
  @override
  Future<void> loadRequest(LoadRequestParams params) async => views.loaded.add(params.uri.path);
  @override
  Future<void> enableZoom(bool enabled) async {}
  @override
  Future<void> setBackgroundColor(Color color) async {}
  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async {}
  @override
  Future<void> clearCache() async => views.clearCacheCalls++;
  @override
  Future<void> clearLocalStorage() async {}
  @override
  Future<void> runJavaScript(String javaScript) async {}
  @override
  Future<void> addJavaScriptChannel(JavaScriptChannelParams javaScriptChannelParams) async {}
  @override
  Future<void> setPlatformNavigationDelegate(PlatformNavigationDelegate handler) async {}
  @override
  Future<void> setOnPlatformPermissionRequest(void Function(PlatformWebViewPermissionRequest request) onPermissionRequest) async {}
}

class FakeDelegate extends PlatformNavigationDelegate {
  FakeDelegate(super.params) : super.implementation();
  @override
  Future<void> setOnNavigationRequest(NavigationRequestCallback onNavigationRequest) async {}
  @override
  Future<void> setOnPageStarted(PageEventCallback onPageStarted) async {}
  @override
  Future<void> setOnPageFinished(PageEventCallback onPageFinished) async {}
  @override
  Future<void> setOnWebResourceError(WebResourceErrorCallback onWebResourceError) async {}
  @override
  Future<void> setOnUrlChange(UrlChangeCallback onUrlChange) async {}
}

class FakeWidget extends PlatformWebViewWidget {
  FakeWidget(super.params) : super.implementation();
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void main() {
  testWidgets('no user agent within 3 s: the web tabs still load, without the app mark', (tester) async {
    final views = FakeWebViews();
    WebViewPlatform.instance = views;  // none set under flutter test
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test-token'});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      if (call.method == 'version' || call.method == 'deviceName') return 'x';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'nearby') return <Object>[];
      return null;
    });
    await tester.pumpWidget(const MaterialApp(home: Home(), localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales, locale: Locale('en')));
    await tester.pump();
    expect(views.loaded, isEmpty);  // waiting for the user agent
    await tester.pump(const Duration(seconds: 4));
    expect(views.loaded, ['/']);  // lazy loading: only the visible tab loads on cold start
    expect(views.clearCacheCalls, 0);  // no unconditional clearCache on startup
    expect(views.agents, isEmpty);  // no AllDayRecApp mark rather than tabs that never load
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
