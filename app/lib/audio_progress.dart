// 导出音频 from a page that cannot share a file itself (web lib/export.ts audioWay): the server encodes the whole m4a
// before it sends the response headers (routes_audio.py Encoded), then sends the file with its Content-Length. The snack
// bar says which of the two it is waiting on: the seconds so far, then the bytes of the total.
import 'package:flutter/foundation.dart';

import 'l10n/app_localizations.dart';

/// What the 导出音频 snack bar shows: before the response headers how long the server has been generating the file,
/// after them how many of its bytes came (of the total when the response sent a Content-Length).
class AudioProgress extends ChangeNotifier {
  bool headers = false;
  int bytes = 0;
  int? total;
  int seconds = 0;
  bool _disposed = false;

  /// One more second waiting for the response headers; after them, nothing.
  void tick() {
    if (_disposed || headers) return;
    seconds++;
    notifyListeners();
  }

  /// The response headers arrived, with the file's total when it sent a Content-Length (null without one).
  void received(int? contentLength) {
    if (_disposed) return;
    headers = true;
    total = contentLength;
    notifyListeners();
  }

  /// So many more bytes of the file arrived.
  void add(int n) {
    if (_disposed) return;
    bytes += n;
    notifyListeners();
  }

  /// The snack bar went away (or the page did): later ticks and bytes are ignored.
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    super.dispose();
  }

  /// The snack bar's line.
  String text(AppLocalizations l) => audioProgressText(l, headers: headers, bytes: bytes, total: total, seconds: seconds);
}

/// 「服务器正在生成音频…（已等 N 秒）」before the response headers; 「下载中 X / Y MB（P%）」after, or
/// 「下载中 X MB」when the response has no Content-Length.
String audioProgressText(AppLocalizations l, {required bool headers, required int bytes, int? total, required int seconds}) {
  if (!headers) return l.audioGenerating(seconds);
  final mb = (bytes / 1e6).toStringAsFixed(1);
  if (total == null || total <= 0) return l.audioDownloadingOnly(mb);
  final pct = (bytes * 100 / total).round();
  return l.audioDownloadingTotal(mb, (total / 1e6).toStringAsFixed(1), pct < 0 ? 0 : pct > 100 ? 100 : pct);
}
