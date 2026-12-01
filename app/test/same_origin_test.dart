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

  test('a server given as http whose pages are at https on the same host: the same origin, and only that', () {
    expect(sameOrigin('https://rec.example.com/live?token=x', 'http://rec.example.com'), isTrue);  // its redirect to 443
    expect(sameOrigin('https://rec.example.com:443/', 'http://rec.example.com:8000'), isTrue);
    expect(sameOrigin('https://rec.example.com:8000/', 'http://rec.example.com:8000'), isTrue);  // the server's port
    expect(sameOrigin('https://rec.example.com:8443/', 'http://rec.example.com'), isFalse);  // another port
    expect(sameOrigin('https://www.example.com/', 'http://rec.example.com'), isFalse);  // another host
    expect(sameOrigin('https://www.rec.example.com/', 'http://rec.example.com'), isFalse);
    expect(sameOrigin('http://rec.example.com/', server), isFalse);  // never down from https to http
    expect(sameOrigin('ws://rec.example.com/', 'http://rec.example.com'), isFalse);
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
    // a link out, another port, http
    for (final u in ['https://github.com/x/y/releases', 'https://rec.example.com:8443/', 'http://rec.example.com/live']) {
      expect(go(u), NavigationDecision.prevent, reason: u);
    }
    // a target=_blank link: iOS asks with no target frame, so not the main frame
    expect(go('https://example.org/docs/', main: false), NavigationDecision.prevent);
    expect(opened, ['https://github.com/x/y/releases', 'https://rec.example.com:8443/', 'http://rec.example.com/live', 'https://example.org/docs/']);
  });

  test('a link out: only web, mail and phone links go to the browser', () {
    final opened = <String>[];
    for (final u in ['mailto:a@example.org', 'tel:+10000000000', 'javascript:alert(1)', 'weixin://dl/x', 'file:///etc/hosts',
        'intent://x#Intent;scheme=http;end', 'content://x/y', 'ftp://example.org/']) {
      expect(navigation(NavigationRequest(url: u, isMainFrame: true), server, opened.add), NavigationDecision.prevent, reason: u);
    }
    expect(opened, ['mailto:a@example.org', 'tel:+10000000000']);
  });

  test('an address with the sign-in token never goes to the browser', () {
    final opened = <String>[];
    for (final u in ['https://other.example.com/live?token=t0', 'https://rec.example.com:8443/?a=1&token=t0', 'https://x.example.org/#token=t0']) {
      expect(navigation(NavigationRequest(url: u, isMainFrame: true), server, opened.add), NavigationDecision.prevent, reason: u);
    }
    expect(opened, isEmpty);
  });

  test("a tab's first load sent off the server: its failed cover, not the browser", () {
    final opened = <String>[];
    var failed = 0;
    NavigationDecision go(String url, {required bool loaded, bool main = true}) =>
        navigation(NavigationRequest(url: url, isMainFrame: main), 'http://rec.example.com', opened.add, loaded: loaded, failed: () => failed++);
    // the server redirects http to another host: the tab never loaded
    expect(go('https://www.example.com/timeline', loaded: false), NavigationDecision.prevent);
    expect([failed, opened], [1, isEmpty]);
    // to https on its own host: that loads
    expect(go('https://rec.example.com/timeline?token=t0', loaded: false), NavigationDecision.navigate);
    expect(failed, 1);
    // a target=_blank link (iOS: not the main frame) and a link once loaded still open in the browser
    expect(go('https://example.org/a', loaded: false, main: false), NavigationDecision.prevent);
    expect(go('https://example.org/b', loaded: true), NavigationDecision.prevent);
    expect([failed, opened], [1, ['https://example.org/a', 'https://example.org/b']]);
  });
}
