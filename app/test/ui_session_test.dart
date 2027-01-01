import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/settings_page.dart';
import 'package:live_record/client_extensions.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/ui_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'web_cache_lazy_test.dart' show RecordingWebViews;

const server = 'https://example.invalid/base';
const tab = {
  'id': 'x',
  'title': {'zh': '今天', 'en': 'Today'},
  'path': '/today',
};
const body = {
  'tabs': [
    tab,
    {
      'id': 'feed',
      'title': {'en': 'Feed'},
      'path': '/',
    },
  ],
  'me_items': [
    {'id': 'todos', 'hidden': true},
    {
      'id': 'upload',
      'title': {'en': 'Queue'},
      'path': '/queue',
    },
  ],
  'settings_items': [
    {'id': 'copies', 'hidden': true},
    {'id': 'check_update', 'hidden': true},
    {
      'id': 'terms',
      'title': {'en': 'Dictionary'},
      'path': '/words',
    },
  ],
  'ui_mode': 'web',
  'fullscreen_web': {'path': '/full'},
};
String owner(String host, String key) => Settings.glanceOwnerKey(server: host, token: key)!;

// This suite exercises the host's fallback independently of the recorder bridge.
class _RecordingHome extends Home {
  const _RecordingHome();
  @override
  bool get supportsWebRecording => true;
}

void main() {
  test('bad rows are isolated before de-duplication and limiting', () {
    final layout = UiLayout.parse({
      'tabs': [
        null,
        0,
        {
          'id': 'me',
          'title': {'zh': '假'},
          'path': '/',
        },
        for (final path in ['//bad', '/a/%2e%2e/b', '/%5c', '/%2561', '/%68ttps:x', '/%00', '/a%0ab'])
          {...tab, 'path': path},
        {
          ...tab,
          'title': {'zh': '', 'en': 'Broken'},
        },
        {...tab, 'icon': 'unknown'},
        {...tab, 'path': '/duplicate'},
        for (var i = 0; i < 6; i++) {...tab, 'id': 't$i', 'path': '/t$i', 'icon': 'calendar'},
      ],
      'me_items': [
        for (final id in UiLayout.fixed.difference(UiLayout.meIds)) {'id': id, 'hidden': true, 'path': '/x'},
        {
          'id': 'upload',
          'title': {'en': 'Sign out'},
        },
        {
          'id': 'saved',
          'title': {'en': 'Settings'},
        },
        {
          'id': 'import',
          'title': {'zh': '隐私政策'},
        },
        {'id': 'todos', 'hidden': 'yes'},
        {'id': 'todos', 'hidden': true},
        {'id': 'todos', 'hidden': false},
      ],
      'settings_items': [
        for (final id in UiLayout.fixed.difference(UiLayout.settingsIds)) {'id': id, 'hidden': true},
        {'id': 'language', 'path': '//bad'},
        {
          'id': 'unknown',
          'title': {'en': 'Test'},
        },
      ],
      'fullscreen_web': {'path': '/a/../x'},
      'ui_mode': 'web',
    }, server);
    expect(layout.tabs.map((t) => t.path), ['/today', '/t0', '/t1', '/t2']);
    expect(layout.tabs.first.icon, isNull);
    expect(layout.tabs.last.icon, 'calendar');
    expect(layout.me.keys, ['todos']);
    expect(layout.me['todos']!.hidden, isTrue);
    expect(layout.settings, isEmpty);
    expect(layout.fullscreen, isNull);
    expect(
      ServerEntry.parse([
        for (final id in UiLayout.fixed) {'id': id, 'path': '/', 'title': 'Help'},
      ]),
      isEmpty,
    );
    expect(strictOrigin('$server/%2e%2e%2fadmin', server), isFalse);
    expect(strictOrigin('$server-other/x', server), isFalse);
    expect(strictOrigin(Uri.parse(server).replace(userInfo: 'user').toString(), server), isFalse);
    expect(UiLayout.parse({'tabs': 42}, server).tabs, isEmpty);
    expect(tabForPath(['/live', '/'], '/c/abc'), 1);
    expect(tabForPath(['/live', '/'], '/live'), 0);
    expect(tabForPath(['/today'], '/live'), isNull);
  });

  test('use the latest allowed set without dropping future day counts', () {
    final layout = UiLayout.parse({
      'audio_retention_options': [180, true, 180, null, 0, 2.5, -1, 36501],
    }, server);
    expect(layout.retention, [180, null, 0]);
    final state = AudioRetentionState.fromJson({
      'allowed': [null, 90, 180, 36500, 1.2, true, 36501],
    });
    expect(layout.orderedDays(state.allowed), [180, null, 90, 36500]);
    expect(const UiLayout().orderedDays([0, 120, 30]), [30, 0, 120]);
    expect(layout.orderedDays(AudioRetentionState.fromJson({}).allowed), [180, null, 0]);
    expect(const UiLayout().orderedDays([]), [null, 90, 30, 0]);
  });

  test('one validated snapshot per account, including base path, cleared on identity change', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final key = owner(server, 'a');
    for (final other in [owner(server, 'b'), owner('$server/sub', 'a'), owner('https://other.invalid', 'a'), '']) {
      final ui = UiSession(prefs, key, server)..layout = UiLayout.parse(body, server);
      expect(ui.web(true), isTrue);
      expect(ui.web(false), isFalse);
      ui.entries = ClientExtensions.parse({
        'me_entries': [{'title': 'Recent', 'path': '/latest', 'icon': 'history'}],
      });
      ui.choice = false;
      ui.save();
      final restored = UiSession(prefs, key, server);
      expect(restored.layout.tabs.first.path, '/today');
      expect(restored.web(true), isFalse);
      expect(restored.entries.me.single.icon, Icons.history);
      expect(UiSession(prefs, other, server).layout.tabs, isEmpty);
      expect(prefs.containsKey(UiSession.key), isFalse);
    }
    await prefs.setString(
      UiSession.key,
      jsonEncode({
        'owner': Settings.ownerTag(key),
        'choice': true,
        'layout': {
          'fullscreen_web': {'path': '//bad'},
        },
      }),
    );
    expect(UiSession(prefs, key, server).web(true), isFalse);
  });

  testWidgets('a hung probe cannot block the deadline and background time is excluded', (tester) async {
    final reasons = <WebFailure>[];
    var healthy = true;
    final health = WebHealth(() => healthy ? Future.value(true) : Completer<bool>().future, reasons.add);
    health.foreground(true);
    for (var i = 0; i < 7; i++) {
      await tester.pump(const Duration(seconds: 2));
    }
    expect(reasons, isEmpty);
    healthy = false;
    health.foreground(false);
    await tester.pump(const Duration(minutes: 1));
    health.foreground(true);
    await tester.pump(const Duration(seconds: 9));
    expect(reasons, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(reasons, [WebFailure.timeout]);
    await tester.pump(const Duration(seconds: 3));
  });

  Future<RecordingWebViews> open(WidgetTester tester, List<String> calls, {bool full = true}) async {
    final views = RecordingWebViews();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    WebViewPlatform.instance = views;
    SharedPreferences.setMockInitialValues({'server': server, 'token': 'a'});
    final prefs = await SharedPreferences.getInstance();
    UiSession(prefs, owner(server, 'a'), server)
      ..layout = UiLayout.parse(body, server)
      ..choice = full
      ..save();
    const channel = MethodChannel('live_record/recorder');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'version' => '1.0.0+1',
        'deviceName' => 'Phone',
        'status' => {'source': 'mic', 'running': true},
        'permissions' || 'recorder' => <String, Object>{},
        'nearby' => <Object>[],
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: full ? const _RecordingHome() : const Home(),
        theme: ThemeData(colorSchemeSeed: const Color(0xff0f6569)),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 300));
    return views;
  }

  testWidgets('the stop button is a native action even while the document is blank', (tester) async {
    final calls = <String>[];
    await open(tester, calls);
    calls.clear();
    await tester.tap(find.byIcon(Icons.stop_circle_outlined));
    await tester.pump();
    expect(calls, contains('stop'));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 12));
  });

  for (final failure in ['500', 'offline', 'terminated', 'outside', 'blank', 'back']) {
    testWidgets('full page $failure returns to native UI and leaves capture running', (tester) async {
      final calls = <String>[];
      final views = await open(tester, calls);
      final c = views.controllers.single;
      expect(c.lastUri!.path, '/base/full');
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.text('Back to app'), findsOneWidget);
      expect(
        tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.stop_circle_outlined)).onPressed,
        isNotNull,
      );
      final delegate = c.delegate!;
      delegate.onPageFinished!(c.lastUri.toString());
      delegate.onHttpError!(
        HttpResponseError(response: WebResourceResponse(uri: Uri.parse('$server/style'), statusCode: 500)),
      );
      await tester.pump();
      expect(find.text('Back to app'), findsOneWidget);
      calls.clear();
      switch (failure) {
        case '500':
          delegate.onHttpError!(HttpResponseError(response: WebResourceResponse(uri: c.lastUri, statusCode: 500)));
        case 'offline':
          delegate.onWebResourceError!(
            const WebResourceError(errorCode: -2, description: 'offline', isForMainFrame: true),
          );
        case 'terminated':
          delegate.onWebResourceError!(
            const WebResourceError(
              errorCode: 2,
              description: 'gone',
              errorType: WebResourceErrorType.webContentProcessTerminated,
            ),
          );
        case 'outside':
          delegate.onUrlChange!(const UrlChange(url: 'https://example.invalid/elsewhere'));
        case 'blank':
          await tester.pump(const Duration(seconds: 8));
        case 'back':
          await tester.tap(find.text('Back to app'));
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(views.loadedUris.last.path, '/base/today');
      expect(calls, isNot(contains('stop')));
      expect(calls, isNot(contains('account')));
      final prefs = await SharedPreferences.getInstance();
      expect(UiSession(prefs, owner(server, 'a'), server).web(true), isFalse);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets('offline layout keeps Me last, restores titles and opens an overridden item', (tester) async {
    final views = await open(tester, [], full: false);
    expect(views.loadedUris.single.path, '/base/today');
    final nav = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(nav.destinations.cast<NavigationDestination>().map((d) => d.label), ['Today', 'Feed', 'Me']);
    await tester.tap(find.text('Me'));
    await tester.pumpAndSettle();
    expect(find.text('To-dos'), findsNothing);
    expect(find.text('Settings'), findsOneWidget);
    await tester.tap(find.text('Queue'));
    await tester.pump();
    expect(views.loadedUris.last.path, '/base/queue');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('native interface stays visible and allowed days, labels and actions follow the server', (tester) async {
    tester.view.physicalSize = const Size(390, 2300);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = AccountPrivacyApi(
      client: MockClient((req) async {
        if (req.url.path.endsWith('/lang')) return http.Response('{"lang":"en"}', 200);
        if (req.url.path.endsWith('/state')) return http.Response('{}', 200);
        return http.Response('{"audio_retention_days":180,"allowed":[null,90,180,0]}', 200);
      }),
    );
    final layout = UiLayout.parse({
      ...body,
      'audio_retention_options': [180, 0],
    }, server);
    String? opened;
    bool? chosen;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          body: SettingsPage(
            version: '1',
            onCheckUpdate: () {},
            onWeb: (_, path) => opened = path,
            settings: Settings()
              ..server = server
              ..token = 'a',
            adapter: SelfHostedAuthAdapter(),
            onLockScreenTalk: (_) async {},
            onLanguage: (_) {},
            privacyApi: api,
            layout: layout,
            webAvailable: true,
            onInterface: (value) => chosen = value,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings_check_update')), findsNothing);
    expect(find.byKey(const Key('settings_keep_recordings')), findsNothing);
    expect(tester.widget<ChoiceChip>(find.byKey(const Key('retention_chip_180'))).selected, isTrue);
    expect(find.byKey(const Key('retention_chip_30')), findsNothing);
    await tester.tap(find.text('Dictionary'));
    expect(opened, '/words');
    await tester.tap(find.text('Interface'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Web interface'));
    await tester.pumpAndSettle();
    expect(chosen, isTrue);
  });
}
