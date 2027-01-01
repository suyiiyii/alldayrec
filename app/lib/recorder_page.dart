import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'action_prompt.dart';
import 'add_recorder_page.dart';
import 'find_recorders_page.dart';
import 'firmware.dart';
import 'l10n/app_localizations.dart';
import 'page_widgets.dart';
import 'pause_button.dart';
import 'recorder.dart';
import 'recorder_status.dart';
import 'settings.dart';

/// How often the device page and the home page's chip read a bean's Wi-Fi fast transfer's step and bytes (the owner,
/// 11-23: 0.1 or 0.05 s, for it to show it goes on, and fast).
const fastEvery = Duration(milliseconds: 50);

/// The step and bytes alone while a fast transfer reaches the bean (the owner, 11-23: refresh it faster so it shows
/// how fast it goes, and say what it is at), merged into the page's status; back to its 2 s status once it is over,
/// waits for Bluetooth (asked, reopen, back with BLE down: nothing moves, #422 review N1) or the page is left.
mixin FastProgress<T extends StatefulWidget> on State<T> {
  Timer? fast;
  Map get fastStatus;
  set fastStatus(Map s);
  String? get fastDevice => null;
  void fastOver();  // over: the status at once, not up to 2 s later

  /// After each status or progress read: on while the fast transfer is being read (syncSpec's reading); Bluetooth back
  /// from a wait, it is on again with the next 2 s status.
  void fastFor(Map status) {
    final y = syncSpec(status);
    _fast(y.phase == 'wifi' && y.reading);
  }

  void _fast(bool on) {
    if (on == (fast != null)) return;
    fast?.cancel();
    fast = on ? Timer.periodic(fastEvery, (_) => _progress()) : null;
  }

  Future<void> _progress() async {
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;  // no frames behind: no reads
    final timer = fast;
    final target = fastDevice;
    final p = await Recorder.progress(device: target);
    if (!mounted || timer == null || !identical(timer, fast)) return;
    if (p['wifi'] != true) { _fast(false); fastOver(); return; }
    final st = fastStatus;
    final patch = {
      'wifiStep': p['wifiStep'],
      'wifiNote': p['wifiNote'],
      'syncDone': p['syncDone'],
      'syncTotal': p['syncTotal'],
      'sync': p['sync'],
    };
    Map next = {...st, ...patch};
    if (target != null && st['devices'] is List) {
      next = {
        ...next,
        'devices': [
          for (final item in st['devices'] as List)
            if (item is Map && item['name'] == target) {...item, ...patch} else item,
        ],
      };
    }
    setState(() => fastStatus = next);
    fastFor(target == null ? fastStatus : _deviceStatusMap(fastStatus, const {}, target));
  }

  @override
  void dispose() {
    fast?.cancel();
    super.dispose();
  }
}

/// Resolves one device's status map from either the multi-device `status['devices']` list or a legacy flat map.
Map _deviceStatusMap(Map st, Map r, String deviceName) {
  if (st['devices'] is List) {
    for (final item in st['devices'] as List) {
      if (item is Map && item['name'] == deviceName) {
        return {
          ...item,
          'dfuBusy': item['dfuBusy'] == true || st['dfuBusy'] == true,
          if (st['wifiHolder'] != null) 'wifiHolder': st['wifiHolder'],
        };
      }
    }
  }
  if (r['devices'] is List) {
    for (final item in r['devices'] as List) {
      if (item is Map && item['name'] == deviceName) {
        final hw = (st['hw'] as Map?) ?? const {};
        if (hw['name'] == deviceName || st['tag'] == deviceName) return st;
        return {
          ...item,
          'running': false,
          'connected': false,
          'dfuBusy': st['dfuBusy'] == true,
          if (st['wifiHolder'] != null) 'wifiHolder': st['wifiHolder'],
        };
      }
    }
  }
  return st;
}

/// Resolves one device's persisted metadata map (`name`, `model`, `fw`, `kicked`, `enabled`, `dfu`, `bootloader`).
Map _deviceMetaMap(Map st, Map r, String deviceName) {
  if (r['devices'] is List) {
    for (final item in r['devices'] as List) {
      if (item is Map && item['name'] == deviceName) return item;
    }
  }
  if (st['devices'] is List) {
    for (final item in st['devices'] as List) {
      if (item is Map && item['name'] == deviceName) return item;
    }
  }
  if (r['name'] == deviceName) return r;
  return {'name': deviceName};
}

/// Minimal list of bound hardware recorders (up to [maxBoundDevices]).
/// Each card shows name/alias, plain-language connection/sync status, battery, and an independent enable switch;
/// tapping a card opens [RecorderDetailPage] for single-device controls, firmware, diagnostics, and removal.
class RecorderPage extends StatefulWidget {
  final Future<void> Function(String source) onSource;
  final Future<void> Function()? onSyncDevices;
  final Future<void> Function(String device, bool enabled)? onToggleDevice;
  final Settings? account;
  final VoidCallback? onDevices;  // the devices the server has audio of; null: its pages cannot show them alone
  const RecorderPage({
    super.key,
    required this.onSource,
    this.onSyncDevices,
    this.onToggleDevice,
    this.onDevices,
    this.account,
  });
  @override
  State<RecorderPage> createState() => _RecorderPageState();
}

class _RecorderPageState extends State<RecorderPage> {
  Map r = {}, st = {};
  Map<String, String> aliases = {};
  Timer? timer;
  final Set<String> toggling = {};

  @override
  void initState() {
    super.initState();
    BeanSlowDismissed.load();
    _load();
    _loadAliases();
    timer = Timer.periodic(const Duration(seconds: 2), (_) => _load());
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _loadAliases() async {
    final al = await RecorderAliases.load();
    if (mounted) setState(() => aliases = al);
  }

  Future<void> _load() async {
    final a = await Recorder.recorder(), b = await Recorder.status();
    if (!mounted) return;
    setState(() { r = a; st = b; });
  }

  Future<void> _add() async {
    final devices = boundDeviceList(st, r);
    final l = AppLocalizations.of(context);
    if (devices.length >= Recorder.maxBoundDevices) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(SnackBar(content: Text(l.deviceLimitReached(Recorder.maxBoundDevices)), behavior: SnackBarBehavior.floating));
      return;
    }
    final bound = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => const AddRecorderPage()));
    if (bound == true) {
      if (widget.onSyncDevices != null) {
        await widget.onSyncDevices!();
      } else {
        await widget.onSource('ble');
      }
    }
    await _load();
    await _loadAliases();
  }

  Future<void> _toggleDevice(String name, bool enabled) async {
    if (toggling.contains(name)) return;
    setState(() => toggling.add(name));
    try {
      if (widget.onToggleDevice != null) {
        await widget.onToggleDevice!(name, enabled);
      } else {
        await Recorder.setDeviceEnabled(name, enabled);
      }
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
      }
    } finally {
      if (mounted) setState(() => toggling.remove(name));
    }
    await _load();
  }

  void _openFindPage() => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => Scaffold(
            appBar: AppBar(title: Text(AppLocalizations.of(context).findNearbyRecorders)),
            body: const FindRecordersPage(),
          ),
        ),
      ).then((_) {
        _load();
        _loadAliases();
      });

  Future<void> _openDetail(String name) async {
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: Text(RecorderAliases.display(aliases, name))),
          body: RecorderDetailPage(
            deviceName: name,
            onSource: widget.onSource,
            onSyncDevices: widget.onSyncDevices,
            onToggleDevice: widget.onToggleDevice,
            onDevices: widget.onDevices,
            account: widget.account,
          ),
        ),
      ),
    );
    await _load();
    await _loadAliases();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final small = t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final devices = boundDeviceList(st, r);
    final atLimit = devices.length >= Recorder.maxBoundDevices;

    if (devices.isEmpty) {
      return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
        heroCard(context, icon: Icons.mic_external_on_rounded, title: l.notBound,
            chips: [stateChip(l.notBound, cs.outline, Icons.link_off_rounded)],
            help: helpButton(context, l.howItRecords, [l.recorderUnboundHelp])),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(l.recorderUnboundShort, style: small),
        ),
        FilledButton.icon(
          onPressed: _add,
          icon: const Icon(Icons.add_rounded),
          label: Text(l.addRecorder),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: _openFindPage,
          icon: const Icon(Icons.radar_rounded),
          label: Text(l.findNearbyRecorders),
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        ),
        if (widget.onDevices != null)
          TextButton.icon(
            onPressed: widget.onDevices,
            icon: const Icon(Icons.devices_other_rounded),
            label: Text(l.otherDevices),
            style: TextButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          ),
      ]);
    }

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 32), children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Text(
            l.deviceListHeader(devices.length, Recorder.maxBoundDevices),
            style: t.textTheme.labelLarge?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
        for (final d in devices) _deviceCard(context, d),
        if (atLimit)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
            child: Text(l.deviceLimitReached(Recorder.maxBoundDevices), style: small),
          ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: atLimit ? null : _add,
          icon: const Icon(Icons.add_rounded),
          label: Text(l.addRecorder),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: _openFindPage,
          icon: const Icon(Icons.radar_rounded),
          label: Text(l.findRecorders),
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        ),
        if (widget.onDevices != null)
          TextButton.icon(
            onPressed: widget.onDevices,
            icon: const Icon(Icons.devices_other_rounded),
            label: Text(l.otherDevices),
            style: TextButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          ),
      ]),
    );
  }

  Widget _deviceCard(BuildContext context, Map d) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final name = d['name'] as String;
    final alias = aliases[name];
    final enabled = d['enabled'] != false;
    final kicked = d['kicked'] == true;
    final bean = name.startsWith('D3200-');
    final hw = (d['hw'] as Map?) ?? const {};
    final running = d['running'] == true;
    final live = d['connected'] == true;
    final linked = running && hw.isNotEmpty;
    final battery = hw['battery'] as int?;
    final y = syncSpec(d);
    final pausedMin = pauseLeftMin(d);

    final (String chip, Color chipColor, IconData chipIcon) = kicked
        ? (l.kickedChip, cs.error, Icons.link_off_rounded)
        : !enabled
            ? (l.deviceDisabled, cs.outline, Icons.bluetooth_disabled_rounded)
            : !running
                ? (l.notConnected, cs.outline, Icons.bluetooth_disabled_rounded)
                : y.reading
                    ? (live ? l.connectedCatchingUp : l.syncing, cs.tertiary, Icons.sync_rounded)
                    : live
                        ? (pausedMin > 0
                            ? l.pausedResumesIn(pausedMin)
                            : bean && hw['recording'] == false
                                ? l.notRecording
                                : l.connected,
                            pausedMin > 0 ? cs.secondary : Colors.green.shade600,
                            pausedMin > 0 ? Icons.pause_circle_outline_rounded : Icons.bluetooth_connected_rounded)
                        : (l.connecting, cs.secondary, Icons.bluetooth_searching_rounded);

    return Card.outlined(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _openDetail(name),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
          child: Row(children: [
            CircleAvatar(
              radius: 20,
              backgroundColor: chipColor.withValues(alpha: 0.14),
              child: Icon(Icons.mic_external_on_rounded, color: chipColor, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                  RecorderAliases.display(aliases, name),
                  style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (alias != null)
                  Text(name, style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    stateChip(chip, chipColor, chipIcon),
                    if (linked && battery != null)
                      Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(hwBatteryIcon(hw, linked: true), size: 16, color: hwBatteryColor(cs, hw, linked: true)),
                        const SizedBox(width: 2),
                        Text('$battery%', style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                      ]),
                  ],
                ),
              ]),
            ),
            const SizedBox(width: 4),
            Semantics(
              label: l.deviceEnableSwitch,
              child: Switch(
                value: enabled,
                onChanged: toggling.contains(name) ? null : (v) => _toggleDevice(name, v),
              ),
            ),
            Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
          ]),
        ),
      ),
    );
  }
}

/// Single-device detail page: battery, storage, pause/bean controls, offline sync, Wi-Fi fast transfer,
/// find/alias/firmware, collapsed diagnostics (LR software pairing reset at bottom), and one bottom Remove entry.
class RecorderDetailPage extends StatefulWidget {
  final String deviceName;
  final Future<void> Function(String source) onSource;
  final Future<void> Function()? onSyncDevices;
  final Future<void> Function(String device, bool enabled)? onToggleDevice;
  final Settings? account;
  final VoidCallback? onDevices;
  const RecorderDetailPage({
    super.key,
    required this.deviceName,
    required this.onSource,
    this.onSyncDevices,
    this.onToggleDevice,
    this.onDevices,
    this.account,
  });
  @override
  State<RecorderDetailPage> createState() => _RecorderDetailPageState();
}

class _RecorderDetailPageState extends State<RecorderDetailPage> with FastProgress {
  Map r = {}, st = {};
  Map<String, String> aliases = {};
  DateTime? ringingUntil;
  bool finding = false;
  Timer? timer;
  bool unbinding = false;
  bool repairing = false;
  final diagnostics = ExpansibleController();

  @override
  Map get fastStatus => st;
  @override
  set fastStatus(Map s) => st = s;
  @override
  String? get fastDevice => widget.deviceName;
  @override
  void fastOver() => _load();

  Map get _devSt => _deviceStatusMap(st, r, widget.deviceName);
  Map get _devMeta => _deviceMetaMap(st, r, widget.deviceName);

  @override
  void initState() {
    super.initState();
    BeanSlowDismissed.load();
    _load();
    _loadAliases();
    // every 2 s; while listening every second, for its line a second
    timer = Timer.periodic(const Duration(seconds: 1), (t) => _devSt['listen'] != null || t.tick.isEven ? _load() : null);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) _stopListening();  // another page covers this one (a sheet or dialog does not)
  }

  @override
  void dispose() {
    timer?.cancel();
    diagnostics.dispose();
    _stopListening();
    super.dispose();
  }

  /// Off whatever the last status said: a start tapped a moment ago may not be in it yet. Nothing to stop: nothing done.
  void _stopListening() => Recorder.listen(false, device: widget.deviceName).ignore();

  Future<void> _loadAliases() async {
    final al = await RecorderAliases.load();
    if (mounted) setState(() => aliases = al);
  }

  Future<void> _load() async {
    final a = await Recorder.recorder(device: widget.deviceName), b = await Recorder.status();
    if (!mounted) return;
    final now = DateTime.now();
    if (ringingUntil != null && !ringingUntil!.isAfter(now)) ringingUntil = null;
    setState(() { r = a; st = b; });
    fastFor(_deviceStatusMap(b, a, widget.deviceName));
  }

  Future<void> _toggleFind(String name) async {
    final now = DateTime.now();
    final isRinging = ringingUntil != null && ringingUntil!.isAfter(now);
    final sec = isRinging ? 0 : 15;
    setState(() => finding = true);
    try {
      await Recorder.find(name: name, seconds: sec);
      if (!mounted) return;
      setState(() => ringingUntil = sec == 0 ? null : DateTime.now().add(Duration(seconds: sec)));
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
      }
    } finally {
      if (mounted) setState(() => finding = false);
    }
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

  void _openFindPage() => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => Scaffold(
            appBar: AppBar(title: Text(AppLocalizations.of(context).findNearbyRecorders)),
            body: const FindRecordersPage(),
          ),
        ),
      ).then((_) {
        _load();
        _loadAliases();
      });

  Future<void> _call(Future<void> Function() f) async {
    try {
      await f();
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating),
        );
      }
    }
    _load();
  }

  bool _stillBound(String name) {
    final devices = boundDeviceList(st, r);
    return devices.any((d) => d['name'] == name) || r['name'] == name;
  }

  Future<void> _format(String name, int kb, bool force) async {
    final l = AppLocalizations.of(context);
    final Map facts;
    try {
      facts = await prepareBoardAction(context, name, 'format', () async => mounted && _stillBound(name),
          force: force, account: widget.account);
    } on PlatformException catch (e) {
      if (e.code != 'cancelled') _pauseDone(e);
      return;
    }
    if (!mounted || facts['kb'] != kb || force != (facts['card'] == 'ok')) return;
    unawaited(showDialog(context: context, barrierDismissible: false, builder: (c) => PopScope(canPop: false, child: AlertDialog(
      content: Row(children: [const CircularProgressIndicator(), const SizedBox(width: 20), Expanded(child: Text(l.formatCardWait))]),
    ))));
    String text;
    try {
      final err = (await Recorder.boardAction(name, 'format', facts))['status'] as int;
      await _load();
      text = err == 0 ? l.formatCardDone(sizeText((_devSt['hw'] as Map?)?['total_kb'] as num? ?? kb))
          : err == -17 && force ? upgradeRequired(l) : formatFailText(l, err);
    } on PlatformException {
      text = l.formatFailNoAnswer;
    }
    if (!mounted) return;
    Navigator.pop(context);
    await showDialog(context: context, builder: (c) => AlertDialog(
      content: Text(text),
      actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(l.ok))],
    ));
  }

  Future<void> _add() async {
    final bound = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => const AddRecorderPage()));
    if (bound == true) {
      if (widget.onSyncDevices != null) {
        await widget.onSyncDevices!();
      } else {
        await widget.onSource('ble');
      }
    }
    _load();
  }

  Future<void> _repair(String name, String id) async {
    if (repairing) return;
    setState(() => repairing = true);
    try {
      await _call(() => Recorder.repair(name, id));
    } finally {
      if (mounted) setState(() => repairing = false);
    }
  }

  Future<void> _remove(String name, {required bool bean}) async {
    final l = AppLocalizations.of(context), cs = Theme.of(context).colorScheme;
    final ok = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
      title: Text(l.removeRecorderTitle(name)),
      scrollable: true,
      content: Text(bean ? l.removeBeanBody : l.removeRecorderBody),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(l.cancel)),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: cs.error, foregroundColor: cs.onError),
          onPressed: () => Navigator.pop(c, true),
          child: Text(l.remove),
        ),
      ],
    ));
    if (!mounted || ok != true || !_stillBound(name)) return;
    setState(() => unbinding = true);
    try {
      await _call(() async {
        await Recorder.localRemove(name);
        if (widget.onSyncDevices != null) {
          await widget.onSyncDevices!();
        }
      });
      if (mounted && Navigator.canPop(context)) Navigator.pop(context);
    } finally {
      if (mounted) setState(() => unbinding = false);
    }
  }

  Future<void> _resetPairing(String name) async {
    final l = AppLocalizations.of(context);
    final Map facts;
    try {
      facts = await prepareBoardAction(context, name, 'unbind', () async => mounted && _stillBound(name),
          account: widget.account, connected: true, bean: false,
          detail: Platform.isIOS ? l.unbindIosForget(name) : '');
    } on PlatformException catch (e) {
      if (e.code != 'cancelled') _pauseDone(e);
      return;
    }
    if (!mounted) return;
    setState(() => unbinding = true);
    try {
      await _call(() async {
        final mode = await Recorder.unbind(device: name, session: facts['session']);
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(mode == 'verified' ? l.managedClear : l.clearConfirmed)));
        await releaseHold(name);
        if (widget.onSyncDevices != null) {
          await widget.onSyncDevices!();
        }
      });
      if (mounted && Navigator.canPop(context)) Navigator.pop(context);
    } finally {
      if (mounted) setState(() => unbinding = false);
    }
  }

  void _pauseDone(PlatformException? e) {
    if (e != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating),
      );
    }
    _load();
  }

  void _askBeanWifi() {
    final l = AppLocalizations.of(context), m = ScaffoldMessenger.of(context);
    _call(() async {
      final res = await Recorder.beanWifi(device: widget.deviceName);
      m.clearSnackBars();  // taps in a row: one note, not a queue of the same
      m.showSnackBar(SnackBar(content: Text(beanWifiAskedText(l, res)), behavior: SnackBarBehavior.floating));
    });
  }

  void _askBeanReconnect() {
    final l = AppLocalizations.of(context), m = ScaffoldMessenger.of(context);
    _call(() async {
      final res = await requestBeanSlowReconnect(device: widget.deviceName);
      if (res == null) return;
      m.clearSnackBars();
      m.showSnackBar(SnackBar(content: Text(beanSlowReconnectText(l, res)), behavior: SnackBarBehavior.floating));
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final dev = _devSt;
    final meta = _devMeta;
    final name = widget.deviceName;
    final model = (meta['model'] ?? (dev['hw'] as Map?)?['model']) as String?;
    final hw = (dev['hw'] as Map?) ?? {};
    final fw = (hw['fw'] ?? meta['fw']) as String?;
    final enabled = meta['enabled'] != false && dev['enabled'] != false;
    final kicked = meta['kicked'] == true || dev['kicked'] == true;
    final recording = dev['running'] == true, linked = recording && hw.isNotEmpty;
    final live = dev['connected'] == true;
    final store = hw['store'] as int?, total = (hw['total_kb'] as num?) ?? 0;
    final free = ((hw['free_kb'] as num?) ?? 0).clamp(0, total);
    final battery = hw['battery'] as int?;
    final y = syncSpec(dev), syncLive = (dev['syncLive'] as num?) ?? 0;
    final syncing = recording && y.reading && y.phase != 'wifi';
    final dfuState = dev['dfu'] ?? meta['dfu'], dfu = dfuState == null ? null : nativeText(context, dfuState);
    final listen = dev['listen'] as List?;
    final bean = name.startsWith('D3200-');
    final wifiHolder = st['wifiHolder'] as String?;
    final wifiBusyOther = dev['wifiBusyOther'] == true || (wifiHolder != null && wifiHolder.isNotEmpty && wifiHolder != name);
    final wifiStep = dev['wifiStep'] as Map?, wifi = bean && y.phase == 'wifi'
        ? wifiStepSpec(l, wifiStep, y.doneKb, y.totalKb, android: t.platform == TargetPlatform.android)
        : null;
    final wifiNote = dev['wifiNote'] == null ? null : nativeText(context, dev['wifiNote']);
    final said = const ['beanWifiNoBle', 'beanWifiLeft'].contains((dev['wifiNote'] as Map?)?['code']);
    final wifiEnd = const ['all', 'part'].contains(wifiStep?['end'])
        ? [wifiEndText(l, wifiStep), if (said) wifiNote].join(' · ')
        : wifiNote ?? wifiEndText(l, wifiStep);
    final fetching = syncing || wifi != null;

    final (String chip, Color chipColor, IconData chipIcon) = !enabled
        ? (l.deviceDisabled, cs.outline, Icons.bluetooth_disabled_rounded)
        : !recording
            ? (l.notConnected, cs.outline, Icons.bluetooth_disabled_rounded)
            : y.reading
                ? (live ? l.connectedCatchingUp : l.syncing, cs.tertiary, Icons.sync_rounded)
                : live
                    ? (l.connected, Colors.green.shade600, Icons.bluetooth_connected_rounded)
                    : (l.connecting, cs.secondary, Icons.bluetooth_searching_rounded);

    Widget section(String title, Widget child, List<String> help) =>
        sectionCard(context, title, child, help: helpButton(context, title, help));
    Widget stat({required IconData icon, required Color color, required String label, required String value, String? sub, double? fraction,
            required List<String> help}) =>
        statTile(context, icon: icon, color: color, label: label, value: value, sub: sub, fraction: fraction ?? 0,
            help: helpButton(context, label, help));

    final card = cardState(l, hw);
    final cardColor = beanNoStorage(hw) ? cs.error : store == null || store == -16 ? cs.outline : store != 0 ? cs.error : free < total * 0.1 ? Colors.orange.shade700 : cs.primary;
    final offline = linked && card == null ? offlineText(l, hw['model'] ?? model, free, total) : null;
    final (String cardValue, String? cardSub) = !linked ? ('—', null) : card != null ? (card.tile, card.sub)
        : offline != null ? (offline, l.offlineLeft) : (sizeText(free), l.cardFreeOf(sizeText(total)));

    final small = t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final pausedMin = pauseLeftMin(dev);
    final alias = aliases[name];
    final now = DateTime.now();
    final findRem = ringingUntil != null && ringingUntil!.isAfter(now) ? ringingUntil!.difference(now).inSeconds + 1 : 0;

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
          // the device
          heroCard(context, icon: Icons.mic_external_on_rounded, title: RecorderAliases.display(aliases, name), chips: [
            kicked ? stateChip(l.kickedChip, cs.error, Icons.link_off_rounded) : stateChip(chip, chipColor, chipIcon),
            if (alias != null) Chip(label: Text(name), visualDensity: VisualDensity.compact),
            if (model != null) Chip(label: Text(model), visualDensity: VisualDensity.compact),
          ], help: helpButton(context, l.howItRecords, [if (kicked) l.kickedHelp, bean ? l.beanRecorderHelp : l.recorderHelp])),
          if (kicked) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('${l.kickedShort}${Platform.isIOS ? l.kickedIosForget(name) : ''}', style: small),
            ),
            FilledButton.icon(
              onPressed: unbinding ? null : _add,
              icon: const Icon(Icons.add_rounded),
              label: Text(l.addAgain),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            ),
          ],
          if (!kicked && !bean)
            BleRepairBanner(
              status: dev,
              boundName: name,
              busy: repairing,
              margin: const EdgeInsets.only(top: 12),
              onRepair: _repair,
            ),
          // pause / bean controls
          if (bean)
            section(l.beanControls, BeanControls(device: name, connected: live && hw['name'] == name, recording: hw['recording'] == true,
                noStorage: beanNoStorage(hw), pausedMin: pausedMin, onDone: _pauseDone), [l.beanRecorderHelp])
          else section(l.pauseRecording, Row(children: [
            Expanded(child: Text(!linked ? l.pauseNeedsLink : pausedMin > 0 ? l.pausedResumesIn(pausedMin) : l.recordingNow)),
            if (linked) PauseButton(device: name, paused: pausedMin > 0, onDone: _pauseDone, labels: true),
          ]), [l.pauseHelp]),
          // battery and card
          const SizedBox(height: 12),
          IntrinsicHeight(
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              stat(icon: hwBatteryIcon(hw, linked: linked),
                  color: hwBatteryColor(cs, hw, linked: linked), label: l.battery, value: linked && battery != null ? '$battery%' : '—', sub: linked ? powerText(l, hw) : null,
                  fraction: linked && battery != null ? battery / 100 : 0, help: [l.batteryHelp]),
              const SizedBox(width: 12),
              stat(icon: Icons.sd_card_rounded, color: cardColor, label: l.card, value: cardValue, sub: cardSub,
                  fraction: linked && total > 0 ? free / total : 0,
                  help: card != null ? [card.help] : [if (offline != null) l.offlineHelp(offline), l.cardHelp,
                    if (linked) l.cardSize(sizeText(free), sizeText(total))]),
            ]),
          ),
          if (live && !bean && const {'blank', 'ok'}.contains(hw['card']) && (hw['card_kb'] as num? ?? 0) > 0)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: OutlinedButton.icon(
                onPressed: () => _format(name, (hw['card_kb'] as num).toInt(), hw['card'] == 'ok'),
                icon: const Icon(Icons.sd_card_alert_rounded),
                label: Text(l.formatCard),
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              ),
            ),
          // offline sync
          section(l.offlineSync, Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (bean)
              BeanSlowBanner(
                status: dev,
                margin: const EdgeInsets.only(bottom: 10),
                onWifi: live && wifi == null && !wifiBusyOther ? _askBeanWifi : null,
                onReconnect: live && wifi == null && dev['dfuBusy'] != true ? _askBeanReconnect : null,
              ),
            if (wifi != null) ...[
              Row(children: [
                Icon(Icons.wifi_rounded, color: cs.tertiary),
                const SizedBox(width: 8),
                Expanded(child: Text(wifi.text, style: t.textTheme.bodyLarge)),
                if (wifi.bytes != null)
                  Text(wifi.bytes!,
                      style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
              ]),
              const SizedBox(height: 10),
              LinearProgressIndicator(value: wifi.bytes != null && y.totalKb > 0 ? (y.doneKb / y.totalKb).clamp(0, 1).toDouble() : null,
                  minHeight: 8, borderRadius: BorderRadius.circular(4)),
              const SizedBox(height: 6),
              Text([if (wifi.n != null) l.wifiStepOf(wifi.n!, wifiSteps), wifi.reopen, if (wifiStep?['step'] == 'back') wifiEnd].nonNulls.join(' · '),
                  style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            ] else if (syncing) ...[
              Row(children: [
                Icon(Icons.downloading_rounded, color: cs.tertiary),
                const SizedBox(width: 8),
                Expanded(child: Text(bean ? l.beanFetching : l.fetchingCard, style: t.textTheme.bodyLarge)),
                if (y.totalKb > 0)
                  Text(progressText(y.doneKb, y.totalKb),
                      style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
              ]),
              const SizedBox(height: 10),
              LinearProgressIndicator(value: y.totalKb > 0 ? y.doneKb / y.totalKb : null, minHeight: 8, borderRadius: BorderRadius.circular(4)),
              const SizedBox(height: 6),
              Text(y.totalKb == 0 ? beanOwed(l, y) : bean ? l.beanSyncHelp : live ? l.syncLiveHelp : l.syncFirstHelp(sizeText(syncLive)),
                  style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            ] else if (recording && (y.owedS > 0 || y.phase == 'stuck'))
              Row(children: [
                Icon(Icons.cloud_sync_rounded, color: Colors.amber.shade700),
                const SizedBox(width: 8),
                Expanded(child: Text(beanOwed(l, y))),
              ])
            else
              Row(children: [
                Icon(dev['lastSync'] != null ? Icons.check_circle_rounded : Icons.cloud_sync_rounded,
                    color: dev['lastSync'] != null ? Colors.green.shade600 : cs.outline),
                const SizedBox(width: 8),
                Expanded(child: Text(dev['lastSync'] == null ? l.syncIdleHelp : nativeText(context, dev['lastSync']))),
              ]),
          ]), [bean ? l.beanSyncMore : l.syncHelp]),
          // device management
          section(l.deviceManagement, Column(children: [
            if (!bean) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(findRem > 0 ? Icons.notifications_active_rounded : Icons.notifications_none_rounded,
                    color: findRem > 0 ? cs.error : cs.primary),
                title: Text(findRem > 0 ? l.findRinging(findRem) : l.findRecorderAction),
                subtitle: Text(l.findRecorderSub),
                trailing: finding
                    ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
                    : findRem > 0
                        ? OutlinedButton(onPressed: live ? () => _toggleFind(name) : null, child: Text(l.findStop))
                        : FilledButton.tonal(onPressed: live ? () => _toggleFind(name) : null, child: Text(l.findRing)),
              ),
              const Divider(height: 20),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.edit_outlined),
                title: Text(l.aliasEdit),
                subtitle: Text(alias ?? name),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: () => _editAlias(name),
              ),
              const Divider(height: 20),
            ],
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.radar_rounded),
              title: Text(l.findRecorders),
              subtitle: Text(l.findRecordersSub),
              trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
              onTap: _openFindPage,
            ),
            const Divider(height: 20),
            if (widget.onDevices != null) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.devices_other_rounded),
                title: Text(l.otherDevices),
                subtitle: Text(l.otherDevicesSub),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: widget.onDevices,
              ),
              const Divider(height: 20),
            ],
            if (!bean) ...[
              FirmwareTile(name: name, model: model, fw: fw, dfu: dfu, dfuBusy: dev['dfuBusy'] == true),
              const Divider(height: 20),
              // listening on this phone (Listen.swift, Listen.kt): off again when this is folded or the page left
              ExpansionTile(
                controller: diagnostics,
                key: PageStorageKey('diagnostics-$name'),
                tilePadding: EdgeInsets.zero,
                shape: const Border(),
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                leading: const Icon(Icons.troubleshoot_rounded),
                title: Text(l.diagnostics),
                subtitle: Text(l.diagnosticsSub, style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
                onExpansionChanged: (open) => open ? null : _call(() => Recorder.listen(false, device: name)),
                children: [
                  Row(children: [
                    Expanded(child: Text(l.liveListening, style: t.textTheme.labelLarge?.copyWith(color: cs.onSurfaceVariant))),
                    helpButton(context, l.diagnostics, [l.diagnosticsHelp, l.listenColumns]),
                  ]),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    secondary: Icon(Icons.headphones_rounded, color: listen != null ? cs.primary : cs.onSurfaceVariant),
                    title: Text(l.listenOnPhone),
                    subtitle: Text(!linked && listen == null ? l.listenNeedsLink : l.listenHelp),
                    value: listen != null,
                    onChanged: linked || listen != null
                        ? (v) { if (!v || diagnostics.isExpanded) _call(() => Recorder.listen(v, device: name)); }
                        : null,
                  ),
                  if (listen != null) ListenLines(lines: listen),
                  const Divider(height: 20),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.bluetooth_disabled_rounded, color: live && !unbinding ? cs.error : cs.outline),
                    title: Text(l.resetPairing, style: TextStyle(color: live && !unbinding ? cs.error : cs.outline)),
                    subtitle: Text(live ? l.resetPairingSub : l.resetPairingOffline),
                    onTap: live && !unbinding ? () => _resetPairing(name) : null,
                  ),
                ],
              ),
              const Divider(height: 20),
            ],
            if (bean && const [TargetPlatform.iOS, TargetPlatform.android].contains(t.platform)) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.wifi_rounded),
                title: Text(l.beanWifi),
                subtitle: Text(wifiBusyOther ? l.beanWifiOtherBusy : ((wifiStep?['step'] == 'done' ? wifiEnd : wifiNote) ?? l.beanWifiSub)),
                onTap: live && wifi == null && !wifiBusyOther ? _askBeanWifi : null,
              ),
              const Divider(height: 20),
            ],
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.link_off_rounded, color: (bean && fetching) || unbinding ? cs.outline : cs.error),
              title: Text(l.removeRecorder, style: TextStyle(color: (bean && fetching) || unbinding ? cs.outline : cs.error)),
              subtitle: Text(bean && fetching ? l.beanRemoveAfterSync : l.removeRecorderSub),
              onTap: (bean && fetching) || unbinding ? null : () => _remove(name, bean: bean),
            ),
          ]), [bean ? l.beanWifiHelp : l.manageHelp]),
        ]),
      );
  }
}

/// Listening's line a second, newest first: the second's level and hum, ms of exact zeros in runs of 10 ms or more (the
/// mic sent nothing), clipped samples, ms lost on the link, and the delay from the recorder's mic to this phone's output.
class ListenLines extends StatelessWidget {
  final List lines;
  const ListenLines({super.key, required this.lines});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final style = t.textTheme.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final dim = style?.copyWith(color: cs.onSurfaceVariant);
    if (lines.isEmpty) return Text(l.listenWaiting, style: dim);
    String hms(num ms) {
      final d = DateTime.fromMillisecondsSinceEpoch(ms.toInt());
      return [d.hour, d.minute, d.second].map((x) => '$x'.padLeft(2, '0')).join(':');
    }
    final rows = [
      [l.listenTime, l.listenLevel, l.listenHum, l.listenZeros, l.listenClipped, l.listenLost, l.listenDelay],
      for (final l in lines.reversed.take(8))
        [hms(l['t']), (l['rms'] as num).toStringAsFixed(1), (l['hum'] as num).toStringAsFixed(1), '${l['zero']}', '${l['full']}', '${l['lost']}', '${l['delay']}'],
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Table(defaultColumnWidth: const IntrinsicColumnWidth(), children: [
        for (final (i, r) in rows.indexed)
          TableRow(children: [
            for (final c in r)
              Padding(padding: const EdgeInsets.fromLTRB(0, 2, 12, 2), child: Text(c, style: i == 0 ? dim : style, textAlign: TextAlign.right)),
          ]),
      ]),
      const SizedBox(height: 6),
      Text(l.listenLegend('${lines.last['queued']}'), style: dim),
    ]);
  }
}
