import 'dart:convert';
import 'dart:io';

import 'package:alldayrec_launcher/models/launcher_models.dart';
import 'package:alldayrec_launcher/services/update_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

class _FakeUpdateInstaller implements UpdateInstaller {
  _FakeUpdateInstaller({required this.onInstall, required this.onRollback});

  final Future<void> Function(ReleaseInfo release, String stagingDir) onInstall;
  final Future<void> Function() onRollback;
  int installCalls = 0;
  int rollbackCalls = 0;

  @override
  Future<void> install(ReleaseInfo release, {required String stagingDir}) async {
    installCalls += 1;
    await onInstall(release, stagingDir);
  }

  @override
  Future<void> rollback() async {
    rollbackCalls += 1;
    await onRollback();
  }
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('alldayrec_upd_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('UpdateManager manual check, DB backup & rollback', () {
    test('checks GitHub Releases manually and selects macOS asset', () async {
      final client = MockClient((req) async {
        expect(req.url.path, '/repos/suyiiyii/alldayrec/releases/latest');
        return http.Response(
          jsonEncode({
            'tag_name': 'v0.5.0',
            'body': 'Improved desktop launcher stability',
            'html_url': 'https://github.com/suyiiyii/alldayrec/releases/tag/v0.5.0',
            'assets': [
              {
                'name': 'AllDayRec-0.5.0-macos-arm64.zip',
                'browser_download_url':
                    'https://example.com/AllDayRec-0.5.0-macos-arm64.zip',
              },
              {
                'name': 'SHA256SUMS.txt',
                'browser_download_url': 'https://example.com/SHA256SUMS.txt',
              },
            ],
          }),
          200,
        );
      });

      final manager = UpdateManager(httpClient: client, platformHint: 'macos');
      addTearDown(manager.dispose);

      final newer = await manager.checkForUpdate(
        currentVersion: '0.4.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(newer.outcome, UpdateOutcome.updateAvailable);
      expect(newer.targetVersion, '0.5.0');
      expect(newer.release?.assetName, 'AllDayRec-0.5.0-macos-arm64.zip');

      final upToDate = await manager.checkForUpdate(
        currentVersion: '0.5.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(upToDate.outcome, UpdateOutcome.upToDate);
    });

    test('backs up live.db before update and rolls back both binary and DB on health failure', () async {
      final dbFile = File(p.join(tempDir.path, 'live.db'));
      final walFile = File(p.join(tempDir.path, 'live.db-wal'));
      final tenantsFile = File(p.join(tempDir.path, 'tenants.json'));
      await dbFile.writeAsString('ORIGINAL_SQLITE_DB_CONTENT_V040');
      await walFile.writeAsString('ORIGINAL_WAL_CONTENT');
      await tenantsFile.writeAsString('[{"id": "main", "token": "local"}]');

      var activeBinaryVersion = '0.4.0';
      var serverRunning = true;
      var healthChecks = 0;

      final installer = _FakeUpdateInstaller(
        onInstall: (release, _) async {
          activeBinaryVersion = release.version;
          // Simulate broken migration corrupting live.db during failed upgrade.
          await dbFile.writeAsString('CORRUPTED_DB_AFTER_BAD_UPGRADE');
        },
        onRollback: () async {
          activeBinaryVersion = '0.4.0';
        },
      );

      final manager = UpdateManager(
        installer: installer,
        platformHint: 'macos',
      );
      addTearDown(manager.dispose);

      final result = await manager.performConfirmedUpdate(
        release: const ReleaseInfo(
          tagName: 'v0.5.0',
          version: '0.5.0',
          notes: 'test',
          htmlUrl: 'https://github.com/suyiiyii/alldayrec/releases/tag/v0.5.0',
        ),
        currentVersion: '0.4.0',
        dataDir: tempDir.path,
        stopServer: () async => serverRunning = false,
        startServer: () async => serverRunning = true,
        verifyHealth: () async {
          healthChecks += 1;
          // Fail health check on new version (call 1), pass after rollback (call 2).
          return activeBinaryVersion == '0.4.0';
        },
      );

      expect(result.outcome, UpdateOutcome.rolledBack);
      expect(result.rolledBack, isTrue);
      expect(result.backupDir, isNotNull);
      expect(Directory(result.backupDir!).existsSync(), isTrue);
      expect(File(p.join(result.backupDir!, 'manifest.json')).existsSync(), isTrue);

      // Binary rolled back AND live.db restored byte-for-byte!
      expect(installer.installCalls, 1);
      expect(installer.rollbackCalls, 1);
      expect(activeBinaryVersion, '0.4.0');
      expect(serverRunning, isTrue);
      expect(healthChecks, 2);
      expect(await dbFile.readAsString(), 'ORIGINAL_SQLITE_DB_CONTENT_V040');
      expect(await walFile.readAsString(), 'ORIGINAL_WAL_CONTENT');
      expect(await tenantsFile.readAsString(), '[{"id": "main", "token": "local"}]');
    });

    test('succeeds when backup, install and post-update health check all pass', () async {
      final dbFile = File(p.join(tempDir.path, 'live.db'));
      await dbFile.writeAsString('SQLITE_V040');

      final installer = _FakeUpdateInstaller(
        onInstall: (_, _) async {},
        onRollback: () async {},
      );

      final manager = UpdateManager(installer: installer, platformHint: 'macos');
      addTearDown(manager.dispose);

      final result = await manager.performConfirmedUpdate(
        release: const ReleaseInfo(
          tagName: 'v0.5.0',
          version: '0.5.0',
          notes: 'ok',
          htmlUrl: 'https://github.com/suyiiyii/alldayrec/releases/tag/v0.5.0',
        ),
        currentVersion: '0.4.0',
        dataDir: tempDir.path,
        stopServer: () async {},
        startServer: () async {},
        verifyHealth: () async => true,
      );

      expect(result.outcome, UpdateOutcome.succeeded);
      expect(result.rolledBack, isFalse);
      expect(installer.rollbackCalls, 0);
      expect(result.backupDir, isNotNull);
      expect(File(p.join(result.backupDir!, 'live.db')).existsSync(), isTrue);
    });
  });
}
