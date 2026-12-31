// parseSignInQr: the web page's sign-in QR is `<server>/?token=<token>`; anything else is not a sign-in QR.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/l10n/app_localizations_zh.dart';
import 'package:live_record/qr_scan_page.dart';

class _InterruptedPicker extends ImagePicker {
  _InterruptedPicker(this.photo);
  final XFile photo;

  @override
  Future<LostDataResponse> retrieveLostData() async => LostDataResponse(file: photo, files: [photo]);
}

void main() {
  test('web URL with the token', () {
    expect(parseSignInQr('https://example.com/?token=a%2Bb%3D'), {'server': 'https://example.com', 'token': 'a+b='});
    expect(parseSignInQr('http://192.0.2.5:8770/?token=t1'), {'server': 'http://192.0.2.5:8770', 'token': 't1'});
    expect(parseSignInQr('https://example.com/rec/?token=t1#x'), {'server': 'https://example.com/rec', 'token': 't1'});
    expect(parseSignInQr('http://192.0.2.5:8770/?token='), {'server': 'http://192.0.2.5:8770', 'token': ''});  // no auth
  });

  test('anything else', () {
    expect(parseSignInQr('https://example.com/'), isNull);
    expect(parseSignInQr('ftp://example.com/?token=t1'), isNull);
    expect(parseSignInQr('hello token=t1'), isNull);
    expect(parseSignInQr('https://example.com/?token=%E0%A4%A'), isNull);  // broken %-escape
  });

  test('a photo from the album: sign-in QR pops, anything else is a hint', () {
    final l10n = AppLocalizationsZh();
    final r = photoQrResult(['https://example.com/?token=t1'], l10n);
    expect(r.signIn, {'server': 'https://example.com', 'token': 't1'});
    expect(r.hint, isNull);
    expect(photoQrResult(['hello', 'https://example.com/?token=t1'], l10n).signIn, {'server': 'https://example.com', 'token': 't1'});
    expect(photoQrResult(['https://example.com/'], l10n), (signIn: null, hint: l10n.notSignInQr));
    expect(photoQrResult([], l10n), (signIn: null, hint: l10n.noQrInPhoto));
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const qr = MethodChannel('live_record/qr');

  for (final fails in [false, true]) {
    test('remove the picker copy before returning (decoder error: $fails)', () async {
      final dir = await Directory.systemTemp.createTemp('qr_test');
      addTearDown(() => dir.delete(recursive: true));
      final copy = await File('${dir.path}/copy.png').writeAsString('image');
      messenger.setMockMethodCallHandler(qr, (call) async {
        expect(call.method, 'decodePhoto');
        expect(call.arguments, copy.path);
        expect(await copy.exists(), isTrue);
        if (fails) throw PlatformException(code: 'invalid_image');
        return ['hello'];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(qr, null));
      if (fails) {
        await expectLater(decodePickedQr(copy), throwsA(isA<PlatformException>()));
      } else {
        expect(await decodePickedQr(copy), ['hello']);
      }
      expect(await copy.exists(), isFalse);
    });
  }

  test('discard an interrupted Android selection without decoding it', () async {
    final dir = await Directory.systemTemp.createTemp('qr_lost');
    addTearDown(() => dir.delete(recursive: true));
    final copy = await File('${dir.path}/lost.png').writeAsString('image');
    await discardLostQrPhotos(_InterruptedPicker(XFile(copy.path)));
    expect(await copy.exists(), isFalse);
  });

  const app = MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: Locale('zh'),
    home: QrScanPage(),
  );

  testWidgets('album remains available without camera access', (tester) async {
    messenger.setMockMethodCallHandler(qr, (call) async => false);
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(find.text(AppLocalizationsZh().qrCameraUnavailable), findsOneWidget);
    expect(find.text(AppLocalizationsZh().pickFromAlbum), findsOneWidget);
  });

  testWidgets('resume after enabling camera in Settings checks without asking twice', (tester) async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(qr, (call) async {
      calls.add(call.method);
      return call.method == 'cameraGranted';
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      if (call.method != 'create') return null;
      final camera = MethodChannel('${qr.name}/${call.arguments["id"]}');
      messenger.setMockMethodCallHandler(camera, (_) async => true);
      return 1;
    });
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(find.text(AppLocalizationsZh().qrCameraUnavailable), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, ['cameraAccess', 'cameraGranted']);
    expect(find.byType(AndroidView), findsOneWidget);
  });

  testWidgets('repeat frames show one hint and a later sign-in pops only once', (tester) async {
    messenger.setMockMethodCallHandler(qr, (call) async => true);
    late MethodChannel camera;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      if (call.method != 'create') return null;
      camera = MethodChannel('${qr.name}/${call.arguments["id"]}');
      messenger.setMockMethodCallHandler(camera, (call) async => true);
      return 1;
    });
    Future<void> frame(String text) async {
      await messenger.handlePlatformMessage(
        camera.name, camera.codec.encodeMethodCall(MethodCall('codes', [text])), null,
      );
      await tester.pump();
    }

    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: app.localizationsDelegates,
      supportedLocales: app.supportedLocales,
      locale: app.locale,
      home: const Scaffold(body: Text('home')),
    ));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    final result = navigator.push(MaterialPageRoute<Map<String, String>>(builder: (_) => const QrScanPage()));
    await tester.pumpAndSettle();
    await frame('hello');
    await frame('hello');
    await tester.pumpAndSettle();
    expect(find.text(AppLocalizationsZh().notSignInQr), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    await frame('https://example.com/?token=t1');
    await frame('https://example.com/?token=t2');
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
    expect(await result, {'server': 'https://example.com', 'token': 't1'});

    // A bridge scan uses the same native channel, including for a sign-in URL.
    final raw = navigator.push(MaterialPageRoute<String>(builder: (_) =>
        const QrScanPage(returnText: true, hint: 'Scan a code')));
    await tester.pumpAndSettle();
    expect(find.text('Scan a code'), findsOneWidget);
    await frame('https://example.invalid/?token=t3');
    await frame('another frame');
    await tester.pumpAndSettle();
    expect(await raw, 'https://example.invalid/?token=t3');
    expect(find.text('home'), findsOneWidget);
  });
}
