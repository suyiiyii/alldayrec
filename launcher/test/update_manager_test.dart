import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:alldayrec_launcher/models/launcher_models.dart';
import 'package:alldayrec_launcher/platform/desktop_host.dart';
import 'package:alldayrec_launcher/platform/desktop_host_factory.dart';
import 'package:alldayrec_launcher/services/launcher_controller.dart';
import 'package:alldayrec_launcher/services/pairing_controller.dart';
import 'package:alldayrec_launcher/services/port_probe.dart';
import 'package:alldayrec_launcher/services/server_api_client.dart';
import 'package:alldayrec_launcher/services/server_supervisor.dart';
import 'package:alldayrec_launcher/services/update_manager.dart';
import 'package:crypto/crypto.dart';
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

class _StaticProbe implements PortProbe {
  _StaticProbe(this.result);
  PortProbeResult result;

  @override
  Future<PortProbeResult> check(int port) async => result;
}

class _DummyProcess implements ManagedProcess {
  final Completer<int> _exit = Completer<int>();
  @override
  int get pid => 3001;
  @override
  Stream<String> get stdoutLines => const Stream.empty();
  @override
  Stream<String> get stderrLines => const Stream.empty();
  @override
  Future<int> get exitCode => _exit.future;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(0);
    return true;
  }
}

class _DummyLauncher implements ProcessLauncher {
  int starts = 0;
  @override
  Future<ManagedProcess> start(ProcessLaunchSpec spec) async {
    starts += 1;
    return _DummyProcess();
  }
}

class _NoTok implements LocalTokenReader {
  @override
  Future<String?> readToken(String dataDir) async => null;
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('alldayrec_upd_test_');
  });

  tearDown(() async {
    for (var attempt = 0; attempt < 5; attempt++) {
      if (!await tempDir.exists()) break;
      try {
        await tempDir.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 4) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  group('Release filtering, offline handling & asset matching (P1-2, P2-2, P2-10)', () {
    test('ignores apk-v* and firmware-* releases and matches only launcher-v* tags', () async {
      final client = MockClient((req) async {
        expect(req.url.path, '/repos/suyiiyii/alldayrec/releases');
        return http.Response(
          jsonEncode([
            {
              'tag_name': 'apk-v1.9.0',
              'body': 'Android APK release',
              'html_url': 'https://github.com/suyiiyii/alldayrec/releases/tag/apk-v1.9.0',
              'assets': [
                {
                  'name': 'app-release.apk',
                  'browser_download_url': 'https://example.com/app-release.apk',
                },
              ],
            },
            {
              'tag_name': 'firmware-20261014',
              'body': 'Firmware release',
              'html_url': 'https://github.com/suyiiyii/alldayrec/releases/tag/firmware-20261014',
              'assets': [],
            },
            {
              'tag_name': 'launcher-v0.2.0',
              'body': 'Desktop launcher release',
              'html_url': 'https://github.com/suyiiyii/alldayrec/releases/tag/launcher-v0.2.0',
              'assets': [
                {
                  'name': 'AllDayRec-0.2.0-macos-x86_64.zip',
                  'browser_download_url': 'https://example.com/x64.zip',
                },
                {
                  'name': 'AllDayRec-0.2.0-macos-arm64.zip',
                  'browser_download_url': 'https://example.com/arm64.zip',
                },
                {
                  'name': 'SHA256SUMS.txt',
                  'browser_download_url': 'https://example.com/SHA256SUMS.txt',
                },
              ],
            },
          ]),
          200,
        );
      });

      final manager = UpdateManager(
        httpClient: client,
        platformHint: 'macos',
        archHint: 'arm64',
      );
      addTearDown(manager.dispose);

      final newer = await manager.checkForUpdate(
        currentVersion: '0.1.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(newer.outcome, UpdateOutcome.updateAvailable);
      expect(newer.targetVersion, '0.2.0');
      expect(newer.release?.tagName, 'launcher-v0.2.0');
      expect(newer.release?.assetName, 'AllDayRec-0.2.0-macos-arm64.zip');

      final upToDate = await manager.checkForUpdate(
        currentVersion: '0.2.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(upToDate.outcome, UpdateOutcome.upToDate);
    });

    test('returns upToDate when repository only has apk-v* releases', () async {
      final client = MockClient((_) async {
        return http.Response(
          jsonEncode([
            {
              'tag_name': 'apk-v1.6.43',
              'body': 'Android only',
              'html_url': 'https://example.com/apk',
              'assets': [],
            },
          ]),
          200,
        );
      });
      final manager = UpdateManager(httpClient: client, platformHint: 'macos');
      addTearDown(manager.dispose);

      final res = await manager.checkForUpdate(
        currentVersion: '0.1.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(res.outcome, UpdateOutcome.upToDate);
    });

    test('catches offline SocketException cleanly without throwing', () async {
      final client = MockClient((_) async => throw const SocketException('offline'));
      final manager = UpdateManager(httpClient: client, platformHint: 'macos');
      addTearDown(manager.dispose);

      final res = await manager.checkForUpdate(
        currentVersion: '0.1.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(res.outcome, UpdateOutcome.failed);
      expect(res.message, contains('无法连接'));
    });

    test('Windows asset matcher never picks darwin and respects CPU arch', () async {
      final client = MockClient((_) async {
        return http.Response(
          jsonEncode([
            {
              'tag_name': 'launcher-v0.3.0',
              'body': '',
              'html_url': 'https://example.com/r',
              'assets': [
                {
                  'name': 'AllDayRec-0.3.0-windows-x64.exe',
                  'browser_download_url': 'https://example.com/win-x64.exe',
                },
                {
                  'name': 'AllDayRec-0.3.0-windows-arm64.exe',
                  'browser_download_url': 'https://example.com/win-arm64.exe',
                },
                {
                  'name': 'AllDayRec-0.3.0-darwin-arm64.zip',
                  'browser_download_url': 'https://example.com/darwin.zip',
                },
              ],
            },
          ]),
          200,
        );
      });

      final winX64 = UpdateManager(
        httpClient: client,
        platformHint: 'windows',
        archHint: 'x86_64',
      );
      addTearDown(winX64.dispose);
      final r1 = await winX64.checkForUpdate(
        currentVersion: '0.1.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(r1.release?.assetName, 'AllDayRec-0.3.0-windows-x64.exe');

      final winArm = UpdateManager(
        httpClient: client,
        platformHint: 'windows',
        archHint: 'arm64',
      );
      addTearDown(winArm.dispose);
      final r2 = await winArm.checkForUpdate(
        currentVersion: '0.1.0',
        githubRepo: 'suyiiyii/alldayrec',
      );
      expect(r2.release?.assetName, 'AllDayRec-0.3.0-windows-arm64.exe');
    });
  });

  group('SHA-256 fail-closed verification (P1-4)', () {
    test('refuses install when checksum asset is missing or returns 503', () async {
      for (final checksumUrl in [null, 'https://example.com/SHA256SUMS.txt']) {
        final client = MockClient((req) async {
          if (req.url.path.contains('SHA256')) {
            return http.Response('unavailable', 503);
          }
          return http.Response('unverified-binary', 200);
        });
        var applied = false;
        final installer = GitHubAssetUpdateInstaller(
          httpClient: client,
          applyStagedArtifact: (_, _) async => applied = true,
          rollbackArtifact: () async {},
        );
        await expectLater(
          installer.install(
            ReleaseInfo(
              tagName: 'launcher-v0.2.0',
              version: '0.2.0',
              notes: '',
              htmlUrl: '',
              assetName: 'AllDayRec-0.2.0-macos-arm64.zip',
              assetDownloadUrl: 'https://example.com/AllDayRec.zip',
              checksumAssetUrl: checksumUrl,
            ),
            stagingDir: tempDir.path,
          ),
          throwsA(anything),
        );
        expect(applied, isFalse);
      }
    });

    test('accepts install only when SHA-256 matches checksum file', () async {
      final bytes = utf8.encode('VALID_RELEASE_ZIP_BYTES');
      final digest = sha256.convert(bytes).toString();
      final client = MockClient((req) async {
        if (req.url.path.contains('SHA256')) {
          return http.Response('$digest  AllDayRec-0.2.0-macos-arm64.zip\n', 200);
        }
        return http.Response.bytes(bytes, 200);
      });
      var applied = false;
      final installer = GitHubAssetUpdateInstaller(
        httpClient: client,
        applyStagedArtifact: (_, _) async => applied = true,
        rollbackArtifact: () async {},
      );

      await installer.install(
        const ReleaseInfo(
          tagName: 'launcher-v0.2.0',
          version: '0.2.0',
          notes: '',
          htmlUrl: '',
          assetName: 'AllDayRec-0.2.0-macos-arm64.zip',
          assetDownloadUrl: 'https://example.com/AllDayRec.zip',
          checksumAssetUrl: 'https://example.com/SHA256SUMS.txt',
        ),
        stagingDir: tempDir.path,
      );
      expect(applied, isTrue);
    });
  });

  group('Real SQLite WAL rollback & never-stuck updating state (P1-1, P1-3)', () {
    test('real SQLite3 WAL rollback deletes post-upgrade -wal/-shm and restores exact old schema and rows', () async {
      final pyScript = File(p.join(tempDir.path, 'sqlite_wal_check.py'))
        ..writeAsStringSync('''
import os, sqlite3, sys
mode, db_path = sys.argv[1], sys.argv[2]
conn = sqlite3.connect(db_path)
if mode == "old":
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")
    conn.executemany("INSERT INTO t(v) VALUES (?)", [("old" * 20,)] * 500)
    conn.commit()
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    conn.close()
elif mode == "new_crash":
    conn.execute("ALTER TABLE t ADD COLUMN extra TEXT")
    conn.execute("UPDATE t SET v='new', extra='x' WHERE id <= 250")
    conn.execute("CREATE TABLE t2(a INTEGER)")
    conn.commit()
    # Crash before checkpoint so live.db-wal / live.db-shm remain on disk.
    os._exit(9)
elif mode == "check":
    tables = sorted(r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'"))
    new_rows = conn.execute("SELECT count(*) FROM t WHERE v='new'").fetchone()[0]
    old_rows = conn.execute("SELECT count(*) FROM t WHERE v LIKE 'old%'").fetchone()[0]
    integrity = conn.execute("PRAGMA integrity_check").fetchone()[0]
    print(f"{','.join(tables)}|{new_rows}|{old_rows}|{integrity}")
''');

      final dataDir = Directory(p.join(tempDir.path, 'data'))..createSync();
      final dbPath = p.join(dataDir.path, 'live.db');
      final pythonBin = Platform.isWindows ? 'python' : 'python3';
      ProcessResult runPy(String mode) =>
          Process.runSync(pythonBin, ['-I', pyScript.path, mode, dbPath]);

      expect(runPy('old').exitCode, 0);
      // Remove any 0-byte Apple SQLite persistent WAL/SHM after clean checkpoint
      // so the backup manifest contains ONLY `live.db` (the exact scenario where
      // a post-upgrade WAL would otherwise corrupt or override the restored DB).
      for (final suffix in const ['-wal', '-shm']) {
        final f = File('$dbPath$suffix');
        if (f.existsSync()) f.deleteSync();
      }
      expect(File('$dbPath-wal').existsSync(), isFalse);

      var activeVersion = '0.1.0';
      final installer = _FakeUpdateInstaller(
        onInstall: (release, _) async {
          activeVersion = release.version;
          // Simulate upgrade mutating SQLite in WAL mode and crashing uncheckpointed.
          final crashed = runPy('new_crash');
          expect(crashed.exitCode, 9);
          expect(File('$dbPath-wal').existsSync(), isTrue);
          expect(File('$dbPath-wal').lengthSync(), greaterThan(0));
        },
        onRollback: () async {
          activeVersion = '0.1.0';
        },
      );

      final manager = UpdateManager(
        installer: installer,
        platformHint: 'macos',
        healthCheckTimeout: const Duration(milliseconds: 120),
        healthCheckInterval: const Duration(milliseconds: 20),
      );
      addTearDown(manager.dispose);

      final res = await manager.performConfirmedUpdate(
        release: const ReleaseInfo(
          tagName: 'launcher-v0.2.0',
          version: '0.2.0',
          notes: '',
          htmlUrl: '',
        ),
        currentVersion: '0.1.0',
        dataDir: dataDir.path,
        stopServer: () async {},
        startServer: () async {},
        verifyHealth: () async => activeVersion == '0.1.0',
      );

      expect(res.outcome, UpdateOutcome.rolledBack);
      expect(res.rolledBack, isTrue);
      expect(File('$dbPath-wal').existsSync(), isFalse);
      expect(File('$dbPath-shm').existsSync(), isFalse);

      final check = runPy('check');
      expect(check.exitCode, 0);
      // Exact old schema (only table `t`, NO `t2`), 0 new rows, 500 old rows, integrity ok!
      expect(check.stdout.toString().trim(), 't|0|500|ok');
    });

    test('polls post-update health check and succeeds when new server becomes healthy after 1.5s', () async {
      final dbFile = File(p.join(tempDir.path, 'live.db'));
      await dbFile.writeAsString('SQLITE_HEADER_STUB');

      DateTime? startedAt;
      var healthAttempts = 0;
      final installer = _FakeUpdateInstaller(
        onInstall: (_, _) async {},
        onRollback: () async {},
      );
      final manager = UpdateManager(
        installer: installer,
        platformHint: 'macos',
        healthCheckTimeout: const Duration(seconds: 4),
        healthCheckInterval: const Duration(milliseconds: 100),
      );
      addTearDown(manager.dispose);

      final res = await manager.performConfirmedUpdate(
        release: const ReleaseInfo(
          tagName: 'launcher-v0.2.0',
          version: '0.2.0',
          notes: '',
          htmlUrl: '',
        ),
        currentVersion: '0.1.0',
        dataDir: tempDir.path,
        stopServer: () async {},
        startServer: () async => startedAt = DateTime.now(),
        verifyHealth: () async {
          healthAttempts += 1;
          return startedAt != null &&
              DateTime.now().difference(startedAt!) >=
                  const Duration(milliseconds: 1500);
        },
      );

      expect(res.outcome, UpdateOutcome.succeeded);
      expect(res.rolledBack, isFalse);
      expect(installer.rollbackCalls, 0);
      expect(healthAttempts, greaterThan(5));
    });

    test('LauncherController never gets stuck in updating on installer failure and blocks hot copy on external server', () async {
      final mockHttp = MockClient((req) async {
        if (req.url.path == '/api/health') return http.Response('{"ok": true}', 200);
        if (req.url.path == '/api/status') return http.Response('{}', 200);
        return http.Response('', 404);
      });
      final api = ServerApiClient(httpClient: mockHttp, tokenReader: _NoTok());
      final host = HeadlessDesktopHost(
        runtimeInfo: DesktopRuntimeInfo(
          platform: 'macos',
          osVersion: 'macOS 15',
          bundlePath: '',
          bundledFfmpegPath: '',
          bundledServerPath: '',
          defaultDataDir: tempDir.path,
        ),
      );
      final probe = _StaticProbe(PortProbeResult.free);
      final launcher = _DummyLauncher();
      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
      );
      final pairing = PairingController(apiClient: api, host: host);
      // Wire UpdateManager with a failing installer to verify rollback/recovery.
      final failingInstaller = _FakeUpdateInstaller(
        onInstall: (_, _) async => throw StateError('simulated install failure'),
        onRollback: () async {},
      );
      final ctl = LauncherController(
        host: host,
        supervisor: sup,
        apiClient: api,
        pairingController: pairing,
        updateManager: UpdateManager(
          httpClient: mockHttp,
          installer: failingInstaller,
          platformHint: 'macos',
          healthCheckTimeout: const Duration(milliseconds: 120),
          healthCheckInterval: const Duration(milliseconds: 20),
        ),
        settingsStore: LauncherSettingsStore.inDataDir(tempDir.path),
        statusPollInterval: const Duration(hours: 1),
        autoStartServerOnInit: true,
      );
      addTearDown(() async {
        ctl.dispose();
        pairing.dispose();
        sup.dispose();
        await host.dispose();
      });

      await ctl.initialize();
      expect(sup.state, ServerRunState.running);

      final res = await ctl.applyConfirmedUpdate(
        const ReleaseInfo(
          tagName: 'launcher-v0.2.0',
          version: '0.2.0',
          notes: '',
          htmlUrl: '',
        ),
      );
      expect(res.outcome, UpdateOutcome.rolledBack);
      // Must NOT remain stuck in `updating`; previous managed server is restored!
      expect(sup.state, isNot(ServerRunState.updating));
      expect(sup.state, ServerRunState.running);

      // Now test P1-3: external server running refuses hot DB backup/update.
      await ctl.stopServer();
      probe.result = PortProbeResult.alldayrecRunning;
      await ctl.startServer();
      expect(sup.state, ServerRunState.externalRunning);

      final blocked = await ctl.applyConfirmedUpdate(
        const ReleaseInfo(
          tagName: 'launcher-v0.2.0',
          version: '0.2.0',
          notes: '',
          htmlUrl: '',
        ),
      );
      expect(blocked.outcome, UpdateOutcome.failed);
      expect(blocked.message, contains('外部'));
      expect(sup.state, ServerRunState.externalRunning);
    });

    test('Windows without auto-installer never stops running server when applyConfirmedUpdate is invoked (P1-4)', () async {
      final mockHttp = MockClient((req) async {
        if (req.url.path == '/api/health') return http.Response('{"ok": true}', 200);
        if (req.url.path == '/api/status') return http.Response('{}', 200);
        return http.Response('', 404);
      });
      final api = ServerApiClient(httpClient: mockHttp, tokenReader: _NoTok());
      final host = HeadlessDesktopHost(
        runtimeInfo: DesktopRuntimeInfo(
          platform: 'windows',
          osVersion: 'Windows 11',
          bundlePath: r'C:\Program Files\AllDayRec',
          bundledFfmpegPath: '',
          bundledServerPath: '',
          defaultDataDir: tempDir.path,
        ),
      );
      final launcher = _DummyLauncher();
      final sup = ServerSupervisor(
        portProbe: _StaticProbe(PortProbeResult.free),
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
      );
      final pairing = PairingController(apiClient: api, host: host);
      final ctl = LauncherController(
        host: host,
        supervisor: sup,
        apiClient: api,
        pairingController: pairing,
        updateManager: UpdateManager(
          httpClient: mockHttp,
          installer: null,
          platformHint: 'windows',
        ),
        settingsStore: LauncherSettingsStore.inDataDir(tempDir.path),
        statusPollInterval: const Duration(hours: 1),
        autoStartServerOnInit: true,
      );
      addTearDown(() async {
        ctl.dispose();
        pairing.dispose();
        sup.dispose();
        await host.dispose();
      });

      await ctl.initialize();
      expect(ctl.supportsAutoUpdate, isFalse);
      expect(sup.state, ServerRunState.running);
      expect(launcher.starts, 1);

      final res = await ctl.applyConfirmedUpdate(
        const ReleaseInfo(
          tagName: 'launcher-v0.2.0',
          version: '0.2.0',
          notes: '',
          htmlUrl: 'https://github.com/suyiiyii/alldayrec/releases/tag/launcher-v0.2.0',
        ),
      );

      expect(res.outcome, UpdateOutcome.failed);
      expect(res.message, contains('未中断'));
      // Server was NEVER stopped or restarted!
      expect(sup.state, ServerRunState.running);
      expect(launcher.starts, 1);
      expect(sup.pid, 3001);
    });
  });
}
