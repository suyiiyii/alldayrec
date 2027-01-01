// The BLE recorder's firmware from the server (server/firmware.py): every version of the recorder's model with its
// notes, the newest sent over Bluetooth (Dfu.kt on Android, DfuRun.swift on iOS) only when the person asks, and the
// recorder's last updates (/api/upgrades).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'l10n/app_localizations.dart';
import 'page_widgets.dart';
import 'recorder.dart';
import 'recorder_status.dart';
import 'settings.dart';

const _ch = MethodChannel('live_record/recorder');

/// App-side default on-battery thresholds before starting BLE OTA (matches native Dfu; can be explicitly overridden).
const dfuMinBatteryPct = 20;
const dfuMinBatteryMv = 3650;

const otaTransportLegacy = 'legacy_dfu';
const otaTransportMcumgr = 'mcumgr_smp';

/// Normalizes native `recorder['otaTransport']` (defaults to legacy DFU when absent/unrecognized).
String deviceOtaTransport(Map? recorder) =>
    recorder?['otaTransport'] == otaTransportMcumgr ? otaTransportMcumgr : otaTransportLegacy;

/// Client-side transport filter for older servers that ignore the `transport` query parameter.
List<Map> filterFirmwareForTransport(Iterable<Map> items, String otaTransport) =>
    items.where((v) => (v['transport'] ?? otaTransportLegacy) == otaTransport).toList();

/// Validates a server-provided relative `download_path` (must start with `/api/firmware/` and contain no traversal).
bool isValidFirmwareDownloadPath(String path) {
  if (!path.startsWith('/api/firmware/') || path.length <= '/api/firmware/'.length) return false;
  if (path.contains('..') || path.contains('\\') || path.contains('//') || path.contains('?') || path.contains('#')) {
    return false;
  }
  final uri = Uri.tryParse(path);
  if (uri == null || uri.hasScheme || uri.hasAuthority || uri.hasQuery || uri.hasFragment) return false;
  final rawSegments = path.split('/').skip(1);
  for (final raw in rawSegments) {
    if (raw.isEmpty || raw == '.' || raw == '..') return false;
    final String decoded;
    try {
      decoded = Uri.decodeComponent(raw);
    } catch (_) {
      return false;
    }
    if (decoded.isEmpty || decoded == '.' || decoded == '..' || decoded.contains('/') || decoded.contains('\\') || decoded.contains('..')) {
      return false;
    }
  }
  return true;
}

/// Resolves the relative server download path for firmware metadata [m].
/// Uses a validated `download_path` when present; when absent, falls back to `/api/firmware/$model/$version.zip`
/// only for legacy DFU packages.
String? resolveFirmwareDownloadPath(Map m) {
  final rawPath = m['download_path'];
  if (rawPath != null) {
    return rawPath is String && isValidFirmwareDownloadPath(rawPath) ? rawPath : null;
  }
  final transport = (m['transport'] as String?) ?? otaTransportLegacy;
  if (transport != otaTransportLegacy) return null;
  final model = m['model'], version = m['version'];
  if (model is! String || model.isEmpty || version is! String || version.isEmpty) return null;
  return '/api/firmware/${Uri.encodeComponent(model)}/${Uri.encodeComponent(version)}.zip';
}

/// User choice from the pre-OTA confirmation dialog.
enum DfuConfirmAction { cancel, start, forceLowBattery }

/// Shows the pre-OTA confirmation dialog. Low battery blocks [DfuConfirmAction.start] by default, while allowing
/// an explicit second confirmation ([DfuConfirmAction.forceLowBattery]) when the firmware model matches.
Future<DfuConfirmAction> showDfuConfirmDialog(
  BuildContext context, {
  bool unknownBoot = false,
  required String model,
  required String? currentFw,
  required Map firmware,
  required int? battery,
  int? mv,
  String? charge,
}) async {
  final cs = Theme.of(context).colorScheme, l = AppLocalizations.of(context);
  final same = firmware['model'] == model;
  final effCharge = effectiveCharge(charge, battery: battery, mv: mv);
  final chargeAnomaly = effCharge == 'usb_idle';
  final charging = effCharge == 'charging' || effCharge == 'full' || chargeAnomaly;
  final tooLow = isDfuBatteryTooLow(battery: battery, mv: mv, charge: charge);
  final lowWarn = !charging && battery != null && battery < 30;
  final reading = [if (battery != null) '$battery%', ?voltageText(mv)].join(' · ');
  final String batteryLine = tooLow
      ? lowBatteryDfuText(l, battery: battery, mv: mv, min: dfuMinBatteryPct, minMv: dfuMinBatteryMv)
      : chargeAnomaly
          ? (reading.isEmpty ? l.dfuUsbIdleWarn : l.dfuUsbIdleWarnNow(reading))
          : (battery == null ? l.keepBattery : l.keepBatteryNow(battery));
  Widget line(IconData icon, String text, [Color? color]) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 18, color: color ?? cs.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(color: color))),
        ]),
      );
  final result = await showDialog<DfuConfirmAction>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(l.updateFirmware),
      content: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text('${currentFw ?? l.unknown} → ${firmware['version']}'),
          line(same ? Icons.check_circle_rounded : Icons.block_rounded,
              same ? l.modelMatches(model) : l.modelMismatch(model, '${firmware['model']}'),
              same ? Colors.green.shade600 : cs.error),
          if (unknownBoot) line(Icons.warning_amber_rounded, l.dfuBootUnknown, cs.error),
          if (!chargeAnomaly) line(Icons.usb_off_rounded, l.unplugUsbFirst),
          line(tooLow || chargeAnomaly ? Icons.battery_alert_rounded : Icons.battery_charging_full_rounded, batteryLine,
              tooLow || chargeAnomaly || lowWarn ? cs.error : null),
          line(Icons.phonelink_ring_rounded, l.updateTakesMinutes),
          line(Icons.info_outline_rounded, l.updateFailedHelp),
        ]),
      ),
      actions: [
        if (same && tooLow)
          TextButton(
            style: TextButton.styleFrom(foregroundColor: cs.error),
            onPressed: () async {
              final confirmed = await showDialog<bool>(
                context: c,
                builder: (c2) => AlertDialog(
                  title: Text(l.forceLowBatteryTitle),
                  content: Text(l.forceLowBatteryBody(dfuMinBatteryPct, (dfuMinBatteryMv / 1000).toStringAsFixed(2))),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(c2, false), child: Text(l.cancel)),
                    FilledButton(
                      style: FilledButton.styleFrom(backgroundColor: cs.error, foregroundColor: cs.onError),
                      onPressed: () => Navigator.pop(c2, true),
                      child: Text(l.forceLowBatteryConfirm),
                    ),
                  ],
                ),
              );
              if (confirmed == true && c.mounted) {
                Navigator.pop(c, DfuConfirmAction.forceLowBattery);
              }
            },
            child: Text(l.forceLowBatteryAction),
          ),
        TextButton(onPressed: () => Navigator.pop(c, DfuConfirmAction.cancel), child: Text(l.cancel)),
        FilledButton(
          onPressed: same && !tooLow ? () => Navigator.pop(c, DfuConfirmAction.start) : null,
          child: Text(l.startUpdate),
        ),
      ],
    ),
  );
  return result ?? DfuConfirmAction.cancel;
}

/// Whether a recorder's battery is below the safe OTA floor (<20% or <3.65 V) while not on external power.
bool isDfuBatteryTooLow({int? battery, int? mv, String? charge}) {
  if (charge == 'charging' || charge == 'full' || charge == 'usb_idle') return false;
  if (battery != null && battery < dfuMinBatteryPct) return true;
  if (mv != null && mv > 0 && mv < dfuMinBatteryMv) return true;
  return false;
}

// Web requests cannot opt into a low-battery override or use a USB-only model.
void checkBridgeDfu(Map? hw, {Object? expectedModel}) {
  final model = hw?['model'];
  if (model is! String || model.isEmpty || model == 'LR-P1') {
    throw PlatformException(code: 'device_not_supported');
  }
  if (expectedModel != null && model != expectedModel) throw PlatformException(code: 'cancelled');
  if (isDfuBatteryTooLow(battery: hw!['battery'], mv: hw['mv'], charge: hw['charge'])) {
    throw PlatformException(code: 'busy');
  }
}

Future<http.Response> _get(String path, [Settings? account]) async {
  final s = account ?? await Settings.load();
  return http.get(Uri.parse('${s.server}$path'), headers: {'Authorization': 'Bearer ${s.token}'}).timeout(const Duration(seconds: 60));
}

/// The recorder page's way in: the revision the recorder runs and how an update goes.
class FirmwareTile extends StatelessWidget {
  final String name;
  final String? model, fw, dfu;  // the bound recorder's model and revision as last read; the update's progress
  final bool dfuBusy;
  const FirmwareTile({super.key, required this.name, required this.model, required this.fw, required this.dfu, required this.dfuBusy});

  @override
  Widget build(BuildContext context) {
    final model = this.model;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(Icons.system_update_rounded, color: Theme.of(context).colorScheme.onSurfaceVariant),
      title: Text(AppLocalizations.of(context).firmwareUpdate),
      subtitle: Text([fw ?? '—', ?dfu].join('\n')),
      trailing: dfuBusy
          ? const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
          : const Icon(Icons.chevron_right_rounded),
      onTap: model == null
          ? null
          : () => Navigator.push(context, MaterialPageRoute(builder: (_) => FirmwarePage(name: name, model: model))),
    );
  }
}

/// One recorder's firmware: the revision it runs, the newest of its model and the update to it, every version of the
/// model newest first with its notes (the ones it would get open), and its last updates.
class FirmwarePage extends StatefulWidget {
  final String name, model;
  const FirmwarePage({super.key, required this.name, required this.model});
  @override
  State<FirmwarePage> createState() => _FirmwarePageState();
}

class _FirmwarePageState extends State<FirmwarePage> {
  Map r = {}, st = {};  // the link, read as the recorder page does
  List<Map>? versions, upgrades;  // the server's, newest first
  String? versionsError, upgradesError, note;  // note: what the last download said
  bool busy = false;
  String? _fetchedTransport;
  Timer? timer;

  Map get hw => (st['hw'] as Map?) ?? {};
  String? get fw => (hw['fw'] ?? r['fw']) as String?;
  String get otaTransport => deviceOtaTransport(r);
  bool get isMcumgr => otaTransport == otaTransportMcumgr;
  bool get linked => st['running'] == true && hw.isNotEmpty;
  bool get dfuBusy => st['dfuBusy'] == true;
  Map? get latest => versions?.firstOrNull;
  // revisions are YYYYMMDD.HHMMSS-<commit> (lr.sh): a later one sorts later as text
  bool newer(Map v) => fw == null || (v['version'] as String).compareTo(fw!) > 0;

  @override
  void initState() {
    super.initState();
    _init();
    timer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  Future<void> _init() async {
    await _poll();
    if (!mounted) return;
    await _fetch();
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _poll() async {
    final a = await Recorder.recorder(device: widget.name), b = await Recorder.status(), was = dfuBusy;
    if (!mounted) return;
    final dev = boundDeviceList(b, a).where((d) => d['name'] == widget.name).firstOrNull;
    final mergedStatus = dev != null ? {...b, ...dev} : b;
    final prevTransport = _fetchedTransport;
    final nextTransport = deviceOtaTransport(a);
    setState(() { r = a; st = mergedStatus; });
    if (was && !dfuBusy || (prevTransport != null && prevTransport != nextTransport)) {
      _fetch();  // an update ended or the recorder's OTA transport changed
    }
  }

  Future<void> _fetch() async {
    Future<(List<Map>?, String?)> list(String path) async {
      try {
        final res = await _get(path);
        if (res.statusCode != 200) return (null, 'HTTP ${res.statusCode}');
        return ((jsonDecode(utf8.decode(res.bodyBytes)) as List).cast<Map>(), null);
      } catch (e) {
        return (null, '$e');
      }
    }
    final transport = otaTransport;
    _fetchedTransport = transport;
    final since = DateTime.now().subtract(const Duration(days: 90)).toIso8601String().substring(0, 10);
    final (v, u) = await (
      list('/api/firmware?model=${Uri.encodeQueryComponent(widget.model)}&transport=${Uri.encodeQueryComponent(transport)}'),
      list('/api/upgrades?device=${Uri.encodeQueryComponent(widget.name)}&since=$since'),
    ).wait;
    if (!mounted) return;
    setState(() {
      versions = v.$1 == null ? null : filterFirmwareForTransport(v.$1!, transport);
      versionsError = v.$2;
      upgrades = u.$1?.reversed.toList();
      upgradesError = u.$2;
    });
  }

  Future<void> _update() async {
    final m = latest!;
    final battery = linked ? (hw['battery'] as num?)?.toInt() : null;  // as the page showed it: no battery once the link is down
    final mv = linked ? (hw['mv'] as num?)?.toInt() : null;
    final charge = linked ? hw['charge'] as String? : null;
    final l = AppLocalizations.of(context);
    final unknownBoot = Platform.isAndroid && !isMcumgr && r['bootloader'] == null;
    if (Platform.isAndroid && !isMcumgr && r['bootloader'] == '0.6.0') return;
    final action = await showDfuConfirmDialog(context, model: widget.model, currentFw: fw,
        firmware: m, battery: battery, mv: mv, charge: charge, unknownBoot: unknownBoot);
    if (action == DfuConfirmAction.cancel) return;
    final allowLowBattery = action == DfuConfirmAction.forceLowBattery;
    setState(() { busy = true; note = l.downloadingFirmware; });
    try {
      await installFirmware(m, battery, mv, charge,
          device: widget.name, allowLowBattery: allowLowBattery, unknownBoot: unknownBoot, deviceTransport: otaTransport);
      note = null;
    } on PlatformException catch (e) {
      if (mounted) note = platformText(context, e);
    } catch (e) {
      note = l.downloadFailed('$e');
    }
    if (mounted) setState(() => busy = false);
  }

  static String _when(String? iso) => iso == null ? '—' : iso.replaceFirst('T', ' ').padRight(16).substring(0, 16).trim();

  static String _took(AppLocalizations l, num ms) {
    final s = (ms / 1000).round();
    return s < 60 ? l.seconds(s) : l.minutesSeconds(s ~/ 60, s % 60);
  }

  Widget _tag(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(4)),
        child: Text(text, style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w600)),
      );

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final small = t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final m = latest, fw = this.fw, wait = busy || dfuBusy, dfuState = st['dfu'] ?? r['dfu'];
    final dfu = dfuState == null ? null : nativeText(context, dfuState);
    final canUpdate = m != null && newer(m);
    // LR-P1's bootloader (nice!nano 0.6.0) erases the firmware when the transfer starts, and a reset midway leaves it
    // in USB-only update mode: a failed Bluetooth update always ends on USB (10-05), so it is updated over USB only
    // (LR-P2, the same board kept for tests with bootloader 0.10.0, keeps the button: its updates are the test)
    final blockedBoot = Platform.isAndroid && !isMcumgr && r['bootloader'] == '0.6.0';
    final usbOnly = blockedBoot || widget.model == 'LR-P1';
    final (String chip, Color chipColor, IconData chipIcon) = versions == null && versionsError == null
        ? (l.checking, cs.outline, Icons.hourglass_empty_rounded)
        : canUpdate
            ? (l.updateAvailable, cs.tertiary, Icons.new_releases_rounded)
            : m != null
                ? (l.upToDate, Colors.green.shade600, Icons.check_circle_rounded)
                : (l.noFirmware, cs.outline, Icons.cloud_off_rounded);

    return Scaffold(
      appBar: AppBar(title: Text(l.firmwareUpdate)),
      body: RefreshIndicator(
        onRefresh: () => Future.wait([_poll(), _fetch()]),
        child: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
          heroCard(context, icon: Icons.memory_rounded, title: widget.name, chips: [
            stateChip(chip, chipColor, chipIcon),
            Chip(label: Text(widget.model), visualDensity: VisualDensity.compact),
          ]),
          sectionCard(context, l.version, Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              leading: const Icon(Icons.memory_rounded),
              title: Text(l.currentVersion),
              subtitle: Text(fw ?? l.versionNotKnownYet),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              leading: const Icon(Icons.cloud_download_rounded),
              title: Text(l.latestVersion),
              subtitle: Text(m != null
                  ? '${m['version']}\n${l.releasedAt(_when(m['uploaded'] as String?))}'
                  : versionsError != null
                      ? l.lookupFailed(versionsError!)
                      : versions == null
                          ? l.askingServer
                          : l.noFirmwareFor(widget.model)),
            ),
            if (wait) ...[
              const SizedBox(height: 4),
              const LinearProgressIndicator(minHeight: 6),
            ],
            for (final s in [?note, ?dfu]) Padding(padding: const EdgeInsets.only(top: 8), child: Text(s)),
            const SizedBox(height: 8),
            if (usbOnly)
              Text(blockedBoot ? l.dfuUsbRequired : l.lrP1UsbOnly, style: small)
            else if (canUpdate)
              FilledButton.icon(
                onPressed: wait ? null : _update,
                icon: const Icon(Icons.system_update_alt_rounded),
                label: Text(l.updateToLatest),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              )
            else if (m != null && fw != null)
              Text(l.alreadyLatest, style: small),
          ])),
          sectionCard(context, l.changelog, versions == null || versions!.isEmpty
              ? Text(versionsError != null ? l.lookupFailed(versionsError!) : versions == null ? l.askingServer : l.noReleases, style: small)
              : Column(children: [
                  for (final v in versions!)
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      shape: const Border(),
                      collapsedShape: const Border(),
                      expandedCrossAxisAlignment: CrossAxisAlignment.start,
                      childrenPadding: const EdgeInsets.only(bottom: 12),
                      // the ones an update would bring, else the one it runs
                      initiallyExpanded: canUpdate ? newer(v) : v['version'] == fw,
                      title: Wrap(spacing: 6, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                        Text('${v['version']}', style: t.textTheme.bodyLarge),
                        if (identical(v, m)) _tag(l.tagLatest, cs.primary),
                        if (v['version'] == fw) _tag(l.tagCurrent, Colors.green.shade700),
                      ]),
                      subtitle: Text(l.releasedAt(_when(v['uploaded'] as String?)), style: small),
                      children: [
                        if ('${v['notes'] ?? ''}'.trim().isEmpty) Text(l.noNotes, style: small),
                        for (final l in '${v['notes'] ?? ''}'.split('\n').where((l) => l.trim().isNotEmpty))  // a change a line (lr_release.py)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              const Text('•  '),
                              Expanded(child: Text(l.trim())),
                            ]),
                          ),
                      ],
                    ),
                ])),
          sectionCard(context, l.recentUpdates, upgrades == null || upgrades!.isEmpty
              ? Text(upgradesError != null ? l.lookupFailed(upgradesError!) : upgrades == null ? l.askingServer : l.noUpdates90Days, style: small)
              : Column(children: [
                  for (final u in upgrades!.take(5))
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: u['ok'] == true
                          ? Icon(Icons.check_circle_rounded, color: Colors.green.shade600)
                          : u['ok'] == false
                              ? Icon(Icons.error_rounded, color: cs.error)
                              : Icon(Icons.help_rounded, color: cs.outline),
                      title: Text('${u['from'] ?? '?'} → ${u['to'] ?? '?'}'),
                      subtitle: Text([
                        _when(u['at'] as String?),
                        u['ok'] == true ? l.succeeded : u['ok'] == false ? l.failed : l.noResult,
                        if (u['ms'] != null) l.took(_took(l, u['ms'] as num)),
                        if (u['why'] != null) '${u['why']}',
                      ].join(' · ')),
                    ),
                ])),
        ]),
      ),
    );
  }
}

Future<Map> boardFirmware(String model, String version, Settings account, {String? transport}) async {
  final t = transport == null ? null : (transport == otaTransportMcumgr ? otaTransportMcumgr : otaTransportLegacy);
  final query = '/api/firmware?model=${Uri.encodeQueryComponent(model)}'
      '${t == null ? '' : '&transport=${Uri.encodeQueryComponent(t)}'}';
  final res = await _get(query, account);
  if (res.statusCode != 200) throw PlatformException(code: 'io_error');
  final rawFiles = (jsonDecode(utf8.decode(res.bodyBytes)) as List).whereType<Map>();
  final files = t == null ? rawFiles : filterFirmwareForTransport(rawFiles, t);
  final match = files.where((v) => v['model'] == model && v['version'] == version).firstOrNull;
  if (match == null || match['sha256'] is! String || !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(match['sha256'])) {
    throw PlatformException(code: 'invalid_params');
  }
  return match;
}

Future<void> installFirmware(Map m, int? battery, int? mv, String? charge,
    {String? device, bool allowLowBattery = false, bool unknownBoot = false, String? deviceTransport,
    Settings? account, Future<bool> Function()? current}) async {
  final pkgTransport = (m['transport'] as String?) ?? otaTransportLegacy;
  if (deviceTransport != null && pkgTransport != deviceTransport) {
    throw PlatformException(
      code: 'transportMismatch',
      details: {'code': 'transportMismatch', 'want': pkgTransport, 'device': deviceTransport},
    );
  }
  final downloadPath = resolveFirmwareDownloadPath(m);
  if (downloadPath == null) throw PlatformException(code: 'invalid_params');
  final res = await _get(downloadPath, account);
  if (res.statusCode != 200) throw PlatformException(code: 'io_error');
  if (current != null) {
    final status = await Recorder.status();
    final devEntry = device != null ? boundDeviceList(status).where((d) => d['name'] == device).firstOrNull : null;
    final hw = (devEntry?['hw'] ?? status['hw']) as Map?;
    if (hw?['model'] != m['model'] || !await current()) throw PlatformException(code: 'cancelled');
    checkBridgeDfu(hw, expectedModel: m['model']);
    battery = hw?['battery']; mv = hw?['mv']; charge = hw?['charge'];
  }
  // Both platform implementations independently check SHA-256, model, transport and battery.
  await _ch.invokeMethod('prepareDfu', device == null ? null : {'device': device});
  await Recorder.withoutDeviceLink(device, () async {
    if (current != null && !await current()) throw PlatformException(code: 'cancelled');
    await _ch.invokeMethod('dfu', {
      'device': ?device,
      'model': m['model'], 'zip': res.bodyBytes, 'sha256': m['sha256'], 'version': m['version'],
      'battery': battery, 'mv': mv, 'charge': charge, 'allowLowBattery': allowLowBattery,
      'unknownBootConfirmed': unknownBoot,
      'transport': pkgTransport,
      'format': m['format'],
      'mcubootHash': m['mcuboot_hash'],
    });
  });
}
