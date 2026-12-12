// main() (SU-717 review): the app's first word to the native side turns its debug state off (debugReset()), before
// anything could have turned it on in this engine.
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
    app.main();
    final debug = calls.where((c) => c.method == 'debug').toList();
    expect(debug.isNotEmpty, true);
    expect(debug.first.arguments, {'action': 'on', 'on': false});
  });
}
