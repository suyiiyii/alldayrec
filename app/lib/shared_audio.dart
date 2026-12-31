import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'l10n/app_localizations.dart';

/// Native providers publish `<UUID>-<name>` with a same-directory rename.
/// Before login files stay unclaimed. Once claimed they never follow an
/// account switch. Interrupted copies and checkpoints are not audio.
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
  return items..sort((a, b) => a.name.compareTo(b.name));
}

class SharedAudio {
  final File file;
  SharedAudio(this.file);
  String get name => file.uri.pathSegments.last.substring(37);
  String get _id => file.uri.pathSegments.last.substring(0, 36);
  File get _checkpoint => File('${file.parent.path}/.$_id');
  int? start, _end;

  Future<void> restore() async {
    if (!await _checkpoint.exists()) return;
    final state = jsonDecode(await _checkpoint.readAsString()) as Map;
    start = state['start'] as int;
    _end = state['end'] as int?;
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
  Future<void> upload(String server, String credential, int at, bool Function() current) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    final batch = 'import-$_id';
    Future<Map> post(String path, {Map? body, bool audio = false}) async {
      if (!current()) throw StateError('Session changed');
      final req = await client.postUrl(Uri.parse('$server/api/$path'));
      if (!current()) throw StateError('Session changed');
      req.followRedirects = false;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $credential');
      if (audio) {
        req.contentLength = await file.length();
        req.headers.contentType = ContentType.binary;
        await req.addStream(file.openRead()).timeout(const Duration(minutes: 5));
      } else if (body != null) {
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(jsonEncode(body)));
      }
      final response = await req.close().timeout(const Duration(minutes: 5));
      final data = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}');
      return jsonDecode(data) as Map;
    }

    try {
      start ??= at;
      await _save();
      if (_end == null) {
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
  final String server, credential;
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

  Future<void> _import(SharedAudio item) async {
    final l = AppLocalizations.of(context);
    var at = item.start;
    if (at == null) {
      final now = DateTime.now();
      final day = await showDatePicker(
        context: context,
        helpText: l.audioStart,
        firstDate: DateTime(1970),
        lastDate: now,
        initialDate: now,
      );
      if (!mounted || day == null) return;
      final time = await showTimePicker(context: context, helpText: l.audioStart, initialTime: TimeOfDay.now());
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
          builder: (_, items, _) => ListView(
            padding: const EdgeInsets.all(12),
            children: [
              for (final item in items)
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
          ),
        ),
      ),
    );
  }
}
