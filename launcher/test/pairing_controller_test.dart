import 'dart:convert';

import 'package:alldayrec_launcher/models/launcher_models.dart';
import 'package:alldayrec_launcher/platform/desktop_host.dart';
import 'package:alldayrec_launcher/platform/desktop_host_factory.dart';
import 'package:alldayrec_launcher/services/pairing_controller.dart';
import 'package:alldayrec_launcher/services/server_api_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _StaticTokenReader implements LocalTokenReader {
  _StaticTokenReader(this.token);
  final String? token;

  @override
  Future<String?> readToken(String dataDir) async => token;
}

void main() {
  group('PairingController (protocol-locked GET /api/pair/requests)', () {
    test('polls GET /api/pair/requests, notifies once, and sends code on approve', () async {
      final calls = <String>[];
      String? approveBody;
      var now = DateTime.utc(2027, 1, 1, 3, 0, 0);

      final client = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.method == 'GET' && req.url.path == '/api/pair/requests') {
          return http.Response(
            jsonEncode({
              'enabled': true,
              'requests': [
                {
                  'request_id': 'pair-1',
                  'device_name': 'Demo Phone',
                  'code': '482915',
                  'remote_ip': 'fd00::42',
                  'created_at': '2027-01-01T03:00:00Z',
                  'expires_at': '2027-01-01T03:02:00Z',
                },
              ],
            }),
            200,
          );
        }
        if (req.method == 'POST' &&
            req.url.path == '/api/pair/requests/pair-1/approve') {
          approveBody = req.body;
          return http.Response('{"ok": true, "status": "approved"}', 200);
        }
        return http.Response('not found', 404);
      });

      final api = ServerApiClient(
        httpClient: client,
        tokenReader: _StaticTokenReader('local-tok'),
      );
      final host = HeadlessDesktopHost(notificationsEnabled: true);
      final controller = PairingController(
        apiClient: api,
        host: host,
        now: () => now,
      );
      addTearDown(() async {
        controller.dispose();
        await host.dispose();
      });

      await controller.poll(port: 8770, dataDir: '/tmp/data');
      await controller.poll(port: 8770, dataDir: '/tmp/data');

      expect(controller.requests.length, 1);
      expect(controller.requests.single.formattedCode, '482 915');
      expect(host.shownNotifications.length, 1);
      expect(host.shownNotifications.single['verificationCode'], '482 915');

      final ok = await controller.approve('pair-1');
      expect(ok, isTrue);
      expect(controller.requests, isEmpty);
      expect(host.clearedNotifications, contains('pair-1'));
      expect(controller.lastFeedback, contains('已允许'));
      expect(calls, contains('GET /api/pair/requests'));
      expect(calls, contains('POST /api/pair/requests/pair-1/approve'));
      expect(jsonDecode(approveBody!), {'code': '482915'});
    });

    test('still displays and rejects request via protocol path when OS notifications are disabled', () async {
      final calls = <String>[];
      final now = DateTime.utc(2027, 1, 1, 3, 0, 0);

      final client = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.method == 'POST' &&
            req.url.path == '/api/pair/requests/pair-2/reject') {
          return http.Response('{"ok": true, "status": "rejected"}', 200);
        }
        return http.Response('not found', 404);
      });

      final api = ServerApiClient(
        httpClient: client,
        tokenReader: _StaticTokenReader(null),
      );
      final host = HeadlessDesktopHost(notificationsEnabled: false);
      final controller = PairingController(
        apiClient: api,
        host: host,
        now: () => now,
      );
      addTearDown(() async {
        controller.dispose();
        await host.dispose();
      });

      await controller.reconcileRequests([
        PairingRequest(
          id: 'pair-2',
          deviceName: 'Tablet',
          verificationCode: '112233',
          remoteIp: 'fd00::90',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 2)),
        ),
      ]);

      expect(controller.notificationsGranted, isFalse);
      expect(controller.requests.length, 1);

      final ok = await controller.reject('pair-2');
      expect(ok, isTrue);
      expect(controller.requests, isEmpty);
      expect(calls, ['POST /api/pair/requests/pair-2/reject']);
    });

    test('does not fall back to non-protocol /api/pair/{id}/reject on 404', () async {
      final calls = <String>[];
      final client = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        return http.Response('not found', 404);
      });

      final api = ServerApiClient(
        httpClient: client,
        tokenReader: _StaticTokenReader(null),
      );
      final ok = await api.rejectPairing(
        port: 8770,
        dataDir: '/tmp/data',
        requestId: 'missing-id',
      );
      expect(ok, isFalse);
      expect(calls, ['POST /api/pair/requests/missing-id/reject']);
    });

    test('prunes expired pairing requests after 2-minute TTL and responds to OS notification actions', () async {
      var now = DateTime.utc(2027, 1, 1, 3, 0, 0);
      var rejected = false;

      final client = MockClient((req) async {
        if (req.method == 'POST' &&
            req.url.path == '/api/pair/requests/pair-notif/reject') {
          rejected = true;
          return http.Response('{"ok": true}', 200);
        }
        return http.Response('not found', 404);
      });

      final api = ServerApiClient(
        httpClient: client,
        tokenReader: _StaticTokenReader(null),
      );
      final host = HeadlessDesktopHost(notificationsEnabled: true);
      final controller = PairingController(
        apiClient: api,
        host: host,
        now: () => now,
      );
      addTearDown(() async {
        controller.dispose();
        await host.dispose();
      });

      await controller.reconcileRequests([
        PairingRequest(
          id: 'pair-exp',
          deviceName: 'Expiring Phone',
          verificationCode: '998877',
          remoteIp: 'fd00::20',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 2)),
        ),
        PairingRequest(
          id: 'pair-notif',
          deviceName: 'Notif Phone',
          verificationCode: '554433',
          remoteIp: 'fd00::21',
          createdAt: now,
          expiresAt: now.add(const Duration(minutes: 2)),
        ),
      ]);

      host.emitNotificationEvent(
        const PairingNotificationEvent(
          requestId: 'pair-notif',
          action: PairingNotificationAction.reject,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rejected, isTrue);
      expect(controller.requests.map((r) => r.id), ['pair-exp']);

      now = now.add(const Duration(minutes: 2, seconds: 1));
      await controller.pruneExpired();
      expect(controller.requests, isEmpty);
      expect(host.clearedNotifications, contains('pair-exp'));
    });
  });
}
