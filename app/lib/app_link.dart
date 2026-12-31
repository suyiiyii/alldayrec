/// Where a Live Activity, home widget, or silent live-summary notification tap should take the app:
/// `alldayrec://live` (the live page), `alldayrec://device` (the recorder page),
/// `alldayrec://upload` (the upload page), `alldayrec://conversation/<id>` (conversation detail),
/// or `alldayrec://widget/toggle` (toggle recording for the active source).
/// Anything else is ignored.
enum AppLink { live, device, upload, conversation, widgetToggle }

final _safeConversationId = RegExp(r'^[A-Za-z0-9._-]+$');

/// Extracts the validated conversation ID from `alldayrec://conversation/<id>`, or null.
String? appLinkConversationId(String? raw) {
  final uri = Uri.tryParse(raw ?? '');
  if (uri == null || uri.scheme.toLowerCase() != 'alldayrec' || !uri.hasAuthority) return null;
  if (uri.host.toLowerCase() != 'conversation') return null;
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList(growable: false);
  if (segments.length != 1) return null;
  final id = segments.first;
  if (id == '.' || id == '..' || !_safeConversationId.hasMatch(id)) return null;
  return id;
}

AppLink? appLinkTarget(String? raw) {
  final uri = Uri.tryParse(raw ?? '');
  if (uri == null || uri.scheme.toLowerCase() != 'alldayrec' || !uri.hasAuthority) return null;
  return switch (uri.host.toLowerCase()) {
    'live' => AppLink.live,
    'device' => AppLink.device,
    'upload' => AppLink.upload,
    'conversation' => appLinkConversationId(raw) != null ? AppLink.conversation : null,
    'widget' => uri.pathSegments.where((s) => s.isNotEmpty).length == 1 &&
            uri.pathSegments.where((s) => s.isNotEmpty).first.toLowerCase() == 'toggle'
        ? AppLink.widgetToggle
        : null,
    _ => null,
  };
}
