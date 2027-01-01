import 'package:flutter/material.dart';

import 'recorder.dart';
import 'l10n/app_localizations.dart';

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
  // Uri.parse escapes raw spaces and removes dot segments. Check the original path first.
  if (url == null || RegExp(r'[\x00-\x20\\\x7f]').hasMatch(url)) return false;
  final rawPath = RegExp(r'^[^:]+://[^/?#]*([^?#]*)').firstMatch(url)?.group(1);
  final u = Uri.tryParse(url), s = Uri.tryParse(server);
  if (u == null || s == null || u.userInfo.isNotEmpty || u.host.isEmpty ||
      (u.scheme != 'https' && u.scheme != 'http') || !sameOrigin(url, server)) {
    return false;
  }
  if (s.userInfo.isNotEmpty || rawPath == null || (rawPath.isNotEmpty && !localPath(rawPath))) return false;
  final base = s.path.replaceFirst(RegExp(r'/+$'), '');
  return u.path == base || (u.path.startsWith('$base/') && localPath(u.path.substring(base.length)));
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
    final raw = path.split(RegExp('[?#]')).first;
    if (RegExp(r'%(?:2f|5c|25)', caseSensitive: false).hasMatch(raw)) return false;
    final decoded = Uri.decodeComponent(raw);
    return !RegExp(r'[\x00-\x1f\x7f\u0085\u2028\u2029]|%[0-9a-fA-F]{2}|^/[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(decoded) &&
        !decoded.startsWith('//') && !decoded.contains('\\') && !decoded.split('/').contains('..');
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

  Map<String, String> toJson() => {
    'title': title, 'path': path,
    if (icons.containsValue(icon)) 'icon': icons.keys.firstWhere((k) => icons[k] == icon),
  };

  Widget tile(BuildContext context, void Function(String, String) open) => ListTile(
    leading: Icon(icon), title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
    trailing: Icon(Icons.chevron_right_rounded, color: Theme.of(context).colorScheme.onSurfaceVariant),
    onTap: () => open(title, path),
  );

  static const icons = {
      'tune': Icons.tune, 'sparkles': Icons.auto_awesome_outlined, 'mic': Icons.mic_none,
      'shield': Icons.shield_outlined, 'download': Icons.download_outlined, 'bell': Icons.notifications_none,
      'search': Icons.search, 'history': Icons.history, 'bolt': Icons.bolt, 'terminal': Icons.terminal,
      'star': Icons.star_outline, 'settings': Icons.settings_outlined,
      'help': Icons.help_outline, 'info': Icons.info_outline,
      'devices': Icons.devices, 'calendar': Icons.calendar_month_outlined,
      'link': Icons.link, 'folder': Icons.folder_outlined,
    };
  static List<ServerEntry> parse(Object? list) {
    final seen = <String>{};
    final entries = <ServerEntry>[];
    if (list is List) {
      for (final item in list.whereType<Map>()) {
        final title = nonempty(item['title']), path = item['path'];
        final id = nonempty(item['id']);
        if (UiLayout.fixed.contains(id) || reservedTitle(title)) continue;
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

String _labelKey(String value) =>
    value.toLowerCase().replaceAll(RegExp(r'[\s\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufeff]'), '');

final _reservedLabels = {
  for (final locale in AppLocalizations.supportedLocales)
    for (final l in [lookupAppLocalizations(locale)])
      for (final label in [
        l.tabMe, l.account, l.connectServer, l.signOut, l.recorder, l.settings,
        l.permissions, l.phoneRecording, l.versionAndLicenses, l.privacyPolicy,
        l.interfaceTitle, l.appInterface, l.webInterface, l.backToApp,
      ]) _labelKey(label),
  '录音来源','recordingsource','录音设备','系统权限','隐私说明','版本与许可','连接服务器','退出登录',
};

bool reservedTitle(String? title) => title != null && _reservedLabels.contains(_labelKey(title));

class UiItem {
  final String id;
  final String? zh, en, path, icon;
  final bool hidden;
  const UiItem(this.id, {this.zh, this.en, this.path, this.icon, this.hidden = false});

  String label(BuildContext context, [String fallback = '']) =>
      (Localizations.localeOf(context).languageCode == 'zh' ? zh : en) ?? en ?? zh ?? fallback;

  Map<String, Object> toJson() => {
    'id': id,
    if (zh != null || en != null) 'title': {'zh': ?zh, 'en': ?en},
    'icon': ?icon, 'path': ?path, if (hidden) 'hidden': true,
  };

  static Map<String, UiItem> parse(Object? list, String server, {Set<String>? ids}) {
    final result = <String, UiItem>{};
    if (list is! List) return result;
    for (final row in list.whereType<Map>()) {
      final id = row['id'], title = row['title'], path = row['path'];
      final tab = ids == null;
      if (id is! String || result.containsKey(id)) continue;
      if (tab ? id == 'me' || !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(id) : !ids.contains(id)) continue;
      if (!tab && row.containsKey('hidden') && row['hidden'] is! bool) continue;
      if ((tab || row.containsKey('path')) && !uiPath(path, server)) continue;
      String? en, zh;
      if (tab || row.containsKey('title')) {
        if (title is! Map) continue;
        en = nonempty(title['en']);
        zh = nonempty(title['zh']);
        if (en == null && zh == null || title.containsKey('zh') && zh == null ||
            title.containsKey('en') && en == null || reservedTitle(en) || reservedTitle(zh)) {
          continue;
        }
      }
      result[id] = UiItem(id, en: en, zh: zh, path: path as String?,
          hidden: !tab && row['hidden'] == true, icon: tab && ServerEntry.icons.containsKey(row['icon']) ? row['icon'] : null);
      if (tab && result.length == 4) break;
    }
    return result;
  }
}

bool uiPath(Object? path, String server) => path is String && localPath(path) &&
    strictOrigin(server.replaceFirst(RegExp(r'/+$'), '') + path, server);

class UiLayout {
  static const meIds = {'upload', 'todos', 'saved', 'incoming', 'import'};
  static const settingsIds = {'copies','language','lock_screen_talk','terms','connect_ai','audio_retention',
    'clear_voiceprints','check_update','terms_of_service','progress'};
  static const fixed = {...meIds,...settingsIds,'account','connect','logout','source','recorder',
    'settings','permissions','phone_recording','version_licenses','privacy','interface'};
  final List<UiItem> tabs;
  final Map<String, UiItem> me, settings;
  final String? fullscreen;
  final bool preferWeb;
  final List<int?> retention;
  const UiLayout({this.tabs = const [], this.me = const {}, this.settings = const {},
      this.fullscreen, this.preferWeb = false, this.retention = const []});

  factory UiLayout.parse(Map data, String server) {
    final full = data['fullscreen_web'], options = data['audio_retention_options'];
    final path = full is Map ? full['path'] : null;
    return UiLayout(
      tabs: UiItem.parse(data['tabs'], server).values.toList(),
      me: UiItem.parse(data['me_items'], server, ids: meIds),
      settings: UiItem.parse(data['settings_items'], server, ids: settingsIds),
      fullscreen: uiPath(path, server) ? path as String : null,
      preferWeb: data['ui_mode'] == 'web',
      retention: <int?>{if (options is List) for (final d in options)
        if (d == null || d is int && d >= 0 && d <= 36500) d as int?}.toList(),
    );
  }

  List<int?> orderedDays(List<int?> allowed) {
    final order = retention.isEmpty ? const <int?>[null,90,30,0] : retention;
    if (allowed.isEmpty) return order;
    return {...order.where(allowed.contains), ...allowed}.toList();
  }

  Map<String, Object> toJson() => {
    'tabs': tabs, 'me_items': me.values.toList(), 'settings_items': settings.values.toList(),
    'audio_retention_options': retention, 'ui_mode': preferWeb ? 'web' : 'app',
    if (fullscreen != null) 'fullscreen_web': {'path':fullscreen},
  };
}
