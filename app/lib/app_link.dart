/// Where a Live Activity tap should take the app: alldayrec://live (the live page), alldayrec://device (the recorder
/// page) or alldayrec://upload (the upload page). Anything else is ignored.
enum AppLink { live, device, upload }

AppLink? appLinkTarget(String? raw) {
  final uri = Uri.tryParse(raw ?? '');
  if (uri == null || uri.scheme != 'alldayrec' || !uri.hasAuthority) return null;
  return switch (uri.host.toLowerCase()) {
    'live' => AppLink.live,
    'device' => AppLink.device,
    'upload' => AppLink.upload,
    _ => null,
  };
}
