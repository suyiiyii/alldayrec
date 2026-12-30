import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final previous = HttpOverrides.current;
  setUp(() {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({'client_perf': false, 'slice_foreground': 5});
  });
  tearDown(() => HttpOverrides.global = previous);

  for (final change in ['account', 'upload', 'unchanged']) {
    test('Client configuration belongs to the requesting session ($change)', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final settings = Settings()
        ..server = 'http://${server.address.address}:${server.port}'
        ..authMode = 'managed'
        ..token = 'jwt'
        ..uploadToken = 'first';
      final flags = <bool>[];
      final views = <Set<String>>[];
      var current = true;
      final incoming = server.first;
      final pending = Slices.fetch(settings, stillCurrent: () => current, onClientPerf: flags.add, onWebViews: views.add);
      final req = await incoming.timeout(const Duration(seconds: 5));
      expect(req.uri.path, '/api/client-config');
      expect(req.headers.value(HttpHeaders.authorizationHeader), 'Bearer first');
      if (change == 'account') current = false;
      if (change == 'upload') settings.uploadToken = 'next';
      req.response.write(jsonEncode({
        'client_perf': true,
        'web_views': ['records', 'saved'],
        'slice': {'foreground': 2, 'background': 3, 'screenOff': 4},
      }));
      await req.response.close();
      final result = await pending;
      final prefs = await SharedPreferences.getInstance();
      if (change == 'unchanged') {
        expect(result, {'foreground': 2, 'background': 3, 'screenOff': 4});
        expect(flags, [true]);
        expect(views, [{'records', 'saved'}]);
        expect(prefs.getBool('client_perf'), isTrue);
        expect(await Slices.cached(), result);
      } else {
        expect(result, isNull);
        expect(flags, isEmpty);
        expect(views, isEmpty);
        expect(prefs.getBool('client_perf'), isFalse);
        expect(await Slices.cached(), {...defaultSlices, 'foreground': 5});
      }
    });
  }
}
