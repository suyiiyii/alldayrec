import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../models/launcher_models.dart';

/// Semantic version helper supporting `v0.4.0`, `launcher-v0.5.1`, `0.5.1+2`.
class SemanticVersion implements Comparable<SemanticVersion> {
  const SemanticVersion(this.major, this.minor, this.patch);

  final int major;
  final int minor;
  final int patch;

  static SemanticVersion? tryParse(String raw) {
    var cleaned = raw.trim();
    cleaned = cleaned.replaceFirst(RegExp(r'^(?:launcher-)?v', caseSensitive: false), '');
    cleaned = cleaned.split('+').first.split('-').first;
    final parts = cleaned.split('.');
    if (parts.isEmpty) return null;
    final major = int.tryParse(parts[0]);
    final minor = parts.length > 1 ? int.tryParse(parts[1]) : 0;
    final patch = parts.length > 2 ? int.tryParse(parts[2]) : 0;
    if (major == null || minor == null || patch == null) return null;
    return SemanticVersion(major, minor, patch);
  }

  @override
  int compareTo(SemanticVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  @override
  String toString() => '$major.$minor.$patch';
}

class DatabaseBackupManifest {
  const DatabaseBackupManifest({
    required this.backupDir,
    required this.createdAt,
    required this.fromVersion,
    required this.toVersion,
    required this.files,
  });

  final String backupDir;
  final DateTime createdAt;
  final String fromVersion;
  final String toVersion;

  /// Relative path (inside `dataDir`) -> expected SHA-256 hex digest.
  final Map<String, String> files;
}

/// Automatically backs up all SQLite `live.db` files (+ `-wal`/`-shm` & `tenants.json`)
/// before an update and restores them byte-for-byte if the update or health check fails.
class DatabaseBackupService {
  const DatabaseBackupService();

  static const Set<String> _protectedFileNames = {
    'live.db',
    'live.db-wal',
    'live.db-shm',
    'tenants.json',
  };

  Future<DatabaseBackupManifest> createBackup({
    required String dataDir,
    required String fromVersion,
    required String toVersion,
    DateTime? now,
  }) async {
    final root = Directory(dataDir);
    if (!await root.exists()) {
      await root.create(recursive: true);
    }

    final ts = (now ?? DateTime.now())
        .toUtc()
        .toIso8601String()
        .replaceAll(':', '-');
    final safeFrom = fromVersion.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final safeTo = toVersion.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final backupDir = Directory(
      p.join(dataDir, 'backups', 'pre-update-$safeFrom-to-$safeTo-$ts'),
    );
    await backupDir.create(recursive: true);

    final filesMap = <String, String>{};
    final backupsRoot = p.normalize(p.join(dataDir, 'backups'));

    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final normalized = p.normalize(entity.path);
      if (p.isWithin(backupsRoot, normalized)) continue;
      final base = p.basename(normalized);
      if (!_protectedFileNames.contains(base)) continue;

      final rel = p.relative(normalized, from: dataDir);
      final dest = File(p.join(backupDir.path, rel));
      await dest.parent.create(recursive: true);

      final srcDigest = await _sha256(entity);
      await entity.copy(dest.path);
      final dstDigest = await _sha256(dest);
      if (srcDigest != dstDigest) {
        throw StateError('Backup integrity verification failed for $rel');
      }
      filesMap[rel] = srcDigest;
    }

    final manifestFile = File(p.join(backupDir.path, 'manifest.json'));
    await manifestFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'created_at': (now ?? DateTime.now()).toUtc().toIso8601String(),
        'from_version': fromVersion,
        'to_version': toVersion,
        'files': filesMap,
      }),
    );

    return DatabaseBackupManifest(
      backupDir: backupDir.path,
      createdAt: now ?? DateTime.now(),
      fromVersion: fromVersion,
      toVersion: toVersion,
      files: filesMap,
    );
  }

  Future<void> restoreBackup({
    required DatabaseBackupManifest manifest,
    required String dataDir,
  }) async {
    for (final entry in manifest.files.entries) {
      final rel = entry.key;
      final expectedDigest = entry.value;
      final src = File(p.join(manifest.backupDir, rel));
      if (!await src.exists()) {
        throw StateError('Backup file missing during rollback: $rel');
      }
      final actualDigest = await _sha256(src);
      if (actualDigest != expectedDigest) {
        throw StateError('Backup file corrupted during rollback: $rel');
      }
      final dest = File(p.join(dataDir, rel));
      await dest.parent.create(recursive: true);
      final tmp = File('${dest.path}.restore.tmp');
      await src.copy(tmp.path);
      await tmp.rename(dest.path);
    }
  }

  Future<String> _sha256(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }
}

/// Pluggable release installer so platform packaging (macOS .app / uvx / Windows)
/// and unit tests share the exact same transactional update + rollback protocol.
abstract interface class UpdateInstaller {
  Future<void> install(ReleaseInfo release, {required String stagingDir});
  Future<void> rollback();
}

/// Default installer that downloads the GitHub Release asset, verifies SHA-256
/// when provided, and hands off staged payload installation with rollback support.
class GitHubAssetUpdateInstaller implements UpdateInstaller {
  GitHubAssetUpdateInstaller({
    http.Client? httpClient,
    required this.applyStagedArtifact,
    required this.rollbackArtifact,
  }) : _http = httpClient ?? http.Client();

  final http.Client _http;
  final Future<void> Function(File downloadedAsset, ReleaseInfo release)
      applyStagedArtifact;
  final Future<void> Function() rollbackArtifact;

  @override
  Future<void> install(ReleaseInfo release, {required String stagingDir}) async {
    final url = release.assetDownloadUrl;
    if (url == null || url.isEmpty) {
      throw StateError('该版本未提供当前平台的安装包附件');
    }
    final dir = Directory(stagingDir);
    await dir.create(recursive: true);
    final fileName = release.assetName ?? 'alldayrec-update.pkg';
    final target = File(p.join(dir.path, fileName));

    final resp = await _http.get(Uri.parse(url));
    if (resp.statusCode != 200) {
      throw HttpException('下载更新包失败（HTTP ${resp.statusCode}）');
    }
    await target.writeAsBytes(resp.bodyBytes, flush: true);

    String? expected = release.expectedSha256;
    if ((expected == null || expected.isEmpty) &&
        release.checksumAssetUrl != null) {
      final sumResp = await _http.get(Uri.parse(release.checksumAssetUrl!));
      if (sumResp.statusCode == 200) {
        expected = _extractChecksum(sumResp.body, fileName);
      }
    }

    if (expected != null && expected.isNotEmpty) {
      final actual = sha256.convert(resp.bodyBytes).toString();
      if (actual.toLowerCase() != expected.toLowerCase()) {
        throw StateError('更新包校验失败（SHA-256 不匹配）');
      }
    }

    await applyStagedArtifact(target, release);
  }

  @override
  Future<void> rollback() => rollbackArtifact();

  static String? _extractChecksum(String content, String fileName) {
    for (final line in const LineSplitter().convert(content)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed.contains(fileName)) {
        final match = RegExp(r'\b([0-9a-fA-F]{64})\b').firstMatch(trimmed);
        if (match != null) return match.group(1);
      }
    }
    final single = RegExp(r'^\s*([0-9a-fA-F]{64})\s*$').firstMatch(content);
    return single?.group(1);
  }
}

/// Manual-only GitHub Releases update manager with mandatory pre-update DB backup
/// and automatic rollback on installation or post-update health check failure.
class UpdateManager {
  UpdateManager({
    http.Client? httpClient,
    DatabaseBackupService? backupService,
    this.installer,
    String? platformHint,
  })  : _http = httpClient ?? http.Client(),
        _backupService = backupService ?? const DatabaseBackupService(),
        _platformHint = platformHint ?? Platform.operatingSystem;

  final http.Client _http;
  final DatabaseBackupService _backupService;
  final UpdateInstaller? installer;
  final String _platformHint;

  Future<UpdateResult> checkForUpdate({
    required String currentVersion,
    required String githubRepo,
    Uri? overrideEndpoint,
  }) async {
    final endpoint = overrideEndpoint ??
        Uri.parse('https://api.github.com/repos/$githubRepo/releases/latest');
    final resp = await _http.get(
      endpoint,
      headers: const {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'AllDayRec-Launcher',
      },
    ).timeout(const Duration(seconds: 10));

    if (resp.statusCode != 200) {
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        message: '检查更新失败（GitHub 返回 HTTP ${resp.statusCode}）',
      );
    }

    final decoded = jsonDecode(resp.body);
    if (decoded is! Map<String, dynamic>) {
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        message: '无法解析 GitHub Releases 响应格式',
      );
    }

    final release = _parseRelease(decoded);
    final currentSemver = SemanticVersion.tryParse(currentVersion);
    final latestSemver = SemanticVersion.tryParse(release.version);

    if (currentSemver != null &&
        latestSemver != null &&
        latestSemver.compareTo(currentSemver) <= 0) {
      return UpdateResult(
        outcome: UpdateOutcome.upToDate,
        currentVersion: currentVersion,
        targetVersion: release.version,
        release: release,
        message: '当前已是最新版本（$currentVersion）',
      );
    }

    return UpdateResult(
      outcome: UpdateOutcome.updateAvailable,
      currentVersion: currentVersion,
      targetVersion: release.version,
      release: release,
      message: '发现新版本 ${release.version}（当前 $currentVersion）',
    );
  }

  /// Executes user-confirmed update:
  /// 1) Gracefully stop server so SQLite WAL flushes
  /// 2) Create & SHA-256 verify database backup (`live.db` + `tenants.json`)
  /// 3) Install release artifact
  /// 4) Restart server and run health check
  /// 5) On any error or failed health check, automatically roll back binary + DB
  Future<UpdateResult> performConfirmedUpdate({
    required ReleaseInfo release,
    required String currentVersion,
    required String dataDir,
    required Future<void> Function() stopServer,
    required Future<void> Function() startServer,
    required Future<bool> Function() verifyHealth,
    UpdateInstaller? installerOverride,
  }) async {
    final activeInstaller = installerOverride ?? installer;
    if (activeInstaller == null) {
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        targetVersion: release.version,
        release: release,
        message: '当前运行环境未配置自动安装器，请在 GitHub Releases 手动下载更新包',
      );
    }

    // Step 1: Stop running server before backing up SQLite DB.
    await stopServer();

    // Step 2: Mandatory verified DB backup.
    DatabaseBackupManifest manifest;
    try {
      manifest = await _backupService.createBackup(
        dataDir: dataDir,
        fromVersion: currentVersion,
        toVersion: release.version,
      );
    } catch (e) {
      await startServer();
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        targetVersion: release.version,
        release: release,
        message: '更新前数据库备份失败，已中止更新并恢复原服务：$e',
      );
    }

    // Step 3 & 4: Install + restart + health check.
    String? failureStage;
    try {
      final stagingDir = p.join(dataDir, 'update-staging', release.version);
      await activeInstaller.install(release, stagingDir: stagingDir);
      await startServer();
      final healthy = await verifyHealth();
      if (!healthy) {
        failureStage = '新版本启动后健康检查未通过';
      }
    } catch (e) {
      failureStage = '安装新版本时出错：$e';
    }

    if (failureStage == null) {
      return UpdateResult(
        outcome: UpdateOutcome.succeeded,
        currentVersion: release.version,
        targetVersion: release.version,
        release: release,
        backupDir: manifest.backupDir,
        message: '已更新至 ${release.version}，健康检查通过（更新前数据库已备份）',
      );
    }

    // Step 5: Automatic rollback (binary + database + restart previous version).
    final rollbackErrors = <String>[];
    try {
      await stopServer();
    } catch (e) {
      rollbackErrors.add('停止异常进程失败：$e');
    }
    try {
      await activeInstaller.rollback();
    } catch (e) {
      rollbackErrors.add('回滚安装包失败：$e');
    }
    try {
      await _backupService.restoreBackup(manifest: manifest, dataDir: dataDir);
    } catch (e) {
      rollbackErrors.add('恢复数据库备份失败：$e');
    }
    var restoredHealthy = false;
    try {
      await startServer();
      restoredHealthy = await verifyHealth();
    } catch (e) {
      rollbackErrors.add('重启旧版本失败：$e');
    }

    final detail = rollbackErrors.isEmpty
        ? (restoredHealthy
            ? '已自动回滚至 $currentVersion 并恢复数据库，服务恢复正常。'
            : '已执行回滚至 $currentVersion 并恢复数据库，请检查服务状态。')
        : '回滚过程存在异常（${rollbackErrors.join("；")}），备份位于 ${manifest.backupDir}。';

    return UpdateResult(
      outcome: UpdateOutcome.rolledBack,
      currentVersion: currentVersion,
      targetVersion: release.version,
      release: release,
      backupDir: manifest.backupDir,
      rolledBack: true,
      message: '$failureStage。$detail',
    );
  }

  ReleaseInfo _parseRelease(Map<String, dynamic> json) {
    final tag = (json['tag_name'] ?? '').toString();
    final version = SemanticVersion.tryParse(tag)?.toString() ?? tag;
    final notes = (json['body'] ?? '').toString();
    final htmlUrl = (json['html_url'] ?? '').toString();
    final publishedAt = json['published_at'] is String
        ? DateTime.tryParse(json['published_at'] as String)
        : null;

    String? assetName;
    String? assetDownloadUrl;
    String? checksumAssetUrl;

    final assets = json['assets'];
    if (assets is List) {
      for (final raw in assets) {
        if (raw is! Map) continue;
        final name = (raw['name'] ?? '').toString();
        final url = (raw['browser_download_url'] ?? '').toString();
        final lower = name.toLowerCase();
        if (lower.contains('sha256') || lower.endsWith('.sha256')) {
          checksumAssetUrl = url;
          continue;
        }
        if (_matchesPlatformAsset(lower)) {
          assetName = name;
          assetDownloadUrl = url;
        }
      }
    }

    return ReleaseInfo(
      tagName: tag,
      version: version,
      notes: notes,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      assetName: assetName,
      assetDownloadUrl: assetDownloadUrl,
      checksumAssetUrl: checksumAssetUrl,
    );
  }

  bool _matchesPlatformAsset(String lowerName) {
    if (_platformHint == 'macos') {
      return lowerName.contains('macos') ||
          lowerName.contains('darwin') ||
          lowerName.endsWith('.dmg') ||
          (lowerName.contains('mac') && lowerName.endsWith('.zip'));
    }
    if (_platformHint == 'windows') {
      return lowerName.contains('windows') ||
          lowerName.contains('win') ||
          lowerName.endsWith('.exe') ||
          lowerName.endsWith('.msi');
    }
    return false;
  }

  void dispose() {
    _http.close();
  }
}
