// Privacy-preserving 1.8.0 crash & diagnostic telemetry controller.
//
// Strict invariants:
//   - Zero native/Dart SDK initialization and zero network requests before explicit consent confirmation.
//   - Public open-source builds with empty endpoints stay completely inert even if enabled in prefs.
//   - Manual native-init first (`autoInitializeNativeSdk = false`), then `SentryFlutter.init` with
//     `enableScopeSync = false` and every Table A / Table B default collector explicitly disabled.
//   - Disabling in Settings immediately closes Dart + native SDKs, drops any in-flight event in
//     `beforeSend`, destroys `daily_ephemeral_id`, and halts heartbeat sends.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'recorder.dart';
import 'telemetry_config.dart';
import 'telemetry_heartbeat.dart';
import 'telemetry_sanitizer.dart';

const String kTelemetryEnabledPrefKey = 'telemetry_enabled';

class TelemetryPreviewSnapshot {
  final bool enabled;
  final bool configured;
  final String channel;
  final String environment;
  final String endpointHost;
  final String? lastHeartbeatDate;
  final String heartbeatJson;
  final String crashSampleJson;

  const TelemetryPreviewSnapshot({
    required this.enabled,
    required this.configured,
    required this.channel,
    required this.environment,
    required this.endpointHost,
    required this.lastHeartbeatDate,
    required this.heartbeatJson,
    required this.crashSampleJson,
  });
}

class Telemetry {
  static const MethodChannel channel = MethodChannel('live_record/telemetry');

  static Telemetry instance = Telemetry();

  TelemetryConfig config;
  TelemetryHeartbeatClient heartbeatClient;

  bool _enabled = false;
  bool _dartInitialized = false;
  Future<void>? _pendingOp;

  Telemetry({
    TelemetryConfig? config,
    TelemetryHeartbeatClient? heartbeatClient,
  })  : config = config ?? TelemetryConfig.fromEnvironment(),
        heartbeatClient = heartbeatClient ??
            TelemetryHeartbeatClient(config: config ?? TelemetryConfig.fromEnvironment());

  bool get isEnabled => _enabled;
  bool get isDartSdkEnabled => Sentry.isEnabled;

  /// Reset instance state for tests.
  @visibleForTesting
  static void resetForTest({
    TelemetryConfig? config,
    TelemetryHeartbeatClient? heartbeatClient,
  }) {
    final cfg = config ?? TelemetryConfig.fromEnvironment();
    instance = Telemetry(
      config: cfg,
      heartbeatClient: heartbeatClient ?? TelemetryHeartbeatClient(config: cfg),
    );
  }

  /// Read persisted preference without initializing any SDK.
  Future<bool> readStoredEnabled({SharedPreferences? prefs}) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    return p.getBool(kTelemetryEnabledPrefKey) ?? false;
  }

  /// Called on subsequent launches ONLY after `consented == true` is confirmed.
  /// Existing installs upgrading without `telemetry_enabled` stay disabled (`false`).
  /// Fail-open: never throws into app startup.
  Future<void> applyStoredConsent({SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      if (p.getBool('consented') != true) return;
      final stored = p.getBool(kTelemetryEnabledPrefKey) ?? false;
      if (stored) {
        await enable(prefs: p);
      }
    } catch (_) {
      _enabled = false;
    }
  }

  /// Save user's consent choice (from onboarding or Settings) and apply immediately.
  /// Returns the effective runtime enabled state (fail-open on init errors).
  Future<bool> setEnabled(bool value, {SharedPreferences? prefs}) async {
    SharedPreferences? p = prefs;
    try {
      p ??= await SharedPreferences.getInstance();
      await p.setBool(kTelemetryEnabledPrefKey, value);
      if (value) {
        await enable(prefs: p);
        if (!_enabled) {
          await p.setBool(kTelemetryEnabledPrefKey, false);
        }
      } else {
        await disable(prefs: p);
      }
    } catch (_) {
      if (value) {
        await _cleanupAfterFailure();
        try {
          await p?.setBool(kTelemetryEnabledPrefKey, false);
        } catch (_) {}
      } else {
        _enabled = false;
      }
    }
    return _enabled;
  }

  /// Trigger a best-effort daily heartbeat check when returning to the foreground,
  /// so long-lived background recording sessions still report across UTC day boundaries.
  Future<void> onAppResumed() async {
    if (!_enabled || !config.hasHeartbeat) return;
    try {
      final device = await _collectDeviceContext();
      if (!_enabled) return;
      await heartbeatClient.sendIfDue(
        isEnabled: () => _enabled,
        device: device,
      );
    } catch (_) {
      // Fail-open: never disrupt foreground resume.
    }
  }

  /// Query native SDK enabled status without triggering initialization.
  Future<bool> nativeIsEnabled() async {
    try {
      return await channel.invokeMethod<bool>('nativeIsEnabled') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Read non-identifying local device tier info (no network, no SDK init).
  Future<HeartbeatDeviceContext> _collectDeviceContext() async {
    String rawVersion = '0.0.0+0';
    try {
      rawVersion = await Recorder.version();
    } catch (_) {}
    final (appVersion, buildNumber) = parseAppVersion(rawVersion);

    bool hasBean = false;
    try {
      final rec = await Recorder.recorder();
      hasBean = rec['name'] != null;
    } catch (_) {}

    int osMajor = 1;
    String ramTier = 'le_4g';
    int? memPeakMbBucket;
    int? thermalPeak;
    Map<String, int>? exitReasonCounts;
    try {
      final info = await channel.invokeMethod<Map<dynamic, dynamic>>('nativeDeviceInfo');
      if (info != null) {
        final rawOs = info['osMajor'];
        if (rawOs is num && rawOs.toInt() >= 1) osMajor = rawOs.toInt().clamp(1, 99);
        final rawRam = info['deviceRamTier'];
        if (rawRam is String && kAllowedRamTiers.contains(rawRam)) ramTier = rawRam;
        final rawMem = info['memPeakMbBucket'];
        if (rawMem is num && rawMem.toInt() >= 0) memPeakMbBucket = rawMem.toInt();
        final rawThermal = info['thermalPeak'];
        if (rawThermal is num && rawThermal.toInt() >= 0) thermalPeak = rawThermal.toInt();
        final rawExits = info['exitReasonCounts'];
        if (rawExits is Map) {
          exitReasonCounts = {
            for (final e in rawExits.entries)
              if (e.key is String && e.value is num) e.key as String: (e.value as num).toInt(),
          };
        }
      }
    } catch (_) {}

    final platformName = defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android';
    return HeartbeatDeviceContext(
      appVersion: appVersion,
      buildNumber: buildNumber,
      platform: platformName,
      osMajor: osMajor,
      deviceRamTier: ramTier,
      cpuCoresBucket: Platform.numberOfProcessors.clamp(0, 256),
      hasHardwareBean: hasBean,
      memPeakMbBucket: memPeakMbBucket,
      thermalPeak: thermalPeak,
      exitReasonCounts: exitReasonCounts,
    );
  }

  /// Enable telemetry after explicit user confirmation:
  /// 1) manual native SDK init, 2) Dart SentryFlutter init (autoInitializeNativeSdk=false),
  /// 3) daily diagnostic heartbeat if configured.
  Future<void> enable({SharedPreferences? prefs}) {
    final op = _runSerialized(() => _enableImpl(prefs: prefs));
    return op;
  }

  Future<void> _cleanupAfterFailure() async {
    _enabled = false;
    if (_dartInitialized || Sentry.isEnabled) {
      try {
        await Sentry.close();
      } catch (_) {}
      _dartInitialized = false;
    }
    try {
      await channel.invokeMethod<Object?>('nativeClose');
    } catch (_) {}
  }

  /// Apply all Table A privacy-hardening options to a SentryOptions instance.
  /// Shared between production init and L1 wire-level serialization tests.
  static void configureBaseSentryOptions(
    SentryOptions options, {
    required String dsn,
    required String release,
    required String dist,
    required String environment,
    required String enforcedChannel,
    required bool Function() isEnabled,
  }) {
    options.dsn = dsn;
    options.release = release;
    options.dist = dist;
    options.environment = environment;
    options.debug = false;

    options.sendDefaultPii = false;
    options.enablePrintBreadcrumbs = false;
    options.recordHttpBreadcrumbs = false;
    options.captureFailedRequests = false;
    options.enableScopeSync = false; // PR2 requirement: explicit false
    options.sendClientReports = false;
    options.maxBreadcrumbs = 0;
    options.attachStacktrace = false;
    options.attachThreads = false;
    options.tracesSampleRate = null;

    // Mark our own Dart package frames as in-app for grouping/alerts.
    options.addInAppInclude('live_record');

    // v10 hard blocks: drop logs, metrics, transactions, feedback unconditionally.
    options.beforeSendLog = (_, _) => null;
    options.beforeSendMetric = (_, _) => null;
    options.beforeSendTransaction = (_, _) => null;
    options.beforeSendFeedback = (_, _) => null;
    options.beforeSend = (event, hint) => sanitizeSentryEvent(
          event,
          isEnabled: isEnabled(),
          enforcedChannel: enforcedChannel,
        );
  }

  Future<void> _enableImpl({SharedPreferences? prefs}) async {
    if (!config.isConfigured) {
      _enabled = false;
      return;
    }
    _enabled = true;
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      final device = await _collectDeviceContext();
      if (!_enabled) return;
      final release = 'alldayrec@${device.appVersion}+${device.buildNumber}';
      final dist = device.buildNumber;
      final ephemeralId = await heartbeatClient.getOrRotateDailyEphemeralId(
        prefs: p,
        isEnabled: () => _enabled,
      );
      if (!_enabled) return;

      final rawTags = <String, String>{
        'app_version': device.appVersion,
        'build_number': device.buildNumber,
        'channel': config.channel,
        'platform': device.platform,
        'os_major': '${device.osMajor}',
        'device_ram_tier': device.deviceRamTier,
        if (!config.isTestFlight && ephemeralId != null) 'daily_ephemeral_id': ephemeralId,
      };
      final tags = whitelistTelemetryTags(rawTags, enforcedChannel: config.channel);

      if (config.hasSentry) {
        // 1. Manual native SDK initialization first.
        try {
          await channel.invokeMethod<Object?>('nativeInit', {
            'dsn': config.dsn,
            'release': release,
            'dist': dist,
            'environment': config.environment,
            'channel': config.channel,
            'tags': tags,
          });
        } catch (_) {
          // Native channel may be absent in unit/widget tests.
        }

        if (!_enabled) {
          await _cleanupAfterFailure();
          return;
        }

        // 2. Dart SentryFlutter initialization (autoInitializeNativeSdk = false).
        if (!_dartInitialized || !Sentry.isEnabled) {
          final cfg = config;
          // Validate DSN shape up front so malformed build defines fail open cleanly
          // and close any native SDK initialized in step 1.
          final parsedDsn = Dsn.parse(cfg.dsn);
          final dsnUri = parsedDsn.uri;
          if (dsnUri == null ||
              (dsnUri.scheme != 'http' && dsnUri.scheme != 'https') ||
              dsnUri.host.isEmpty ||
              parsedDsn.publicKey.isEmpty ||
              parsedDsn.projectId.isEmpty) {
            throw ArgumentError('Invalid telemetry DSN');
          }
          await SentryFlutter.init(
            (options) {
              configureBaseSentryOptions(
                options,
                dsn: cfg.dsn,
                release: release,
                dist: dist,
                environment: cfg.environment,
                enforcedChannel: cfg.channel,
                isEnabled: () => _enabled,
              );

              // Table A Flutter-specific switches: all default collectors off.
              options.autoInitializeNativeSdk = false;
              options.enableAutoSessionTracking = false;
              options.anrEnabled = false;
              options.enableAppHangTracking = false;
              options.enableWatchdogTerminationTracking = false;
              options.enableAutoNativeBreadcrumbs = false;
              options.enableUserInteractionBreadcrumbs = false;
              options.enableUserInteractionTracing = false;
              options.enableAutoPerformanceTracing = false;
              options.captureNativeFailedRequests = false;
              options.enableNdkScopeSync = false;
              // ignore: experimental_member_use
              options.profiling.sessionSampleRate = 0;
              options.replay.sessionSampleRate = null;
              options.replay.onErrorSampleRate = null;
              options.attachScreenshot = false;
              options.attachViewHierarchy = false;
              options.enableFramesTracking = false;
              options.enableNativeTraceSync = false;
              options.reportPackages = false;
            },
          );
          if (!Sentry.isEnabled) {
            await _cleanupAfterFailure();
            return;
          }
          _dartInitialized = true;
        }

        if (!_enabled) {
          await _cleanupAfterFailure();
          return;
        }

        await Sentry.configureScope((scope) {
          for (final entry in tags.entries) {
            scope.setTag(entry.key, entry.value);
          }
        });
      }

      // 3. Fire-and-forget daily diagnostic heartbeat (best-effort, at most once/UTC day).
      if (config.hasHeartbeat && _enabled) {
        unawaited(
          heartbeatClient.sendIfDue(
            isEnabled: () => _enabled,
            device: device,
            prefs: p,
          ),
        );
      }
    } catch (_) {
      // Fail-open: roll back enabled state and close any half-initialized native/Dart SDK.
      await _cleanupAfterFailure();
    }
  }

  /// Disable telemetry immediately: close Dart & native SDKs, clear daily ephemeral ID.
  Future<void> disable({SharedPreferences? prefs}) {
    final op = _runSerialized(() => _disableImpl(prefs: prefs));
    return op;
  }

  Future<void> _disableImpl({SharedPreferences? prefs}) async {
    _enabled = false;
    final p = prefs ?? await SharedPreferences.getInstance();
    await heartbeatClient.clearEphemeralId(prefs: p);
    if (_dartInitialized || Sentry.isEnabled) {
      try {
        await Sentry.close();
      } catch (_) {}
      _dartInitialized = false;
    }
    try {
      await channel.invokeMethod<Object?>('nativeClose');
    } catch (_) {
      // Native channel may be absent in unit/widget tests.
    }
  }

  /// Flush pending native/Dart events (primarily for tests/verification).
  Future<void> flush({double timeoutSeconds = 5.0}) async {
    try {
      await channel.invokeMethod<Object?>('nativeFlush', {'timeout': timeoutSeconds});
    } catch (_) {}
  }

  /// Build an exact live preview of what telemetry sends (for Settings › Preview payload).
  /// Safe to call whether telemetry is enabled or disabled; sends zero network traffic.
  Future<TelemetryPreviewSnapshot> buildPreviewSnapshot({SharedPreferences? prefs}) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    final enabled = await readStoredEnabled(prefs: p);
    final device = await _collectDeviceContext();
    final hb = await heartbeatClient.buildPreview(device, prefs: p);
    final release = 'alldayrec@${device.appVersion}+${device.buildNumber}';
    final tags = whitelistTelemetryTags(
      {
        'app_version': device.appVersion,
        'build_number': device.buildNumber,
        'channel': config.channel,
        'platform': device.platform,
        'os_major': '${device.osMajor}',
        'device_ram_tier': device.deviceRamTier,
        if (!config.isTestFlight && hb['daily_ephemeral_id'] is String)
          'daily_ephemeral_id': hb['daily_ephemeral_id'] as String,
      },
      enforcedChannel: config.channel,
    );
    final crashSample = buildSampleCrashPreview(
      release: release,
      dist: device.buildNumber,
      tags: tags,
      enforcedChannel: config.channel,
    );
    const encoder = JsonEncoder.withIndent('  ');
    return TelemetryPreviewSnapshot(
      enabled: enabled,
      configured: config.isConfigured,
      channel: config.channel,
      environment: config.environment,
      endpointHost: config.displayEndpointHost,
      lastHeartbeatDate: await heartbeatClient.lastSentDate(prefs: p),
      heartbeatJson: encoder.convert(hb),
      crashSampleJson: encoder.convert(crashSample),
    );
  }

  Future<void> _runSerialized(Future<void> Function() fn) {
    final previous = _pendingOp ?? Future<void>.value();
    final next = previous.catchError((_) {}).then((_) => fn());
    _pendingOp = next;
    return next;
  }
}
