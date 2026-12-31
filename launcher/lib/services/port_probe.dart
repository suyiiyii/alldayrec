import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Result of inspecting the configured local server port (default 8770).
enum PortProbeResult {
  /// Port is available for the launcher to start a server.
  free,

  /// An AllDayRec server is already serving `/api/health` on this port.
  alldayrecRunning,

  /// Another unrelated process is listening on this port.
  occupiedByOther,
}

abstract interface class PortProbe {
  Future<PortProbeResult> check(int port);
}

/// Real loopback TCP + `/api/health` probe preventing duplicate process launches.
class LocalPortProbe implements PortProbe {
  LocalPortProbe({http.Client? httpClient})
      : _httpClient = httpClient ?? http.Client();

  final http.Client _httpClient;

  @override
  Future<PortProbeResult> check(int port) async {
    final inUse = await _isPortInUse(port);
    if (!inUse) {
      return PortProbeResult.free;
    }

    // Port is occupied: check if it responds like an AllDayRec server.
    try {
      final resp = await _httpClient
          .get(Uri.parse('http://127.0.0.1:$port/api/health'))
          .timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['ok'] == true) {
          return PortProbeResult.alldayrecRunning;
        }
      }
    } catch (_) {
      // Not an AllDayRec HTTP server or timed out.
    }
    return PortProbeResult.occupiedByOther;
  }

  Future<bool> _isPortInUse(int port) async {
    // 1. Fast TCP connect check on loopback IPv4.
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 600),
      );
      socket.destroy();
      return true;
    } catch (_) {
      // Might not accept IPv4 connect or port is free; verify with bind test.
    }

    // 2. Try binding loopback IPv4 to detect listeners bound to wildcard or 127.0.0.1.
    try {
      final server = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await server.close();
      return false;
    } on SocketException {
      return true;
    }
  }
}
