import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeManagedAdapter extends AccountAuthAdapter {
  AccountSession? _session;
  int refreshCalls = 0;
  AccountSession? nextRefreshedSession;

  _FakeManagedAdapter([this._session]);

  @override
  AuthMode get mode => AuthMode.managed;

  @override
  AccountSession? get currentSession => _session;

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
    if (nextRefreshedSession != null) {
      _session = nextRefreshedSession;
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
    });

    await Recorder.start(
      server: 'https://cloud.example.invalid',
      token: 'jwt-1',
      uploadToken: 'up-1',
      device: 'TestPhone',
      archive: true,
      source: 'mic',
      slices: defaultSlices,
    );
    expect(calls.last.method, 'start');
    expect((calls.last.arguments as Map)['token'], 'up-1');
    expect((calls.last.arguments as Map)['uploadToken'], 'up-1');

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

  testWidgets('SettingsPage renders retention + clear voiceprints when supported and hides on old servers',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    var currentRetention = 90;
    var deleteCalled = 0;

    final api = AccountPrivacyApi(
      client: MockClient((req) async {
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
          return http.Response(jsonEncode({'ok': true}), 200);
        }
        return http.Response('not found', 404);
      }),
    );

    final settings = Settings()
      ..server = 'https://self.example.invalid'
      ..token = 'tok-1'
      ..device = 'Phone';

    tester.view.physicalSize = const Size(420 * 2, 1600 * 2);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: SettingsPage(
          settings: settings,
          onSaved: () async {},
          privacyApi: api,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings_privacy_data_card')), findsOneWidget);
    expect(find.byKey(const Key('retention_chip_forever')), findsOneWidget);
    expect(find.byKey(const Key('retention_chip_90')), findsOneWidget);
    expect(find.byKey(const Key('retention_chip_30')), findsOneWidget);
    expect(find.byKey(const Key('retention_chip_0')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('retention_chip_30')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('retention_chip_30')));
    await tester.pumpAndSettle();
    expect(currentRetention, 30);

    await tester.ensureVisible(find.byKey(const Key('settings_clear_voiceprints_tile')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings_clear_voiceprints_tile')));
    await tester.pumpAndSettle();
    expect(find.text('Clear all voiceprints?'), findsOneWidget);
    expect(find.textContaining('Contacts, profiles, transcripts'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm_clear_voiceprints_button')));
    await tester.pumpAndSettle();
    expect(deleteCalled, 1);

    // Old server (404): section hidden, zero errors.
    final oldApi = AccountPrivacyApi(client: MockClient((_) async => http.Response('not found', 404)));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: SettingsPage(key: const ValueKey('old_server'), settings: settings, onSaved: () async {}, privacyApi: oldApi),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings_privacy_data_card')), findsNothing);
  });

  testWidgets('Home and SettingsPage mount managed adapter slots without modifying self-hosted flow', (tester) async {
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

    // Me tab renders managed entries and Settings renders managed account + privacy slots.
    await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
    await tester.pumpAndSettle();
    expect(find.text('Account & Plan'), findsOneWidget);

    await tester.tap(find.widgetWithText(ListTile, 'Settings'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fake_managed_account_section')), findsOneWidget);
    expect(find.text('Scan QR code'), findsNothing);
    await tester.scrollUntilVisible(find.byKey(const Key('fake_managed_privacy_ext')), 150);
    expect(find.byKey(const Key('fake_managed_privacy_ext')), findsOneWidget);

    // Scroll back up to sign out and confirm empty upload credentials go to native recorder.
    await tester.scrollUntilVisible(find.byKey(const Key('fake_managed_sign_out')), -150);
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
      'token': 'legacy-static-tok',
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
    expect(prefs.getString('token'), 'legacy-static-tok');

    // Me tab shows existing self-hosted server host; Settings exposes switch back to managed account.
    await tester.tap(find.widgetWithText(NavigationDestination, 'Me'));
    await tester.pumpAndSettle();
    expect(find.text('old-selfhosted.example.invalid'), findsOneWidget);

    await tester.tap(find.widgetWithText(ListTile, 'Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Scan QR code'), findsOneWidget);
    expect(find.byKey(const Key('settings_switch_to_managed_button')), findsOneWidget);

    // User explicitly switching to managed mode returns cleanly to managed sign-in screen.
    await tester.tap(find.byKey(const Key('settings_switch_to_managed_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);
    expect(accountCalls.last['token'], '');
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byType(ActionChip), findsNothing);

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
    await tester.tap(find.byKey(const Key('empty_switch_to_managed_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fake_managed_sign_in')), findsOneWidget);

    // P1-2: Sign in, then trigger refresh failure -> notifySessionExpired() returns Home to sign-in page.
    await tester.tap(find.byKey(const Key('fake_managed_sign_in')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const Key('fake_managed_sign_in')), findsNothing);
    expect(accountCalls.last['token'], 'up-1');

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
}
