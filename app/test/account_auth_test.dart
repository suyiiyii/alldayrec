import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/account_page.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder.dart';
import 'package:live_record/recorder_status.dart';
import 'package:live_record/session_controller.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/settings_page.dart';
import 'package:live_record/upload_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeManagedAdapter extends AccountAuthAdapter {
  AccountSession? _session;
  int refreshCalls = 0;
  bool transientFailure = false;
  AccountSession? nextRefreshedSession;

  _FakeManagedAdapter([this._session]);

  @override
  AuthMode get mode => AuthMode.managed;

  @override
  AccountSession? get currentSession => _session;

  void replayExpiry() => notifySessionExpired();

  @override
  Future<AccountSession?> restoreSession({
    required String savedServer,
    required String savedToken,
    required String deviceName,
  }) async =>
      _session;

  @override
  Future<AccountSession?> refreshSession() async {
    refreshCalls++;
    if (transientFailure) return null;
    if (nextRefreshedSession != null) {
      _session = nextRefreshedSession;
      await notifySessionRefreshed(_session!);
      return _session;
    }
    _session = null;
    notifySessionExpired();
    return null;
  }

  @override
  Future<void> signOut() async {
    _session = null;
  }

  @override
  Uri webViewUri(AccountSession session, String path) => Uri.parse('${session.server}$path');

  @override
  String accountSubtitle(AccountSession? session, {required String notSignedInLabel}) =>
      session?.displayLabel ?? notSignedInLabel;

  @override
  String? signInMethodLabel(AccountSession session) => 'Example ID';

  @override
  Widget? buildSignInPage(BuildContext context, AccountUiHost host) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FilledButton(
              key: const Key('fake_managed_sign_in'),
              onPressed: () async {
                final next = const AccountSession(
                  server: 'https://example.invalid',
                  accessToken: 'jwt-1',
                  uploadToken: 'up-1',
                  accountId: 'user-1',
                  displayLabel: 'Managed User',
                );
                _session = next;
                await host.onSessionChanged(next);
              },
              child: const Text('Managed Sign In'),
            ),
            if (host.onSwitchToSelfHosted != null)
              TextButton(
                key: const Key('fake_switch_to_self_hosted'),
                onPressed: host.onSwitchToSelfHosted,
                child: const Text('Use Self-Hosted'),
              ),
          ],
        ),
      );

  @override
  Widget? buildAccountSettingsSection(BuildContext context, AccountUiHost host) => Card.outlined(
        key: const Key('fake_managed_account_section'),
        child: ListTile(
          title: const Text('Managed Account'),
          trailing: TextButton(
            key: const Key('fake_managed_sign_out'),
            onPressed: () async {
              await signOut();
              await host.onSignedOut();
            },
            child: const Text('Sign out'),
          ),
        ),
      );

  @override
  Widget? buildPrivacySettings(BuildContext context, AccountUiHost host) =>
      const Text('Region', key: Key('fake_managed_privacy_settings'));

  @override
  Widget? buildPrivacyExtension(BuildContext context, AccountUiHost host) => const Card.outlined(
        key: Key('fake_managed_privacy_ext'),
        child: ListTile(title: Text('Managed Privacy Slot')),
      );

  @override
  List<AccountMeEntry> buildMeEntries(BuildContext context, AccountUiHost host) => [
        AccountMeEntry(
          icon: Icons.verified_user_outlined,
          title: 'Account & Plan',
          onTap: () {},
        ),
      ];
}

void main() {
  test('SelfHostedAuthAdapter preserves default behavior and redacts credentials in toString', () async {
    final adapter = SelfHostedAuthAdapter();
    expect(adapter.mode, AuthMode.selfHosted);
    final restored = await adapter.restoreSession(
      savedServer: 'https://self.example.invalid',
      savedToken: 'tok-secret-value',
      deviceName: 'TestPhone',
    );
    expect(restored, isNotNull);
    expect(restored!.isSignedIn, isTrue);
    expect(restored.effectiveUploadToken, 'tok-secret-value');
    expect(restored.toString(), isNot(contains('tok-secret-value')));
    expect(
      adapter.webViewUri(restored, '/live').toString(),
      'https://self.example.invalid/live?token=tok-secret-value',
    );
    expect(adapter.webViewCookies(restored), isEmpty);
    expect(adapter.accountSubtitle(restored, notSignedInLabel: 'Not signed in'), 'self.example.invalid');
    expect(adapter.accountSubtitle(null, notSignedInLabel: 'Not signed in'), 'Not signed in');
    expect(await adapter.refreshSession(), isNull);
  });

  test('Recorder separates uploadToken from interactive token when provided', () async {
    final calls = <MethodCall>[];
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));

    // Self-hosted: no uploadToken passed -> uses token directly, no extra key.
    await Recorder.account('https://self.example.invalid', 'static-tok');
    expect(calls.last.method, 'account');
    expect(calls.last.arguments, {'server': 'https://self.example.invalid', 'token': 'static-tok'});

    // Managed: uploadToken takes precedence for native background uploader.
    await Recorder.account('https://cloud.example.invalid', 'jwt-1', uploadToken: 'up-1');
    expect(calls.last.arguments, {
      'server': 'https://cloud.example.invalid',
      'token': 'up-1',
      'uploadToken': 'up-1',
      'ownershipBearer': 'jwt-1',
    });

    await Recorder.start(
      server: 'https://cloud.example.invalid',
      token: 'jwt-1',
      uploadToken: 'up-1',
      accountId: 'user-1',
      device: 'TestPhone',
      source: 'mic',
      slices: defaultSlices,
    );
    expect(calls.last.method, 'start');
    expect((calls.last.arguments as Map).containsKey('archive'), isFalse);
    expect((calls.last.arguments as Map)['token'], 'up-1');
    expect((calls.last.arguments as Map)['uploadToken'], 'up-1');
    expect((calls.last.arguments as Map)['accountId'], 'user-1');

    // P1-2: Managed account missing accountId must still pass pollTalk=false even if caller asks for pollTalk=true.
    await Recorder.start(
      server: 'https://cloud.example.invalid',
      token: 'jwt-1',
      uploadToken: 'up-1',
      accountId: null,
      pollTalk: true,
      device: 'TestPhone',
      source: 'mic',
      slices: defaultSlices,
    );
    expect((calls.last.arguments as Map)['pollTalk'], isFalse);
    expect((calls.last.arguments as Map)['uploadToken'], 'up-1');
    expect((calls.last.arguments as Map).containsKey('accountId'), isFalse);

    // Explicit self-hosted start passes pollTalk=true.
    await Recorder.start(
      server: 'https://self.example.invalid',
      token: 'static-tok',
      pollTalk: true,
      device: 'TestPhone',
      source: 'mic',
      slices: defaultSlices,
    );
    expect((calls.last.arguments as Map)['pollTalk'], isTrue);
    expect((calls.last.arguments as Map).containsKey('uploadToken'), isFalse);

    // Settings.save(persistToken: false) removes plain SharedPreferences token.
    SharedPreferences.setMockInitialValues({'server': 'https://old.example.invalid', 'token': 'plain-1'});
    final s = Settings()
      ..server = 'https://cloud.example.invalid'
      ..token = 'jwt-1'
      ..uploadToken = 'up-1';
    expect(s.effectiveUploadToken, 'up-1');
    await s.save(persistToken: false);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('token'), isNull);
    s.authMode = 'managed';
    s.uploadToken = '';
    expect(s.hasUploadCredentials, isFalse);
    await s.save();
    expect(prefs.getString('token'), isNull);
  });

  test('AccountPrivacyApi supports retention, voiceprint clear, 404 hide, and 401 refresh retry', () async {
    var retentionCalls = 0;
    final mockClient = MockClient((req) async {
      if (req.url.path == '/api/audio-retention' && req.method == 'GET') {
        retentionCalls++;
        if (req.headers['Authorization'] == 'Bearer old-1') {
          return http.Response('{"detail":"expired"}', 401);
        }
        expect(req.headers['Authorization'], 'Bearer new-1');
        return http.Response(
          jsonEncode({'audio_retention_days': null, 'mode': 'forever', 'allowed': [null, 0, 30, 90]}),
          200,
        );
      }
      if (req.url.path == '/api/audio-retention' && req.method == 'PUT') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        expect(body['audio_retention_days'], 30);
        return http.Response(
          jsonEncode({'audio_retention_days': 30, 'mode': '30d', 'allowed': [null, 0, 30, 90]}),
          200,
        );
      }
      if (req.url.path == '/api/voiceprints/state' && req.method == 'GET') {
        return http.Response(jsonEncode({'voice_learning_state': 'active', 'allowed': true}), 200);
      }
      if (req.url.path == '/api/voiceprints' && req.method == 'DELETE') {
        return http.Response(jsonEncode({'ok': true, 'clips_removed': 2}), 200);
      }
      return http.Response('not found', 404);
    });

    final adapter = _FakeManagedAdapter(const AccountSession(
      server: 'https://api.example.invalid',
      accessToken: 'old-1',
      uploadToken: 'up-1',
    ))
      ..nextRefreshedSession = const AccountSession(
        server: 'https://api.example.invalid',
        accessToken: 'new-1',
        uploadToken: 'up-1',
      );
    final settings = Settings()
      ..server = 'https://api.example.invalid'
      ..token = 'old-1';
    final api = AccountPrivacyApi(client: mockClient);

    final state = await api.fetchAudioRetention(settings, adapter: adapter);
    expect(adapter.refreshCalls, 1);
    expect(retentionCalls, 2);
    expect(settings.token, 'new-1');
    expect(state?.audioRetentionDays, isNull);

    final updated = await api.updateAudioRetention(settings, 30, adapter: adapter);
    expect(updated.audioRetentionDays, 30);
    expect(await api.supportsVoiceprintClear(settings, adapter: adapter), isTrue);
    final cleared = await api.clearVoiceprints(settings, adapter: adapter);
    expect(cleared['ok'], isTrue);

    // Older server returning 404 gracefully hides both controls.
    final oldApi = AccountPrivacyApi(client: MockClient((_) async => http.Response('not found', 404)));
    expect(await oldApi.fetchAudioRetention(settings), isNull);
    expect(await oldApi.supportsVoiceprintClear(settings), isFalse);
  });

  testWidgets('Settings has retention + clear voiceprints when supported and says so on old servers',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    var currentRetention = 90;
    var deleteCalled = 0, deleteWorks = true;
    Completer<void>? held;
    final clears = <(bool, int)>[];  // what the provider's section hears, and the requests made by then
    final adapter = SelfHostedAuthAdapter(), busy = adapter.consentBusy;
    busy.addListener(() => clears.add((busy.value, deleteCalled)));
    final languages = <String>[];
    final pages = <(String, String)>[];
    var reject = true;

    final api = AccountPrivacyApi(
      client: MockClient((req) async {
        if (req.url.path == '/api/lang') {
          if (req.method == 'GET') return http.Response('{"lang":"en"}', 200);
          expect(req.method, 'PUT');
          expect(jsonDecode(req.body), {'lang': 'zh'});
          return reject ? http.Response('', 503) : http.Response('{"lang":"zh"}', 200);
        }
        if (req.url.path == '/api/audio-retention' && req.method == 'GET') {
          return http.Response(
            jsonEncode({'audio_retention_days': currentRetention, 'allowed': [null, 0, 30, 90]}),
            200,
          );
        }
        if (req.url.path == '/api/audio-retention' && req.method == 'PUT') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          currentRetention = (body['audio_retention_days'] as num?)?.toInt() ?? -1;
          return http.Response(
            jsonEncode({'audio_retention_days': body['audio_retention_days'], 'allowed': [null, 0, 30, 90]}),
            200,
          );
        }
        if (req.url.path == '/api/voiceprints/state') {
          return http.Response(jsonEncode({'voice_learning_state': 'active'}), 200);
        }
        if (req.url.path == '/api/voiceprints' && req.method == 'DELETE') {
          deleteCalled++;
          await held?.future;
          return http.Response(jsonEncode({'ok': true}), deleteWorks ? 200 : 503);
        }
        return http.Response('not found', 404);
      }),
    );

    final settings = Settings()
      ..server = 'https://self.example.invalid'
      ..token = 'tok-1'
      ..device = 'Phone';

    tester.view.physicalSize = const Size(420 * 2, 2600 * 2);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    Widget page() => MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: SettingsPage(
          settings: settings,
          version: '1',
          onCheckUpdate: () {},
          onWeb: (title, path) => pages.add((title, path)),
          privacyExtra: const Text('region', key: Key('extra')),
          adapter: adapter,
          onLanguage: languages.add,
          privacyApi: api,
        ),
      ),
    );
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('data_unavailable')), findsNothing);
    expect(find.byKey(const Key('retention_chip_forever')), findsOneWidget);
    expect(find.byKey(const Key('retention_chip_90')), findsOneWidget);
    expect(find.byKey(const Key('retention_chip_30')), findsOneWidget);
    expect(find.byKey(const Key('retention_chip_0')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('retention_chip_30')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('retention_chip_30')));
    await tester.pumpAndSettle();
    expect(currentRetention, 30);

    await tester.ensureVisible(find.byKey(const Key('clear_voiceprints_tile')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('clear_voiceprints_tile')));
    await tester.pumpAndSettle();
    expect(find.text('Clear all voiceprints?'), findsOneWidget);
    expect(find.textContaining('Contacts, profiles, transcripts'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm_clear_voiceprints_button')));
    await tester.pumpAndSettle();
    expect(deleteCalled, 1);
    expect(clears, [(true, 0), (false, 1)]);  // before the request goes out, and after its answer
    deleteWorks = false;  // refused or timed out: the server may have done it
    clears.clear();
    await tester.tap(find.byKey(const Key('clear_voiceprints_tile')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_clear_voiceprints_button')));
    await tester.pumpAndSettle();
    expect(clears, [(true, 1), (false, 2)]);
    // one at a time with the provider's save, also one that began while the question was open
    final clear = find.byKey(const Key('clear_voiceprints_tile'));
    await tester.tap(clear);
    await tester.pumpAndSettle();
    busy.value = true;
    await tester.tap(find.byKey(const Key('confirm_clear_voiceprints_button')));
    await tester.pump(const Duration(seconds: 1));
    expect(deleteCalled, 2);
    expect(tester.widget<ListTile>(clear).onTap, isNull);
    busy.value = false;
    await tester.pumpAndSettle();
    // a clear outlives its page: the next one waits for it
    held = Completer<void>();
    await tester.tap(clear);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm_clear_voiceprints_button')));
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(page());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.widget<ListTile>(clear).onTap, isNull);
    held.complete();
    await tester.pumpAndSettle();
    expect(deleteCalled, 3);
    expect(tester.widget<ListTile>(clear).onTap, isNotNull);
    expect(find.byKey(const Key('lock_screen_talk_switch')), findsNothing);
    expect(find.byKey(const Key('lock_screen_talk_info')), findsOneWidget);
    bool selected(String label) => tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, label)).selected;
    expect(selected('English'), isTrue);
    await tester.tap(find.text('中文'));
    await tester.pumpAndSettle();
    expect(languages, isEmpty);
    expect(selected('English'), isTrue);
    reject = false;
    await tester.tap(find.text('中文'));
    await tester.pumpAndSettle();
    expect(languages, ['zh']);
    expect(selected('中文'), isTrue);
    expect(find.text('Web and AI summary language'), findsOneWidget);
    expect(find.byKey(const Key('extra')), findsOneWidget);
    for (final row in ['Terms', 'Connect AI', 'Progress']) {
      await tester.ensureVisible(find.text(row));
      await tester.tap(find.text(row));
    }
    expect(pages, [('Terms', '/terms'), ('Connect AI', '/connect#ai'), ('Progress', '/progress')]);

    // Old server (404): says so instead of the controls, zero errors.
    final oldApi = AccountPrivacyApi(client: MockClient((_) async => http.Response('not found', 404)));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: SettingsPage(key: const ValueKey('old_server'), settings: settings, adapter: SelfHostedAuthAdapter(),
            version: '1', onCheckUpdate: () {}, onWeb: (_, _) {},
            onLanguage: (_) {}, privacyApi: oldApi),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('data_unavailable')), findsOneWidget);
    expect(find.byKey(const Key('clear_voiceprints_tile')), findsNothing);
    expect(find.byKey(const Key('lock_screen_talk_switch')), findsNothing);
    expect(find.byKey(const Key('lock_screen_talk_info')), findsOneWidget);
  });

  testWidgets('Me shows the managed account; its page has the adapter slots, sign-out and account deletion one tap away', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final accountCalls = <Map>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'account') accountCalls.add(Map.of(call.arguments as Map));
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));

    final adapter = _FakeManagedAdapter();
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: adapter),
    ));
    await tester.pumpAndSettle();

    // Unauthenticated managed mode renders adapter's sign-in slot instead of self-hosted prompt.
    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);

    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(ActionChip), findsNothing);
    await tester.tap(find.byKey(const Key('fake_managed_sign_in')));
    await tester.pumpAndSettle();

    // Me tab: the account card and managed entries; its page: the managed account + privacy slots.
    await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
    await tester.pumpAndSettle();
    expect(find.text('Account & Plan'), findsOneWidget);

    expect(find.text('Managed User'), findsOneWidget);
    expect(find.text('Managed account · Example ID'), findsOneWidget);
    await tester.tap(find.byKey(const Key('account_card')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fake_managed_account_section')), findsOneWidget);
    expect(find.byKey(const Key('account_sign_out')), findsNothing);  // the section has its own
    expect(find.text('Scan QR code'), findsNothing);
    expect(find.byKey(const Key('fake_managed_privacy_ext')), findsOneWidget);

    // The provider's privacy settings are in Settings, not with the account.
    expect(find.byKey(const Key('fake_managed_privacy_settings')), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, 'Settings'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const Key('fake_managed_privacy_settings')), 200,
        scrollable: find.descendant(of: find.byType(SettingsPage), matching: find.byType(Scrollable)).first);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('account_card')));
    await tester.pumpAndSettle();

    // Signing out sends empty upload credentials to the native recorder.
    await tester.tap(find.byKey(const Key('fake_managed_sign_out')));
    await tester.pumpAndSettle();
    expect(accountCalls.isNotEmpty, isTrue);
    expect(accountCalls.last['token'], '');
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(ActionChip), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
      'Legacy self-hosted upgrade preserves signed-in credentials under managed plugin without disruption',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'server': 'https://old-selfhosted.example.invalid',
      'token': 'old-key',
    });
    final accountCalls = <Map>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'account') accountCalls.add(Map.of(call.arguments as Map));
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));

    // Upgrading an existing self-hosted user to a dual-mode build MUST preserve server & token untouched.
    final adapter = _FakeManagedAdapter(null);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: adapter),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const Key('fake_managed_sign_in')), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('server'), 'https://old-selfhosted.example.invalid');
    expect(prefs.getString('token'), 'old-key');
    // The native process could still point at a previous account after a killed settings save.
    expect(accountCalls.single, {'server': 'https://old-selfhosted.example.invalid', 'token': 'old-key', 'pollTalk': true});

    // Me tab shows the existing self-hosted server's host; its page offers the managed account.
    await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
    await tester.pumpAndSettle();
    expect(find.text('old-selfhosted.example.invalid'), findsOneWidget);

    expect(find.text('Self-hosted server'), findsOneWidget);
    await tester.tap(find.byKey(const Key('account_card')));
    await tester.pumpAndSettle();
    expect(find.text('Scan QR code'), findsOneWidget);

    // Switching to managed mode asks first, then returns cleanly to the managed sign-in screen.
    await tester.ensureVisible(find.byKey(const Key('account_switch_mode')));
    await tester.tap(find.byKey(const Key('account_switch_mode')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountPage), findsOneWidget);
    await tester.tap(find.byKey(const Key('account_switch_mode')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('account_leave_confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);
    expect(accountCalls.last['token'], '');
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(ActionChip), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final stuck in [false, true]) {
    testWidgets('A signed-in managed account switches to a self-hosted server from the account page${stuck ? ', its recorder stuck running' : ''}', (tester) async {
      SharedPreferences.setMockInitialValues({'auth_mode': 'managed'});
      final accountCalls = <Map>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
          (call) async {
        if (call.method == 'deviceName') return 'TestPhone';
        if (call.method == 'version') return '1.0.0+1';
        if (call.method == 'status' && stuck) return {'running': true, 'source': 'mic'};
        if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
        if (call.method == 'account') accountCalls.add(Map.of(call.arguments as Map));
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));
      final adapter = _FakeManagedAdapter(const AccountSession(
          server: 'https://example.invalid', accessToken: 'jwt-1', uploadToken: 'up-1', accountId: 'user-1', displayLabel: 'Managed User'));
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Home(authAdapter: adapter),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account_card')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Switch to a self-hosted server'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account_leave_confirm')));
      for (var i = 0; stuck && i < 12; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pumpAndSettle();
      expect(adapter.currentSession, isNull);
      expect(accountCalls.last['token'], '');
      expect(find.text('Connect to a server'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('An upgrade from a managed account to a build without one drops it and connects to a self-hosted server', (tester) async {
    SharedPreferences.setMockInitialValues({'auth_mode': 'managed', 'server': 'https://managed.invalid', 'glance': true});
    final accountCalls = <Map>[];
    final opened = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.9.0+190';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'open') opened.add((call.arguments as Map)['url'] as String);
      if (call.method == 'account') accountCalls.add(Map.of(call.arguments as Map));
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: SelfHostedAuthAdapter()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Connect to a server'), findsOneWidget);
    expect(find.byKey(const Key('empty_switch_to_managed_button')), findsNothing);
    // the native side leaves the old account's queue instead of uploading to it
    expect(accountCalls.single, {'server': '', 'token': '', 'pollTalk': false});

    // someone without a server gets a way on
    for (final link in ['View demo', 'Setup guide']) {
      await tester.ensureVisible(find.text(link));
      await tester.tap(find.text(link));
    }
    expect(opened, [
      'https://suyiiyii.github.io/alldayrec/demo/',
      'https://suyiiyii.github.io/alldayrec/en/tutorial/first-run.html',
    ]);

    final fields = find.byType(TextField);
    await tester.ensureVisible(fields.at(0));
    await tester.enterText(fields.at(0), 'https://self.invalid');
    await tester.enterText(fields.at(1), 'own-token');
    await tester.ensureVisible(find.widgetWithText(FilledButton, 'Connect'));
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(accountCalls.last['server'], 'https://self.invalid');
    expect(accountCalls.last['token'], 'own-token');
    expect(accountCalls.last['accountId'], isNull);
    final p = await SharedPreferences.getInstance();
    expect(p.getString('auth_mode'), 'selfHosted');
    expect(p.getString('token'), 'own-token');

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('Dual-mode sign-in switches smoothly between managed and self-hosted, and returns on session expiry',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final accountCalls = <Map>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'),
        (call) async {
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      if (call.method == 'account') accountCalls.add(Map.of(call.arguments as Map));
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('live_record/recorder'), null));

    final adapter = _FakeManagedAdapter(null);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: adapter),
    ));
    await tester.pumpAndSettle();

    // Fresh install starts on managed sign-in with switch-to-self-hosted option.
    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);
    await tester.tap(find.byKey(const Key('fake_switch_to_self_hosted')));
    await tester.pumpAndSettle();

    // Switched to self-hosted empty view with option to return to managed sign-in.
    expect(find.text('Connect to a server'), findsOneWidget);
    expect(find.byKey(const Key('empty_switch_to_managed_button')), findsOneWidget);

    // Switch back to managed sign-in.
    await tester.ensureVisible(find.byKey(const Key('empty_switch_to_managed_button')));
    await tester.tap(find.byKey(const Key('empty_switch_to_managed_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);

    // P1-2: Sign in, then trigger refresh failure -> notifySessionExpired() returns Home to sign-in page.
    await tester.tap(find.byKey(const Key('fake_managed_sign_in')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const Key('fake_managed_sign_in')), findsNothing);
    expect(accountCalls.last['token'], 'up-1');

    expect(accountCalls.last['accountId'], 'user-1');
    final count = accountCalls.length;
    // A delayed notification from an older session must not sign out the current owner.
    adapter.replayExpiry();
    await tester.pump();
    expect(accountCalls, hasLength(count));
    adapter.nextRefreshedSession = adapter.currentSession!.copyWith(accessToken: 'renewed');
    await adapter.refreshSession();
    adapter.transientFailure = true;
    expect(await adapter.refreshSession(), isNull);
    await tester.pump();
    expect(accountCalls, hasLength(count));
    expect(find.byKey(const Key('fake_managed_sign_in')), findsNothing);
    adapter.transientFailure = false;
    adapter.nextRefreshedSession = null;
    expect(await adapter.refreshSession(), isNull);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);
    expect(accountCalls.last['token'], '');
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(ActionChip), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
  const a = AccountSession(
    server: 'https://example.invalid',
    accessToken: 'jwt-a',
    uploadToken: 'up-a',
    accountId: 'a',
  );
  final b = a.copyWith(accountId: 'b', accessToken: 'jwt-b', uploadToken: 'up-b');
  Settings activeSettings() => Settings()
    ..authMode = 'managed'
    ..server = a.server
    ..token = a.accessToken
    ..uploadToken = a.uploadToken;

  test('Offline restore verifies the bound owner without disclosing the interactive credential', () async {
    final offline = a.copyWith(uploadToken: '');
    expect(offline.hasUploadCredentials, isFalse);
    final host = SessionController()..bind(offline);
    final settings = activeSettings()..uploadToken = '';
    final calls = <MethodCall>[];
    const channel = MethodChannel('live_record/recorder');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await host.syncRecorder(settings);
    expect(calls.single.method, 'account');
    expect(calls.single.arguments, {'server': a.server, 'accountId': 'a', 'verifyOnly': true});
    host.bind(b);
    await host.syncRecorder(settings);
    expect(calls, hasLength(1));
    expect(() => Recorder.start(server: a.server, token: a.accessToken, accountId: 'a',
        device: 'phone', source: 'mic', slices: {}), throwsA(isA<PlatformException>()));
    expect(calls, hasLength(1));
  });

  test('WebView refresh checks the top frame, origin, account generation and document replay count', () async {
    final settings = activeSettings();
    final host = SessionController()..bind(a);
    final adapter = _FakeManagedAdapter(a)..nextRefreshedSession = a.copyWith(accessToken: 'jwt-2');
    final replies = <String>[];
    String? url = 'https://untrusted.invalid/';
    var mainFrame = true;
    var open = true;
    final bridge = WebSessionBridge(
      sessions: host,
      adapter: adapter,
      active: () => open,
      currentUrl: () async => url,
      evaluate: (_) async => mainFrame,
      reply: (reply) async => replies.add(reply),
    );
    adapter.addSessionRefreshedListener((next) async {
      expect(host.rotate(settings, next, adapter.currentSession), isTrue);
    });
    const id = '1-2-3-4';
    for (final page in [null, 'data:,1', 'http://example.invalid', 'https://example.invalid:444', 'https://bad.invalid']) {
      url = page;
      await bridge.receive(id);
    }
    url = 'https://example.invalid/';
    final document = Uri.parse(url);
    mainFrame = false;
    await bridge.receive(id);
    mainFrame = true;
    await bridge.receive('1-2-3-4";arbitrary()');
    expect(adapter.refreshCalls, 0);
    await bridge.receive(id);
    expect(replies.single, 'window.__alldayrecSessionResult?.("1-2-3-4", true)');
    expect(settings.token, 'jwt-2');
    expect(settings.uploadToken, a.uploadToken);
    expect(await bridge.retryDocument(Uri.parse('https://example.invalid/api/thing')), isFalse);
    expect(await bridge.retryDocument(document), isTrue);
    bridge.started(document.toString());
    expect(await bridge.retryDocument(document), isFalse);
    open = false;
    await bridge.receive(id);
    open = true;
    host.bind(null);
    host.bind(a);
    await bridge.receive(id);
    expect(adapter.refreshCalls, 2);
    expect(replies, hasLength(1));
  });

  test('An obsolete privacy 401 cannot replay a destructive operation or mutate the new account', () async {
    final adapter = _FakeManagedAdapter(a)..nextRefreshedSession = b;
    final settings = activeSettings();
    final pending = Completer<http.Response>();
    final entered = Completer<void>();
    var requests = 0;
    final api = AccountPrivacyApi(client: MockClient((request) async {
      requests++;
      entered.complete();
      return pending.future;
    }));
    final result = api.clearVoiceprints(settings, adapter: adapter);
    await entered.future;
    adapter._session = b;
    settings.token = b.accessToken;
    settings.uploadToken = b.uploadToken;
    pending.complete(http.Response('', 401));
    await expectLater(result, throwsStateError);
    expect(requests, 1);
    expect(adapter.refreshCalls, 0);
    expect(settings.token, b.accessToken);
    expect(settings.uploadToken, b.uploadToken);
  });

  test('Only a bound account can rotate, and cookie writes finish before the next account', () async {
    final host = SessionController()..bind(a);
    final settings = activeSettings();
    expect(host.rotate(settings, b, b), isFalse);
    expect(host.rotate(settings, a.copyWith(uploadToken: 'other'), a), isFalse);
    expect(settings.token, a.accessToken);
    final entered = Completer<void>(), resume = Completer<void>();
    final events = <String>[];
    final write = host.serialize(() async {
      entered.complete();
      await resume.future;
      events.add('cookie-a');
    });
    await entered.future;
    final clear = host.serialize(() async {
      host.bind(null);
      events.add('clear');
    });
    final attach = host.serialize(() async {
      host.bind(b);
      events.add('cookie-b');
    });
    resume.complete();
    await Future.wait([write, clear, attach]);
    expect(events, ['cookie-a', 'clear', 'cookie-b']);
    expect(host.rotate(settings, a, a), isFalse);
    expect(host.owns(b), isTrue);
  });

  testWidgets('Revocation clears post-kill recovery while a temporary outage preserves it', (tester) async {
    SharedPreferences.setMockInitialValues({'auth_mode': 'managed', 'glance': true});
    final calls = <MethodCall>[];
    final channel = const MethodChannel('live_record/recorder');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status') {
        return {'running': false, 'micRecovery': {'code': 'killed', 'at': 1800000000000}};
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final adapter = _FakeManagedAdapter(a)..transientFailure = true;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Home(authAdapter: adapter),
    ));
    await tester.pumpAndSettle();
    await adapter.refreshSession();
    await tester.pump();
    expect(calls.where((c) => c.method == 'stop'), isEmpty);
    adapter.transientFailure = false;
    await adapter.refreshSession();
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'stop'), hasLength(1));
    expect(calls.lastWhere((c) => c.method == 'account').arguments, {'server': '', 'token': ''});
    expect((await SharedPreferences.getInstance()).getBool('glance'), isFalse);
    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test('Slices.fetch learns queueOwner without touching accountId, detects mismatch, and supports old servers', () async {
    final prevHttp = HttpOverrides.current;
    HttpOverrides.global = null;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var mode = 'old';
    srv.listen((req) async {
      final res = req.response;
      if (mode == '401') {
        res.statusCode = 401;
        res.write('{"detail":"unauthorized"}');
      } else if (mode == '403') {
        res.statusCode = 403;
        res.write('{"detail":"forbidden"}');
      } else if (mode == '404') {
        res.statusCode = 404;
        res.write('not found');
      } else if (mode == '500') {
        res.statusCode = 500;
        res.write('server error');
      } else if (mode == 'badjson') {
        res.statusCode = 200;
        res.write('not-json{');
      } else if (mode == 'old') {
        res.write(jsonEncode({'slice': defaultSlices, 'web_views': ['records']}));
      } else if (mode == 'v1') {
        res.write(jsonEncode({
          'slice': defaultSlices,
          'identity_version': 1,
          'instance_id': 'inst_srv1',
          'queue_owner': 'qo_alice_1',
          'server_verify_pub': 'DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD',
        }));
      } else if (mode == 'mismatch') {
        res.write(jsonEncode({
          'slice': defaultSlices,
          'identity_version': 1,
          'instance_id': 'inst_srv1',
          'queue_owner': 'qo_recreated_2',
          'server_verify_pub': 'DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD',
        }));
      }
      await res.close();
    });
    final channel = const MethodChannel('live_record/recorder');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => 'TestPhone');
    addTearDown(() async {
      await srv.close(force: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      HttpOverrides.global = prevHttp;
    });

    SharedPreferences.setMockInitialValues({});
    final url = 'http://127.0.0.1:${srv.port}';
    final s = Settings()
      ..server = url
      ..token = 'tok-1'
      ..authMode = 'selfHosted';
    await s.save();

    // 1. Old server without queue_owner works 100% compatibly.
    expect(await Slices.fetch(s), defaultSlices);
    expect(s.queueOwner, isNull);
    expect(s.instanceId, isNull);

    // 2. Upgraded server returns queue_owner + instance_id + server_verify_pub.
    mode = 'v1';
    ServerIdentityInfo? learned;
    expect(await Slices.fetch(s, onIdentity: (i) => learned = i), defaultSlices);
    expect(learned?.queueOwner, 'qo_alice_1');
    final reloaded = await Settings.load();
    expect(reloaded.queueOwner, 'qo_alice_1');
    expect(reloaded.instanceId, 'inst_srv1');
    expect(reloaded.serverVerifyPub, 'DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD');

    // 3. Mid-session identity mismatch triggers onIdentityMismatch and refuses to overwrite pinned owner.
    mode = 'mismatch';
    var mismatched = false;
    expect(await Slices.fetch(s, onIdentityMismatch: () => mismatched = true), isNull);
    expect(mismatched, isTrue);
    expect(s.queueOwner, 'qo_alice_1');

    // 4. Isolated credential probe distinguishes 200, 401, 403, 404 (legacy), 500, and invalid JSON.
    mode = '401';
    expect((await probeServerIdentity(url, 'revoked')).status, ServerProbeStatus.unauthorized);
    mode = '403';
    expect((await probeServerIdentity(url, 'denied')).status, ServerProbeStatus.forbidden);
    mode = '404';
    expect((await probeServerIdentity(url, 'old')).status, ServerProbeStatus.legacyNotFound);
    mode = '500';
    expect((await probeServerIdentity(url, 'err')).status, ServerProbeStatus.serverError);
    mode = 'badjson';
    expect((await probeServerIdentity(url, 'err')).status, ServerProbeStatus.serverError);
    mode = 'v1';
    final ok = await probeServerIdentity(url, 'tok-2');
    expect(ok.status, ServerProbeStatus.ok);
    expect(ok.identity?.queueOwner, 'qo_alice_1');

    // 5. PendingCredentialSwitch crash-recovery journal reconciles to complete target, complete previous, or missingToken.
    final p = await SharedPreferences.getInstance();
    final journalRecord = PendingCredentialSwitch(
      prevServer: 'http://srv-old.example.invalid:8770',
      prevTokenHash: PendingCredentialSwitch.tokenDigest('tok-old'),
      prevQueueOwner: 'qo_old',
      prevInstanceId: 'inst_old',
      prevServerId: 'srv_old',
      prevServerVerifyPub: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      targetServer: 'http://srv-new.example.invalid:8770',
      targetTokenHash: PendingCredentialSwitch.tokenDigest('tok-new'),
      queueOwner: 'qo_new',
      instanceId: 'inst_new',
      serverId: 'srv_new',
      serverVerifyPub: 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
      startedAtMs: 1700000000000,
    );
    await PendingCredentialSwitch.write(journalRecord);
    // Crash point A: new token written, metadata missing -> reconciles to complete target.
    final partialNew = Settings()..server = 'http://srv-new.example.invalid:8770'..token = 'tok-new';
    final rNew = await (await PendingCredentialSwitch.read())!.reconcile(partialNew, p);
    expect(rNew, PendingSwitchOutcome.restoredTarget);
    expect(partialNew.queueOwner, 'qo_new');
    expect(partialNew.instanceId, 'inst_new');
    expect(partialNew.serverVerifyPub, 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB');
    // Crash point B: old token intact, metadata cleared -> reconciles to complete previous.
    final partialOld = Settings()..server = 'http://srv-old.example.invalid:8770'..token = 'tok-old';
    final rOld = await (await PendingCredentialSwitch.read())!.reconcile(partialOld, p);
    expect(rOld, PendingSwitchOutcome.restoredPrevious);
    expect(partialOld.queueOwner, 'qo_old');
    expect(partialOld.instanceId, 'inst_old');
    // Crash point C: token cleared mid-server-change -> restores previous server metadata + returns missingToken.
    final partialEmpty = Settings()..server = 'http://srv-new.example.invalid:8770'..token = '';
    final rEmpty = await (await PendingCredentialSwitch.read())!.reconcile(partialEmpty, p);
    expect(rEmpty, PendingSwitchOutcome.missingToken);
    expect(partialEmpty.server, 'http://srv-old.example.invalid:8770');
    expect(partialEmpty.queueOwner, 'qo_old');
    // Crash point D (R3): unknown 3rd token on prevServer must NOT silently restore old owner -> returns mismatched.
    final unknownThird = Settings()..server = 'http://srv-old.example.invalid:8770'..token = 'tok-unknown-3rd';
    final rMismatch = await (await PendingCredentialSwitch.read())!.reconcile(unknownThird, p);
    expect(rMismatch, PendingSwitchOutcome.mismatched);
    expect(unknownThird.queueOwner, isNull);
    await PendingCredentialSwitch.clear();
    expect(await PendingCredentialSwitch.read(), isNull);
  });

  testWidgets('UploadAuthPausedBanner renders cleanly on 360px narrow English + large text without overflow', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    var reSignInTapped = 0;
    var viewPendingTapped = 0;
    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(size: Size(360, 800), textScaler: TextScaler.linear(1.3)),
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: UploadAuthPausedBanner(
            status: const {
              'pending': 1,
              'note': {'code': 'uploadUnauthorized', 'pending': 1},
            },
            onReSignIn: () => reSignInTapped++,
            onViewPending: () => viewPendingTapped++,
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('Uploads are paused. Unsent recordings stay on this phone.'), findsOneWidget);
    expect(find.textContaining('1 recordings'), findsNothing);
    expect(find.textContaining('401'), findsNothing);
    expect(find.textContaining('HTTP'), findsNothing);
    // Text occupies full content width instead of being crushed beside action buttons.
    final textBox = tester.getSize(find.textContaining('Uploads are paused.'));
    expect(textBox.width, greaterThan(260));
    await tester.tap(find.byKey(const Key('upload_auth_resign_in')));
    await tester.tap(find.byKey(const Key('upload_auth_view_pending')));
    expect(reSignInTapped, 1);
    expect(viewPendingTapped, 1);
  });

  testWidgets('UploadPage never shows Recording+Uploading while uploads are paused', (tester) async {
    final channel = const MethodChannel('live_record/recorder');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'status') {
        return {
          'running': true,
          'uploading': false,
          'uploadPaused': true,
          'uploadHaltedAt': 1700000000000,
          'pending': 2,
          'pendingBytes': 4096,
          'sent': 0,
          'note': {'code': 'uploadUnauthorized', 'pending': 2},
        };
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    final s = Settings()
      ..server = ''
      ..token = ''
      ..device = 'TestPhone';
    var reSignInCount = 0;
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: UploadPage(settings: s, onReSignIn: () => reSignInCount++)),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Recording continues. Uploads are paused.'), findsOneWidget);
    expect(find.text('Recording, uploading as it goes'), findsNothing);
    expect(find.text('Uploading'), findsNothing);
    expect(find.byKey(const Key('upload_page_resign_in')), findsOneWidget);
    await tester.tap(find.byKey(const Key('upload_page_resign_in')));
    expect(reSignInCount, 1);
  });

  testWidgets('Home pauses native upload on identity mismatch and preserves credentials on 500/403 re-login', (tester) async {
    final prevHttp = HttpOverrides.current;
    HttpOverrides.global = null;
    var mode = 'mismatch';
    final srv = (await tester.runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0)))!;
    srv.listen((req) async {
      final res = req.response;
      if (req.uri.path == '/api/client-config') {
        if (mode == 'mismatch') {
          res.write(jsonEncode({
            'slice': defaultSlices,
            'identity_version': 1,
            'instance_id': 'inst_srv1',
            'queue_owner': 'qo_other_account',
            'server_verify_pub': 'DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD',
          }));
        } else if (mode == '500') {
          res.statusCode = 500;
          res.write('internal error');
        } else if (mode == '403') {
          res.statusCode = 403;
          res.write('{"detail":"forbidden"}');
        } else if (mode == '200_no_id') {
          res.statusCode = 200;
          res.write(jsonEncode({'slice': defaultSlices}));
        }
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });

    final url = 'http://127.0.0.1:${srv.port}';
    SharedPreferences.setMockInitialValues({
      'auth_mode': 'selfHosted',
      'server': url,
      'token': 'orig-token',
      'instance_id': 'inst_srv1',
      'queue_owner': 'qo_orig_owner',
      'server_verify_pub': 'DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD',
    });
    final calls = <MethodCall>[];
    final channel = const MethodChannel('live_record/recorder');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status' || call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      return null;
    });
    addTearDown(() async {
      await srv.close(force: true);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      HttpOverrides.global = prevHttp;
    });

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Home(authAdapter: SelfHostedAuthAdapter()),
    ));
    await tester.pump();
    for (var i = 0; i < 40 && !calls.any((c) => c.method == 'pauseUpload'); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();

    // P1-2: Identity mismatch triggers real native pauseUpload('identityChanged') and displays mismatch banner.
    expect(
      calls.any((c) => c.method == 'pauseUpload' && (c.arguments as Map)['reason'] == 'identityChanged'),
      isTrue,
    );
    expect(find.byKey(const Key('upload_auth_paused_banner')), findsOneWidget);

    // P1-3 & R3: Re-signing in when server returns 500, 403, or 200-without-pinned-identity preserves old credentials.
    await tester.tap(find.byKey(const Key('upload_auth_resign_in')));
    await tester.pumpAndSettle();
    for (final failMode in ['500', '403', '200_no_id']) {
      mode = failMode;
      final fields = find.byType(TextField);
      await tester.ensureVisible(fields.at(1));
      await tester.enterText(fields.at(1), 'bad-attempt-$failMode');
      await tester.ensureVisible(find.widgetWithText(FilledButton, 'Connect'));
      await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      if (failMode == '403') {
        expect(find.textContaining('Your current connection was not changed'), findsOneWidget);
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('token'), 'orig-token');
      expect(prefs.getString('queue_owner'), 'qo_orig_owner');
      expect(prefs.getString('instance_id'), 'inst_srv1');
      expect(calls.where((c) => c.method == 'prepareSwitch'), isEmpty);
    }

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('R3: consecutive cold starts after missingToken interruption never clear native account', (tester) async {
    SharedPreferences.setMockInitialValues({
      'auth_mode': 'selfHosted',
      'server': 'http://srv-new.example.invalid:8770',
      'token': '',
    });
    await PendingCredentialSwitch.write(PendingCredentialSwitch(
      prevServer: 'http://srv-old.example.invalid:8770',
      prevTokenHash: PendingCredentialSwitch.tokenDigest('tok-old'),
      prevQueueOwner: 'qo_old',
      prevInstanceId: 'inst_old',
      targetServer: 'http://srv-new.example.invalid:8770',
      targetTokenHash: PendingCredentialSwitch.tokenDigest('tok-new'),
      queueOwner: 'qo_new',
      instanceId: 'inst_new',
      startedAtMs: 1700000000000,
    ));
    final calls = <MethodCall>[];
    final channel = const MethodChannel('live_record/recorder');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'deviceName') return 'TestPhone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status') return <String, Object>{'running': true, 'pending': 2};
      if (call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    for (var startNum = 1; startNum <= 2; startNum++) {
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Home(authAdapter: SelfHostedAuthAdapter()),
      ));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'stop'), isEmpty, reason: 'cold start #$startNum must not stop recording');
      expect(calls.where((c) => c.method == 'account'), isEmpty, reason: 'cold start #$startNum must not clear native account');
      expect(
        calls.where((c) => c.method == 'pauseUpload' && (c.arguments as Map)['reason'] == 'auth').length,
        startNum,
      );
      expect(await PendingCredentialSwitch.read(), isNotNull, reason: 'journal must survive cold start #$startNum');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    }
  });
}
