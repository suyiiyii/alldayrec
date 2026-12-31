import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'l10n/app_localizations.dart';

String incomingMessage(AppLocalizations l, {required bool failed, required bool saved}) {
  if (failed) return saved ? l.incomingPartial : l.incomingFailed;
  return saved ? l.incomingSaved : '';
}

/// Native providers publish `<UUID>-<name>` with a same-directory rename.
/// Signed-out callers see only unclaimed files. Older connections are
/// represented by a count until the user explicitly moves their files.
Future<List<SharedAudio>> pendingAudio(Directory inbox, String? scope) async {
  if (!await inbox.exists()) return [];
  final folder = scope == null ? inbox : Directory('${inbox.path}/$scope');
  Future<List<File>> files(Directory dir) async => !await dir.exists()
      ? []
      : dir
            .list(followLinks: false)
            .where((f) => f is File && RegExp(r'^[0-9a-fA-F-]{36}-.+').hasMatch(f.uri.pathSegments.last))
            .cast<File>()
            .toList();
  if (scope != null) {
    for (final file in await files(inbox)) {
      await folder.create();
      await file.rename('${folder.path}/${file.uri.pathSegments.last}');
    }
  }
  final items = <SharedAudio>[];
  for (final file in await files(folder)) {
    final item = SharedAudio(file);
    await item.restore();
    items.add(item);
  }
  items.sort((a, b) => a.name.compareTo(b.name));
  if (scope != null) {
    await for (final old in inbox.list(followLinks: false)) {
      if (old is! Directory || old.path == folder.path) continue;
      for (final file in await files(old)) {
        items.add(SharedAudio(file, destination: folder));
      }
    }
  }
  return items;
}

class SharedAudio {
  final File file;
  final Directory? destination;
  SharedAudio(this.file, {this.destination});
  bool get previous => destination != null;
  String get name => previous ? '' : file.uri.pathSegments.last.substring(37);
  String get _id => file.uri.pathSegments.last.substring(0, 36);
  File get _checkpoint => File('${file.parent.path}/.$_id');
  int? start, _end;

  bool get accepted => _end != null;

  Future<SharedAudio> transfer() async {
    final target = destination!;
    await target.create();
    final next = SharedAudio(File('${target.path}/${file.uri.pathSegments.last}'));
    if (await next.file.exists()) throw const FileSystemException('Duplicate pending file');
    // A previous server's receipt cannot acknowledge this connection's upload.
    if (await next._checkpoint.exists()) await next._checkpoint.delete();
    await file.rename(next.file.path);
    if (await _checkpoint.exists()) await _checkpoint.delete();
    return next;
  }

  Future<void> restore() async {
    if (!await _checkpoint.exists()) return;
    try {
      final state = jsonDecode(utf8.decode(await _checkpoint.readAsBytes()));
      if (state case {'start': int at, 'end': final end}) {
        if (at < 0 || at > 8640000000000000 || (end != null && (end is! int || end <= at))) return;
        start = at;
        _end = end as int?;
      }
    } on FormatException {
      // An interrupted or malformed checkpoint must not hide any audio.
    } on FileSystemException {
      // A concurrent completion can remove the checkpoint during a scan.
    }
  }

  Future<void> _save() async {
    final part = File('${_checkpoint.path}.tmp');
    await part.writeAsString(jsonEncode({'start': start, 'end': _end}), flush: true);
    await part.rename(_checkpoint.path);
  }

  Future<void> remove() async {
    await file.delete();
    if (await _checkpoint.exists()) await _checkpoint.delete();
  }

  /// Same independent batch as the web import page. Persist the chosen time
  /// before the first POST and retry only the end marker once audio is accepted.
  Future<void> upload(String server, String Function() credential, int at, bool Function() current) async {
    if (previous) throw StateError('Confirm the transfer before uploading');
    const idle = Duration(minutes: 5);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    final batch = 'import-$_id';
    Future<Map> post(String path, {Map? body, bool audio = false}) async {
      if (!current()) throw StateError('Session changed');
      final req = await client.postUrl(Uri.parse('$server/api/$path'));
      if (!current()) throw StateError('Session changed');
      req.followRedirects = false;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${credential()}');
      if (audio) {
        req.contentLength = await file.length();
        req.headers.contentType = ContentType.binary;
        // Bound each backpressured write, not the duration of the whole file.
        await for (final chunk in file.openRead().timeout(idle)) {
          if (!current()) throw StateError('Session changed');
          req.add(chunk);
          await req.flush().timeout(idle);
        }
      } else if (body != null) {
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(jsonEncode(body)));
      }
      final response = await req.close().timeout(idle);
      final data = await response.timeout(idle).transform(utf8.decoder).join();
      if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}');
      return jsonDecode(data) as Map;
    }

    try {
      if (!accepted) {
        start = at;
        await _save();
        final reserved = await post('import-batches', body: {'batch': batch, 'request_id': _id});
        if (reserved['batch'] != batch) throw const FormatException();
        final result = await post('chunks?device=$batch&start=$start', audio: true);
        final seconds = result['seconds'] as num;
        if (seconds <= 0) throw const FormatException();
        _end = start! + (seconds * 1000).round();
        await _save();
      }
      final done = await post('chunks/end?device=$batch&t=$_end');
      if (done['ok'] != true) throw const FormatException();
      await remove();
    } finally {
      client.close(force: true);
    }
  }
}

class SharedAudioPage extends StatefulWidget {
  final ValueNotifier<List<SharedAudio>> items;
  final String server;
  final String Function() credential;
  final bool Function() current;
  const SharedAudioPage({
    super.key,
    required this.items,
    required this.server,
    required this.credential,
    required this.current,
  });

  @override
  State<SharedAudioPage> createState() => _SharedAudioPageState();
}

class _SharedAudioPageState extends State<SharedAudioPage> {
  String? busy, failed;

  Future<void> _transfer(List<SharedAudio> previous) async {
    final l = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.transferAudio),
        content: Text('${l.transferConfirm(previous.length)}\n${widget.server}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.transferAudio)),
        ],
      ),
    );
    if (!mounted || confirmed != true || !widget.current()) return;
    setState(() => busy = 'transfer');
    try {
      for (final item in previous) {
        if (!widget.current()) return;
        final next = await item.transfer();
        if (!mounted || !widget.current()) return;
        widget.items.value = [for (final entry in widget.items.value) entry.file.path == item.file.path ? next : entry];
      }
    } on FileSystemException {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(l.transferFailed)));
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  Future<void> _import(SharedAudio item) async {
    final l = AppLocalizations.of(context);
    var at = item.start;
    if (!item.accepted || at == null) {
      final now = DateTime.now();
      final saved = at == null ? now : DateTime.fromMillisecondsSinceEpoch(at);
      final initial = saved.isAfter(now) ? now : saved;
      final day = await showDatePicker(
        context: context,
        helpText: l.audioStart,
        firstDate: DateTime(1970),
        lastDate: now,
        initialDate: initial,
      );
      if (!mounted || day == null) return;
      final time = await showTimePicker(
        context: context,
        helpText: l.audioStart,
        initialTime: TimeOfDay.fromDateTime(initial),
      );
      if (!mounted || time == null) return;
      at = DateTime(day.year, day.month, day.day, time.hour, time.minute).millisecondsSinceEpoch;
    }
    if (!mounted || !widget.current()) return;
    final when = DateFormat.yMd(l.localeName).add_Hm().format(DateTime.fromMillisecondsSinceEpoch(at));
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.importToAccount),
        content: Text('${item.name}\n$when\n${widget.server}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.importRecordings)),
        ],
      ),
    );
    if (!mounted || confirmed != true || !widget.current()) return;
    setState(() {
      busy = item.file.path;
      failed = null;
    });
    try {
      await item.upload(widget.server, widget.credential, at, widget.current);
      if (!mounted) return;
      _removed(item);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(l.audioImported)));
    } on Object {
      if (mounted) setState(() => failed = item.file.path);
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  void _removed(SharedAudio item) {
    widget.items.value = widget.items.value.where((x) => x.file.path != item.file.path).toList();
    if (widget.items.value.isEmpty) Navigator.pop(context);
  }

  Future<void> _discard(SharedAudio item) async {
    final l = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.removeCopy),
        content: Text(l.removeCopyConfirm),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
          TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l.removeCopy)),
        ],
      ),
    );
    if (!mounted || confirmed != true || !widget.current()) return;
    await item.remove();
    if (mounted) _removed(item);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return PopScope(
      canPop: busy == null,
      child: Scaffold(
        appBar: AppBar(title: Text(l.pendingAudio)),
        body: ValueListenableBuilder(
          valueListenable: widget.items,
          builder: (_, items, _) {
            final previous = items.where((item) => item.previous).toList();
            return ListView(
              padding: const EdgeInsets.all(12),
              children: [
                if (previous.isNotEmpty)
                  Card.outlined(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(l.previousAudio(previous.length), style: Theme.of(context).textTheme.titleMedium),
                          const SizedBox(height: 8),
                          if (busy == 'transfer')
                            const LinearProgressIndicator()
                          else
                            OutlinedButton(
                              onPressed: busy == null ? () => _transfer(previous) : null,
                              child: Text(l.transferAudio),
                            ),
                        ],
                      ),
                    ),
                  ),
                for (final item in items.where((item) => !item.previous))
                  Card.filled(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(item.name, style: Theme.of(context).textTheme.titleMedium),
                          const SizedBox(height: 12),
                          if (failed == item.file.path)
                            Text(l.importFailed, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                          if (busy == item.file.path)
                            const LinearProgressIndicator()
                          else
                            Wrap(
                              spacing: 8,
                              children: [
                                FilledButton.icon(
                                  onPressed: busy == null ? () => _import(item) : null,
                                  icon: const Icon(Icons.file_upload_outlined),
                                  label: Text(failed == item.file.path ? l.retry : l.importToAccount),
                                ),
                                TextButton(
                                  onPressed: busy == null ? () => _discard(item) : null,
                                  child: Text(l.removeCopy),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}
