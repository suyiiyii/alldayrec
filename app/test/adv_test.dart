// advText: a recorder's power and card from its scan response, as the add-recorder list shows them.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/l10n/app_localizations.dart';
import 'package:live_record/recorder_status.dart' as status;

void main() {
  final zh = lookupAppLocalizations(const Locale('zh')), en = lookupAppLocalizations(const Locale('en'));
  String advText(Map d) => status.advText(zh, d);  // the Chinese the add-recorder list shows on a phone in Chinese

  test('power and card from the scan response', () {
    expect(advText({'state': 1, 'mv': 3840, 'card': 0}), '电池 3.84 V · 卡正常');
    expect(advText({'state': 1 | 1 << 3, 'mv': 4300, 'card': 19}), '充电中 · 没插卡');  // on USB the mV is the cable's
    expect(advText({'state': 2 << 3, 'mv': 4200, 'card': 28}), '已充满 · 卡满');
    expect(advText({'state': 3 << 3, 'mv': 1400, 'card': 0}), '已插电 · 充电异常 · 卡正常');
    expect(advText({'state': 2 << 3, 'mv': 1400, 'card': 0}), '已插电 · 充电异常 · 卡正常');  // legacy full + low mV
    expect(status.advText(en, {'state': 3 << 3, 'mv': 1400, 'card': 0}), 'Plugged in · charging issue · Card OK');
    expect(status.advText(en, {'state': 2 << 3, 'mv': 3949, 'card': 0}), 'Plugged in · charging issue · Card OK');
    expect(status.advText(en, {'state': 2 << 3, 'mv': 3950, 'card': 0}), 'Charged · Card OK');
    expect(advText({'state': 0, 'mv': 3700, 'card': 5}), '电池 3.70 V · 卡出错');
    expect(advText({'state': 0, 'mv': 0, 'card': 16}), '用电池 · 暂不可用');  // battery not read yet; legacy firmware -16
    expect(status.advText(en, {'state': 1, 'mv': 3840, 'card': 0}), 'Battery 3.84 V · Card OK');  // a phone in English
    expect(status.advText(en, {'state': 0, 'mv': 0, 'card': 16}), 'On battery · Unavailable');
  });

  test('legacy firmware store -16 shows neutral unavailable card state', () {
    final cZh = status.cardState(zh, {'store': -16, 'total_kb': 31000000});
    expect(cZh?.tile, '暂不可用');
    expect(cZh?.sub, contains('拔掉 USB'));
    final cEn = status.cardState(en, {'store': -16, 'total_kb': 31000000});
    expect(cEn?.tile, 'Unavailable');
    expect(cEn?.sub, contains('unplug USB'));
  });

  test('a D3200 with no capacity has lost its storage', () {
    expect(status.cardState(zh, {'model': 'D3200', 'total_kb': 0})?.tile, '读不到');
    expect(status.cardState(zh, {'model': 'D3200', 'total_kb': 7551136}), isNull);
    expect(status.cardState(zh, {'model': 'D3200'}), isNull);  // not read yet
    expect(status.cardState(zh, {'model': 'P3', 'total_kb': 0}), isNull);
  });

  test('nothing from an older firmware or no scan response yet', () {
    expect(advText({'state': 1, 'mv': -1, 'card': -1}), '');
    expect(advText({'state': -1, 'mv': -1, 'card': -1}), '');
    expect(advText({'state': 1}), '');  // a native list without the fields
  });
}
