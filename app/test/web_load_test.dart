import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/home.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:webview_flutter/webview_flutter.dart';

// the callbacks each platform's WebView gives a failed first load, then a good one
const offlineIos = WebResourceError(errorCode: -1009, description: 'offline', isForMainFrame: true);
const offlineAndroid = WebResourceError(errorCode: -2, description: 'host lookup', errorType: WebResourceErrorType.hostLookup, isForMainFrame: true);

void main() {
  test('iOS: a failed provisional load shows the cover, a good retry clears it', () {
    final w = WebLoad()..started();
    expect(w.error(offlineIos), isTrue);  // no onPageFinished after it on iOS
    expect([w.failed, w.loaded], [true, false]);
    w..started()..finished();
    expect([w.failed, w.loaded, w.attempts], [false, true, 0]);
  });

  test("Android: onPageFinished after the error page does not count as loaded", () {
    final w = WebLoad()..started();
    expect(w.error(offlineAndroid), isTrue);
    w.finished();  // Android's error page
    expect([w.failed, w.loaded], [true, false]);
    w..started()..finished();
    expect([w.failed, w.loaded], [false, true]);
  });

  test('cut-short navigations, subresources and a killed web process are no failed load', () {
    for (final e in const [
      WebResourceError(errorCode: -999, description: 'cancelled', isForMainFrame: true),
      WebResourceError(errorCode: 102, description: 'frame load interrupted', isForMainFrame: true),
      WebResourceError(errorCode: -2, description: 'an image', isForMainFrame: false),
      WebResourceError(errorCode: 2, description: 'gone', errorType: WebResourceErrorType.webContentProcessTerminated, isForMainFrame: true),
    ]) {
      final w = WebLoad()..started();
      expect(w.error(e), isFalse, reason: e.description);
      w.finished();
      expect([w.failed, w.loaded], [false, true], reason: e.description);
    }
  });

  test('a first load sent off the server: failed, and its interrupted load and any page finished after it do not clear that', () {
    final w = WebLoad()..started()..blocked();
    expect(w.error(const WebResourceError(errorCode: 102, description: 'frame load interrupted', isForMainFrame: true)), isFalse);
    w.finished();  // Android may finish the page it was on
    expect([w.failed, w.loaded, w.unsettled], [true, false, true]);
  });

  test('a page never loaded is loaded from its address, a loaded one reloaded', () {
    final w = WebLoad(), calls = <String>[];
    void load() => w.load(reload: () => calls.add('reload'), fromStart: () => calls.add('fromStart'));
    w..started()..error(offlineIos);
    load();  // the first launch's failed load: reload() would do nothing
    w..started()..finished()..started()..error(offlineIos);
    load();  // a later navigation failed: the page is there to reload
    expect(calls, ['fromStart', 'reload']);
  });

  test('retries by itself only in front; coming back retries what is not loaded', () {
    final w = WebLoad();
    expect(w.unsettled, isTrue);  // a first load under way, maybe hung
    w..started()..error(offlineIos);
    expect([for (final s in AppLifecycleState.values) if (w.due(s)) s], [AppLifecycleState.resumed]);
    expect(w.due(null), isFalse);
    expect(w.unsettled, isTrue);
    w..started()..finished();
    expect([w.unsettled, w.due(AppLifecycleState.resumed)], [false, false]);
  });

  test('retries back off and stop', () {
    final w = WebLoad();
    final waits = [for (Duration? d; (d = w.nextRetry()) != null;) d!.inSeconds];
    expect(waits, [2, 4, 8, 16, 32, 64]);
    w..started()..finished();  // a success starts them afresh
    expect(w.nextRetry(), const Duration(seconds: 2));
  });

  test('skeleton covers initial load and webContentProcessTerminated recovery, never the error cover', () {
    final w = WebLoad();
    expect(w.showSkeleton, isTrue);  // before first paint
    w..started()..finished();
    expect(w.showSkeleton, isFalse);  // fades out once ready

    w.terminated();  // iOS reclaimed the WebView content process
    expect([w.showSkeleton, w.recovering, w.failed], [true, true, false]);
    w..started()..finished();
    expect([w.showSkeleton, w.recovering], [false, false]);

    // An offline error during recovery must show LoadFailed, never hidden by the skeleton
    w..terminated()..started()..error(offlineIos);
    expect([w.failed, w.recovering, w.showSkeleton], [true, false, false]);

    // Explicit tap on retry clears error and brings skeleton back until loaded or failed again
    w.retrying();
    expect([w.failed, w.recovering, w.showSkeleton], [false, true, true]);
    w..started()..finished();
    expect([w.failed, w.recovering, w.showSkeleton], [false, false, false]);
  });

  for (final (locale, text) in [(const Locale('zh'), '加载失败，点重试'), (const Locale('en'), "Couldn't load, tap to retry")]) {
    testWidgets('the cover says so and retries on a tap ($locale)', (tester) async {
      var taps = 0;
      await tester.pumpWidget(MaterialApp(locale: locale, localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales, home: LoadFailed(onRetry: () => taps++)));
      await tester.tap(find.text(text));
      expect(taps, 1);
    });
  }

  test('authErrored survives the 401 body finish, forces fromStart over reload, and limits auto-reload per token', () {
    final target = Uri.parse('https://example.invalid/');
    final w = WebLoad()
      ..started()
      ..finished();
    expect([w.loaded, w.authErrored], [true, false]);

    // A 401 response body still triggers onPageFinished; authErrored must remain set until a clean 200 finish.
    w
      ..started()
      ..httpAuthError(target)
      ..finished();
    expect(w.authErrored, isTrue);
    expect(w.authErrorTarget, target);

    final calls = <String>[];
    w.load(reload: () => calls.add('reload'), fromStart: () => calls.add('fromStart'));
    expect(calls, ['fromStart']);

    // Each renewed token may claim at most one automatic recovery reload.
    expect(w.claimAutoReload(''), isFalse);
    expect(w.claimAutoReload('jwt-2'), isTrue);
    expect(w.loadedToken, 'jwt-2');
    expect(w.claimAutoReload('jwt-2'), isFalse);
    expect(w.claimAutoReload('jwt-3'), isTrue);

    // Clean 200 load clears authErrored and restores normal reload().
    w
      ..started()
      ..finished();
    expect([w.loaded, w.authErrored, w.authErrorTarget], [true, false, null]);
    w.load(reload: () => calls.add('reload'), fromStart: () => calls.add('fromStart'));
    expect(calls, ['fromStart', 'reload']);
  });
}
