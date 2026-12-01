import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/home.dart';
import 'package:webview_flutter/webview_flutter.dart';

const server = 'https://rec.example.com';

void main() {
  test('same origin: scheme, host and port', () {
    expect(sameOrigin('https://rec.example.com/live?token=x', server), isTrue);
    expect(sameOrigin('https://REC.example.com:443/me', server), isTrue);  // the default port, any case
    expect(sameOrigin('https://rec.example.com/p/1', '$server/'), isTrue);
    expect(sameOrigin('https://rec.example.com:8443/', server), isFalse);  // another port
    expect(sameOrigin('http://rec.example.com/', server), isFalse);  // http, not https
    expect(sameOrigin('https://example.com/', server), isFalse);
    expect(sameOrigin('https://rec.example.com.evil.test/', server), isFalse);
    expect(sameOrigin('http://192.168.1.5:8000/live', 'http://192.168.1.5:8000'), isTrue);
    expect(sameOrigin('http://192.168.1.5:8001/live', 'http://192.168.1.5:8000'), isFalse);
  });

  test('the AllDayRec bridge and the microphone: refused on any page not the server\'s', () {
    for (final page in [null, '', 'about:blank', 'data:text/html,<p>x', 'https://github.com/x/y', 'http://rec.example.com/']) {
      expect(sameOrigin(page, server), isFalse, reason: '$page');
    }
    expect(sameOrigin('https://rec.example.com/record', ''), isFalse);  // no server set
  });

  test('navigations: the server\'s pages stay, a link out opens in the browser', () {
    final opened = <String>[];
    NavigationDecision go(String url, {bool main = true}) => navigation(NavigationRequest(url: url, isMainFrame: main), server, opened.add);
    // the server's own pages, a redirect to another of them, and what is no other site
    for (final u in ['$server/live', '$server/p/3#x', 'about:blank', 'data:text/html,x', 'blob:$server/0a1b']) {
      expect(go(u), NavigationDecision.navigate, reason: u);
    }
    expect(opened, isEmpty);
    // a link out (target=_blank: iOS loads it in the same WebView, a main-frame request), another port, http
    for (final u in ['https://github.com/x/y/releases', 'https://rec.example.com:8443/', 'http://rec.example.com/live']) {
      expect(go(u), NavigationDecision.prevent, reason: u);
    }
    expect(opened, ['https://github.com/x/y/releases', 'https://rec.example.com:8443/', 'http://rec.example.com/live']);
    // another site in a frame inside a page: kept out, no browser opened for it
    expect(go('https://ads.example.net/', main: false), NavigationDecision.prevent);
    expect(opened, hasLength(3));
  });
}
