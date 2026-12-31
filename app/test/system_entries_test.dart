import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/recording_shortcut.dart';
import 'package:live_record/shared_audio.dart';
import 'package:live_record/settings.dart';
import 'package:live_record/l10n/app_localizations_en.dart';

void main() {
  const idle = {
    'running': true,
    'source': 'ble',
    'connected': true,
    'hw': {'name': 'D3200-0000', 'recording': false},
  };
  final active = {
    ...idle,
    'hw': {'name': 'D3200-0000', 'recording': true},
  };
  test('explicit commands are idempotent and the tile toggles the selected source', () {
    expect(recordingAction('toggle', 'mic', {}), RecordingAction.startMic);
    expect(recordingAction('toggle', 'mic', {'running': true}), RecordingAction.stopMic);
    expect(recordingAction('start', 'mic', {'running': true}), RecordingAction.unchanged);
    expect(recordingAction('stop', 'mic', {}), RecordingAction.unchanged);
    expect(recordingAction('toggle', 'ble', idle), RecordingAction.startBean);
    expect(recordingAction('toggle', 'ble', active), RecordingAction.stopBean);
    expect(recordingAction('start', 'ble', active), RecordingAction.unchanged);
    expect(recordingAction('stop', 'ble', idle), RecordingAction.unchanged);
    final paused = {...idle, 'pausedUntil': DateTime.now().millisecondsSinceEpoch + 60000};
    expect(recordingAction('start', 'ble', paused), RecordingAction.resumeBean);
    expect(recordingAction('stop', 'ble', paused), RecordingAction.stopBean);
  });

  test('stale hardware, cold BLE and a changed source never start the phone or command a bean', () {
    for (final cmd in ['start', 'stop', 'toggle']) {
      expect(recordingAction(cmd, 'ble', {}), RecordingAction.disconnected);
      expect(recordingAction(cmd, 'ble', {...active, 'connected': false}), RecordingAction.disconnected);
      expect(recordingAction(cmd, 'mic', active), RecordingAction.unavailable);
      expect(recordingAction(cmd, 'ble', {...idle, 'dfuBusy': true}), RecordingAction.unavailable);
      expect(recordingAction(cmd, 'other', {}), RecordingAction.unavailable);
    }
    expect(recordingAction('expired', 'mic', {}), RecordingAction.unavailable);
    expect(
      recordingAction('stop', 'ble', {
        ...idle,
        'hw': {'name': 'LR-P1-0000'},
      }),
      RecordingAction.unsupported,
    );
  });

  late Directory dir;
  String id(int n) => n.toString().padLeft(36, '0');
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('incoming-audio');
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });
  Future<void> share(int n) async {
    await File('${dir.path}/${id(n)}-Meeting.m4a').writeAsBytes([1, 2, 3]);
  }

  test('before login and after cold launch, duplicate names survive and accounts stay isolated', () async {
    await share(1);
    await share(2);
    await File('${dir.path}/.${id(3)}').writeAsBytes([1]);
    expect(await pendingAudio(dir, null), hasLength(2));
    expect(await pendingAudio(dir, 'first'), hasLength(2));
    final other = await pendingAudio(dir, 'second');
    expect(other, hasLength(2));
    expect(other.every((f) => f.previous && f.name.isEmpty), isTrue);
    expect(await pendingAudio(dir, null), isEmpty);
    final restored = await pendingAudio(dir, 'first');
    expect(restored.map((i) => i.name), ['Meeting.m4a', 'Meeting.m4a']);
    await restored.first.remove();
    expect(await pendingAudio(dir, 'first'), hasLength(1));
  });

  test('changing server or credential requires transfer and never reuses a server receipt', () async {
    String scope(String url, String key) => Settings.importScope(Settings.glanceOwnerKey(server: url, token: key)!);
    final first = scope('https://a.example.invalid', 'one');
    final address = scope('https://b.example.invalid', 'one');
    final rotated = scope('https://a.example.invalid', 'two');
    await share(1);
    final item = (await pendingAudio(dir, first)).single;
    await File('${item.file.parent.path}/.${id(1)}').writeAsString('{"start":1000,"end":2000}');
    for (final connection in [address, rotated]) {
      final previous = (await pendingAudio(dir, connection)).single;
      expect(previous.previous, isTrue);
      expect(previous.name, isEmpty);
      await expectLater(previous.upload('http://127.0.0.1:1', () => 'test', 1000, () => true), throwsStateError);
      expect((await pendingAudio(dir, first)).single.accepted, isTrue);
    }
    final moved = await (await pendingAudio(dir, address)).single.transfer();
    expect(moved.name, 'Meeting.m4a');
    expect(moved.accepted, isFalse);
    expect(await moved.file.readAsBytes(), [1, 2, 3]);
    expect((await pendingAudio(dir, first)).single.previous, isTrue);
    expect((await pendingAudio(dir, address)).single.previous, isFalse);
  });

  test('an invalid checkpoint never hides the file or resets other receipts', () async {
    for (final n in [1, 2, 3, 4]) {
      await share(n);
    }
    await pendingAudio(dir, 'first');
    for (final (i, data) in ['{', '{"start":"bad","end":123}', '{"start":300,"end":500}'].indexed) {
      await File('${dir.path}/first/.${id(i + 1)}').writeAsString(data);
    }
    await File('${dir.path}/first/.${id(4)}').writeAsBytes([0xff]);
    final items = await pendingAudio(dir, 'first');
    expect(items, hasLength(4));
    expect(items.where((i) => i.accepted).single.start, 300);
    expect(items.where((i) => i.start == null), hasLength(3));
  });

  test('partial copy has one message containing both outcomes', () {
    final l = AppLocalizationsEn();
    expect(incomingMessage(l, failed: true, saved: true), l.incomingPartial);
    expect(incomingMessage(l, failed: true, saved: false), l.incomingFailed);
    expect(incomingMessage(l, failed: false, saved: true), l.incomingSaved);
    expect(incomingMessage(l, failed: false, saved: false), isEmpty);
  });

  test(
    'offline retry can correct time and rotate credentials, resumes end only, cleans up after acknowledgment',
    () async {
      await share(1);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final url = 'http://127.0.0.1:${server.port}';
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      var reject = true;
      var access = 'initial';
      server.listen((request) async {
        final path = request.uri.path;
        requests.add(path);
        final bytes = await request.expand((b) => b).toList();
        expect(request.headers.value('Authorization'), 'Bearer $access');
        final response = request.response;
        if (path == '/api/import-batches') {
          final data = jsonDecode(utf8.decode(bytes));
          expect(data['request_id'], id(1));
          access = 'refreshed';
          response.write(jsonEncode({'batch': data['batch']}));
        } else if (path == '/api/chunks') {
          expect(request.uri.queryParameters['start'], '2000');
          expect(bytes, [1, 2, 3]);
          response.write('{"seconds":1.5}');
        } else {
          expect(request.uri.queryParameters['t'], '3500');
          if (reject) response.statusCode = 503;
          response.write('{"ok":true}');
        }
        await response.close();
      });
      Future<SharedAudio> restore() async => (await pendingAudio(dir, 'first')).single;
      final item = await restore();
      await expectLater(
        item.upload('http://127.0.0.1:1', () => access, 1000, () => true),
        throwsA(isA<SocketException>()),
      );
      expect((await restore()).start, 1000);
      await expectLater((await restore()).upload(url, () => access, 2000, () => true), throwsA(isA<HttpException>()));
      expect(await item.file.readAsBytes(), [1, 2, 3]);
      expect((await restore()).start, 2000);
      reject = false;
      await (await restore()).upload(url, () => access, 3000, () => true);
      expect(requests, ['/api/import-batches', '/api/chunks', '/api/chunks/end', '/api/chunks/end']);
      expect(await item.file.parent.list().toList(), isEmpty);
    },
  );
}
