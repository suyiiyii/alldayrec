import 'package:flutter/material.dart';

import 'recorder.dart';

/// Whether [url] is a page of [server] itself: scheme, host and port the same. Only such a page gets the AllDayRec bridge
/// and the microphone, and the WebViews go nowhere else (App Store age rating: no unrestricted web access).
/// One more: a server given as http://H whose pages are at https://H (it redirects there), on 443 or the server's port.
/// Who trusts http://H already trusts what answers for H; other hosts and ports stay out.
bool sameOrigin(String? url, String server) {
  final u = Uri.tryParse(url ?? ''), s = Uri.tryParse(server);
  if (u == null || s == null || u.host.isEmpty || u.host != s.host) return false;
  if (u.scheme == s.scheme) return u.port == s.port;
  return s.scheme == 'http' && u.scheme == 'https' && (u.port == 443 || u.port == s.port);
}

bool strictOrigin(String? url, String server) {
  final u = Uri.tryParse(url ?? ''), s = Uri.tryParse(server);
  if (u == null || s == null || u.userInfo.isNotEmpty || u.host.isEmpty ||
      (u.scheme != 'https' && u.scheme != 'http') || !sameOrigin(url, server)) {
    return false;
  }
  if (s.userInfo.isNotEmpty || url!.contains('\\') || RegExp(r'%(?:2f|5c|25)', caseSensitive: false).hasMatch(u.path)) return false;
  final base = s.path.replaceFirst(RegExp(r'/+$'), '');
  return base.isEmpty || u.path == base || u.path.startsWith('$base/');
}

bool webUrl(String? value) {
  if (value == null || RegExp(r'[\x00-\x20\\\x7f]').hasMatch(value)) return false;
  final u = Uri.tryParse(value);
  return u != null && u.userInfo.isEmpty && u.host.isNotEmpty && (u.scheme == 'https' || u.scheme == 'http');
}

bool localPath(String path) {
  if (RegExp(r'^/[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(path)) return false;
  if (!path.startsWith('/') || path.startsWith('//') || RegExp(r'[\x00-\x20\\\x7f]').hasMatch(path)) return false;
  final u = Uri.tryParse(path);
  if (u == null || u.hasScheme || u.hasAuthority) return false;
  try {
    final decoded = Uri.decodeComponent(path.split(RegExp('[?#]')).first);
    return !decoded.startsWith('//') && !decoded.contains('\\') && !decoded.split('/').contains('..');
  } on FormatException {
    return false;
  } on ArgumentError {
    return false;
  }
}

String? nonempty(Object? value) => value is String && value.trim().isNotEmpty ? value.trim() : null;

class ServerEntry {
  final String title, path;
  final IconData icon;
  const ServerEntry(this.title, this.path, this.icon);

  Widget tile(BuildContext context, void Function(String, String) open) => ListTile(
    leading: Icon(icon), title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
    trailing: Icon(Icons.chevron_right_rounded, color: Theme.of(context).colorScheme.onSurfaceVariant),
    onTap: () => open(title, path),
  );

  static List<ServerEntry> parse(Object? list) {
    const icons = {
      'tune': Icons.tune, 'sparkles': Icons.auto_awesome_outlined, 'mic': Icons.mic_none,
      'shield': Icons.shield_outlined, 'download': Icons.download_outlined, 'bell': Icons.notifications_none,
      'search': Icons.search, 'history': Icons.history, 'bolt': Icons.bolt, 'terminal': Icons.terminal,
      'star': Icons.star_outline, 'settings': Icons.settings_outlined,
      'help': Icons.help_outline, 'info': Icons.info_outline,
      'devices': Icons.devices, 'calendar': Icons.calendar_month_outlined,
      'link': Icons.link, 'folder': Icons.folder_outlined,
    };
    final seen = <String>{};
    final entries = <ServerEntry>[];
    if (list is List) {
      for (final item in list.whereType<Map>()) {
        final title = nonempty(item['title']), path = item['path'];
        final id = nonempty(item['id']);
        if (title != null && path is String && localPath(path) && seen.add(id ?? path)) {
          entries.add(ServerEntry(title, path, icons[item['icon']] ?? Icons.language));
        }
      }
    }
    return entries;
  }
}

class UpdateNotice {
  final String title, body, minimum;
  final String? url;
  const UpdateNotice(this.title, this.body, this.url, this.minimum);

  static UpdateNotice? parse(Object? item) {
    if (item is! Map) return null;
    final title = nonempty(item['title']), body = nonempty(item['body']);
    final url = nonempty(item['url']), minimum = nonempty(item['min_version']);
    if (title == null || body == null || minimum == null || !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(minimum)) {
      return null;
    }
    return UpdateNotice(title, body, webUrl(url) ? url : null, minimum);
  }

  bool applies(String installed) {
    List<int>? version(String s) {
      if (!RegExp(r'^\d+\.\d+\.\d+(?:\+\d+)?$').hasMatch(s)) return null;
      return s.split('+').first.split('.').map((n) => int.tryParse(n) ?? -1).toList();
    }
    final a = version(installed), b = version(minimum);
    if (a == null || b == null || a.contains(-1) || b.contains(-1)) return false;
    for (var i = 0; i < 3; i++) {
      if (a[i] != b[i]) return a[i] < b[i];
    }
    return false;
  }
}

class ClientExtensions {
  final List<ServerEntry> me, settings;
  final UpdateNotice? notice;
  const ClientExtensions({this.me = const [], this.settings = const [], this.notice});

  factory ClientExtensions.parse(Map data) => ClientExtensions(
    me: ServerEntry.parse(data['me_entries']),
    settings: ServerEntry.parse(data['settings_entries']),
    notice: UpdateNotice.parse(data['app_update_notice']),
  );
}

class NoticeTile extends StatelessWidget {
  final UpdateNotice notice;
  final VoidCallback onClose;
  const NoticeTile(this.notice, this.onClose, {super.key});
  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.secondaryContainer,
    child: ListTile(
      leading: const Icon(Icons.system_update_outlined),
      title: Text(notice.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(notice.body, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: CloseButton(onPressed: onClose),
      onTap: notice.url == null ? null : () => Recorder.open(notice.url!).ignore(),
    ),
  );
}
