// nativeText: what the native side says as codes (Ble.kt/Ble.swift, RecorderService.kt/Recorder.swift, Dfu.kt/DfuRun.swift),
// in words in either language.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_status.dart';

// every code the native side sends, with the values it sends with it
final codes = <Map<String, Object?>>[
  {'code': 'scanning'}, {'code': 'scanning', 'name': 'LR-P3-2420'}, {'code': 'bluetoothOff'}, {'code': 'noPermission'},
  {'code': 'unbound'}, {'code': 'kicked'}, {'code': 'elsewhere', 'name': 'LR-P3-2420'}, {'code': 'bluetoothNotOn', 's': 5},
  {'code': 'scanFailed', 'err': 2, 's': 5}, {'code': 'connectFailed', 's': 5}, {'code': 'away', 'lastSeen': null},
  {'code': 'away', 'lastSeen': 1800000000000}, {'code': 'connecting'}, {'code': 'stalePairing', 'name': 'LR-P3-2420'},
  {'code': 'stalePairing', 'name': null}, {'code': 'mtu'}, {'code': 'pairing'}, {'code': 'pairingDialog'}, {'code': 'encrypting'},
  {'code': 'pairingFailed'}, {'code': 'services'}, {'code': 'clock'}, {'code': 'status'}, {'code': 'permission_denied'}, {'code': 'accountUnverified'}, {'code': 'otherOwner'}, {'code': 'uncertain'}, {'code': 'joining'},
  {'code': 'connected'}, {'code': 'beanIdle'}, {'code': 'linkError', 'detail': 'GATT 133'}, {'code': 'synced', 'at': 1800000000000, 'kb': 1234},
  {'code': 'notConnected'}, {'code': 'rejected'},
  {'code': 'uploadFailed', 'detail': 'HTTP 502'}, {'code': 'uploadRefused', 'detail': 'HTTP 404'},
  {'code': 'uploadForbidden', 'pending': 2},
  {'code': 'uploadIdentityChanged', 'pending': 2},
  {'code': 'uploadUnauthorized', 'pending': 3}, {'code': 'uploadUnauthorized'},
  {'code': 'endFailed', 'detail': 'HTTP 502'}, {'code': 'archiveFailed', 'detail': 'EIO'},
  {'code': 'killed', 'count': 7}, {'code': 'interrupted', 'at': 1800000000000},
  {'code': 'routeFailed', 'at': 1800000000000, 'detail': 'busy'}, {'code': 'resumeFailed', 'at': 1800000000000, 'detail': 'busy'},
  {'code': 'dfuPreparing'}, {'code': 'dfuRebooting'}, {'code': 'dfuStarting'}, {'code': 'dfuProgress', 'pct': 42, 'kbps': 1.94},
  {'code': 'dfuDone'}, {'code': 'dfuAborted'}, {'code': 'dfuFailed', 'why': null, 'detail': 'Device disconnected'},
  for (final why in ['dfuNoBluetooth', 'dfuUnknown', 'dfuNoConnect', 'dfuNoService', 'dfuNoReboot', 'dfuDropped', 'dfuNoBootloader'])
    {'code': 'dfuFailed', 'why': why, 'detail': null},
  {'code': 'dfuFailed', 'why': 'dfuRefused', 'detail': 'Write not permitted'},
  {'code': 'permission'}, {'code': 'notStarted'}, {'code': 'listen', 'detail': 'busy'}, {'code': 'updating'}, {'code': 'linked'},
  {'code': 'noModel'}, {'code': 'model', 'want': 'LR-X1', 'model': 'LR-P3'}, {'code': 'same', 'version': '20261011.164128-098861b'},
  {'code': 'lowBattery', 'battery': 15, 'min': 20},
  {'code': 'lowBattery', 'battery': 20, 'mv': 3640, 'min': 20, 'minMv': 3650},
  {'code': 'lowBattery', 'mv': 3580, 'minMv': 3650},
  {'code': 'lowBattery', 'min': 20},
  {'code': 'sha256'}, {'code': 'transportMismatch'}, {'code': 'zip', 'detail': 'bad zip'},
  {'code': 'beanWifiRecording'}, {'code': 'beanWifiLowBattery', 'battery': 25}, {'code': 'beanWifiNoHotspot'}, {'code': 'beanWifiGone'},
  {'code': 'beanWifiDenied'}, {'code': 'beanWifiUnavailable'}, {'code': 'beanWifiBackground'}, {'code': 'beanWifiLeft'}, {'code': 'beanWifiNoJoin'}, {'code': 'beanWifiJoinLate'}, {'code': 'beanWifiNoAsk'}, {'code': 'beanWifiJoinTimeout'},
  {'code': 'beanWifiPhoneOff'}, {'code': 'beanWifiNoSocket'}, {'code': 'beanWifiNoAnswer'}, {'code': 'beanWifiBusy'}, {'code': 'beanWifiNoUnits'},
  {'code': 'beanWifiFailed', 'detail': 'Wi-Fi socket closed'},
  {'code': 'repairNotFound'},
];

void main() {
  Future<BuildContext> contextIn(WidgetTester tester, Locale locale) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(builder: (c) {
        context = c;
        return const SizedBox();
      }),
    ));
    return context;
  }

  testWidgets('every code has its words in both languages', (tester) async {
    final han = RegExp(r'[一-鿿]');
    final zh = await contextIn(tester, const Locale('zh')), zhTexts = [for (final v in codes) nativeText(zh, v)];
    final en = await contextIn(tester, const Locale('en')), enTexts = [for (final v in codes) nativeText(en, v)];
    for (final (i, v) in codes.indexed) {
      expect(zhTexts[i], allOf(isNot(v['code']), contains(han)), reason: '$v');
      expect(enTexts[i], allOf(isNot(v['code']), isNot(contains(han))), reason: '$v');
    }
  });

  testWidgets('the words and their values', (tester) async {
    final zh = await contextIn(tester, const Locale('zh'));
    expect(nativeText(zh, {'code': 'connected'}), '已连接 · 实时上传');
    expect(nativeText(zh, {'code': 'kicked'}), contains('配对已失效（设备可能被重置或被其他手机绑定）'));
    expect(nativeText(zh, {'code': 'repairNotFound'}), contains('重新配对'));
    expect(nativeText(zh, {'code': 'scanning', 'name': 'LR-P3-2420'}), '正在找 LR-P3-2420');
    expect(nativeText(zh, {'code': 'dfuProgress', 'pct': 42, 'kbps': 1.94}), '升级中 42% · 1.9 KB/s');
    expect(nativeText(zh, {'code': 'dfuFailed', 'why': 'dfuNoConnect'}), '升级失败：连不上录音设备（录音设备还在就再试一次，不见了就请连接电脑按官网教程通过 USB 恢复）');
    const refused = {'code': 'uploadUnauthorized', 'pending': 3};
    expect(nativeText(zh, refused), allOf(contains('上传已暂停'), contains('未上传的录音'), contains('重新登录'), isNot(contains('401')), isNot(contains('HTTP'))));
    expect(nativeText(zh, const {'code': 'uploadForbidden', 'pending': 2}), allOf(contains('没有上传权限'), isNot(contains('403')), isNot(contains('HTTP'))));
    expect(nativeText(zh, const {'code': 'uploadIdentityChanged', 'pending': 2}), allOf(contains('账号发生变化'), contains('上传已暂停'), isNot(contains('401'))));
    expect(nativeText(zh, const {'code': 'endFailed', 'detail': 'HTTP 401'}), allOf(contains('上传已暂停'), contains('重新登录'), isNot(contains('401')), isNot(contains('HTTP'))));
    expect(nativeText(zh, const {'code': 'endFailed', 'detail': 'HTTP 403'}), allOf(contains('没有上传权限'), isNot(contains('403')), isNot(contains('HTTP'))));
    expect(nativeText(zh, const {'code': 'uploadUnauthorized'}, managed: true), allOf(contains('重新登录'), isNot(contains('401'))));
    final en = await contextIn(tester, const Locale('en'));
    expect(nativeText(en, {'code': 'kicked'}), contains('Pairing lost (device may have been reset or bound to another phone)'));
    expect(nativeText(en, {'code': 'repairNotFound'}), contains('re-pair'));
    expect(nativeText(en, refused), allOf(contains('Uploads are paused'), contains('Unsent recordings'), contains('Sign in'), isNot(contains('401')), isNot(contains('HTTP'))));
    expect(nativeText(en, const {'code': 'uploadForbidden', 'pending': 2}), allOf(contains('permission'), isNot(contains('403')), isNot(contains('HTTP'))));
    expect(nativeText(en, const {'code': 'uploadIdentityChanged', 'pending': 2}), allOf(contains('account changed'), contains('paused'), isNot(contains('401'))));
    expect(nativeText(en, const {'code': 'endFailed', 'detail': 'HTTP 401'}), allOf(contains('Uploads are paused'), contains('Sign in'), isNot(contains('401')), isNot(contains('HTTP'))));
    expect(nativeText(en, const {'code': 'endFailed', 'detail': 'HTTP 403'}), allOf(contains('permission'), isNot(contains('403')), isNot(contains('HTTP'))));
    expect(nativeText(en, const {'code': 'uploadUnauthorized'}, managed: true), allOf(contains('Sign in'), isNot(contains('401'))));
    expect(nativeText(en, {'code': 'dfuFailed', 'why': 'dfuRefused', 'detail': 'Write not permitted'}),
        'Update failed: The recorder refused update mode (Write not permitted) (recorder still there: try again; gone: connect it to a computer and recover it over USB, following the guide on our website)');
    expect(nativeText(en, {'code': 'dfuFailed', 'detail': 'Device disconnected'}), startsWith('Update failed: Device disconnected ('));
    expect(platformText(en, PlatformException(code: 'model', details: {'code': 'model', 'want': 'LR-X1', 'model': 'LR-P3'})),
        'This firmware is for LR-X1 and the recorder is LR-P3: it cannot go on');
    expect(platformText(en, PlatformException(code: 'listen', message: 'busy')), 'Cannot play: busy');
    expect(platformText(en, PlatformException(code: 'start', message: 'Error Domain=x Code=1')), 'Error Domain=x Code=1');  // the system's own
    expect(nativeText(en, 'java.io.IOException: EIO'), 'java.io.IOException: EIO');
  });

  testWidgets('only a recorder another account holds asks for its button to be held', (tester) async {
    for (final (locale, hold, account) in [(const Locale('zh'), '长按', '暂时无法验证账号，请联网重试。仍无法连接时，请重新登录。'),
        (const Locale('en'), 'hold the', "Can't verify your account right now. Connect to the internet and try again, or sign in again.")]) {
      final c = await contextIn(tester, locale);
      for (final code in deniedLinks) {
        final bind = platformText(c, PlatformException(code: code));
        expect(nativeText(c, {'code': 'linkError', 'detail': code}), bind);  // adding it and reconnecting say the same
        expect(bind.contains(hold), code == 'otherOwner', reason: bind);
      }
      expect(platformText(c, PlatformException(code: 'accountUnverified')), account);
    }
  });
}
