// Build-time telemetry endpoint injection (--dart-define).
// Public open-source builds leave every endpoint empty, keeping all telemetry strictly inert.
import 'package:flutter/foundation.dart';

import 'settings.dart' show store;

const _rawDsn = String.fromEnvironment('LR_TELEMETRY_DSN');
const _rawHeartbeatUrl = String.fromEnvironment('LR_TELEMETRY_HEARTBEAT_URL');
const _rawChannel = String.fromEnvironment('LR_TELEMETRY_CHANNEL');
const _rawEnvironment = String.fromEnvironment('LR_TELEMETRY_ENV');

/// Test-only harness flag (`--dart-define=LR_TELEMETRY_TEST_MODE=true`), false in all normal builds.
const telemetryTestMode = bool.fromEnvironment('LR_TELEMETRY_TEST_MODE');

const Set<String> kAllowedTelemetryChannels = {
  'app_store',
  'google_play',
  'github_apk',
  'testflight',
};

final RegExp _envPattern = RegExp(r'^[a-z0-9_-]{1,24}$');

class TelemetryConfig {
  final String dsn;
  final String heartbeatUrl;
  final String channel;
  final String environment;

  const TelemetryConfig({
    required this.dsn,
    required this.heartbeatUrl,
    required this.channel,
    required this.environment,
  });

  /// Build-time configuration resolved from `--dart-define`.
  /// When both `LR_TELEMETRY_DSN` and `LR_TELEMETRY_HEARTBEAT_URL` are empty,
  /// [isConfigured] is false and no SDK initialization or network request ever occurs.
  factory TelemetryConfig.fromEnvironment({
    String dsn = _rawDsn,
    String heartbeatUrl = _rawHeartbeatUrl,
    String channel = _rawChannel,
    String environment = _rawEnvironment,
    TargetPlatform? platform,
    bool? isStoreBuild,
  }) {
    final cleanDsn = dsn.trim();
    final cleanHeartbeat = heartbeatUrl.trim();
    final targetPlatform = platform ?? defaultTargetPlatform;
    final storeBuild = isStoreBuild ?? store;
    final trimmedChannel = channel.trim();
    final resolvedChannel = kAllowedTelemetryChannels.contains(trimmedChannel)
        ? trimmedChannel
        : (targetPlatform == TargetPlatform.iOS
            ? 'testflight'
            : (storeBuild ? 'google_play' : 'github_apk'));
    final trimmedEnv = environment.trim();
    final resolvedEnv = _envPattern.hasMatch(trimmedEnv) ? trimmedEnv : 'production';
    return TelemetryConfig(
      dsn: cleanDsn,
      heartbeatUrl: cleanHeartbeat,
      channel: resolvedChannel,
      environment: resolvedEnv,
    );
  }

  bool get hasSentry => dsn.isNotEmpty;
  bool get hasHeartbeat => heartbeatUrl.isNotEmpty;
  bool get isConfigured => hasSentry || hasHeartbeat;
  bool get isTestFlight => channel == 'testflight';

  /// Safe display host for UI preview (never exposes DSN public key or path credentials).
  String get displayEndpointHost {
    for (final raw in [heartbeatUrl, dsn]) {
      if (raw.isEmpty) continue;
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.host.isNotEmpty) {
        return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
      }
    }
    return '';
  }
}
