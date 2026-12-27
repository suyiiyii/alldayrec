// Whole-event whitelist sanitizer for Dart Sentry events (design §2.2).
// Reconstructs a brand-new SentryEvent carrying only allow-listed keys and shape-validated values.
import 'package:sentry_flutter/sentry_flutter.dart';

import 'telemetry_config.dart';

/// Exact top-level Sentry event keys permitted to leave the device.
const Set<String> kAllowedTelemetryEventKeys = {
  'event_id',
  'timestamp',
  'platform',
  'level',
  'release',
  'dist',
  'tags',
  'exception',
  'debug_meta',
};

const Set<String> kAllowedRamTiers = {'le_4g', '6g', '8g', 'ge_12g'};

final RegExp _safeVersionRe = RegExp(r'^[0-9A-Za-z._+-]{1,32}$');
final RegExp _osMajorRe = RegExp(r'^[0-9]{1,3}$');
final RegExp _ephemeralIdRe = RegExp(r'^[0-9a-f]{16}$');
final RegExp _identifierRe = RegExp(r'^[A-Za-z0-9_.:$<>\-]+$');
final RegExp _windowsDriveRe = RegExp(r'^[A-Za-z]:');

/// Tag key and value whitelist; poisoned values on allowed keys are rejected, and
/// TestFlight never carries `daily_ephemeral_id`.
Map<String, String> whitelistTelemetryTags(
  Map<String, String>? tags, {
  String? enforcedChannel,
}) {
  final out = <String, String>{};
  if (tags == null) return out;
  for (final entry in tags.entries) {
    final k = entry.key;
    final v = entry.value;
    final ok = switch (k) {
      'app_version' || 'build_number' => _safeVersionRe.hasMatch(v),
      'channel' => kAllowedTelemetryChannels.contains(v),
      'platform' => v == 'ios' || v == 'android',
      'os_major' => _osMajorRe.hasMatch(v),
      'device_ram_tier' => kAllowedRamTiers.contains(v),
      'daily_ephemeral_id' => _ephemeralIdRe.hasMatch(v),
      _ => false,
    };
    if (ok) out[k] = v;
  }
  if (enforcedChannel != null && kAllowedTelemetryChannels.contains(enforcedChannel)) {
    out['channel'] = enforcedChannel;
  }
  if (out['channel'] == 'testflight' || enforcedChannel == 'testflight') {
    out.remove('daily_ephemeral_id');
  }
  return out;
}

String? telemetryBasename(String? value) {
  if (value == null || value.isEmpty) return null;
  final normalized = value.replaceAll('\\', '/');
  final parts = normalized.split('/');
  final last = parts.isEmpty ? normalized : parts.last;
  return last.isEmpty ? null : last;
}

String? telemetrySafeIdentifier(String? value) {
  if (value == null || value.isEmpty) return null;
  final candidate = (value.contains('/') || value.contains('\\') || _windowsDriveRe.hasMatch(value))
      ? telemetryBasename(value)
      : value;
  if (candidate == null || candidate.isEmpty) return null;
  if (!_identifierRe.hasMatch(candidate)) return null;
  return candidate;
}

SentryStackFrame _sanitizeFrame(SentryStackFrame frame) {
  final pkg = telemetrySafeIdentifier(frame.package);
  final mod = telemetrySafeIdentifier(frame.module);
  final inApp = frame.inApp ??
      ((pkg == 'live_record' || (mod != null && mod.startsWith('live_record'))) ? true : null);
  return SentryStackFrame(
    fileName: telemetryBasename(frame.fileName ?? frame.absPath),
    function: telemetrySafeIdentifier(frame.function),
    module: mod,
    package: pkg,
    lineNo: frame.lineNo,
    colNo: frame.colNo,
    inApp: inApp,
    platform: frame.platform,
    imageAddr: frame.imageAddr,
    symbolAddr: frame.symbolAddr,
    instructionAddr: frame.instructionAddr,
  );
}

SentryException _sanitizeException(SentryException exception) {
  Mechanism? mechanism;
  final m = exception.mechanism;
  if (m != null) {
    mechanism = Mechanism(
      type: m.type,
      handled: m.handled,
      synthetic: m.synthetic,
    );
  }
  SentryStackTrace? stackTrace;
  final st = exception.stackTrace;
  if (st != null) {
    stackTrace = SentryStackTrace(
      frames: st.frames.map(_sanitizeFrame).toList(growable: false),
    );
  }
  return SentryException(
    type: telemetrySafeIdentifier(exception.type) ?? 'Error',
    value: '',
    module: telemetrySafeIdentifier(exception.module),
    stackTrace: stackTrace,
    mechanism: mechanism,
  );
}

DebugMeta? _sanitizeDebugMeta(DebugMeta? debugMeta) {
  if (debugMeta == null) return null;
  final out = DebugMeta();
  for (final image in debugMeta.images) {
    out.addDebugImage(
      DebugImage(
        type: image.type,
        name: telemetryBasename(image.name),
        debugId: image.debugId,
        imageAddr: image.imageAddr,
        imageVmAddr: image.imageVmAddr,
        imageSize: image.imageSize,
        arch: image.arch,
        codeId: image.codeId,
        uuid: image.uuid,
        codeFile: telemetryBasename(image.codeFile),
        debugFile: telemetryBasename(image.debugFile),
      ),
    );
  }
  return out.images.isEmpty ? null : out;
}

/// Whole-event whitelist reconstruction for Dart `beforeSend`.
/// Drops the event immediately when [isEnabled] is false.
SentryEvent? sanitizeSentryEvent(
  SentryEvent event, {
  required bool isEnabled,
  String? enforcedChannel,
}) {
  if (!isEnabled) return null;
  final exceptions = event.exceptions?.map(_sanitizeException).toList(growable: false);
  final debugMeta = _sanitizeDebugMeta(event.debugMeta);
  final tags = whitelistTelemetryTags(event.tags, enforcedChannel: enforcedChannel);
  return SentryEvent(
    eventId: event.eventId,
    timestamp: event.timestamp,
    platform: event.platform,
    level: event.level,
    release: event.release,
    dist: event.dist,
    tags: tags.isEmpty ? null : tags,
    exceptions: exceptions == null || exceptions.isEmpty ? null : exceptions,
    debugMeta: debugMeta,
  );
}

/// Build an exact sanitized crash payload preview by running a synthetic event through
/// the live [sanitizeSentryEvent] pipeline.
Map<String, dynamic> buildSampleCrashPreview({
  required String release,
  required String dist,
  required Map<String, String> tags,
  required String enforcedChannel,
}) {
  final synthetic = SentryEvent(
    eventId: SentryId.fromId('00000000000000000000000000000000'),
    timestamp: DateTime.now().toUtc(),
    platform: 'dart',
    level: SentryLevel.error,
    release: release,
    dist: dist,
    tags: {
      ...tags,
      // Demonstrate that unknown/sensitive fields are stripped by beforeSend.
      'stripped_example': 'never_sent',
    },
    exceptions: [
      SentryException(
        type: 'StateError',
        value: 'sensitive message stripped to empty string',
        stackTrace: SentryStackTrace(
          frames: [
            SentryStackFrame(
              fileName: 'home.dart',
              absPath: '/example/local/path/home.dart',
              function: '_HomeState._tick',
              package: 'live_record',
              lineNo: 1,
              inApp: true,
            ),
          ],
        ),
        mechanism: Mechanism(type: 'generic', handled: false),
      ),
    ],
  );
  final clean = sanitizeSentryEvent(
    synthetic,
    isEnabled: true,
    enforcedChannel: enforcedChannel,
  )!;
  return clean.toJson();
}

/// Parse `"1.6.44+88"` into `(appVersion, buildNumber)` with safe fallbacks.
(String, String) parseAppVersion(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '?') return ('0.0.0', '0');
  final plus = trimmed.indexOf('+');
  if (plus <= 0) return (_safeVersionRe.hasMatch(trimmed) ? trimmed : '0.0.0', '0');
  final ver = trimmed.substring(0, plus);
  final build = trimmed.substring(plus + 1);
  return (
    _safeVersionRe.hasMatch(ver) ? ver : '0.0.0',
    _safeVersionRe.hasMatch(build) ? build : '0',
  );
}

/// Bucket total device RAM bytes into design §2.1 tiers.
String deviceRamTierFromBytes(int totalBytes) {
  final gb = totalBytes / (1024 * 1024 * 1024);
  if (gb <= 4.5) return 'le_4g';
  if (gb <= 6.5) return '6g';
  if (gb <= 9.0) return '8g';
  return 'ge_12g';
}
