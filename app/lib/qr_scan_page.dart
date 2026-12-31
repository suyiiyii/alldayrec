import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

import 'l10n/app_localizations.dart';

/// The web page's "连接手机" QR is the web app's URL with the token, `<server>/?token=<token>` (a phone camera opens it
/// signed in): {'server', 'token'} (server keeps a path prefix, drops the trailing `/`), or null for anything else.
/// The token may be empty: a server without auth.
Map<String, String>? parseSignInQr(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https')) || uri.host.isEmpty) return null;
  final String? token;
  try {
    token = uri.queryParameters['token'];
  } on FormatException {  // a broken %-escape
    return null;
  }
  if (token == null) return null;
  final path = uri.path.endsWith('/') ? uri.path.substring(0, uri.path.length - 1) : uri.path;
  return {'server': '${uri.scheme}://${uri.authority}$path', 'token': token};
}

/// A photo's QR texts → the first sign-in QR's map to pop with, or the hint to show (no QR at all / none a sign-in one).
({Map<String, String>? signIn, String? hint}) photoQrResult(Iterable<String> raws, AppLocalizations l10n) {
  if (raws.isEmpty) return (signIn: null, hint: l10n.noQrInPhoto);
  for (final raw in raws) {
    final r = parseSignInQr(raw);
    if (r != null) return (signIn: r, hint: null);
  }
  return (signIn: null, hint: l10n.notSignInQr);
}

const _qr = MethodChannel('live_record/qr');

/// The picker gives us a temporary copy, never the original. It can contain a sign-in token.
/// Finish the cleanup even when the page went away or the native decoder threw.
Future<List<String>> decodePickedQr(File copy) async {
  try {
    return await _qr.invokeListMethod<String>('decodePhoto', copy.path) ?? const [];
  } finally {
    await _removeCopy(copy);
  }
}

Future<void> _removeCopy(File copy) async {
  try {
    await copy.delete();
  } on FileSystemException {
    // If unlinking failed, at least clear the sensitive contents.
    if (await copy.exists()) await copy.writeAsBytes(const []);
  }
}

// Android may have destroyed the activity while the picker was open. Never
// sign in with an abandoned selection or leave its token in the picker cache.
Future<void> discardLostQrPhotos(ImagePicker picker) async {
  try {
    final lost = await picker.retrieveLostData();
    final paths = {if (lost.file != null) lost.file!.path, ...?lost.files?.map((file) => file.path)};
    await Future.wait(paths.map((path) => _removeCopy(File(path))));
  } on PlatformException {
    // An interrupted picker may have no recoverable result.
  } on FileSystemException {
    // Cleanup is best effort if the cache is no longer writable.
  }
}

/// Both platforms return only decoded text. Only this page decides whether to sign in.
class QrScanPage extends StatefulWidget {
  // The WebView can request raw text without ever initiating a sign-in.
  final bool returnText;
  final String? hint;
  final ValueChanged<String?>? onCameraError;
  const QrScanPage({super.key, this.returnText = false, this.hint, this.onCameraError});
  @override
  State<QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<QrScanPage> with WidgetsBindingObserver {
  MethodChannel? _camera;
  bool? _available;
  String? _lastRaw;
  bool _done = false;
  bool _picking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) discardLostQrPhotos(ImagePicker());
    _requestCamera();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _available != null && !_done) {
      _requestCamera(checkOnly: true);
    }
  }

  Future<void> _requestCamera({bool checkOnly = false}) async {
    var allowed = false;
    try {
      allowed = await _qr.invokeMethod<bool>(checkOnly ? 'cameraGranted' : 'cameraAccess') ?? false;
    } on PlatformException {
      // The album still works without a camera.
    }
    if (!mounted || allowed == _available) return;
    widget.onCameraError?.call(allowed ? null : 'permission_denied');
    if (!allowed) {
      _camera?.setMethodCallHandler(null);
      _camera = null;
    }
    setState(() => _available = allowed);
  }

  Future<void> _start(int id) async {
    if (!mounted) return;
    final channel = MethodChannel('${_qr.name}/$id');
    _camera = channel;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'codes' && !_picking) {
        _accept((call.arguments as List).cast<String>(), live: true);
      }
    });
    var started = false;
    try {
      started = await channel.invokeMethod<bool>('start') ?? false;
    } on PlatformException {
      // e.g. another app is using the camera.
    }
    if (!started && mounted && _camera == channel) {
      channel.setMethodCallHandler(null);
      _camera = null;
      widget.onCameraError?.call('io_error');
      setState(() => _available = false);
    }
  }

  void _accept(List<String> texts, {required bool live}) {
    if (!mounted || _done || ModalRoute.of(context)?.isCurrent != true) return;
    if (widget.returnText && texts.isNotEmpty) {
      _done = true;
      Navigator.pop(context, texts.first);
      return;
    }
    final result = photoQrResult(texts, AppLocalizations.of(context));
    if (result.signIn != null) {
      _done = true;
      Navigator.pop(context, result.signIn);
      return;
    }
    if (live) {
      if (texts.isEmpty || texts.contains(_lastRaw)) return;
      _lastRaw = texts.first;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result.hint!), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _pickPhoto() async {
    if (_done || _picking) return;
    _picking = true;
    final picker = ImagePickerPlatform.instance;
    if (picker is ImagePickerAndroid) picker.useAndroidPhotoPicker = true;  // no storage permission
    try {
      // PHPicker needs no photo library permission without full metadata.
      final file = await ImagePicker().pickImage(source: ImageSource.gallery, requestFullMetadata: false);
      if (file == null) return;
      _accept(await decodePickedQr(File(file.path)), live: false);
    } on PlatformException catch (e) {
      if (e.code != 'multiple_request' && e.code != 'already_active') _accept([], live: false);
    } on FileSystemException {
      _accept([], live: false);
    } finally {
      _picking = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _camera?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
        appBar: AppBar(title: Text(widget.returnText ? widget.hint ?? l10n.scanCode : l10n.scanToSignIn), actions: [
          TextButton.icon(onPressed: _pickPhoto, icon: const Icon(Icons.photo_library_outlined), label: Text(l10n.pickFromAlbum)),
        ]),
        body: switch (_available) {
          null => const Center(child: CircularProgressIndicator()),
          false => Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(l10n.qrCameraUnavailable))),
          true => Platform.isIOS
              ? UiKitView(viewType: _qr.name, onPlatformViewCreated: _start)
              : AndroidView(viewType: _qr.name, onPlatformViewCreated: _start),
        });
  }
}
