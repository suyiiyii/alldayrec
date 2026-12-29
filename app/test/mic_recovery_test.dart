// Phone-microphone interruption & post-kill recovery banner (recorder_status.dart, home.dart).
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('micBannerKind selects the right banner and stays hidden for BLE or healthy mic', () {
    expect(micBannerKind({'running': false}, ble: false), isNull);
    expect(micBannerKind({'running': true, 'source': 'mic'}, ble: false), isNull);
    expect(micBannerKind({'running': true, 'error': {'code': 'interrupted', 'at': 1800000000000}}, ble: true), isNull);
    expect(micBannerKind({'running': false, 'micRecovery': {'code': 'killed', 'at': 1800000000000}}, ble: true), isNull);

    expect(micBannerKind({'running': true, 'error': {'code': 'interrupted', 'at': 1800000000000}}, ble: false),
        MicBannerKind.interrupted);
    expect(micBannerKind({'running': true, 'error': {'code': 'resumeFailed', 'at': 1800000000000, 'detail': 'busy'}}, ble: false),
        MicBannerKind.interrupted);
    expect(micBannerKind({'running': true, 'error': {'code': 'routeFailed', 'at': 1800000000000, 'detail': 'busy'}}, ble: false),
        MicBannerKind.interrupted);
    expect(micBannerKind({'running': false, 'micRecovery': {'code': 'killed', 'at': 1800000000000}}, ble: false),
        MicBannerKind.killed);
    expect(micBannerKind({'running': false, 'micRecovery': {'code': 'killedPermission', 'at': 1800000000000}}, ble: false),
        MicBannerKind.killedPermission);
  });

  testWidgets('MicRecoveryBanner renders zh/en copy, retrying state, and wires Resume/Stop actions', (tester) async {
    var resumed = 0, stopped = 0;
    Future<void> pump(Map status, {Locale locale = const Locale('zh')}) => tester.pumpWidget(MaterialApp(
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: MicRecoveryBanner(
              status: status,
              onResume: () => resumed++,
              onStop: () => stopped++,
            ),
          ),
        ));

    // Interrupted live mic in Chinese
    await pump({'running': true, 'error': {'code': 'resumeFailed', 'at': 1800000000000, 'detail': 'busy'}});
    expect(find.text('录音已被打断暂停'), findsOneWidget);
    expect(find.text('一键续录'), findsOneWidget);
    await tester.tap(find.text('一键续录'));
    await tester.tap(find.text('停止'));
    expect(resumed, 1);
    expect(stopped, 1);

    // Retrying state in English
    await pump({'running': true, 'micRetrying': true, 'error': {'code': 'resumeFailed', 'at': 1800000000000, 'detail': 'busy'}},
        locale: const Locale('en'));
    expect(find.text('Resuming phone microphone recording…'), findsOneWidget);
    expect(find.text('Automatically reactivating the microphone…'), findsOneWidget);

    // Post-kill permission blocked in English
    await pump({'running': false, 'micRecovery': {'code': 'killedPermission', 'at': 1800000000000}},
        locale: const Locale('en'));
    expect(find.text('Previous recording was ended by the system'), findsOneWidget);
    expect(find.textContaining('Check microphone permission'), findsOneWidget);
    expect(find.text('Resume recording'), findsOneWidget);
  });

  testWidgets('Home shows MicRecoveryBanner for interrupted live mic and invokes native resume/stop', (tester) async {
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': 'mic'});
    final calls = <String>[];
    Map<String, Object?> nativeStatus = {
      'running': true,
      'source': 'mic',
      'error': {'code': 'resumeFailed', 'at': 1800000000000, 'detail': 'busy'},
      'pending': 0,
    };
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      calls.add(call.method);
      if (call.method == 'deviceName') return 'Test Phone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status') return nativeStatus;
      if (call.method == 'resume') {
        nativeStatus = {'running': true, 'source': 'mic', 'pending': 0};
        return true;
      }
      if (call.method == 'stop') {
        nativeStatus = {'running': false, 'pending': 0};
        return null;
      }
      if (call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      return null;
    });

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    expect(find.text('Recording paused by interruption'), findsOneWidget);
    await tester.tap(find.text('Resume recording'));
    await tester.pumpAndSettle();
    expect(calls, contains('resume'));
    expect(find.text('Recording paused by interruption'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('Home shows post-kill MicRecoveryBanner and Stop clears recovery state', (tester) async {
    SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': 'mic'});
    final calls = <String>[];
    Map<String, Object?> nativeStatus = {
      'running': false,
      'micRecovery': {'code': 'killed', 'at': 1800000000000},
      'pending': 0,
    };
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
      calls.add(call.method);
      if (call.method == 'deviceName') return 'Test Phone';
      if (call.method == 'version') return '1.0.0+1';
      if (call.method == 'status') return nativeStatus;
      if (call.method == 'stop') {
        nativeStatus = {'running': false, 'pending': 0};
        return null;
      }
      if (call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
      return null;
    });

    await tester.pumpWidget(const MaterialApp(
      home: Home(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: Locale('en'),
    ));
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    expect(find.text('Previous recording was ended by the system'), findsOneWidget);
    await tester.tap(find.text('Stop'));
    await tester.pumpAndSettle();
    expect(calls, contains('stop'));
    expect(find.text('Previous recording was ended by the system'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('Home post-kill Resume keeps banner and shows SnackBar when microphone permission is denied', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': 'mic'});
      final calls = <String>[];
      final nativeStatus = <String, Object?>{
        'running': false,
        'micRecovery': {'code': 'killedPermission', 'at': 1800000000000},
        'pending': 0,
      };
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('com.llfbandit.record/messages'), (call) async {
        if (call.method == 'hasPermission') return false;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'), null));
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
        calls.add(call.method);
        if (call.method == 'deviceName') return 'Test Phone';
        if (call.method == 'version') return '1.0.0+1';
        if (call.method == 'status') return nativeStatus;
        if (call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
        return null;
      });

      await tester.pumpWidget(const MaterialApp(
        home: Home(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('en'),
      ));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      expect(find.text('Previous recording was ended by the system'), findsOneWidget);
      await tester.tap(find.text('Resume recording'));
      await tester.pumpAndSettle();

      expect(calls, isNot(contains('start')));
      expect(calls, isNot(contains('resume')));
      expect(find.text('Previous recording was ended by the system'), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('No microphone permission'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Home post-kill Resume keeps banner and shows SnackBar when native start throws', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      SharedPreferences.setMockInitialValues({'server': 'http://127.0.0.1:1', 'token': 'test', 'source': 'mic'});
      final calls = <String>[];
      final nativeStatus = <String, Object?>{
        'running': false,
        'micRecovery': {'code': 'killed', 'at': 1800000000000},
        'pending': 0,
      };
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('com.llfbandit.record/messages'), (call) async {
        if (call.method == 'hasPermission') return true;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'), null));
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (call) async {
        calls.add(call.method);
        if (call.method == 'deviceName') return 'Test Phone';
        if (call.method == 'version') return '1.0.0+1';
        if (call.method == 'status') return nativeStatus;
        if (call.method == 'resume') return false;
        if (call.method == 'start') throw PlatformException(code: 'start', message: 'AVAudioSession busy');
        if (call.method == 'recorder' || call.method == 'permissions') return <String, Object>{};
        return null;
      });

      await tester.pumpWidget(const MaterialApp(
        home: Home(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('en'),
      ));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      expect(find.text('Previous recording was ended by the system'), findsOneWidget);
      await tester.tap(find.text('Resume recording'));
      await tester.pumpAndSettle();

      expect(calls, containsAllInOrder(['resume', 'start']));
      expect(find.text('Previous recording was ended by the system'), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('AVAudioSession busy'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
