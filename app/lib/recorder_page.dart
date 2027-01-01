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

/// The BLE recorder: which one is bound and, as last read over the link, its battery, card, offline sync and firmware;
/// the firmware page (firmware.dart: versions, notes, the update), unbinding.
class RecorderPage extends StatefulWidget {
  final Future<void> Function(String source) onSource;  // bound: 'ble'; unbound: back to 'mic'
  final Settings? account;
  final VoidCallback? onDevices;  // the devices the server has audio of; null: its pages cannot show them alone
  const RecorderPage({super.key, required this.onSource, this.onDevices, this.account});
  @override
  State<RecorderPage> createState() => _RecorderPageState();
}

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
    final p = await Recorder.progress();
    if (!mounted || timer == null || !identical(timer, fast)) return;
    if (p['wifi'] != true) { _fast(false); fastOver(); return; }
    final st = fastStatus;
    setState(() => fastStatus = {...st, 'wifiStep': p['wifiStep'], 'wifiNote': p['wifiNote'], 'syncDone': p['syncDone'],
        'syncTotal': p['syncTotal'], 'sync': p['sync']});
    fastFor(fastStatus);  // transfer to back or reopen: off at once
  }

  @override
  void dispose() {
    fast?.cancel();
    super.dispose();
  }
}

class _RecorderPageState extends State<RecorderPage> with FastProgress {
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
  void fastOver() => _load();

  @override
  void initState() {
    super.initState();
    BeanSlowDismissed.load();
    _load();
    _loadAliases();
    // every 2 s; while listening every second, for its line a second
    timer = Timer.periodic(const Duration(seconds: 1), (t) => st['listen'] != null || t.tick.isEven ? _load() : null);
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
  void _stopListening() => Recorder.listen(false).ignore();

  Future<void> _loadAliases() async {
    final al = await RecorderAliases.load();
    if (mounted) setState(() => aliases = al);
  }

  Future<void> _load() async {
    final a = await Recorder.recorder(), b = await Recorder.status();
    if (!mounted) return;
    final now = DateTime.now();
    if (ringingUntil != null && !ringingUntil!.isAfter(now)) ringingUntil = null;
    setState(() { r = a; st = b; });
    fastFor(b);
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
          builder: (_) => Scaffold(appBar: AppBar(title: Text(AppLocalizations.of(context).findRecorders)), body: const FindRecordersPage())))
      .then((_) { _load(); _loadAliases(); });

  Future<void> _call(Future<void> Function() f) async {
    try {
      await f();
    } on PlatformException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
    }
    _load();
  }

  Future<void> _format(String name, int kb, bool force) async {
    final l = AppLocalizations.of(context);
    final Map facts;
    try {
      facts = await prepareBoardAction(context, name, 'format', () async => mounted && r['name'] == name, force: force, account: widget.account);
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
      text = err == 0 ? l.formatCardDone(sizeText((st['hw'] as Map?)?['total_kb'] as num? ?? kb)) : err == -17 && force ? upgradeRequired(l) : formatFailText(l, err);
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
    if (bound == true) await widget.onSource('ble');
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

  String _transferStatus(AppLocalizations l) {
    final count = st['pending'] as int?, bytes = st['pendingBytes'] as num?;
    final sync = syncSpec(st);
    final left = sync.totalKb - sync.doneKb;
    final queue = [
      if (count != null && count >= 0) l.piecesPending(count),
      if (bytes != null && bytes > 0) sizeText((bytes / 1024).ceil()),
    ];
    final lines = [
      if (queue.isNotEmpty) [l.transferQueue, ...queue].join(' · '),
      if (left > 0) [l.transferBacklog, sizeText(left)].join(' · ')
      else if (sync.owedS > 0 || sync.stuckS > 0) beanOwed(l, sync)
      else if (sync.phase == 'synced') l.allSynced,
    ];
    return lines.isEmpty ? l.transferUnknown : lines.join('\n');
  }

  Future<void> _remove(String name, {bool transfer = false}) async {
    final l = AppLocalizations.of(context);
    final choice = await showDialog<String>(context: context, builder: (c) => AlertDialog(
      title: Text(transfer ? l.transferDevice : l.localRemove),
      scrollable: true,
      content: Text([name, if (transfer) _transferStatus(l), transfer ? l.transferBody : l.localBody].join('\n\n')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: Text(l.cancel)),
        if (transfer) ...[
          TextButton(onPressed: () => Navigator.pop(c, 'cleared'), child: Text(l.mediaCleared)),
          TextButton(onPressed: () => Navigator.pop(c, 'replaced'), child: Text(l.mediaReplaced)),
        ] else FilledButton(onPressed: () => Navigator.pop(c, 'local'), child: Text(l.localRemove)),
      ],
    ));
    if (!mounted || choice == null || r['name'] != name) return;
    setState(() => unbinding = true);
    try {
      await _call(() async {
        if (transfer) {
          await Recorder.withoutLink(() => Recorder.release(name, choice));
        }
        await Recorder.localRemove(name);
        await widget.onSource('mic');
      });
    } finally {
      if (mounted) setState(() => unbinding = false);
    }
  }

  Future<void> _unbind(String name, bool linked, bool bean) async {
    final l = AppLocalizations.of(context);
    if (bean || !linked) return _remove(name);
    final Map facts;
    try {
      facts = await prepareBoardAction(context, name, 'unbind', () async => mounted && r['name'] == name,
          account: widget.account, connected: linked, bean: bean, detail: bean ? l.beanUnbindBody :
              [if (!linked) l.unbindAwayBody, if (Platform.isIOS) l.unbindIosForget(name)].join('\n'));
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
        await widget.onSource('mic');
        await releaseHold(name);
      });
    } finally {
      if (mounted) setState(() => unbinding = false);
    }
  }

  void _pauseDone(PlatformException? e) {
    if (e != null && mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(platformText(context, e)), behavior: SnackBarBehavior.floating));
    _load();
  }

  void _askBeanWifi() {
    final l = AppLocalizations.of(context), m = ScaffoldMessenger.of(context);
    _call(() async {
      final r = await Recorder.beanWifi();
      m.clearSnackBars();  // taps in a row: one note, not a queue of the same
      m.showSnackBar(SnackBar(content: Text(beanWifiAskedText(l, r)), behavior: SnackBarBehavior.floating));
    });
  }

  void _askBeanReconnect() {
    final l = AppLocalizations.of(context), m = ScaffoldMessenger.of(context);
    _call(() async {
      final r = await requestBeanSlowReconnect();
      if (r == null) return;
      m.clearSnackBars();
      m.showSnackBar(SnackBar(content: Text(beanSlowReconnectText(l, r)), behavior: SnackBarBehavior.floating));
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context), cs = t.colorScheme, l = AppLocalizations.of(context);
    final name = r['name'] as String?, model = r['model'] as String?;
    final hw = (st['hw'] as Map?) ?? {};
    final fw = (hw['fw'] ?? r['fw']) as String?;
    final recording = st['running'] == true, linked = recording && hw.isNotEmpty;
    final live = st['connected'] == true;  // the link is up (its text is for showing, not for comparing)
    final store = hw['store'] as int?, total = (hw['total_kb'] as num?) ?? 0;
    final free = ((hw['free_kb'] as num?) ?? 0).clamp(0, total);  // never more than there is, whatever it reports
    final battery = hw['battery'] as int?;
    final y = syncSpec(st), syncLive = (st['syncLive'] as num?) ?? 0;
    final syncing = recording && y.reading && y.phase != 'wifi';  // as the top bar's chip
    final dfuState = st['dfu'] ?? r['dfu'], dfu = dfuState == null ? null : nativeText(context, dfuState);
    final listen = st['listen'] as List?;  // listening on this phone: its lines
    final bean = name?.startsWith('D3200-') == true;
    final wifiStep = st['wifiStep'] as Map?, wifi = bean && y.phase == 'wifi' ?
        wifiStepSpec(l, wifiStep, y.doneKb, y.totalKb, android: t.platform == TargetPlatform.android) : null;
    final wifiNote = st['wifiNote'] == null ? null : nativeText(context, st['wifiNote']);
    // how it ended: what the hotspots got first (the last of them may have got nothing, its note), else why it failed
    // Bluetooth not back after it (beanWifiNoBle): what it got, then that
    // said with what Wi-Fi got: BLE not back, or the app left for the background (the transfer ended for that)
    final said = const ['beanWifiNoBle', 'beanWifiLeft'].contains((st['wifiNote'] as Map?)?['code']);
    final wifiEnd = const ['all', 'part'].contains(wifiStep?['end'])
        ? [wifiEndText(l, wifiStep), if (said) wifiNote].join(' · ') : wifiNote ?? wifiEndText(l, wifiStep);
    final fetching = syncing || wifi != null;  // from a fast transfer's tap to Bluetooth back too: unbinding then strands the bean's hotspot

    // connection chip: what the link is doing, in one colour
    final (String chip, Color chipColor, IconData chipIcon) = !recording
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
    final offline = linked && card == null ? offlineText(l, hw['model'] ?? model, free, total) : null;  // a small flash: time, not MB
    final (String cardValue, String? cardSub) = !linked ? ('—', null) : card != null ? (card.tile, card.sub)
        : offline != null ? (offline, l.offlineLeft) : (sizeText(free), l.cardFreeOf(sizeText(total)));

    final small = t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final add = FilledButton.icon(
        onPressed: unbinding ? null : _add, icon: const Icon(Icons.add_rounded), label: Text(name == null ? l.addRecorder : l.addAgain),
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)));
    if (name == null) {
      return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
        heroCard(context, icon: Icons.mic_external_on_rounded, title: l.notBound, chips: [stateChip(l.notBound, cs.outline, Icons.link_off_rounded)],
            help: helpButton(context, l.howItRecords, [l.recorderUnboundHelp])),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(l.recorderUnboundShort, style: small),
        ),
        add,
        const SizedBox(height: 10),
        OutlinedButton.icon(
            onPressed: _openFindPage, icon: const Icon(Icons.radar_rounded), label: Text(l.findRecorders),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48))),
        if (widget.onDevices != null)
          TextButton.icon(
              onPressed: widget.onDevices, icon: const Icon(Icons.devices_other_rounded), label: Text(l.otherDevices),
              style: TextButton.styleFrom(minimumSize: const Size.fromHeight(48))),
      ]);
    }
    final pausedMin = pauseLeftMin(st);
    final alias = aliases[name];
    final now = DateTime.now();
    final findRem = ringingUntil != null && ringingUntil!.isAfter(now) ? ringingUntil!.difference(now).inSeconds + 1 : 0;

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
        // the device
        heroCard(context, icon: Icons.mic_external_on_rounded, title: RecorderAliases.display(aliases, name), chips: [
          r['kicked'] == true ? stateChip(l.kickedChip, cs.error, Icons.link_off_rounded) : stateChip(chip, chipColor, chipIcon),
          if (alias != null) Chip(label: Text(name), visualDensity: VisualDensity.compact),
          if (model != null) Chip(label: Text(model), visualDensity: VisualDensity.compact),
        ], help: helpButton(context, l.howItRecords, [if (r['kicked'] == true) l.kickedHelp, bean ? l.beanRecorderHelp : l.recorderHelp])),
        if (r['kicked'] == true) ...[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text('${l.kickedShort}${Platform.isIOS ? l.kickedIosForget(name) : ''}', style: small),
          ),
          add,
        ],
        if (r['kicked'] != true && !bean)
          BleRepairBanner(
            status: st,
            boundName: name,
            busy: repairing,
            margin: const EdgeInsets.only(top: 12),
            onRepair: _repair,
          ),
        // pause
        if (bean)
          section(l.beanControls, BeanControls(connected: live && hw['name'] == name, recording: hw['recording'] == true,
              noStorage: beanNoStorage(hw), pausedMin: pausedMin, onDone: _pauseDone), [l.beanRecorderHelp])
        else section(l.pauseRecording, Row(children: [
          Expanded(child: Text(!linked ? l.pauseNeedsLink : pausedMin > 0 ? l.pausedResumesIn(pausedMin) : l.recordingNow)),
          if (linked) PauseButton(paused: pausedMin > 0, onDone: _pauseDone, labels: true),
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
                fraction: linked && total > 0 ? free / total : 0,  // the space left, as the text
                help: card != null ? [card.help] : [if (offline != null) l.offlineHelp(offline), l.cardHelp,
                  if (linked) l.cardSize(sizeText(free), sizeText(total))]),
          ]),
        ),
        if (live && !bean && const {'blank','ok'}.contains(hw['card']) && (hw['card_kb'] as num? ?? 0) > 0)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: OutlinedButton.icon(
                onPressed: () => _format(name, (hw['card_kb'] as num).toInt(), hw['card'] == 'ok'),
                icon: const Icon(Icons.sd_card_alert_rounded), label: Text(l.formatCard),
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48))),
          ),
        // offline sync
        section(l.offlineSync, Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (bean)
            BeanSlowBanner(
              status: st,
              margin: const EdgeInsets.only(bottom: 10),
              onWifi: live && wifi == null ? _askBeanWifi : null,
              onReconnect: live && wifi == null && st['dfuBusy'] != true ? _askBeanReconnect : null,
            ),
          if (wifi != null) ...[  // a Wi-Fi fast transfer from the tap to Bluetooth back: each step, the bytes real ones only
            Row(children: [
              Icon(Icons.wifi_rounded, color: cs.tertiary),
              const SizedBox(width: 8),
              Expanded(child: Text(wifi.text, style: t.textTheme.bodyLarge)),
              if (wifi.bytes != null)
                Text(wifi.bytes!,  // tabular: the label does not shift as the digits change every 0.05 s
                    style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
            const SizedBox(height: 10),
            // how long a step before the transfer takes is not known: no made-up share, only the transfer's bytes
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
              if (y.totalKb > 0)  // else a bean's file read from behind: its length in time, below
                Text(progressText(y.doneKb, y.totalKb),  // tabular: the label does not shift as the digits change
                    style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
            const SizedBox(height: 10),
            LinearProgressIndicator(value: y.totalKb > 0 ? y.doneKb / y.totalKb : null, minHeight: 8, borderRadius: BorderRadius.circular(4)),
            const SizedBox(height: 6),
            Text(y.totalKb == 0 ? beanOwed(l, y) : bean ? l.beanSyncHelp : live ? l.syncLiveHelp : l.syncFirstHelp(sizeText(syncLive)),
                style: t.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
          ] else if (recording && (y.owedS > 0 || y.phase == 'stuck'))  // held back, or what the bean would not give: as the chip
            Row(children: [
              Icon(Icons.cloud_sync_rounded, color: Colors.amber.shade700),
              const SizedBox(width: 8),
              Expanded(child: Text(beanOwed(l, y))),
            ])
          else
            Row(children: [
              Icon(st['lastSync'] != null ? Icons.check_circle_rounded : Icons.cloud_sync_rounded,
                  color: st['lastSync'] != null ? Colors.green.shade600 : cs.outline),
              const SizedBox(width: 8),
              Expanded(child: Text(st['lastSync'] == null ? l.syncIdleHelp : nativeText(context, st['lastSync']))),
            ]),
        ]), [bean ? l.beanSyncMore : l.syncHelp]),
        // firmware and binding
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
            FirmwareTile(name: name, model: model, fw: fw, dfu: dfu, dfuBusy: st['dfuBusy'] == true),
            const Divider(height: 20),
            // listening on this phone (Listen.swift, Listen.kt): off again when this is folded or the page left
            ExpansionTile(
              controller: diagnostics,
              key: const PageStorageKey('diagnostics'),  // still open after scrolling away and back, listening with it
              tilePadding: EdgeInsets.zero,
              shape: const Border(),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              leading: const Icon(Icons.troubleshoot_rounded),
              title: Text(l.diagnostics),
              subtitle: Text(l.diagnosticsSub, style: t.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),  // as a ListTile's
              onExpansionChanged: (open) => open ? null : _call(() => Recorder.listen(false)),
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
                  // while it folds away the switch still takes a tap: off only, or it would play on out of sight
                  onChanged: linked || listen != null
                      ? (v) { if (!v || diagnostics.isExpanded) _call(() => Recorder.listen(v)); }
                      : null,
                ),
                if (listen != null) ListenLines(lines: listen),
              ],
            ),
            const Divider(height: 20),
          ],
          // #431: the bean's Wi-Fi fast transfer, by hand
          if (bean && const [TargetPlatform.iOS, TargetPlatform.android].contains(t.platform)) ...[  // the tests' too
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.wifi_rounded),
              title: Text(l.beanWifi),
              subtitle: Text((wifiStep?['step'] == 'done' ? wifiEnd : wifiNote) ?? l.beanWifiSub),
              onTap: live && wifi == null ? _askBeanWifi : null,
            ),
            const Divider(height: 20),
          ],
          if (!bean) ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.phonelink_erase),
            title: Text(l.localRemove),
            subtitle: Text(l.localBody),
            onTap: unbinding ? null : () => _remove(name),
          ),
          if (bean || live) ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.link_off_rounded, color: bean && fetching ? cs.outline : cs.error),
            title: Text(l.unbind, style: TextStyle(color: bean && fetching ? cs.outline : cs.error)),
            subtitle: Text(bean ? (fetching ? l.beanUnbindAfterSync : l.beanUnbindSub) : l.unbindSub),
            onTap: (bean && fetching) || unbinding ? null : () => _unbind(name, live, bean),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.swap_horiz),
            title: Text(l.transferDevice),
            onTap: unbinding || fetching ? null : () => _remove(name, transfer: true),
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
