// main() (SU-717 review): the app's first word to the native side turns its debug state off (debugReset()), before
// anything could have turned it on in this engine.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/main.dart' as app;

void main() {
  testWidgets('main() turns the native debug state off first', (tester) async {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('live_record/recorder'), (c) async {
      calls.add(c);
      return null;
    });
    // main() sets both error hooks for the app; the test's own are back before any expect, so a failure reports at once
    final flutterError = FlutterError.onError, platformError = tester.binding.platformDispatcher.onError;
    app.main();
    FlutterError.onError = flutterError;
    tester.binding.platformDispatcher.onError = platformError;
    final debug = calls.where((c) => c.method == 'debug').toList();
    expect(debug.isNotEmpty, true);
    expect(debug.first.arguments, {'action': 'on', 'on': false});
  });
}
