import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:live_record/account_auth.dart';
import 'package:live_record/consent.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/settings_page.dart';
import 'package:live_record/telemetry.dart';
import 'package:live_record/telemetry_config.dart';
import 'package:live_record/telemetry_heartbeat.dart';
import 'package:live_record/telemetry_preview_page.dart';
import 'package:live_record/telemetry_sanitizer.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Construct synthetic canary strings dynamically so repository static scanners see no false positives.
final _canarySecret = ['sk', 'canary', 'secret', '7f3a9b2c'].join('-');
final _canaryPath = ['', 'Users', 'canary-owner', 'private', 'recording.m4a'].join('/');
final _canaryEmail = ['canary-person-lin', 'canary.invalid'].join('@');
const _canaryPerson = 'canary-person-lin';
const _canaryTag = 'canary-tag-value';
const _canaryExtra = 'canary-extra-value';
const _canaryContext = 'canary-context-value';
const _canaryBreadcrumb = 'canary-breadcrumb-msg';
const _canaryMessage = 'canary-exception-message';

class _RecordingTransport implements Transport {
  _RecordingTransport(this.options);
  final SentryOptions options;
  final List<Uint8List> rawEnvelopes = [];

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    final chunks = await envelope.envelopeStream(options).toList();
    final total = chunks.fold<int>(0, (acc, c) => acc + c.length);
    final bytes = Uint8List(total);
    var offset = 0;
    for (final c in chunks) {
      bytes.setRange(offset, offset + c.length, c);
      offset += c.length;
    }
    rawEnvelopes.add(bytes);
    return envelope.header.eventId ?? SentryId.newId();
  }
}

void main() {
  group('TelemetryConfig', () {
    test('defaults to unconfigured when build defines are empty', () {
      final cfg = TelemetryConfig.fromEnvironment(dsn: '', heartbeatUrl: '', channel: '');
      expect(cfg.isConfigured, isFalse);
      expect(cfg.hasSentry, isFalse);
      expect(cfg.hasHeartbeat, isFalse);
      expect(cfg.displayEndpointHost, '');
    });

    test('extracts display host without exposing DSN key', () {
      final sampleDsn = Uri(
        scheme: 'https',
        userInfo: '0123456789abcdef0123456789abcdef',
        host: 'telemetry.example.invalid',
        path: '/1',
      ).toString();
      final cfg = TelemetryConfig.fromEnvironment(
        dsn: sampleDsn,
        heartbeatUrl: '',
        channel: 'testflight',
      );
      expect(cfg.isConfigured, isTrue);
      expect(cfg.displayEndpointHost, 'telemetry.example.invalid');
      expect(cfg.displayEndpointHost.contains('0123456789abcdef'), isFalse);
    });
  });

  group('L1/L2 Dart whole-event whitelist & canary sanitization', () {
    test('reconstructs only allowed keys, strips canaries and paths, preserves in_app', () {
      final poisoned = SentryEvent(
        eventId: SentryId.fromId('11111111111111111111111111111111'),
        timestamp: DateTime.utc(2026, 12, 27, 12, 0, 0),
        platform: 'dart',
        level: SentryLevel.error,
        release: 'alldayrec@1.8.0+100',
        dist: '100',
        environment: 'canary-env',
        serverName: 'canary-host',
        logger: 'canary-logger',
        transaction: '/canary/route',
        message: SentryMessage('$_canaryMessage $_canarySecret'),
        user: SentryUser(
          id: 'canary-user-id',
          username: _canaryPerson,
          email: _canaryEmail,
          data: {'canary_key': _canarySecret},
        ),
        tags: {
          'app_version': '1.8.0',
          'build_number': '100',
          'channel': 'testflight',
          'platform': 'ios',
          'os_major': '18',
          'device_ram_tier': '8g',
          'daily_ephemeral_id': '0123456789abcdef',
          'canary_tag': _canaryTag,
          'canary_path': _canaryPath,
        },
        // ignore: deprecated_member_use
        extra: {'canary_extra': _canaryExtra},
        breadcrumbs: [Breadcrumb(message: _canaryBreadcrumb, data: {'canary_key': _canarySecret})],
        exceptions: [
          SentryException(
            type: 'StateError',
            value: '$_canaryMessage $_canarySecret $_canaryPerson $_canaryPath',
            module: 'live_record.home',
            stackTrace: SentryStackTrace(
              frames: [
                SentryStackFrame(
                  fileName: _canaryPath,
                  absPath: _canaryPath,
                  function: '_HomeState._tick',
                  package: 'live_record',
                  lineNo: 42,
                  contextLine: 'final v = "$_canarySecret";',
                  vars: {'canary_var': _canarySecret},
                ),
              ],
            ),
            mechanism: Mechanism(
              type: 'generic',
              handled: false,
              description: _canarySecret,
              data: {'canary': _canaryExtra},
            ),
          ),
        ],
        debugMeta: DebugMeta(
          images: [
            DebugImage(
              type: 'macho',
              debugId: 'abc123',
              codeFile: _canaryPath,
              debugFile: _canaryPath,
            ),
          ],
        ),
      );
      poisoned.contexts['canary_context'] = {'k': _canaryContext};

      final clean = sanitizeSentryEvent(
        poisoned,
        isEnabled: true,
        enforcedChannel: 'testflight',
      );
      expect(clean, isNotNull);

      final jsonMap = clean!.toJson();
      final extraKeys = jsonMap.keys.toSet().difference(kAllowedTelemetryEventKeys);
      expect(extraKeys, isEmpty);

      final blob = jsonEncode(jsonMap).toLowerCase();
      for (final poison in [
        _canarySecret,
        'canary-owner',
        _canaryPerson,
        _canaryEmail,
        _canaryTag,
        _canaryExtra,
        _canaryContext,
        _canaryBreadcrumb,
        _canaryMessage,
        'canary-user-id',
        'canary-host',
      ]) {
        expect(blob.contains(poison.toLowerCase()), isFalse, reason: 'leaked $poison');
      }
      expect(blob.contains('/users/'), isFalse);

      // TestFlight must never carry daily_ephemeral_id.
      final tags = (jsonMap['tags'] as Map).cast<String, dynamic>();
      expect(tags['channel'], 'testflight');
      expect(tags.containsKey('daily_ephemeral_id'), isFalse);

      // Exception value must be empty; frame must be basename-only and in_app=true.
      final exc = ((jsonMap['exception'] as Map)['values'] as List).first as Map;
      expect(exc['value'], '');
      final frame = ((exc['stacktrace'] as Map)['frames'] as List).first as Map;
      expect(frame['filename'], 'recording.m4a');
      expect(frame['in_app'], isTrue);
      expect(frame.containsKey('abs_path'), isFalse);
      expect(frame.containsKey('vars'), isFalse);
      expect(frame.containsKey('context_line'), isFalse);

      // debug_meta paths must be basenames only.
      final img = ((jsonMap['debug_meta'] as Map)['images'] as List).first as Map;
      expect(img['code_file'], 'recording.m4a');
      expect(img['debug_file'], 'recording.m4a');
    });

    test('rejects poisoned values on allowed tag keys and strips daily_ephemeral_id on testflight', () {
      final clean = whitelistTelemetryTags({
        'app_version': '1.8.0; drop table',
        'build_number': '100',
        'channel': 'unknown_store',
        'platform': 'linux',
        'os_major': '18.2',
        'device_ram_tier': '64g',
        'daily_ephemeral_id': 'not-hex-value!!!',
        'extra_key': 'bad',
      });
      expect(clean, {'build_number': '100'});

      final storeTags = whitelistTelemetryTags({
        'channel': 'app_store',
        'daily_ephemeral_id': '0123456789abcdef',
      });
      expect(storeTags['daily_ephemeral_id'], '0123456789abcdef');

      final tfTags = whitelistTelemetryTags({
        'channel': 'testflight',
        'daily_ephemeral_id': '0123456789abcdef',
      });
      expect(tfTags.containsKey('daily_ephemeral_id'), isFalse);
    });

    test('returns null immediately when disabled', () {
      final ev = SentryEvent(message: SentryMessage('hello'));
      expect(sanitizeSentryEvent(ev, isEnabled: false), isNull);
    });

    test('safeIdentifier re-validates basename after stripping path separators', () {
      final urlWithQuery = 'https://host.invalid/api?k=$_canarySecret';
      final spacedPath = ['', 'Users', 'alice', 'My Note.m4a'].join('/');
      final cleanPath = ['', 'build', 'out', 'MainActivity.kt'].join('/');
      expect(telemetrySafeIdentifier(urlWithQuery), isNull);
      expect(telemetrySafeIdentifier(spacedPath), isNull);
      expect(telemetrySafeIdentifier('C:\\Users\\alice\\My Note.m4a'), isNull);
      expect(telemetrySafeIdentifier(cleanPath), 'MainActivity.kt');
      expect(telemetrySafeIdentifier('_HomeState._tick'), '_HomeState._tick');
    });

    test('L1 wire-level SentryClient + mock Transport emits only whitelisted event envelope bytes', () async {
      final sampleDsn = Uri(
        scheme: 'http',
        userInfo: '0123456789abcdef0123456789abcdef',
        host: '127.0.0.1',
        port: 9000,
        path: '/1',
      ).toString();
      final options = SentryOptions(dsn: sampleDsn);
      final transport = _RecordingTransport(options);
      Telemetry.configureBaseSentryOptions(
        options,
        dsn: sampleDsn,
        release: 'alldayrec@1.8.0+100',
        dist: '100',
        environment: 'testflight',
        enforcedChannel: 'testflight',
        isEnabled: () => true,
      );
      options.transport = transport;

      final client = SentryClient(options);
      final hub = Hub(options)..bindClient(client);
      final scope = Scope(options)
        ..setUser(SentryUser(id: 'canary-user-id', username: _canaryPerson, email: _canaryEmail))
        ..setTag('app_version', '1.8.0')
        ..setTag('channel', 'testflight')
        ..setTag('daily_ephemeral_id', '0123456789abcdef')
        ..setTag('canary_tag', _canaryTag)
        ..setContexts('canary_ctx', {'k': _canaryContext})
        ..addBreadcrumb(Breadcrumb(message: _canaryBreadcrumb));

      final poisoned = SentryEvent(
        platform: 'dart',
        level: SentryLevel.error,
        exceptions: [
          SentryException(
            type: 'https://host.invalid/api?k=$_canarySecret',
            value: '$_canaryMessage $_canarySecret $_canaryPerson $_canaryPath',
            stackTrace: SentryStackTrace(
              frames: [
                SentryStackFrame(
                  fileName: _canaryPath,
                  absPath: _canaryPath,
                  function: 'https://host.invalid/fn?x=1',
                  package: 'live_record',
                  lineNo: 12,
                ),
              ],
            ),
          ),
        ],
      );

      await client.captureEvent(poisoned, scope: scope);
      await hub.startTransaction('canary-tx', 'op').finish();
      // ignore: invalid_use_of_internal_member
      await client.captureLog(
        SentryLog(
          timestamp: DateTime.now().toUtc(),
          traceId: SentryId.newId(),
          level: SentryLogLevel.info,
          body: 'canary-log-message $_canarySecret',
          attributes: {'canary': SentryAttribute.string(_canarySecret)},
        ),
        scope: scope,
      );
      // ignore: invalid_use_of_internal_member
      await client.captureMetric(
        SentryCounterMetric(
          timestamp: DateTime.now().toUtc(),
          name: 'canary-metric-key',
          value: 1,
          traceId: SentryId.newId(),
        ),
        scope: scope,
      );
      await client.captureFeedback(
        SentryFeedback(message: 'canary-feedback $_canarySecret'),
        scope: scope,
      );
      await client.close();

      // Strictly 1 envelope (only the sanitized error event; 0 log/metric/feedback/client_report).
      expect(transport.rawEnvelopes.length, 1);
      final wireText = utf8.decode(transport.rawEnvelopes.first);
      final wireLower = wireText.toLowerCase();
      for (final poison in [
        _canarySecret,
        'canary-owner',
        _canaryPerson,
        _canaryEmail,
        _canaryTag,
        _canaryContext,
        _canaryBreadcrumb,
        _canaryMessage,
        'canary-user-id',
        'canary-log-message',
        'canary-metric-key',
        'canary-feedback',
      ]) {
        expect(wireLower.contains(poison.toLowerCase()), isFalse, reason: 'wire leaked $poison');
      }

      // Parse envelope lines: header \n itemHeader \n itemPayload.
      final lines = wireText.split('\n').where((l) => l.isNotEmpty).toList();
      expect(lines.length, 3);
      final itemHeader = (jsonDecode(lines[1]) as Map).cast<String, dynamic>();
      expect(itemHeader['type'], 'event');
      final eventJson = (jsonDecode(lines[2]) as Map).cast<String, dynamic>();
      expect(eventJson.keys.toSet().difference(kAllowedTelemetryEventKeys), isEmpty);
      final tags = (eventJson['tags'] as Map).cast<String, dynamic>();
      expect(tags['channel'], 'testflight');
      expect(tags.containsKey('daily_ephemeral_id'), isFalse);
      final exc = ((eventJson['exception'] as Map)['values'] as List).first as Map;
      expect(exc['type'], 'Error');
      expect(exc['value'], '');
      final frame = ((exc['stacktrace'] as Map)['frames'] as List).first as Map;
      expect(frame['function'], isNull);
      expect(frame['filename'], 'recording.m4a');
      expect(lines[2].toLowerCase().contains('/users/'), isFalse);
    });
  });

  group('L1 Heartbeat Schema v1 & ClickHouse dedup invariants', () {
    test('TestFlight omits daily_ephemeral_id (null) and passes schema validation', () async {
      SharedPreferences.setMockInitialValues({});
      final posted = <Map<String, Object?>>[];
      final cfg = const TelemetryConfig(
        dsn: '',
        heartbeatUrl: 'http://127.0.0.1:9000/api/v1/heartbeat',
        channel: 'testflight',
        environment: 'testflight',
      );
      final client = TelemetryHeartbeatClient(
        config: cfg,
        nowUtc: () => DateTime.utc(2026, 12, 27, 15, 0, 0),
        rng: Random(42),
        httpClientFactory: () => MockClient((req) async {
          posted.add((jsonDecode(req.body) as Map).cast<String, Object?>());
          return http.Response('', 204);
        }),
      );
      const device = HeartbeatDeviceContext(
        appVersion: '1.8.0',
        buildNumber: '100',
        platform: 'ios',
        osMajor: 18,
        deviceRamTier: '8g',
        cpuCoresBucket: 6,
        hasHardwareBean: true,
      );

      final ok = await client.sendIfDue(isEnabled: () => true, device: device);
      expect(ok, isTrue);
      expect(posted.length, 1);
      expect(validateHeartbeatSchemaV1(posted.first), isEmpty);
      expect(posted.first['channel'], 'testflight');
      expect(posted.first['daily_ephemeral_id'], isNull);

      // Same UTC day does not re-send.
      final okAgain = await client.sendIfDue(isEnabled: () => true, device: device);
      expect(okAgain, isFalse);
      expect(posted.length, 1);
    });

    test('retry across UTC midnight reuses exact same utc_date and report_id', () async {
      SharedPreferences.setMockInitialValues({});
      final posted = <Map<String, Object?>>[];
      var now = DateTime.utc(2026, 12, 27, 23, 59, 50);
      var statusCode = 503;

      final cfg = const TelemetryConfig(
        dsn: '',
        heartbeatUrl: 'http://127.0.0.1:9000/api/v1/heartbeat',
        channel: 'app_store',
        environment: 'production',
      );
      final client = TelemetryHeartbeatClient(
        config: cfg,
        nowUtc: () => now,
        rng: Random(7),
        httpClientFactory: () => MockClient((req) async {
          posted.add((jsonDecode(req.body) as Map).cast<String, Object?>());
          return http.Response('', statusCode);
        }),
      );
      const device = HeartbeatDeviceContext(
        appVersion: '1.8.0',
        buildNumber: '100',
        platform: 'android',
        osMajor: 14,
        deviceRamTier: '8g',
        cpuCoresBucket: 8,
      );

      // First attempt fails (503).
      expect(await client.sendIfDue(isEnabled: () => true, device: device), isFalse);
      expect(posted.length, 1);
      final firstDate = posted[0]['utc_date'];
      final firstReportId = posted[0]['report_id'];
      expect(firstDate, '2026-12-27');
      expect(validateHeartbeatSchemaV1(posted[0]), isEmpty);
      expect(posted[0]['daily_ephemeral_id'], matches(RegExp(r'^[0-9a-f]{16}$')));

      // Advance across UTC midnight and retry (now succeeds 204).
      now = DateTime.utc(2026, 12, 28, 0, 0, 10);
      statusCode = 204;
      expect(await client.sendIfDue(isEnabled: () => true, device: device), isTrue);
      expect(posted.length, 2);
      expect(posted[1]['utc_date'], firstDate);
      expect(posted[1]['report_id'], firstReportId);
    });

    test('disabled or unconfigured heartbeat sends zero HTTP requests', () async {
      SharedPreferences.setMockInitialValues({});
      var hits = 0;
      final cfg = const TelemetryConfig(
        dsn: '',
        heartbeatUrl: 'http://127.0.0.1:9000/api/v1/heartbeat',
        channel: 'testflight',
        environment: 'testflight',
      );
      final client = TelemetryHeartbeatClient(
        config: cfg,
        httpClientFactory: () => MockClient((_) async {
          hits++;
          return http.Response('', 204);
        }),
      );
      const device = HeartbeatDeviceContext(
        appVersion: '1.8.0',
        buildNumber: '100',
        platform: 'ios',
        osMajor: 18,
        deviceRamTier: '8g',
        cpuCoresBucket: 6,
      );
      expect(await client.sendIfDue(isEnabled: () => false, device: device), isFalse);
      expect(hits, 0);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('telemetry_hb_pending_report_id'), isNull);
      expect(prefs.getString('telemetry_ephemeral_id'), isNull);
    });
  });

  group('L3 Consent onboarding & Settings UI', () {
    tearDown(() {
      Telemetry.resetForTest();
    });

    List<MethodCall> installMocks(WidgetTester tester) {
      final telemetryCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(Telemetry.channel, (call) async {
        telemetryCalls.add(call);
        if (call.method == 'nativeIsEnabled') return false;
        if (call.method == 'nativeDeviceInfo') {
          return {'osMajor': 15, 'deviceRamTier': '8g', 'thermalPeak': 0};
        }
        return 'ok';
      });
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
        if (call.method == 'version') return '1.8.0+100';
        if (call.method == 'recorder') return <String, Object?>{};
        return null;
      });
      return telemetryCalls;
    }

    testWidgets('Consent checkbox is checked by default, zero init before confirm, uncheck keeps 0 init', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final telemetryCalls = installMocks(tester);
      final cfg = const TelemetryConfig(
        dsn: '',
        heartbeatUrl: 'http://127.0.0.1:9000/api/v1/heartbeat',
        channel: 'testflight',
        environment: 'testflight',
      );
      Telemetry.resetForTest(
        config: cfg,
        heartbeatClient: TelemetryHeartbeatClient(
          config: cfg,
          httpClientFactory: () => MockClient((_) async => http.Response('', 204)),
        ),
      );

      await tester.pumpWidget(const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('zh'),
        home: Consent(child: Text('HOME_READY')),
      ));
      await tester.pumpAndSettle();

      final boxFinder = find.byKey(const Key('consent_telemetry_checkbox'));
      await tester.ensureVisible(boxFinder);
      await tester.pumpAndSettle();
      expect(boxFinder, findsOneWidget);
      expect(find.byIcon(Icons.shield_outlined), findsNothing);  // the build asks for usage data: never says it collects none
      expect(tester.widget<CheckboxListTile>(boxFinder).value, isTrue);
      // Strictly zero init while sitting on onboarding page with checkbox checked.
      expect(telemetryCalls.where((c) => c.method == 'nativeInit'), isEmpty);
      expect(Telemetry.instance.isEnabled, isFalse);

      // Uncheck and confirm -> still zero init.
      await tester.tap(boxFinder);
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(boxFinder).value, isFalse);

      final agreeBtn = find.byKey(const Key('consent_agree_button'));
      await tester.ensureVisible(agreeBtn);
      await tester.pumpAndSettle();
      await tester.tap(agreeBtn);
      await tester.pumpAndSettle();
      expect(find.text('HOME_READY'), findsOneWidget);
      expect(telemetryCalls.where((c) => c.method == 'nativeInit'), isEmpty);
      expect(Telemetry.instance.isEnabled, isFalse);
      expect((await SharedPreferences.getInstance()).getBool(kTelemetryEnabledPrefKey), isFalse);
    });

    testWidgets('Settings toggle disables telemetry and preview shows exact payload', (tester) async {
      SharedPreferences.setMockInitialValues({
        'consented': true,
        kTelemetryEnabledPrefKey: true,
      });
      final telemetryCalls = installMocks(tester);
      final cfg = const TelemetryConfig(
        dsn: '',
        heartbeatUrl: 'http://127.0.0.1:9000/api/v1/heartbeat',
        channel: 'testflight',
        environment: 'testflight',
      );
      Telemetry.resetForTest(
        config: cfg,
        heartbeatClient: TelemetryHeartbeatClient(
          config: cfg,
          httpClientFactory: () => MockClient((_) async => http.Response('', 204)),
        ),
      );

      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        home: Scaffold(body: SettingsPage(
            settings: Settings(), version: '1.0.0+1', adapter: SelfHostedAuthAdapter(), onKeepRecordings: (_) async {},
            onLockScreenTalk: (_) async {}, onLanguage: (_) {}, onCheckUpdate: () {}, onWeb: (_, _) {})),
      ));
      await tester.pumpAndSettle();

      final listView = find.byType(ListView);
      final switchFinder = find.byKey(const Key('settings_telemetry_switch'));
      await tester.drag(listView, const Offset(0, -500));
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(switchFinder).value, isTrue);

      // Open payload preview page.
      final previewTile = find.byKey(const Key('settings_telemetry_preview_tile'));
      await tester.ensureVisible(previewTile);
      await tester.pumpAndSettle();
      await tester.tap(previewTile);
      await tester.pumpAndSettle();
      expect(find.byType(TelemetryPreviewPage), findsOneWidget);
      expect(find.textContaining('127.0.0.1:9000'), findsOneWidget);
      expect(find.textContaining('diagnostic_heartbeat'), findsOneWidget);
      await tester.drag(find.byType(ListView), const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(find.textContaining('StateError'), findsOneWidget);

      // Back to Settings and turn telemetry OFF.
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.ensureVisible(switchFinder);
      await tester.pumpAndSettle();
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(switchFinder).value, isFalse);
      expect(Telemetry.instance.isEnabled, isFalse);
      expect((await SharedPreferences.getInstance()).getBool(kTelemetryEnabledPrefKey), isFalse);
      expect(telemetryCalls.where((c) => c.method == 'nativeClose'), isNotEmpty);
    });

    testWidgets('Consent default-checked confirm enables telemetry and sends heartbeat', (tester) async {
      SharedPreferences.setMockInitialValues({});
      installMocks(tester);
      final posted = <Map<String, Object?>>[];
      final cfg = const TelemetryConfig(
        dsn: '',
        heartbeatUrl: 'http://127.0.0.1:9000/api/v1/heartbeat',
        channel: 'testflight',
        environment: 'testflight',
      );
      Telemetry.resetForTest(
        config: cfg,
        heartbeatClient: TelemetryHeartbeatClient(
          config: cfg,
          httpClientFactory: () => MockClient((req) async {
            posted.add((jsonDecode(req.body) as Map).cast<String, Object?>());
            return http.Response('', 204);
          }),
        ),
      );

      await tester.pumpWidget(const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('zh'),
        home: Consent(child: Text('HOME_READY')),
      ));
      await tester.pumpAndSettle();

      // Default checked -> zero requests before confirming.
      expect(posted, isEmpty);
      final agreeBtn = find.byKey(const Key('consent_agree_button'));
      await tester.ensureVisible(agreeBtn);
      await tester.pumpAndSettle();
      await tester.tap(agreeBtn);
      await tester.pumpAndSettle();

      expect(find.text('HOME_READY'), findsOneWidget);
      expect(Telemetry.instance.isEnabled, isTrue);
      expect((await SharedPreferences.getInstance()).getBool(kTelemetryEnabledPrefKey), isTrue);
      expect(posted.length, 1);
      expect(posted.first['channel'], 'testflight');
      expect(posted.first['daily_ephemeral_id'], isNull);
    });

    testWidgets('Unconfigured open-source build hides telemetry UI and stays strictly inert', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final telemetryCalls = installMocks(tester);
      Telemetry.resetForTest(
        config: const TelemetryConfig(dsn: '', heartbeatUrl: '', channel: 'github_apk', environment: 'production'),
      );

      await tester.pumpWidget(const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('zh'),
        home: Consent(child: Text('HOME_READY')),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('consent_telemetry_checkbox')), findsNothing);

      await Telemetry.instance.enable();
      expect(Telemetry.instance.isEnabled, isFalse);
      expect(telemetryCalls.where((c) => c.method == 'nativeInit'), isEmpty);
    });

    testWidgets('Malformed DSN fails open without wedging Consent onboarding or startup', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final telemetryCalls = installMocks(tester);
      final badCfg = const TelemetryConfig(
        dsn: 'not-a-valid-dsn',
        heartbeatUrl: '',
        channel: 'testflight',
        environment: 'testflight',
      );
      Telemetry.resetForTest(config: badCfg);

      await tester.pumpWidget(const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('zh'),
        home: Consent(child: Text('HOME_READY')),
      ));
      await tester.pumpAndSettle();

      final agreeBtn = find.byKey(const Key('consent_agree_button'));
      await tester.ensureVisible(agreeBtn);
      await tester.pumpAndSettle();
      await tester.tap(agreeBtn);
      await tester.pumpAndSettle();

      // Must enter Home smoothly, leave telemetry disabled, and close half-initialized native SDK.
      expect(find.text('HOME_READY'), findsOneWidget);
      expect(Telemetry.instance.isEnabled, isFalse);
      expect(telemetryCalls.where((c) => c.method == 'nativeClose'), isNotEmpty);

      // Subsequent launch with stored telemetry_enabled=true + malformed DSN also fails open.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      SharedPreferences.setMockInitialValues({'consented': true, kTelemetryEnabledPrefKey: true});
      Telemetry.resetForTest(config: badCfg);
      await tester.pumpWidget(const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('zh'),
        home: Consent(child: Text('HOME_SECOND_LAUNCH')),
      ));
      await tester.pumpAndSettle();
      expect(find.text('HOME_SECOND_LAUNCH'), findsOneWidget);
      expect(Telemetry.instance.isEnabled, isFalse);

      // Also verify Sentry's own empty-path ArgumentError shape fails open.
      Telemetry.resetForTest(
        config: const TelemetryConfig(
          dsn: 'https://pub@127.0.0.1/',
          heartbeatUrl: '',
          channel: 'testflight',
          environment: 'testflight',
        ),
      );
      expect(await Telemetry.instance.setEnabled(true), isFalse);
      expect(Telemetry.instance.isEnabled, isFalse);
    });

    testWidgets('onAppResumed sends daily heartbeat across UTC day boundary', (tester) async {
      SharedPreferences.setMockInitialValues({});
      installMocks(tester);
      final posted = <Map<String, Object?>>[];
      var now = DateTime.utc(2026, 12, 27, 23, 59, 0);
      final cfg = const TelemetryConfig(
        dsn: '',
        heartbeatUrl: 'http://127.0.0.1:9000/api/v1/heartbeat',
        channel: 'testflight',
        environment: 'testflight',
      );
      Telemetry.resetForTest(
        config: cfg,
        heartbeatClient: TelemetryHeartbeatClient(
          config: cfg,
          nowUtc: () => now,
          httpClientFactory: () => MockClient((req) async {
            posted.add((jsonDecode(req.body) as Map).cast<String, Object?>());
            return http.Response('', 204);
          }),
        ),
      );

      await Telemetry.instance.setEnabled(true);
      await tester.pumpAndSettle();
      expect(posted.length, 1);
      expect(posted.last['utc_date'], '2026-12-27');

      // Same day resume -> no duplicate send.
      await Telemetry.instance.onAppResumed();
      expect(posted.length, 1);

      // Next UTC day resume -> sends new heartbeat for the new UTC day.
      now = DateTime.utc(2026, 12, 28, 0, 5, 0);
      await Telemetry.instance.onAppResumed();
      expect(posted.length, 2);
      expect(posted.last['utc_date'], '2026-12-28');
    });
  });
}
