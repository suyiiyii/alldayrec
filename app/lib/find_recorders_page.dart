import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'add_recorder_page.dart';
import 'l10n/app_localizations.dart';
import 'page_widgets.dart';
import 'recorder.dart';
import 'recorder_status.dart';
import 'settings.dart';

export 'add_recorder_page.dart' show isOwnRecorderName;

/// Dialog to edit or clear a local alias for hardware recorder [name].
/// Returns the saved trimmed alias (empty string if cleared), or null if cancelled.
Future<String?> showAliasDialog(BuildContext context, {required String name, String? current}) {
  final l = AppLocalizations.of(context);
  final ctrl = TextEditingController(text: current ?? '');
  return showDialog<String>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text('${l.aliasEdit} · $name'),
      content: TextField(
        controller: ctrl,
        autofocus: true,
        maxLength: 32,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(hintText: l.aliasHint, border: const OutlineInputBorder()),
        onSubmitted: (v) => Navigator.pop(c, v.trim()),
      ),
      actions: [
        if ((current ?? '').isNotEmpty)
          TextButton(onPressed: () => Navigator.pop(c, ''), child: Text(l.aliasClear)),
        TextButton(onPressed: () => Navigator.pop(c), child: Text(l.cancel)),
        FilledButton(onPressed: () => Navigator.pop(c, ctrl.text.trim()), child: Text(l.save)),
      ],
    ),
  );
}

/// Lists all nearby AllDayRec hardware recorders, lets the user ring any idle or connected one
/// (buzzer + alternating red/green flashes), and manages local aliases to distinguish multiple units.
class FindRecordersPage extends StatefulWidget {
  const FindRecordersPage({super.key});
  @override
  State<FindRecordersPage> createState() => _FindRecordersPageState();
}

class _FindRecordersPageState extends State<FindRecordersPage> {
  Map perms = {};
  List<Map> found = [];
  Map<String, String> aliases = {};
  Set<String> boundNames = {};
  Set<String> connectedBoundNames = {};
  final Set<String> triggering = {};
  final Map<String, DateTime> ringingUntil = {};
  Timer? timer;
  bool scanning = false;
  int ticks = 0;

  @override
  void initState() {
    super.initState();
    _loadAliases();
    _tick();
    timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  @override
  void dispose() {
    timer?.cancel();
    Recorder.scan(false);
    super.dispose();
  }

  Future<void> _loadAliases() async {
    final a = await RecorderAliases.load();
    if (mounted) setState(() => aliases = a);
  }

  Future<void> _tick() async {
    final p = await Recorder.permissions();
    if (p['bluetooth'] == true && p['bluetoothOn'] == true && (!scanning || ++ticks % 30 == 0)) {
      scanning = true;
      await Recorder.scan(true);
    }
    final nearbyRaw = await Recorder.nearby();
    final rec = await Recorder.recorder();
    final st = await Recorder.status();
    final ownOnly = [
      for (final d in nearbyRaw)
        if (d is Map && isOwnRecorderName(d['name'] as String?)) d,
    ];
    final devices = boundDeviceList(st, rec);
    final nextBound = <String>{};
    final nextConnected = <String>{};
    for (final d in devices) {
      final n = d['name'] as String?;
      if (n == null || n.isEmpty) continue;
      nextBound.add(n);
      if (d['running'] == true && d['connected'] == true) nextConnected.add(n);
    }
    if (nextBound.isEmpty && rec['name'] is String && (rec['name'] as String).isNotEmpty) {
      final n = rec['name'] as String;
      nextBound.add(n);
      if (st['running'] == true && st['connected'] == true) nextConnected.add(n);
    }
    final now = DateTime.now();
    ringingUntil.removeWhere((_, until) => !until.isAfter(now));
    if (!mounted) return;
    setState(() {
      perms = p;
      boundNames = nextBound;
      connectedBoundNames = nextConnected;
      found = mergeNearby(found, ownOnly);
    });
  }

  Future<void> _editAlias(String name) async {
    final res = await showAliasDialog(context, name: name, current: aliases[name]);
    if (res == null || !mounted) return;
    final updated = await RecorderAliases.set(name, res);
    if (!mounted) return;
    setState(() => aliases = updated);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(AppLocalizations.of(context).aliasSaved), behavior: SnackBarBehavior.floating));
  }

  Future<void> _ring(Map d, {required bool isBoundLive}) async {
    final name = d['name'] as String;
    final address = d['address'] as String?;
    final key = name;
    final now = DateTime.now();
    final isRinging = ringingUntil[key]?.isAfter(now) == true;
    final seconds = isRinging ? 0 : (isBoundLive ? 15 : 5);
    setState(() => triggering.add(key));
    try {
      await Recorder.find(address: address, name: name, seconds: seconds);
      if (!mounted) return;
      setState(() {
        if (seconds == 0) {
          ringingUntil.remove(key);
        } else {
          ringingUntil[key] = DateTime.now().add(Duration(seconds: seconds));
        }
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
    } finally {
      if (mounted) setState(() => triggering.remove(key));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final small = t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);

    // Ensure every currently connected bound LR-* recorder appears even before a scan response arrives.
    final rows = <Map>[...found];
    for (final bn in connectedBoundNames.toList().reversed) {
      if (isOwnRecorderName(bn) && !rows.any((r) => r['name'] == bn)) {
        rows.insert(0, {
          'name': bn,
          'address': null,
          'rssi': -50,
          'state': 3,
          'mv': -1,
          'card': -1,
          'busy': false,
          'gone': false,
          'nearest': false,
        });
      }
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        if (perms['bluetoothOn'] == false)
          Padding(padding: const EdgeInsets.only(top: 12), child: Text(l.bluetoothOff, style: TextStyle(color: cs.error))),
        if (perms.isNotEmpty && perms['bluetooth'] != true)
          sectionCard(
            context,
            l.permissions,
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.error_outline_rounded, color: cs.error),
              title: Text(Platform.isIOS ? l.permBluetooth : l.permNearbyDevices),
              subtitle: Text(l.permBluetoothWhy),
              trailing: TextButton(onPressed: () => Recorder.askPermission('bluetooth'), child: Text(l.allow)),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(l.findRecordersHelp, style: small),
        ),
        if (perms['bluetooth'] == true && rows.isEmpty)
          Padding(padding: const EdgeInsets.all(24), child: Center(child: Text(l.searchingNearby))),
        for (final d in rows) _card(d, cs, l),
      ],
    );
  }

  Widget _card(Map d, ColorScheme cs, AppLocalizations l) {
    final name = d['name'] as String;
    final alias = aliases[name];
    final state = (d['state'] as int?) ?? -1;
    final rssi = (d['rssi'] as int?) ?? -100;
    final gone = d['gone'] == true;
    final isBound = boundNames.contains(name);
    final isBoundLive = connectedBoundNames.contains(name);
    final busyOther = !isBoundLive && (d['busy'] == true || (state >= 0 && state & 2 != 0));
    final boundOrClaimed = state >= 0 && (state & 0x41) != 0;
    final canUnpaired = !gone && !busyOther && state >= 0 && (state & 0x41) == 0;
    final near = [l.signalFar, l.signalMid, l.signalNear][signalLevel(rssi)];
    final adv = advText(l, d);

    final statusLabel = gone
        ? l.signalLost
        : isBoundLive
            ? l.findConnectedHere
            : busyOther
                ? l.busyOtherPhone
                : boundOrClaimed
                    ? (isBound ? l.findBoundDisconnected : l.findBoundOther)
                    : state < 0
                        ? l.oldFirmware
                        : l.notBound;

    final subParts = <String>[
      if (alias != null) name,
      statusLabel,
      if (!gone && d['address'] != null) '$near ($rssi dBm)',
      if (!gone && adv.isNotEmpty) adv,
    ];

    final now = DateTime.now();
    final until = ringingUntil[name];
    final rem = until != null && until.isAfter(now) ? until.difference(now).inSeconds + 1 : 0;
    final isRinging = rem > 0;
    final isBusyTrigger = triggering.contains(name);
    final canRing = !gone && !isBusyTrigger && (isBoundLive || canUnpaired);

    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
        child: Row(
          children: [
            Icon(
              Icons.mic_external_on_rounded,
              color: gone || busyOther ? cs.outline : isRinging ? cs.error : cs.primary,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        RecorderAliases.display(aliases, name),
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(color: gone ? cs.outline : null),
                      ),
                      if (isBound)
                        Badge(label: Text(l.findCurrentBound), backgroundColor: Colors.green.shade600),
                      if (d['nearest'] == true && !gone)
                        Badge(label: Text(l.nearest), backgroundColor: cs.primary),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subParts.join(' · '),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: l.aliasEdit,
              icon: const Icon(Icons.edit_outlined, size: 20),
              onPressed: () => _editAlias(name),
            ),
            const SizedBox(width: 4),
            if (isBusyTrigger)
              const SizedBox(
                width: 36,
                height: 36,
                child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator(strokeWidth: 2)),
              )
            else if (isRinging)
              OutlinedButton.icon(
                onPressed: canRing ? () => _ring(d, isBoundLive: isBoundLive) : null,
                icon: const Icon(Icons.stop_rounded, size: 18),
                label: Text('${l.findStop} ${rem}s'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: cs.error,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  visualDensity: VisualDensity.compact,
                ),
              )
            else
              FilledButton.tonalIcon(
                onPressed: canRing ? () => _ring(d, isBoundLive: isBoundLive) : null,
                icon: const Icon(Icons.notifications_active_rounded, size: 18),
                label: Text(l.findRing),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  visualDensity: VisualDensity.compact,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
