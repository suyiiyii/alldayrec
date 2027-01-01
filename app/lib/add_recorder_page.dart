import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/app_localizations.dart';
import 'page_widgets.dart';
import 'recorder.dart';
import 'recorder_status.dart';
import 'settings.dart';

/// True for our own LR-* hardware recorders (excludes third-party D3200-* beans and arbitrary BLE names).
bool isOwnRecorderName(String? name) =>
    name != null && RegExp(r'^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*$').hasMatch(name);

bool canBindNearby(Map device) => device['ambiguous'] != true && device['fullNameConfirmed'] == true &&
    RegExp(r'^(LR-[A-Z0-9]+(?:-[A-Z0-9]+)*|D3200)-[0-9A-F]{4}$').hasMatch(device['name']);

/// Whether a nearby scan row can be rung without pairing from the add-recorder page:
/// only our own LR-* recorders that are reachable, idle, and neither BOUND (0x01) nor CLAIMED (0x40).
bool canRingNearbyUnbound(Map d) {
  final name = d['name'] as String? ?? '';
  final address = d['address'] as String? ?? '';
  if (!isOwnRecorderName(name) || address.isEmpty) return false;
  final state = (d['state'] as int?) ?? -1;
  final gone = d['gone'] == true;
  final busy = d['busy'] == true || (state >= 0 && (state & 2) != 0);
  return !gone && !busy && d['ambiguous'] != true && state >= 0 && (state & 0x41) == 0;
}

/// Device category that determines the plain-language confirmation copy shown before binding.
enum BindConfirmKind { v2Recorder, legacyRecorder, bean }

BindConfirmKind bindConfirmKind(Map d) {
  final name = d['name'] as String? ?? '';
  if (name.startsWith('D3200-')) return BindConfirmKind.bean;
  final state = (d['state'] as int?) ?? -1;
  if (state >= 0 && (state & 0x20) != 0) return BindConfirmKind.v2Recorder;
  return BindConfirmKind.legacyRecorder;
}

/// The add-recorder page's rows after a scan (Recorder.nearby: the ones seen in the last 5 s, strongest first). A row
/// keeps its place while the page is open, so the one under a finger is the one it pressed: one already listed is
/// updated where it is (found by address, keeping distinct radios separate), a new one goes to the end (the first
/// scan's come strongest first) and one missing from 3 scans in a row stays where it was, 'gone' (Android restarts its
/// scan every 30 s, which empties one). 'nearest' marks the strongest of several not gone, and moves to another only
/// 6 dB stronger: RSSI swings a few dB from scan to scan.
List<Map> mergeNearby(List<Map> rows, List scan) {
  final out = [for (final r in rows) {...r, 'missed': (r['missed'] as int) + 1}];
  for (final Map d in scan) {
    var i = out.indexWhere((r) => r['address'] == d['address']);
    if (i < 0 && canBindNearby(d) && scan.where((x) => x['name'] == d['name']).length == 1) {
      final same = out.where((r) => r['name'] == d['name']);
      if (same.length == 1) i = out.indexOf(same.single);
    }
    if (i < 0) {
      out.add({...d, 'missed': 0});
    } else if (canBindNearby(out[i]) && !canBindNearby(d)) {
      out[i] = {...d, 'name': out[i]['name'], 'fullNameConfirmed': true, 'missed': 0, 'nearest': out[i]['nearest']};
    } else if (out[i]['missed'] != 0 || !canBindNearby(out[i]) && canBindNearby(d)) {  // else this scan has it twice (one name, two addresses): the first, stronger, stays
      out[i] = {...d, 'missed': 0, 'nearest': out[i]['nearest']};
    }
  }
  for (final r in out) {
    r['ambiguous'] = scan.where((x) => x['name'] == r['name']).map((x) => x['address']).toSet().length > 1;
    r['gone'] = r['missed'] >= 3;
  }
  final live = out.where((r) => !r['gone']).toList();
  Map? best;
  for (final r in live) {
    if (best == null || r['rssi'] > best['rssi']) best = r;
  }
  final held = live.where((r) => r['nearest'] == true).firstOrNull;
  final nearest = held != null && best!['rssi'] - held['rssi'] < 6 ? held : best;
  for (final r in out) {
    r['nearest'] = live.length > 1 && identical(r, nearest);
  }
  return out;
}

/// The current source stays active until native authorization succeeds.
class AddRecorderPage extends StatefulWidget {
  const AddRecorderPage({super.key});
  @override
  State<AddRecorderPage> createState() => _AddRecorderPageState();
}

class _AddRecorderPageState extends State<AddRecorderPage> {
  Map perms = {};
  List<Map> found = [];
  Set<String> boundNames = {};
  Set<String> kickedNames = {};
  Map<String, String> aliases = {};
  final Set<String> ringing = {};
  final Map<String, DateTime> ringingUntil = {};
  Timer? timer;
  bool scanning = false;

  bool get atLimit => boundNames.length >= Recorder.maxBoundDevices;

  @override
  void initState() {
    super.initState();
    RecorderAliases.load().then((a) { if (mounted) setState(() => aliases = a); });
    _tick();
    timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  @override
  void dispose() {
    timer?.cancel();
    Recorder.scan(false);
    super.dispose();
  }

  int ticks = 0;

  Future<void> _tick() async {
    final p = await Recorder.permissions();
    // (re)started once permitted and then every 30 s: a scan started with Bluetooth off finds nothing, and Android
    // allows an app 5 scan starts in 30 s
    if (p['bluetooth'] == true && p['bluetoothOn'] == true && (!scanning || ++ticks % 30 == 0)) {
      scanning = true;
      await Recorder.scan(true);
    }
    final f = await Recorder.nearby();
    final rec = await Recorder.recorder();
    final bound = <String>{};
    final kicked = <String>{};
    for (final d in boundDeviceList(const {}, rec)) {
      final n = d['name'];
      if (n is String && n.isNotEmpty) {
        bound.add(n);
        if (d['kicked'] == true) kicked.add(n);
      }
    }
    final now = DateTime.now();
    ringingUntil.removeWhere((_, until) => !until.isAfter(now));
    if (mounted) setState(() { perms = p; found = mergeNearby(found, f); boundNames = bound; kickedNames = kicked; });
  }

  bool binding = false;

  Future<void> _ring(Map d) async {
    if (!canRingNearbyUnbound(d)) return;
    final name = d['name'] as String;
    final address = d['address'] as String;
    final now = DateTime.now();
    if (ringing.contains(address) || ringingUntil[address]?.isAfter(now) == true) return;
    setState(() => ringing.add(address));
    try {
      await Recorder.find(address: address, name: name, seconds: 5);
      if (!mounted) return;
      setState(() => ringingUntil[address] = DateTime.now().add(const Duration(seconds: 5)));
    } on PlatformException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => ringing.remove(address));
    }
  }

  Future<void> _bind(Map d) async {
    if (binding || !canBindNearby(d)) return;
    final l = AppLocalizations.of(context);
    final name = d['name'] as String;
    if (atLimit && !boundNames.contains(name)) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(l.deviceLimitReached(Recorder.maxBoundDevices)), behavior: SnackBarBehavior.floating));
      return;
    }
    final body = switch (bindConfirmKind(d)) {
      BindConfirmKind.v2Recorder => l.pairConfirmV2,
      BindConfirmKind.legacyRecorder => l.pairConfirm,
      BindConfirmKind.bean => l.beanConfirm,
    };
    final ok = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
      title: Text(l.bindTitle(name)),
      content: Text(body),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(l.cancel)),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(l.bind)),
      ],
    ));
    if (ok != true || !mounted) return;
    setState(() => binding = true);
    try {
      await Recorder.bind(name, d['address']);
      if (mounted) Navigator.pop(context, true);
    } on PlatformException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(platformText(context, e))));
    } finally {
      if (mounted) setState(() => binding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final small = t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    Widget perm(String key, String title, String why) => ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(perms[key] == true ? Icons.check_circle_rounded : Icons.error_outline_rounded,
              color: perms[key] == true ? Colors.green.shade600 : cs.error),
          title: Text(title),
          subtitle: Text(why),
          trailing: perms[key] == true ? null : TextButton(onPressed: () => Recorder.askPermission(key), child: Text(l.allow)),
        );
    return Scaffold(
      appBar: AppBar(title: Text(l.addRecorder)),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
        if (perms['bluetoothOn'] == false)
          Padding(padding: const EdgeInsets.only(top: 12), child: Text(l.bluetoothOff, style: TextStyle(color: cs.error))),
        if (['bluetooth', 'notifications', 'battery'].any((k) => perms.isNotEmpty && perms[k] != true) || perms['xiaomi'] == false)
          sectionCard(context, l.permissions, Column(children: [
            perm('bluetooth', Platform.isIOS ? l.permBluetooth : l.permNearbyDevices, l.permBluetoothWhy),
            perm('notifications', l.permNotifications, l.permNotificationsWhy),
            perm('battery', l.permBackground, l.permBackgroundWhy),
            // a Xiaomi phone's cleanup force-stops the app: nothing tells whether it is locked, the person says so
            if (perms['xiaomi'] == false) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.error_outline_rounded, color: cs.error),
                title: Text(l.permXiaomi),
                subtitle: Text(l.xiaomiLockHow),
              ),
              Align(alignment: AlignmentDirectional.centerEnd, child: Wrap(spacing: 8, children: [
                xiaomiButtons(l),
                TextButton(onPressed: () => Recorder.askPermission('xiaomi').then((_) => _tick()), child: Text(l.xiaomiDone)),
              ])),
            ],
          ])),
        if (atLimit)
          Card.outlined(
            margin: const EdgeInsets.only(top: 12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(children: [
                Icon(Icons.info_outline_rounded, color: cs.primary),
                const SizedBox(width: 10),
                Expanded(child: Text(l.deviceLimitBanner(boundNames.length, Recorder.maxBoundDevices), style: small)),
              ]),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(l.addRecorderHelp, style: small),
        ),
        if (perms['bluetooth'] == true && found.isEmpty)
          Padding(padding: const EdgeInsets.all(24), child: Center(child: Text(l.searchingNearby))),
        for (final d in found) _row(d, cs, l),
      ]),
    );
  }

  Widget _row(Map d, ColorScheme cs, AppLocalizations l) {
    final name = d['name'] as String;
    final address = d['address'] as String? ?? '';
    final alias = aliases[name];
    final state = d['state'] as int, rssi = d['rssi'] as int;
    // busy: not connectable (connected to another phone), told by the advertisement itself; the state byte comes in
    // the scan response, which a busy recorder seldom gets across
    final busy = d['busy'] == true || (state >= 0 && state & 2 != 0), bound = state >= 0 && state & 0x41 != 0;
    final near = [l.signalFar, l.signalMid, l.signalNear][signalLevel(rssi)];
    final compactStyle = ButtonStyle(
      padding: WidgetStateProperty.all(const EdgeInsets.symmetric(horizontal: 10)),
      visualDensity: VisualDensity.compact,
    );
    // A kicked device may be re-bound in-place even at the 3-device cap; only healthy bound devices show "Added".
    final alreadyBound = boundNames.contains(name) && !kickedNames.contains(name);
    final blockedByCap = atLimit && !kickedNames.contains(name);
    final (String what, Widget? bindAction) = alreadyBound
        ? (l.alreadyAdded, null)
        : d['ambiguous'] == true
        ? (l.sameName, null)
        : d['gone']
        ? (l.signalLost, null)
        : busy
            ? (l.busyOtherPhone, null)
            : bound
                ? (l.boundOtherPhone, TextButton(style: compactStyle, onPressed: binding || blockedByCap ? null : () => _bind(d), child: Text(l.bind)))
                : (beanText(l, d).isNotEmpty ? '' : state < 0 ? l.oldFirmware : l.notBound,  // a bean: its vendor binding state
                    FilledButton(style: compactStyle, onPressed: binding || blockedByCap ? null : () => _bind(d), child: Text(l.bind)));
    final showRing = canRingNearbyUnbound(d);
    final now = DateTime.now();
    final until = ringingUntil[address];
    final rem = until != null && until.isAfter(now) ? until.difference(now).inSeconds + 1 : 0;
    final ringBusy = ringing.contains(address);
    final showBind = canBindNearby(d) && bindAction != null;
    final subtitle = d['gone']
        ? what
        : [if (alias != null) name, what, near, advText(l, d), beanText(l, d)].where((s) => s.isNotEmpty).join(' · ');

    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
        child: Row(children: [
          Icon(Icons.mic_external_on_rounded, color: d['gone'] || busy || bound ? cs.outline : cs.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    RecorderAliases.display(aliases, name),
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(color: d['gone'] ? cs.outline : null),
                  ),
                  if (d['nearest'] == true) Badge(label: Text(l.nearest), backgroundColor: cs.primary),
                ],
              ),
              if (subtitle.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(subtitle, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
              ],
            ]),
          ),
          if (showRing) ...[
            const SizedBox(width: 8),
            if (ringBusy)
              const SizedBox(
                width: 28,
                height: 28,
                child: Padding(padding: EdgeInsets.all(4), child: CircularProgressIndicator(strokeWidth: 2)),
              )
            else
              OutlinedButton(
                style: compactStyle,
                onPressed: rem > 0 ? null : () => _ring(d),
                child: Text(rem > 0 ? l.findRinging(rem) : l.findRing),
              ),
          ],
          if (showBind) ...[
            const SizedBox(width: 6),
            bindAction,
          ],
        ]),
      ),
    );
  }
}

/// A D3200 recorder bean's advertised flags: whether the vendor app has it (bit 7), and the byte itself, which the
/// first tests with one want to see before and after this phone connects to it; '' for a recorder of ours.
String beanText(AppLocalizations l, Map d) {
  final flags = d['flags'] as int? ?? -1;
  if (flags < 0) return '';
  return '${flags & 0x80 != 0 ? l.beanVendorBound : l.beanVendorNotBound} (0x${flags.toRadixString(16).padLeft(2, '0').toUpperCase()})';
}
