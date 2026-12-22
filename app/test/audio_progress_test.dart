// 导出音频's snack bar on the app (home.dart _shareAudio): the seconds while the server generates the m4a, then the
// MB that came of the total (lib/export.ts audioWay: Android, iOS over http).
import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/audio_progress.dart';
import 'package:live_record/l10n/app_localizations_en.dart';
import 'package:live_record/l10n/app_localizations_zh.dart';

void main() {
  test('the line in both languages, before and after the response headers', () {
    final zh = AppLocalizationsZh(), en = AppLocalizationsEn();
    String text(bool headers, int bytes, int? total, int seconds) =>
        audioProgressText(zh, headers: headers, bytes: bytes, total: total, seconds: seconds);
    // before the response headers: how long the server has been generating
    expect(text(false, 0, null, 0), '服务器正在生成音频…（已等 0 秒）');
    expect(text(false, 0, null, 14), '服务器正在生成音频…（已等 14 秒）');
    // after: bytes of the Content-Length and its percentage, a decimal of a MB
    expect(text(true, 0, 62914970, 0), '下载中 0.0 / 62.9 MB（0%）');
    expect(text(true, 12345678, 62914970, 0), '下载中 12.3 / 62.9 MB（20%）');
    expect(text(true, 62914970, 62914970, 0), '下载中 62.9 / 62.9 MB（100%）');
    expect(text(true, 70000000, 62914970, 0), '下载中 70.0 / 62.9 MB（100%）'); // the total overshot: no over 100%
    // no Content-Length: just the bytes; a zero or negative total is no usable total either
    expect(text(true, 12345678, null, 0), '下载中 12.3 MB');
    expect(text(true, 12345678, 0, 0), '下载中 12.3 MB');
    expect(text(true, 12345678, -1, 0), '下载中 12.3 MB');
    expect(audioProgressText(en, headers: false, bytes: 0, total: null, seconds: 3),
        'Generating the audio on the server… (3 s elapsed)');
    expect(audioProgressText(en, headers: true, bytes: 12345678, total: 62914970, seconds: 3),
        'Downloading 12.3 / 62.9 MB (20%)');
    expect(audioProgressText(en, headers: true, bytes: 12345678, total: null, seconds: 3), 'Downloading 12.3 MB');
  });

  test('the progress state: seconds only before the headers, bytes count up after', () {
    final zh = AppLocalizationsZh(), p = AudioProgress();
    expect(p.text(zh), '服务器正在生成音频…（已等 0 秒）');
    p.tick();
    p.tick();
    expect(p.text(zh), '服务器正在生成音频…（已等 2 秒）');
    p.received(62914970);
    p.tick();
    expect(p.seconds, 2); // the headers arrived: the seconds stop
    expect(p.text(zh), '下载中 0.0 / 62.9 MB（0%）');
    p.add(12345678);
    expect(p.text(zh), '下载中 12.3 / 62.9 MB（20%）');
    p.add(12345678);
    expect(p.text(zh), '下载中 24.7 / 62.9 MB（39%）');
    var updates = 0;
    p.addListener(() => updates++);
    p.add(100);
    p.tick();
    expect(updates, 1); // the bytes; no tick after the headers
  });

  test('after dispose, late ticks, headers and bytes are ignored and no listener is told', () {
    final zh = AppLocalizationsZh(), p = AudioProgress();
    var updates = 0;
    p.addListener(() => updates++);
    p.dispose();
    p.tick();
    p.received(62914970);
    p.add(12345678);
    p.tick();
    expect(updates, 0);
    expect((p.headers, p.bytes, p.total, p.seconds), (false, 0, null, 0));
    expect(p.text(zh), '服务器正在生成音频…（已等 0 秒）');
    p.dispose(); // again: no error
  });
}
