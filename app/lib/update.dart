// The Android app's own updates: the server's /app.apk (server/apk.py reads its version) offered at the top of the home
// page when its build number is higher than this build's, downloaded by the system's DownloadManager (MainActivity
// "download": it carries on with the app closed and resumes after a drop) and handed to the system installer. Checked at
// start and, back in front, once a day, and at once from 设置 › 检查更新; iPhone builds come through the App Store (TestFlight
// builds too: the TestFlight app tells its testers itself, and an App Store build may not name it, guideline 2.2), and
// so do an Android app-store build and an F-Droid one (settings.dart selfUpdate): stores allow no other updates.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'l10n/app_localizations.dart';
import 'recorder.dart';
import 'settings.dart';

const _ch = MethodChannel('live_record/recorder');

/// The server's APK (/api/app/latest) when its versionCode is above this build's and above the one whose offer was
/// closed; null otherwise, also for anything that is not such an answer.
Map? apkOffer(Object? latest, int mine, int dismissed) {
  if (latest is! Map || latest['package'] != applicationId) return null;
  final code = latest['versionCode'];
  return code is int && code > mine && code > dismissed ? latest : null;
}

/// The build whose offer was closed [on] (a yyyy-mm-dd day), kept only that day: the next day it is offered again.
int dismissedToday(int code, String? on, DateTime now) => on == day(now) ? code : 0;

String day(DateTime t) => t.toIso8601String().substring(0, 10);

enum UpdateCheck { newer, latest, signedOut, offline, unauthorized, noApk, failed }

/// What 设置 › 检查更新 tells from /api/app/latest's status and (decoded) body.
UpdateCheck checkResult(int status, Object? latest, int mine) => switch (status) {
      200 when apkOffer(latest, mine, 0) != null => UpdateCheck.newer,
      200 when latest is Map && latest['package'] == applicationId && latest['versionCode'] is int => UpdateCheck.latest,
      401 => UpdateCheck.unauthorized,
      404 => UpdateCheck.noApk,  // also a server without the route
      _ => UpdateCheck.failed,
    };

/// [raw] when it is a page of the App Store, else null: no button rather than a dead link.
String? appStoreUrl(String raw) {
  final u = Uri.tryParse(raw.trim());
  return u != null && u.scheme == 'https' && u.host == 'apps.apple.com' && u.path.length > 1 ? u.toString() : null;
}

/// This app's page in its store. Android: the store app (Google Play, or F-Droid for [viaFdroid]) by the running
/// package's name, else that store's page in the browser.
Future<bool> openStorePage(String? iosUrl, {bool viaFdroid = fdroid}) async {
  if (iosUrl != null) return Recorder.open(iosUrl);
  final id = await Recorder.packageName();
  final (app, page) = viaFdroid
      ? ('org.fdroid.fdroid', 'https://f-droid.org/packages/$id/')
      : ('com.android.vending', 'https://play.google.com/store/apps/details?id=$id');
  return await Recorder.open('market://details?id=$id', androidPackage: app) || await Recorder.open(page);
}

/// 检查更新 in a build that its app store updates: the version, and a button to the app's page there.
Future<void> showStoreUpdate(BuildContext context, String version, {String iosUrl = iosStoreUrl, bool viaFdroid = fdroid}) {
  final l = AppLocalizations.of(context), messenger = ScaffoldMessenger.of(context);
  final ios = defaultTargetPlatform == TargetPlatform.iOS, url = ios ? appStoreUrl(iosUrl) : null;
  Future<void> open(BuildContext c) async {
    Navigator.pop(c);
    final opened = await openStorePage(url, viaFdroid: viaFdroid).catchError((Object _) => false);
    if (!opened) messenger.showSnackBar(SnackBar(content: Text(l.storeOpenFailed), behavior: SnackBarBehavior.floating));
  }

  return showDialog(context: context, builder: (c) => AlertDialog(
        title: Text(l.checkUpdate),
        content: Text(ios ? l.iosUpdateHow(version) : viaFdroid ? l.fdroidUpdateHow(version) : l.storeUpdateHow(version)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(l.close)),
          if (!ios || url != null)
            FilledButton(key: const Key('open_store_button'), onPressed: () => open(c), child: Text(ios ? l.openAppStore : viaFdroid ? l.openFdroid : l.openPlayStore)),
        ],
      ));
}

class UpdateBanner extends StatefulWidget {
  const UpdateBanner({super.key});
  @override
  State<UpdateBanner> createState() => UpdateBannerState();
}

class UpdateBannerState extends State<UpdateBanner> with WidgetsBindingObserver {
  Map? offer;
  double? progress;  // downloading: the share so far
  bool waiting = false;  // the download not going: no network yet, or a retry
  String? error;  // the last download's failure
  DateTime checked = DateTime(2000);  // the server's last answer
  Timer? watch;  // in front with the offer's download going: its progress, and the installer once it is done

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (defaultTargetPlatform == TargetPlatform.android && selfUpdate) _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    watch?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return watch?.cancel();
    if (offer != null) _watch();
    if (defaultTargetPlatform == TargetPlatform.android && selfUpdate && DateTime.now().difference(checked).inHours >= 24) _check();
  }

  /// The offer from the server's answer, its closing ignored when asked for [now]. What it found is for 设置 › 检查更新
  /// only (with the error, when there was one): at start and back in front no token, offline, a 401 or a server
  /// without the route only mean no offer (and another try next time in front).
  Future<(UpdateCheck, Object?)> _check({bool now = false}) async {
    if (progress != null) return (UpdateCheck.newer, null);  // its download going
    try {
      final s = await Settings.load();
      if (s.token.isEmpty) return (UpdateCheck.signedOut, null);
      final http.Response res;
      try {
        res = await http.get(Uri.parse('${s.server}/api/app/latest').replace(queryParameters: {'package': applicationId}), headers: {'Authorization': 'Bearer ${s.token}'})
            .timeout(const Duration(seconds: 30));
      } catch (e) {
        return (UpdateCheck.offline, e);
      }
      final mine = await _ch.invokeMethod('app') as int;
      final latest = res.statusCode == 200 ? jsonDecode(res.body) : null;
      final r = checkResult(res.statusCode, latest, mine);
      if (r == UpdateCheck.unauthorized || r == UpdateCheck.failed) return (r, 'HTTP ${res.statusCode}');
      checked = DateTime.now();
      final p = await SharedPreferences.getInstance();
      final o = apkOffer(latest, mine, now ? 0 : dismissedToday(p.getInt('apkDismissed') ?? 0, p.getString('apkDismissedOn'), checked));
      if (o == null) _ch.invokeMethod('dropDownload').ignore();  // the download this build was installed from
      if (mounted) setState(() => offer = o);
      if (o != null) _watch();  // one left going when the app was closed
      return (r, null);
    } catch (e) {
      return (UpdateCheck.failed, e);
    }
  }

  /// 设置 › 检查更新: this build's [version] and, on Android, the server's answer now; a newer one is offered in the
  /// banner too and downloads from here as from there.
  Future<void> checkNow(String version) async {
    final l = AppLocalizations.of(context);
    if (defaultTargetPlatform != TargetPlatform.android || !selfUpdate) return showStoreUpdate(context, version);
    final found = _check(now: true);
    return showDialog(context: context, builder: (c) => FutureBuilder(future: found, builder: (c, snap) {
          final (r, e) = snap.data ?? (null, null);
          final o = offer;
          final size = o?['size'] as num? ?? 0;
          return AlertDialog(
            title: Text(l.checkUpdate),
            content: Text(switch (r) {
              null => l.askingServer,
              UpdateCheck.newer => l.updateNewer('${o?['versionName']}', size > 0 ? l.appUpdateSize(_mb(size)) : '', version),
              UpdateCheck.latest => l.appUpToDate(version),
              UpdateCheck.signedOut => l.notSignedIn,
              UpdateCheck.offline => l.updateOffline('$e'),
              UpdateCheck.unauthorized => l.updateUnauthorized,
              UpdateCheck.noApk => l.updateNoApk,
              UpdateCheck.failed => l.updateCheckFailed('$e'),
            }),
            actions: [
              if (r == UpdateCheck.newer && o != null && progress == null)
                TextButton(onPressed: () {
                  Navigator.popUntil(c, (r) => r.isFirst);  // to the banner, which shows the download
                  _download();
                }, child: Text(l.update)),
              TextButton(onPressed: () => Navigator.pop(c), child: Text(l.ok)),
            ],
          );
        }));
  }

  Future<void> _dismiss() async {
    final p = await SharedPreferences.getInstance();
    p.setString('apkDismissedOn', day(DateTime.now()));
    p.setInt('apkDismissed', offer!['versionCode'] as int);
    _ch.invokeMethod('dropDownload').ignore();
    watch?.cancel();
    setState(() { offer = null; progress = null; });
  }

  /// /app.apk by the system's DownloadManager, the one already going or done when there is one.
  Future<void> _download() async {
    final o = offer!, l = AppLocalizations.of(context);
    setState(() { progress = 0; waiting = false; error = null; });
    try {
      if (await _ch.invokeMethod('allowInstalls') != true) return setState(() { progress = null; error = l.allowInstalls; });
      final s = await Settings.load();
      await _ch.invokeMethod('download', {'code': o['versionCode'], 'version': '${o['versionName']}', 'url': '${s.server}/app.apk', 'token': s.token});
      _watch();
    } catch (e) {
      if (mounted) setState(() { progress = null; error = l.downloadFailedRetry('$e'); });
    }
  }

  void _watch() {
    watch?.cancel();
    watch = Timer.periodic(const Duration(seconds: 1), (_) => _poll());
    _poll();
  }

  /// The installer when a download this banner showed going is done; one found done (its installer closed, or done
  /// with the app closed) waits for a tap, which finds it done at once.
  Future<void> _poll() async {
    final o = offer, l = AppLocalizations.of(context);
    if (o == null) return watch?.cancel();
    Map? d;
    try {
      d = await _ch.invokeMethod('downloaded', {'code': o['versionCode']}) as Map?;
    } on PlatformException catch (e) {
      d = {'status': 'failed', 'reason': e.message};
    }
    if (!mounted) return;
    final st = d?['status'];
    if (st == 'running' || st == 'waiting') {
      final t = d!['total'] as int, total = t > 0 ? t : o['size'] as num? ?? 0;  // -1 until the server answers
      return setState(() { progress = total > 0 ? d!['done'] / total : 0; waiting = st == 'waiting'; });
    }
    watch?.cancel();  // done, failed or gone (null): the banner can be tapped again and shows the error
    final shown = progress != null;
    setState(() {
      progress = null;
      if (st == 'failed') error = l.downloadFailedRetry('${d!['reason']}');
    });
    if (!shown || st != 'done') return;
    try {
      await _ch.invokeMethod('install');
    } on PlatformException catch (e) {
      if (mounted) setState(() => error = l.cannotOpenInstaller('${e.message}'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final o = offer, p = progress;
    if (o == null) return const SizedBox.shrink();
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final size = o['size'] as num? ?? 0;
    return Material(
      color: cs.secondaryContainer,
      child: InkWell(
        onTap: p == null ? _download : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 4, 4),
          child: Row(children: [
            Icon(Icons.system_update_rounded, color: cs.onSecondaryContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  Text(p != null ? l.downloadingApp('${o['versionName']}', _mb(p * size), _mb(size))
                      : l.appUpdate('${o['versionName']}', size > 0 ? l.appUpdateSize(_mb(size)) : ''),
                      style: TextStyle(color: cs.onSecondaryContainer, fontWeight: FontWeight.w500)),
                  if (p != null) ...[
                    const SizedBox(height: 6),
                    LinearProgressIndicator(value: p, borderRadius: BorderRadius.circular(2)),
                    if (waiting) Text(l.waitingForNetwork, style: t.textTheme.bodySmall?.copyWith(color: cs.onSecondaryContainer)),
                  ],
                  if (error != null && p == null) Text(error!, style: t.textTheme.bodySmall?.copyWith(color: cs.error)),
                ]),
              ),
            ),
            IconButton(icon: const Icon(Icons.close_rounded), tooltip: l.notToday, color: cs.onSecondaryContainer, onPressed: _dismiss),
          ]),
        ),
      ),
    );
  }
}

String _mb(num b) => (b / 1048576).toStringAsFixed(b < 10485760 ? 1 : 0);
