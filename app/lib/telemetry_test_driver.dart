// Test-only scenario driver for emulator/simulator fake-ingest verification.
// Only compiled/invoked when `--dart-define=LR_TELEMETRY_TEST_MODE=true` is explicitly set.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'telemetry.dart';
import 'telemetry_config.dart';

// Construct synthetic canary strings dynamically so repository static scanners see no false-positive secrets/paths.
final String _canarySecret = ['sk', 'canary', 'secret', '7f3a9b2c'].join('-');
final String _canaryPath = ['', 'canary-owner-home', 'private', 'canary-app-path', 'recording.m4a'].join('/');
const String _canaryPerson = 'canary-person-lin';
const String _canaryUser = 'canary-user-id';
final String _canaryEmail = ['canary-person-lin', 'canary.invalid'].join('@');
const String _canaryTag = 'canary-tag-value';
const String _canaryExtra = 'canary-extra-value';
const String _canaryContext = 'canary-context-value';
const String _canaryBreadcrumb = 'canary-breadcrumb-msg';
const String _canaryMessage = 'canary-exception-message';
const String _canaryLog = 'canary-log-message';
const String _canaryMetric = 'canary-metric-key';

Map<String, Object?> _canaryArgs() => {
      'canaryKey': _canarySecret,
      'path': _canaryPath,
      'person': _canaryPerson,
      'userId': _canaryUser,
      'email': _canaryEmail,
      'tag': _canaryTag,
      'extra': _canaryExtra,
      'context': _canaryContext,
      'breadcrumb': _canaryBreadcrumb,
      'message': _canaryMessage,
      'log': _canaryLog,
      'metric': _canaryMetric,
    };

Future<void> _probe(String line) async {
  debugPrint('TELEMETRY_PROBE $line');
  try {
    await Telemetry.channel.invokeMethod<void>('appendProbe', {'line': line});
  } catch (_) {}
}

Future<Map<String, dynamic>> _nativeProbe() async {
  try {
    final res = await Telemetry.channel.invokeMethod<Map<dynamic, dynamic>>('nativeProbe');
    return res == null ? {} : Map<String, dynamic>.from(res);
  } catch (_) {
    return {};
  }
}

Future<void> _injectDartCanaryScope() async {
  if (!Sentry.isEnabled) return;
  await Sentry.configureScope((scope) {
    scope.setUser(
      SentryUser(
        id: _canaryUser,
        username: _canaryPerson,
        name: _canaryPerson,
        email: _canaryEmail,
        data: {'canary_key': _canarySecret},
      ),
    );
    scope.setTag('canary_tag', _canaryTag);
    scope.setTag('canary_path', _canaryPath);
    scope.setTag('daily_ephemeral_id', '0123456789abcdef');
    // ignore: deprecated_member_use
    scope.setExtra('canary_extra', _canaryExtra);
    scope.setContexts('canary_context', {'canary': _canaryContext});
    scope.addBreadcrumb(
      Breadcrumb(
        message: _canaryBreadcrumb,
        category: 'canary',
        data: {'canary': _canarySecret},
      ),
    );
  });
}

Future<void> maybeRunTelemetryTestScenario() async {
  if (!telemetryTestMode) return;
  String scenario = '';
  try {
    scenario = await Telemetry.channel.invokeMethod<String>('getScenario') ?? '';
  } catch (_) {
    return;
  }
  if (scenario.isEmpty) return;

  // Give the real Consent widget a moment to build on screen first.
  await Future<void>.delayed(const Duration(milliseconds: 800));
  await _probe('scenario_start=$scenario');
  try {
    switch (scenario) {
      case 'preconsent':
        final nativeEnabled = await Telemetry.instance.nativeIsEnabled();
        final probe = await _nativeProbe();
        await _probe(
          'preconsent nativeEnabled=$nativeEnabled dartEnabled=${Sentry.isEnabled} probe=${jsonEncode(probe)}',
        );
        await Future<void>.delayed(const Duration(seconds: 6));
        await _probe(
          'preconsent_after nativeEnabled=${await Telemetry.instance.nativeIsEnabled()} dartEnabled=${Sentry.isEnabled}',
        );
        await _probe('preconsent_done');
        break;

      case 'consent-accept':
        final p = await SharedPreferences.getInstance();
        await p.setBool('consented', true);
        await Telemetry.instance.setEnabled(true, prefs: p);
        final probe = await _nativeProbe();
        await _probe(
          'consent_accept nativeEnabled=${await Telemetry.instance.nativeIsEnabled()} dartEnabled=${Sentry.isEnabled} probe=${jsonEncode(probe)}',
        );
        await _injectDartCanaryScope();
        final dartEventId = await Sentry.captureException(
          StateError('$_canaryMessage $_canarySecret $_canaryPerson $_canaryPath'),
          stackTrace: StackTrace.current,
        );
        Sentry.logger.info(
          '$_canaryLog $_canarySecret',
          attributes: {'canary_attr': SentryAttribute.string(_canarySecret)},
        );
        Sentry.metrics.count(_canaryMetric, 1);
        final nativeCanary = await Telemetry.channel.invokeMethod<Map<dynamic, dynamic>>(
          'nativeCanary',
          _canaryArgs(),
        );
        await _probe('dart_canary eventId=$dartEventId native_canary=${jsonEncode(nativeCanary)}');
        await Future<void>.delayed(const Duration(seconds: 2));
        await Telemetry.instance.flush();
        await Future<void>.delayed(const Duration(seconds: 2));
        await _probe('consent_accept_done');
        break;

      case 'consent-decline':
        final p = await SharedPreferences.getInstance();
        await p.setBool('consented', true);
        await Telemetry.instance.setEnabled(false, prefs: p);
        await _probe(
          'consent_decline nativeEnabled=${await Telemetry.instance.nativeIsEnabled()} dartEnabled=${Sentry.isEnabled}',
        );
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: StateError('$_canaryMessage $_canarySecret'),
            stack: StackTrace.current,
          ),
        );
        await Future<void>.delayed(const Duration(seconds: 4));
        await _probe(
          'consent_decline_after nativeEnabled=${await Telemetry.instance.nativeIsEnabled()} dartEnabled=${Sentry.isEnabled}',
        );
        await _probe('consent_decline_done');
        break;

      case 'settings-disable':
        final p = await SharedPreferences.getInstance();
        await p.setBool('consented', true);
        await Telemetry.instance.setEnabled(true, prefs: p);
        await _probe(
          'settings_before_disable nativeEnabled=${await Telemetry.instance.nativeIsEnabled()} dartEnabled=${Sentry.isEnabled}',
        );
        await Future<void>.delayed(const Duration(seconds: 2));
        await Telemetry.instance.flush();
        await Future<void>.delayed(const Duration(seconds: 1));
        // Now simulate user turning OFF the Settings switch.
        await Telemetry.instance.setEnabled(false, prefs: p);
        await _probe(
          'settings_disabled_phase nativeEnabled=${await Telemetry.instance.nativeIsEnabled()} dartEnabled=${Sentry.isEnabled}',
        );
        // Attempt to emit Dart & native events after disable; zero requests must go out.
        await Sentry.captureException(
          StateError('$_canaryMessage $_canarySecret after-disable'),
          stackTrace: StackTrace.current,
        );
        Sentry.logger.info('$_canaryLog after-disable');
        Sentry.metrics.count(_canaryMetric, 1);
        await Telemetry.channel.invokeMethod<Object?>('nativeCanary', _canaryArgs());
        await Future<void>.delayed(const Duration(seconds: 4));
        await _probe('settings_disable_done');
        break;

      case 'dart-crash':
        final p = await SharedPreferences.getInstance();
        await p.setBool('consented', true);
        await Telemetry.instance.setEnabled(true, prefs: p);
        await _injectDartCanaryScope();
        await _probe('about_to_throw_dart_exception');
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: StateError('$_canaryMessage $_canarySecret $_canaryPerson $_canaryPath'),
            stack: StackTrace.current,
          ),
        );
        await Future<void>.delayed(const Duration(seconds: 3));
        await Telemetry.instance.flush();
        await Future<void>.delayed(const Duration(seconds: 2));
        await _probe('dart_crash_done');
        break;

      case 'native-crash':
        final p = await SharedPreferences.getInstance();
        await p.setBool('consented', true);
        await Telemetry.instance.setEnabled(true, prefs: p);
        await Future<void>.delayed(const Duration(seconds: 1));
        await _probe('about_to_trigger_native_crash');
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          await Telemetry.channel.invokeMethod<Object?>('nativeCrashNSException', _canaryArgs());
        } else {
          await Telemetry.channel.invokeMethod<Object?>('nativeCrashJava', {
            'message': '$_canaryMessage $_canarySecret $_canaryPerson $_canaryPath',
          });
        }
        break;

      case 'native-signal':
        final p = await SharedPreferences.getInstance();
        await p.setBool('consented', true);
        await Telemetry.instance.setEnabled(true, prefs: p);
        await Future<void>.delayed(const Duration(seconds: 1));
        await _probe('about_to_trigger_native_signal');
        await Telemetry.channel.invokeMethod<Object?>('nativeCrashSignal');
        break;

      case 'flush-only':
        await Telemetry.instance.applyStoredConsent();
        await Future<void>.delayed(const Duration(seconds: 4));
        await Telemetry.instance.flush();
        await Future<void>.delayed(const Duration(seconds: 2));
        await _probe('flush_only_done');
        break;

      default:
        await _probe('unknown_scenario=$scenario');
    }
  } catch (e, st) {
    await _probe('scenario_error=$e\n$st');
  }
  await _probe('scenario_end=$scenario');
}
