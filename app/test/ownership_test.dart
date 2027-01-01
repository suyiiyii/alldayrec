import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/recorder.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('live_record/recorder');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const name = 'LR-R2C-A1B2';
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'bind') throw PlatformException(code: 'permission_denied');
      if (call.method == 'unbind') return 'legacy';
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('denied selection never stops or changes the old source', () async {
    await expectLater(Recorder.bind(name, 'candidate'), throwsA(isA<PlatformException>()));
    expect(calls.map((c) => c.method), ['bind']);
    expect(calls.single.arguments, {'name': name, 'address': 'candidate', 'confirmed': true});
  });

  test('offline removal, confirmed clear and release are independent', () async {
    await Recorder.localRemove(name);
    expect(calls.single.method, 'local_remove');
    expect(await Recorder.unbind(device: name, session: 'connection'), 'legacy');
    await Recorder.release(name, 'replaced');
    expect(calls.map((c) => c.method), ['local_remove', 'unbind', 'release']);
    expect(calls[1].arguments, {'device': name, 'session': 'connection'});
    expect(calls.last.arguments, {'device': name, 'media': 'replaced'});
  });

  test('missing board confirmation never becomes a local removal', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true; // an old host cannot attest the result
    });
    await expectLater(Recorder.unbind(device: name, session: 'connection'),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'uncertain')));
    expect(calls.single.method, 'unbind');
  });

  test('shared native peripheral vectors have one ordered transcript per action', () {
    final data = jsonDecode(File('android/app/src/test/resources/ownership.json').readAsStringSync());
    final rounds = data['rounds'] as List;
    expect(rounds.map((r) => r['action']), ['claim', 'connect', 'repair', 'renew', 'board_clear', 'release', 'claim']);
    const sizes = {'hello': 49, 'challenge': 133, 'grant': 151, 'ready': 64, 'prove': 64, 'result': 117};
    for (final r in rounds) {
      for (final entry in sizes.entries) {
        expect(r[entry.key].length, 2 * entry.value);
      }
      expect(r['grant'].substring(0, 34), r['hello'].substring(0, 34));
      expect(r['result'].substring(2, 34), r['hello'].substring(2, 34));
      expect(r['result'].substring(42, 106), r['ready'].substring(0, 64));
    }
    expect(calls, isEmpty);
  });
}
