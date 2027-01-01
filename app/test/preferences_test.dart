// 设置's switches (kept and told to the native side, or back as they were), and leaving an account whose
// recorder does not stop.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/account_page.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const channel = MethodChannel('live_record/recorder');

/// A disk that does not take the switches' writes.
class _FullDisk extends InMemorySharedPreferencesStore {
  _FullDisk(super.data) : super.withData();
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      !key.endsWith('glance') && !key.endsWith('archive') && await super.setValue(valueType, key, value);
}

void main() {
  late List<MethodCall> calls;
  late Object? Function(MethodCall call) native;

  Future<void> open(WidgetTester tester, List<String> path) async {
    calls = [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'deviceName' => 'Phone',
        'version' => '1.0.0+1',
        'nearby' => <Object>[],
        'recorder' || 'permissions' => <String, Object>{},
        _ => native(call),
      };
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates, supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('en'), home: Home()));
    await tester.pumpAndSettle();
    for (final label in path) {
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  }

  Object? idle(MethodCall call) => call.method == 'status' ? <String, Object>{} : null;
  List<Object?> glances() => [for (final c in calls) if (c.method == 'glance') (c.arguments as Map)['on']];
  bool shown(WidgetTester tester, String key) => tester.widget<SwitchListTile>(find.byKey(Key(key))).value;
  const signedIn = {'server': 'http://127.0.0.1:1', 'token': 'test'};

  testWidgets('the lock screen switch is kept and told to the native side, on, off and on', (tester) async {
    SharedPreferences.setMockInitialValues(signedIn);
    native = idle;
    await open(tester, ['Me', 'Settings']);
    calls.clear();
    final kept = <bool?>[];
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byKey(const Key('lock_screen_talk_switch')));
      await tester.pumpAndSettle();
      kept.add((await SharedPreferences.getInstance()).getBool('glance'));
    }
    expect(glances(), [true, false, true]);
    expect(kept, [true, false, true]);
    expect(shown(tester, 'lock_screen_talk_switch'), isTrue);
    expect(find.byType(SnackBar), findsNothing);
    await close(tester);
  });

  testWidgets('a native side that refuses the lock screen switch: it goes back everywhere and says so', (tester) async {
    SharedPreferences.setMockInitialValues(signedIn);
    native = (call) => call.method == 'glance' && (call.arguments as Map)['on'] == true ? throw PlatformException(code: 'x') : idle(call);
    await open(tester, ['Me', 'Settings']);
    calls.clear();
    await tester.tap(find.byKey(const Key('lock_screen_talk_switch')));
    await tester.pumpAndSettle();
    expect(glances(), [true, false]);
    expect((await SharedPreferences.getInstance()).getBool('glance'), isFalse);
    expect(shown(tester, 'lock_screen_talk_switch'), isFalse);
    expect(find.textContaining("Couldn't save"), findsOneWidget);
    await close(tester);
  });

  testWidgets('legacy archive asks before expiry, saves once and never interrupts recording', (tester) async {
    SharedPreferences.setMockInitialValues({...signedIn, 'archive': true});
    int? saved;
    native = (call) {
      if (call.method == 'recordingCopies') {
        expect(call.arguments, isNull);
        return {'days': saved ?? -1, 'prompt': saved == null, 'free': 999999999};
      }
      if (call.method == 'setRecordingCopies') {
        saved = call.arguments['days'] as int;
        return true;
      }
      return idle(call);
    };
    await open(tester, []);
    expect(find.textContaining('existing copies'), findsOneWidget);
    await tester.tap(find.byKey(const Key('copies_3')));
    await tester.pumpAndSettle();
    expect(saved, 3);
    expect(calls.where((c) => c.method == 'stop'), isEmpty);
    await close(tester);
    await open(tester, []);
    expect(find.textContaining('existing copies'), findsNothing);
    expect(find.textContaining('Less than 1 GB'), findsOneWidget);
    await close(tester);
  });

  testWidgets('lock screen: a switch that cannot be written goes back and says so', (tester) async {
    const key = 'lock_screen_talk_switch';
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = _FullDisk({for (final e in signedIn.entries) 'flutter.${e.key}': e.value});
    native = idle;
    await open(tester, ['Me', 'Settings']);
    calls.clear();
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
    expect(shown(tester, key), false);
    expect(glances(), isNot(contains(true)));
    expect(find.textContaining("Couldn't save"), findsOneWidget);
    await close(tester);
  });

  testWidgets('one of the two server settings missing: only that one is asked for again', (tester) async {
    tester.view.physicalSize = const Size(390, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final asked = <String>[];
    var up = false;
    final api = AccountPrivacyApi(client: MockClient((req) async {
      asked.add(req.url.path);
      if (req.url.path == '/api/lang') return http.Response('{"lang":"zh"}', 200);
      if (req.url.path.endsWith('state')) return http.Response('{}', 200);
      return up ? http.Response(jsonEncode({'audio_retention_days': 30, 'allowed': [null, 30]}), 200) : http.Response('', 503);
    }));
    await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates, supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(body: SettingsPage(
            version: '1', onCheckUpdate: () {}, onWeb: (_, _) {},
            settings: Settings()..server = 'https://example.invalid'..token = 'test',
            adapter: SelfHostedAuthAdapter(), onLockScreenTalk: (_) async {}, onLanguage: (_) {}, privacyApi: api))));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('clear_voiceprints_tile')), findsOneWidget);
    expect(find.byKey(const Key('data_unavailable')), findsOneWidget);
    up = true;
    asked.clear();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(asked, ['/api/audio-retention']);
    expect(find.byKey(const Key('retention_chip_30')), findsOneWidget);
    expect(find.byKey(const Key('data_unavailable')), findsNothing);
  });

  testWidgets('a retention saved while the retry for the voiceprints is still out: it stays', (tester) async {
    tester.view.physicalSize = const Size(390, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Completer<http.Response>? state;  // the first ask is refused, the retry waits
    final api = AccountPrivacyApi(client: MockClient((req) async {
      if (req.url.path == '/api/lang') return http.Response('{"lang":"zh"}', 200);
      if (req.url.path.endsWith('state')) return state?.future ?? http.Response('', 503);
      final days = req.method == 'PUT' ? jsonDecode(req.body)['audio_retention_days'] : 180;
      return http.Response(jsonEncode({'audio_retention_days': days, 'allowed': [null, 90, 30]}), 200);
    }));
    await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates, supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(body: SettingsPage(
            version: '1', onCheckUpdate: () {}, onWeb: (_, _) {},
            settings: Settings()..server = 'https://example.invalid'..token = 'test',
            adapter: SelfHostedAuthAdapter(), onLockScreenTalk: (_) async {}, onLanguage: (_) {}, privacyApi: api))));
    await tester.pumpAndSettle();
    bool on(String chip) => tester.widget<ChoiceChip>(find.byKey(Key('retention_chip_$chip'))).selected;
    // The server dropped 180 days from its allowed set, but the saved value still applies.
    expect(on('180'), isTrue);
    expect(tester.widget<ChoiceChip>(find.byKey(const Key('retention_chip_180'))).onSelected, isNull);
    state = Completer();
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.tap(find.byKey(const Key('retention_chip_30')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(on('30'), isTrue);
    expect(find.byKey(const Key('retention_chip_180')), findsNothing);
    state.complete(http.Response('{}', 200));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('clear_voiceprints_tile')), findsOneWidget);
    expect(on('30'), isTrue);
  });

  // a host that keeps saying it records, and one that never answers the stop
  for (final hangs in [false, true]) {
    testWidgets('signing out while the recorder ${hangs ? 'never answers' : 'stays running'}: cleared after the wait', (tester) async {
      SharedPreferences.setMockInitialValues(signedIn);
      native = (call) => switch (call.method) {
            'status' => {'running': true, 'source': 'mic'},
            'stop' when hangs => Future<Object?>.delayed(const Duration(days: 1)),
            _ => null,
          };
      await open(tester, ['Me']);
      await tester.tap(find.byKey(const Key('account_card')));
      await tester.pumpAndSettle();
      calls.clear();
      await tester.tap(find.byKey(const Key('account_sign_out')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account_leave_confirm')));
      await tester.pump(const Duration(seconds: 5));
      expect(calls.where((c) => c.method == 'account'), isEmpty);  // still waiting for the last pieces
      expect(find.byType(AccountPage), findsOneWidget);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pump(const Duration(seconds: 1));
      expect(calls.lastWhere((c) => c.method == 'account').arguments, {'server': '', 'token': ''});
      expect((await SharedPreferences.getInstance()).getString('token') ?? '', '');
      expect(find.byType(AccountPage), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(days: 1));
    });
  }

  testWidgets('a stop that fails: the account stays, says so, and signing out can be tried again', (tester) async {
    SharedPreferences.setMockInitialValues(signedIn);
    var broken = true, running = true;
    native = (call) {
      if (call.method == 'stop') {
        if (broken) throw PlatformException(code: 'x');
        running = false;
      }
      return call.method == 'status' ? {'running': running, 'source': 'mic'} : null;
    };
    await open(tester, ['Me']);
    await tester.tap(find.byKey(const Key('account_card')));
    await tester.pumpAndSettle();
    Future<void> leave() async {
      await tester.tap(find.byKey(const Key('account_sign_out')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account_leave_confirm')));
      await tester.pumpAndSettle();
    }

    await leave();
    expect(find.textContaining("Couldn't sign out"), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getString('token'), 'test');
    broken = false;
    await leave();
    expect(find.byType(AccountPage), findsNothing);
    await close(tester);
  });
}
