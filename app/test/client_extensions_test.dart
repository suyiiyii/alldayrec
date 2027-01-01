import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/client_extensions.dart';
import 'package:live_record/action_prompt.dart';
import 'package:live_record/device_command.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/native_bridge.dart';
import 'package:shared_preferences/shared_preferences.dart';

const server = 'https://example.invalid';
const board = 'LR-N6-2022-ABCD';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('live_record/recorder');
  final writes = <Map>[], logs = <Map>[], labels = <Object?>[];
  final calls = <String>[];
  var device = board;
  var connected = true;
  var model = 'LR-P2', battery = 88;
  String? nativeFailure;
  var replySize = 2;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    device = board;
    connected = true;
    model = 'LR-P2';
    battery = 88;
    nativeFailure = null;
    replySize = 2;
    calls.clear();
    logs.clear();
    labels.clear();
    writes.clear();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'status':
          return {'connected': connected, 'source': 'ble', 'hw': {'name': device, 'battery': battery, 'model': model, 'private': 'hidden'}};
        case 'recorder':
          return {'name': device};
        case 'boardAction':
          return {};
        case 'deviceName':
          return 'phone';
        case 'deviceCommand':
          final args = call.arguments as Map;
          if (nativeFailure != null) throw PlatformException(code: nativeFailure!);
          writes.add(args);
          if (replySize == -1) throw PlatformException(code: 'timeout');
          return args['expect'] ? (Uint8List(replySize)..first = args['op'] | 128) : null;
        case 'commandLog':
          logs.add(call.arguments['fields']);
          labels.add(call.arguments['label']);
        case 'version':
          return '1.9.0+191';
      }
      return null;
    });
  });
  tearDown(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

  test('old config, unknown fields, bad entries and duplicate paths', () {
    final old = ClientExtensions.parse({'future': true});
    expect(old.me, isEmpty);
    expect(old.settings, isEmpty);
    expect(old.notice, isNull);
    final paths = ['//other.invalid', 'https://other.invalid', '/\\other.invalid', 'javascript:alert(1)', '/%2fother.invalid',
      '/%5cother.invalid', '/x\n', '/https://other.invalid', 'data:x', '/a/../b', '/me?view=saved#top', '/me?view=saved#top'];
    final cfg = ClientExtensions.parse({
      'me_entries': [null, 1, for (final p in paths) {'title': 'Saved', 'path': p, 'icon': 'future'}],
      'settings_entries': [{'title': 'Help', 'path': '/help', 'icon': 'help'}],
    });
    expect(cfg.me.single.path, paths.last);
    expect(cfg.settings.single.icon, Icons.help_outline);
    expect(strictOrigin('$server/me', server), isTrue);
    expect(strictOrigin('$server/me', 'http://example.invalid'), isTrue);
    expect(strictOrigin('$server:8080/me', 'http://example.invalid:8080'), isTrue);
    expect(strictOrigin('$server:8081/me', 'http://example.invalid:8080'), isFalse);
    expect(strictOrigin('http://example.invalid', server), isFalse);
    expect(strictOrigin('$server/me', 'http://another.invalid'), isFalse);
    expect(strictOrigin('$server:8080/', server), isFalse);
    expect(strictOrigin('$server/rec/me', '$server/rec/'), isTrue);
    expect(strictOrigin('$server/recorder', '$server/rec'), isFalse);
    expect(strictOrigin('$server/rec/../other', '$server/rec'), isFalse);
    final offline = recorderSummary({'source':'ble', 'connected':false, 'tag':'D3200-ABCD'});
    expect(offline['device_type'], 'bean');
    expect(offline['device_name'], isNull);
  });

  testWidgets('version threshold ignores builds, banner closes without leaving the page', (tester) async {
    final n = UpdateNotice.parse({'title': 'Update available', 'body': 'See the changes', 'min_version': '1.10.0', 'url': 'file:///x'})!;
    expect(n.applies('1.9.9+123'), isTrue);
    expect(n.applies('1.10.0+1'), isFalse);
    expect(n.applies('2.0.0'), isFalse);
    expect(n.applies('bad'), isFalse);
    expect(n.url, isNull);
    var visible = true;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(builder: (_, update) =>
        visible ? NoticeTile(n, () => update(() => visible = false)) : const Text('Home')))));
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
  });

  testWidgets('native prompt uses server labels, dismissing is never approval', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    bool? approved;
    await tester.pumpWidget(MaterialApp(localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () async {
          approved = await confirmCommand(context, board, 64,
            {'title': 'Recorder settings', 'body': 'Apply this profile?', 'confirm_label': 'Apply', 'cancel_label': 'Keep current'});
        }, child: const Text('Open'))))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Apply'), findsOneWidget);
    expect(find.textContaining(board), findsOneWidget);
    await tester.tap(find.text('Keep current'));
    await tester.pumpAndSettle();
    expect(approved, isFalse);
  });

  final runner = DeviceCommands();
  Future<Map> run(Map args, {bool approve = false, bool trusted = true, String owner = 'account',
      Future<bool> Function()? prompt}) => runner.execute(args, owner, () async => trusted,
          (_, _, _) async => prompt == null ? approve : await prompt());
  Matcher fails(String code) => throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));
  const base = {'command_id':'command-1', 'op':64, 'device':board};
  test('only the reserved opcodes can reach the native layer', () async {
    for (var op = 0; op <= 255; op++) {
      final result = run({...base, 'op': op, 'command_id':'command-$op', 'kind':'silent'});
      if (op >= 48 && op <= 127) {
        expect((await result)['op'], op);
      } else {
        await expectLater(result, fails('opcode_forbidden'));
      }
    }
    for (final op in [64.0, '64', -1, 320, true]) {
      await expectLater(run({...base, 'op': op}), fails('opcode_forbidden'));
    }
    expect(writes.length, 80);
    expect(logs.length, 261);
    expect(logs.first['outcome'], 'rejected_opcode');
  });

  test('the log line names the op, or the action when there is no op', () async {
    await run({...base, 'kind': 'silent'});
    for (final action in ['start', 'format']) {
      await runner.action('account', 'label-$action', action, () async => true, (_) async => {});
    }
    await expectLater(run({...base, 'op': null, 'command_id': 'command-2'}), fails('opcode_forbidden'));
    expect(labels, ['0x40', 'start', 'format', '-']);
  });

  test('cancel, default confirmation, persistent id, account isolation and busy', () async {
    for (final kind in [null, 'typo', 'confirm']) {
      await expectLater(run({...base, 'kind':kind, 'command_id':'cancel-$kind'}), fails('cancelled'));
    }
    await expectLater(run(base), fails('cancelled'));
    expect(writes, isEmpty);
    await expectLater(run(base, approve: true), fails('duplicate_command'));
    final waiting = Completer<bool>();
    final first = run(base, owner:'another', prompt: () => waiting.future);
    await expectLater(run(base), fails('busy'));
    waiting.complete(true);
    expect((await first)['reply_b64'], 'wAA=');
    await expectLater(DeviceCommands().execute(base, 'another', () async => true, (_, _, _) async => true), fails('duplicate_command'));
    expect(writes.length, 1);
    expect(logs.last['outcome'], 'duplicate');
    expect(logs.last, isNot(contains('payload_b64')));
  });

  test('no forwarding to beans, disconnected or different boards or after navigation', () async {
    await expectLater(run(base, trusted:false), fails('untrusted_origin'));
    device = 'D3200-ABCD';
    await expectLater(run(base), fails('device_not_supported'));
    device = 'LR-P3-ABCD';
    await expectLater(run(base), fails('device_not_connected'));
    device = board;
    connected = false;
    await expectLater(run(base), fails('device_not_connected'));
    connected = true;
    var current = true;
    await expectLater(runner.execute(base, 'account', () async => current, (_, _, _) async {
      current = false;
      return true;
    }), fails('untrusted_origin'));
    expect(writes, isEmpty);
  });

  test('only definite pre-write failures release a command id', () async {
    for (final code in ['busy', 'device_not_connected', 'invalid_params', 'expired_before_write']) {
      nativeFailure = code;
      await expectLater(run(base, approve: true), fails(code == 'expired_before_write' ? 'timeout' : code));
    }
    nativeFailure = null;
    await run(base, approve: true);
    expect(writes.length, 1);
    for (final code in ['reply_disconnected', 'reply_oversize']) {
      nativeFailure = code;
      final args = {...base, 'command_id': code};
      await expectLater(run(args, approve: true), fails(code == 'reply_oversize' ? 'invalid_params' : 'device_not_connected'));
      await expectLater(run(args, approve: true), fails('duplicate_command'));
    }
  });

  test('lost reply leaves a durable unknown outcome and never repeats the write', () async {
    replySize = -1;
    await expectLater(run(base, approve: true), fails('timeout'));
    expect(logs.last['outcome'], 'timeout');
    await expectLater(DeviceCommands().execute(base, 'account', () async => true, (_, _, _) async => true),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'duplicate_command')
            .having((e) => e.message, 'message', contains('Check the device'))));
    expect(writes.length, 1);
  });

  test('single-frame bounds, malformed base64, timeout clamping and no-reply mode', () async {
    for (final encoded in ['bad!', base64Encode(Uint8List(241))]) {
      await expectLater(run({...base, 'payload_b64':encoded}), fails('invalid_params'));
    }
    expect(writes, isEmpty);
    replySize = 245;
    await expectLater(run({...base, 'kind':'silent', 'timeout_ms':-1}), fails('io_error'));
    expect(writes.single['timeout'], 1000);
    replySize = 244;
    final ok = await run({...base, 'command_id':'command-2','kind':'silent','payload_b64':base64Encode(Uint8List(240))});
    expect(base64Decode(ok['reply_b64']).length, 244);
    expect(writes.last['timeout'], 10000);
    final no = await run({...base, 'command_id':'command-3','kind':'silent','timeout_ms':40000,'expect_reply':false});
    expect(no['reply_b64'], isNull);
    expect(writes.last['timeout'], 30000);
  });

  test('online confirmation uses real facts once, offline and partial policies fail safe', () {
    const copy = {'title':'{device_name}', 'body':'{pending_count} / {pending_bytes} · {connected}',
      'confirm_label':'Proceed','cancel_label':'Back'};
    final config = {'with_pending':copy,'without_pending':{...copy,'title':'Empty'}};
    for (final action in dangerous) {
      Prompt? prompt(Object? policy, {int? n = 3, bool force = false}) =>
          actionPrompt(action, '{connected}', {'count':n,'bytes':512}, policy, zh:true, connected:true, force:force);
      final filled = prompt(config)!;
      expect(filled.title, '{connected}');
      expect(filled.body, contains('3 / 512 B · 已连接'));
      expect(filled.body, contains('未上传'));
      expect(filled.confirm, 'Proceed');
      expect(filled.cancel, 'Back');
      expect(filled.body, contains(action == 'unbind' ? '不会清空' : '永久丢失'));
      expect(prompt(config, n:0)!.title, 'Empty');
      expect(prompt(null, n:null)!.body, contains('可能还有没传完的录音'));
      expect(prompt({'confirm':false}, n:null), isNotNull);
      expect(prompt({'confirm':false}), isNull);
      for (final broken in [{'with_pending':copy}, {...config,'confirm':0},
          for (final body in ['<div>', '', '{unknown}', '{}']) {...config,'without_pending':{...copy,'body':body}}]) {
        expect(prompt(broken)!.confirm, isNot('Proceed'));
      }
      if (action == 'format') expect(prompt({'confirm':false}, force:true), isNotNull);
    }
  });

  testWidgets('web DFU blocks USB-only and low power before prompting and checks again after consent', (tester) async {
    await tester.pumpWidget(const MaterialApp(localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales, home: Scaffold(body: Text('device'))));
    final context = tester.element(find.text('device'));
    Future<Map> prepare() => prepareBoardAction(context, board, 'firmware_update', () async => true, firmwareModel: model);
    model = 'LR-P1';
    await expectLater(prepare(), fails('device_not_supported'));
    model = 'LR-P2';
    battery = 19;
    await expectLater(prepare(), fails('busy'));
    expect(find.byType(AlertDialog), findsNothing);
    battery = 90;
    final check = expectLater(prepare(), fails('busy'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    battery = 15;
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    await check;
    expect(calls, isNot(contains('dfu')));
  });

  test('bean requires a visible native tap and matching click once, bound to this device and document', () async {
    device = 'D3200-ABCD';
    var visible = true, click = false, executed = 0;
    final replies = <String>[];
    final bridge = NativeBridge(server: server, owner:'account', active: () => true, visible: () => visible,
      currentUrl: () async => '$server/rec', evaluate: (js) async => !js.contains('_adr_') || click,
      reply: (r) async => replies.add(r), scan: (_) async => null,
      commands: runner, confirm: (_, _, _) async => false, offline: () {},
      control: (method, args, trusted, commit) async {
        await commit();
        executed++;
        return {'recording':true};
      });
    Future<void> send(String id, [String action = 'start']) => bridge.receive(jsonEncode({
      'method':'recording_control','params':{'source':'bean','action':action,'command_id':id},'id':'req'}));
    await bridge.receive(jsonEncode({'method':'capabilities','id':'init'}));
    bridge.installClick();
    expect(replies.last, contains('"device_actions":[]'));
    connected = false;
    await send('offline-01');
    expect(replies.last, contains('device_not_connected'));
    expect(executed, 0);
    connected = true;
    for (final action in ['start','pause','resume','stop']) {
      await send('auto-$action', action);
      expect(replies.last, contains('user_gesture_required'));
    }
    bridge.tap(device);
    await send('test-001');
    expect(replies.last, contains('user_gesture_required'));
    click = true;
    bridge.tap('D3200-DCBA');
    await send('test-002');
    expect(executed, 0);
    bridge.tap(device);
    bridge.started();
    await bridge.receive(jsonEncode({'method':'capabilities','id':'next'}));
    bridge.installClick();
    await send('test-003');
    expect(executed, 0);
    visible = false;
    bridge.tap(device);
    await send('test-004');
    visible = true;
    await send('test-005');
    expect(executed, 0);
    bridge.tap(device);
    await send('test-006');
    expect(executed, 1);
    await send('test-007');
    expect(replies.last, contains('user_gesture_required'));
    expect(executed, 1);
    await bridge.receive(jsonEncode({'id':'raw','method':'device_command','params':{...base,'command_id':'test-006'}}));
    expect(replies.last, contains('duplicate_command'));
    expect(logs.any((e) => e['action'] == 'start' && e['outcome'] == 'ok'), isTrue);
  });

  test('upload status only exports a short code and count and LR advertises the full range', () async {
    final replies = <String>[];
    final bridge = NativeBridge(server: server, owner:'account', active: () => true,
      currentUrl: () async => server, evaluate: (_) async => true, reply: (r) async => replies.add(r),
      scan: (_) async => null, commands: runner, confirm: (_, _, _) async => false, offline: () {},
      state: () async => {'source':'ble','hw':{'name':board}, 'connected':true,
        'pending':7,'note':{'code':'uploadFailed', 'detail':'private'}});
    await bridge.receive(jsonEncode({'id':'init','method':'capabilities'}));
    expect(replies.last, contains('"raw_op_ranges":[[48,127]]'));
    expect(replies.last, contains(jsonEncode(boardActions)));
    await bridge.receive(jsonEncode({'id':'upload','method':'upload_status'}));
    expect(replies.last, contains('"pending_count":7,"last_error":"uploadFailed"'));
    expect(replies.last, isNot(contains('private')));
  });

  test('upgraded page can change its query while awaiting a reply but cannot leave its prefix', () async {
    var url = '$server/rec/me?tab=1';
    final replies = <String>[];
    final bridge = NativeBridge(server: 'http://example.invalid/rec', owner: 'account', active: () => true,
        currentUrl: () async => url, evaluate: (js) async => js.contains('location.origin === "$server"'),
        reply: (r) async => replies.add(r), commands: runner, confirm: (_, _, _) async => false, offline: () {},
        scan: (hint) async { url = hint!; return 'scanned'; });
    await bridge.receive(jsonEncode({'id':'one','method':'capabilities'}));
    Future<void> scan(String next) => bridge.receive(jsonEncode({'id':'two','method':'scan_qr','params':{'hint':next}}));
    await scan('$server/rec/me?tab=2');
    expect(replies.last, contains('scanned'));
    await scan('$server/outside');
    expect(replies.length, 2);
  });

  test('bridge requires top-document claim and capabilities, drops stale replies', () async {
    final replies = <String>[];
    String? url = 'https://outside.invalid';
    var claimed = true;
    final scan = Completer<String>();
    final bridge = NativeBridge(server: server, owner:'account', active: () => true,
        currentUrl: () async => url, evaluate: (_) async => claimed, reply: (r) async => replies.add(r),
        scan: (_) => scan.future, commands: runner, confirm: (_, _, _) async => false, offline: () {});
    Future<void> send(String method, [Map args = const {}]) =>
        bridge.receive(jsonEncode({'method':method,'params':args,'id':'unique'}));
    await send('capabilities');
    url = server;
    claimed = false;
    await send('capabilities');
    expect(replies, isEmpty);
    claimed = true;
    await send('share', {'text':'hello'});
    expect(replies.last, contains('unsupported_method'));
    await send('capabilities');
    for (final method in NativeBridge.methods) {
      expect(replies.last, contains(method));
    }
    await send('notify', {'body':'text','title':'news'});
    await send('share', {'url':'https://example.invalid'});
    await send('recorder_status');
    expect(replies.last, contains('"battery":88'));
    expect(replies.last, isNot(contains('hidden')));
    expect(calls, containsAll(['notifyLocal', 'shareText', 'status']));
    await send('device_command', base);
    expect(replies.last, contains('cancelled'));
    expect(writes, isEmpty);
    final pending = send('scan_qr');
    await Future<void>.delayed(Duration.zero);
    bridge.started();
    scan.complete('secret scan');
    await pending;
    expect(replies.last, contains('cancelled'));
    await send('recorder_status');
    expect(replies.last, contains('unsupported_method'));
  });
}
