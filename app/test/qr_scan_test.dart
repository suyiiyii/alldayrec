// parseSignInQr: the web page's sign-in QR is `<server>/?token=<token>`; anything else is not a sign-in QR.
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/l10n/app_localizations_zh.dart';
import 'package:live_record/qr_scan_page.dart';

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
}
