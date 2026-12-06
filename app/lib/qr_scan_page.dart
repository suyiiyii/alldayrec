import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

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

/// Scans that QR (camera, or a photo picked from the album); pops with parseSignInQr's map on a match. Other QR contents get a hint and the scanner stays open
/// (repeated frames of the same one don't spam it).
class QrScanPage extends StatefulWidget {
  const QrScanPage({super.key});
  @override
  State<QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<QrScanPage> {
  final controller = MobileScannerController();
  String? lastRaw;
  bool _done = false;  // popped already: the camera and the album path must not pop twice

  void _onDetect(BarcodeCapture capture) {
    if (!mounted || _done) return;  // a stray detection after the page is already popping
    final raw = capture.barcodes.isEmpty ? null : capture.barcodes.first.rawValue;
    if (raw == null || raw == lastRaw) return;
    lastRaw = raw;
    final r = parseSignInQr(raw);
    if (r == null) {
      _hint(AppLocalizations.of(context).notSignInQr);
      return;
    }
    _done = true;
    Navigator.pop(context, r);
  }

  void _hint(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));

  Future<void> _pickPhoto() async {
    if (_done) return;
    final picker = ImagePickerPlatform.instance;
    if (picker is ImagePickerAndroid) picker.useAndroidPhotoPicker = true;  // below Android 16 too: no storage permission
    // requestFullMetadata false: iOS's PHPicker then needs no photo library permission
    final XFile? file;
    try {
      file = await ImagePicker().pickImage(source: ImageSource.gallery, requestFullMetadata: false);
    } on PlatformException catch (e) {
      if (e.code == 'multiple_request' || e.code == 'already_active') return;  // a second tap while the picker is up
      if (mounted && !_done) _hint(AppLocalizations.of(context).noQrInPhoto);  // e.g. an iCloud photo that failed to download
      return;
    }
    if (file == null) return;  // cancelled
    BarcodeCapture? capture;
    try {
      capture = await controller.analyzeImage(file.path, formats: const [BarcodeFormat.qrCode]);
    } on MobileScannerBarcodeException {  // not a readable image
    } finally {
      try {
        await File(file.path).delete();  // image_picker's copy; a sign-in QR in it carries the token
      } on FileSystemException {
        // best effort: it sits in the app's temp directory anyway
      }
    }
    if (!mounted || _done) return;  // the camera signed in meanwhile
    final result = photoQrResult(
        capture?.barcodes.map((b) => b.rawValue).whereType<String>() ?? const [], AppLocalizations.of(context));
    if (result.signIn == null) return _hint(result.hint!);
    _done = true;
    Navigator.pop(context, result.signIn);
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
        appBar: AppBar(title: Text(l10n.scanToSignIn), actions: [
          TextButton.icon(onPressed: _pickPhoto, icon: const Icon(Icons.photo_library_outlined), label: Text(l10n.pickFromAlbum)),
        ]),
        body: MobileScanner(controller: controller, onDetect: _onDetect));
  }
}
