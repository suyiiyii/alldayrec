import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/firmware.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder.dart';
import 'package:live_record/recorder_status.dart';
import 'package:live_record/recording_copies.dart';

void main() {
  const channel = MethodChannel('live_record/recorder');
  test('warning below 1 GB, excluding missing measurements', () {
    expect(lowStorage(999999999), isTrue);
    expect(lowStorage(0), isTrue);
    expect(lowStorage(1000000000), isFalse);
    expect(lowStorage(-1), isFalse);
    expect(lowStorage(null), isFalse);
  });

  test('local server permission excludes public hosts and loopback', () {
    expect(localServer('http://recorder.local'), isTrue);
    expect(localServer('http://desk'), isTrue);
    expect(localServer('http://[fd00::2]'), isTrue);
    expect(localServer('https://example.invalid'), isFalse);
    expect(localServer('http://127.0.0.1'), isFalse);
  });

  Future<BuildContext> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: const RecordingCopiesTile()),
      ),
    );
    await tester.pumpAndSettle();
    return tester.element(find.byType(RecordingCopiesTile));
  }

  testWidgets(
    'failed preferences, cancellation and folder retry preserve state',
    (tester) async {
      var days = 3, failed = true, cancel = true;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'recordingCopies') {
          return {'days': days, 'failed': failed};
        }
        if (call.method == 'retryCopies') {
          failed = false;
          return true;
        }
        final next = call.arguments['days'] as int;
        if (next == 0) throw PlatformException(code: 'ENOSPC');
        if (next == folderCopies && cancel) return false;
        days = next;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final context = await open(tester);
      final l = AppLocalizations.of(context);
      Future<void> choose(int value) async {
        await tester.tap(find.byKey(const Key('settings_keep_recordings')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(Key('copies_$value')));
        await tester.pumpAndSettle();
      }

      await choose(0);
      expect(find.text(l.settingNotSaved), findsOneWidget);
      expect(find.text(l.copiesThree), findsOneWidget);
      await choose(30);
      await choose(folderCopies);
      expect(find.text(l.copiesThirty), findsOneWidget);
      cancel = false;
      await choose(folderCopies);
      expect(find.text(l.copiesExternal), findsOneWidget);
      await tester.tap(find.text(l.retry));
      await tester.pumpAndSettle();
      expect(failed, isFalse);
      expect(find.text(l.copiesTemporary), findsNothing);
    },
  );

  for (final days in [3, 30, -1, 0]) {
    testWidgets('temporary copies can be resolved with policy $days', (
      tester,
    ) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      var retries = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'recordingCopies') {
          return {'days': days, 'failed': retries == 0};
        }
        expect(call.method, 'retryCopies');
        expect(call.arguments['days'], days);
        retries++;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final context = await open(tester);
      final l = AppLocalizations.of(context);
      expect(
        find.text(days == 0 ? l.copiesRetryOff : l.copiesRetryLocal),
        findsOneWidget,
      );
      await tester.tap(find.text(l.retry));
      await tester.pumpAndSettle();
      if (days == 0) {
        expect(find.text(l.copiesConfirmRemoval), findsOneWidget);
        await tester.tap(find.text(l.cancel));
        await tester.pumpAndSettle();
        expect(retries, 0);
        await tester.tap(find.text(l.retry));
        await tester.pumpAndSettle();
        await tester.tap(find.text(l.copiesRemove));
        await tester.pumpAndSettle();
      }
      expect(retries, 1);
      expect(find.text(l.copiesTemporary), findsNothing);
    });
  }

  testWidgets('legacy choice, ENOSPC and the unknown bootloader warning', (
    tester,
  ) async {
    final context = await open(tester);
    final l = AppLocalizations.of(context);
    expect(find.text(l.copiesThree), findsOneWidget);
    expect(nativeText(context, 'ENOSPC'), l.copiesFull);
    final choice = chooseCopies(context, -1, upgrade: true);
    await tester.pumpAndSettle();
    expect(find.text(l.copiesUpgrade), findsOneWidget);
    Navigator.pop(context);
    await tester.pumpAndSettle();
    expect(await choice, isNull);
    if (!context.mounted) return;
    final decision = showDfuConfirmDialog(
      context,
      model: 'LR-TEST',
      currentFw: '1',
      firmware: {'model': 'LR-TEST', 'version': '2'},
      battery: 80,
      unknownBoot: true,
    );
    await tester.pumpAndSettle();
    expect(find.text(l.dfuBootUnknown), findsOneWidget);
    await tester.tap(find.text(l.cancel));
    await tester.pumpAndSettle();
    expect(await decision, DfuConfirmAction.cancel);
  });
}
