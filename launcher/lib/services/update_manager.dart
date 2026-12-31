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

  /// Parses strict `major.minor.patch` versions with an optional `v` or `launcher-v` prefix.
  /// Returns `null` for unrelated release tags such as `apk-v1.6.43` or `firmware-20261014`.
  static SemanticVersion? tryParse(
    String raw, {
    String? requiredTagPrefix,
  }) {
    var cleaned = raw.trim();
    if (requiredTagPrefix != null && requiredTagPrefix.isNotEmpty) {
      if (!cleaned.toLowerCase().startsWith(requiredTagPrefix.toLowerCase())) {
        return null;
      }
      cleaned = cleaned.substring(requiredTagPrefix.length);
    } else {
      cleaned = cleaned.replaceFirst(
        RegExp(r'^(?:launcher-)?v', caseSensitive: false),
        '',
      );
    }
    cleaned = cleaned.split('+').first.split('-').first;
    final match = RegExp(r'^(\d+)\.(\d+)\.(\d+)$').firstMatch(cleaned);
    if (match == null) return null;
    final major = int.tryParse(match.group(1)!);
    final minor = int.tryParse(match.group(2)!);
    final patch = int.tryParse(match.group(3)!);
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
///
/// Before restoring any `.db` file, removes any post-backup `-wal` and `-shm` sidecar files
/// from `dataDir` so SQLite never replays newer WAL frames on top of the restored database.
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
    // 1. Validate every backed-up file before modifying target dataDir.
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
    }

    // 2. Remove any post-backup SQLite WAL/SHM sidecar files before restoring `.db` files,
    // so SQLite never replays transactions from the aborted upgrade onto the rolled-back DB.
    final root = Directory(dataDir);
    final backupsRoot = p.normalize(p.join(dataDir, 'backups'));
    if (await root.exists()) {
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final normalized = p.normalize(entity.path);
        if (p.isWithin(backupsRoot, normalized)) continue;
        final base = p.basename(normalized);
        if (base.endsWith('.db-wal') || base.endsWith('.db-shm')) {
          await entity.delete();
        }
      }
    }

    for (final rel in manifest.files.keys) {
      if (rel.endsWith('.db')) {
        for (final suffix in const ['-wal', '-shm']) {
          final sidecar = File(p.join(dataDir, '$rel$suffix'));
          if (await sidecar.exists()) {
            await sidecar.delete();
          }
        }
      }
    }

    // 3. Atomically restore every backed-up file.
    for (final entry in manifest.files.entries) {
      final rel = entry.key;
      final src = File(p.join(manifest.backupDir, rel));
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

/// Pluggable release installer so platform packaging (macOS .app / Windows)
/// and unit tests share the exact same transactional update + rollback protocol.
abstract interface class UpdateInstaller {
  Future<void> install(ReleaseInfo release, {required String stagingDir});
  Future<void> rollback();
}

/// Default installer that downloads the GitHub Release asset, enforces fail-closed
/// SHA-256 verification, and hands off staged payload installation with rollback support.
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
    final fileName = release.assetName ?? 'alldayrec-update.zip';

    // Fail-closed SHA-256 verification: require a valid checksum before applying anything.
    String? expected = release.expectedSha256?.trim();
    if (expected == null || expected.isEmpty) {
      final checksumUrl = release.checksumAssetUrl;
      if (checksumUrl == null || checksumUrl.isEmpty) {
        throw StateError('该版本缺少 SHA-256 校验文件，已拒绝安装');
      }
      final sumResp = await _http
          .get(Uri.parse(checksumUrl))
          .timeout(const Duration(seconds: 15));
      if (sumResp.statusCode != 200) {
        throw HttpException(
          '无法下载 SHA-256 校验文件（HTTP ${sumResp.statusCode}），已拒绝安装',
        );
      }
      expected = _extractChecksum(sumResp.body, fileName);
      if (expected == null || expected.isEmpty) {
        throw StateError('校验文件中未找到 $fileName 的 SHA-256 摘要，已拒绝安装');
      }
    }
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(expected)) {
      throw StateError('SHA-256 校验值格式无效，已拒绝安装');
    }

    final dir = Directory(stagingDir);
    await dir.create(recursive: true);
    final target = File(p.join(dir.path, fileName));

    final resp = await _http
        .get(Uri.parse(url))
        .timeout(const Duration(minutes: 2));
    if (resp.statusCode != 200) {
      throw HttpException('下载更新包失败（HTTP ${resp.statusCode}）');
    }
    await target.writeAsBytes(resp.bodyBytes, flush: true);

    final actual = sha256.convert(resp.bodyBytes).toString();
    if (actual.toLowerCase() != expected.toLowerCase()) {
      await target.delete();
      throw StateError('更新包 SHA-256 校验失败，已删除文件并拒绝安装');
    }

    await applyStagedArtifact(target, release);
  }

  @override
  Future<void> rollback() => rollbackArtifact();

  static String? _extractChecksum(String content, String fileName) {
    final baseName = p.basename(fileName);
    for (final line in const LineSplitter().convert(content)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed.contains(baseName)) {
        final match = RegExp(r'\b([0-9a-fA-F]{64})\b').firstMatch(trimmed);
        if (match != null) return match.group(1);
      }
    }
    final single = RegExp(r'^\s*([0-9a-fA-F]{64})\s*$').firstMatch(content);
    return single?.group(1);
  }
}

/// Real macOS `.app` bundle swapper wired into `GitHubAssetUpdateInstaller`.
///
/// Extracts a verified `.zip` release archive with `/usr/bin/ditto`, verifies it contains
/// `AllDayRec.app`, moves the existing `.app` bundle to a sibling rollback slot, moves the
/// new bundle in place, and restores the previous bundle cleanly on `rollback()`.
class MacOsBundleSwapper {
  MacOsBundleSwapper({required this.currentBundlePath});

  final String currentBundlePath;
  String? _rollbackBackupPath;
  bool _swapped = false;

  Future<void> apply(File downloadedArchive, ReleaseInfo release) async {
    if (currentBundlePath.isEmpty ||
        !currentBundlePath.endsWith('.app') ||
        !Directory(currentBundlePath).existsSync()) {
      throw StateError(
        '当前并非从已安装的 AllDayRec.app 运行，无法原地替换应用包，请前往 GitHub Releases 手动下载安装。',
      );
    }
    if (!downloadedArchive.path.toLowerCase().endsWith('.zip')) {
      throw StateError('当前仅支持 .zip 格式的 macOS 应用更新包自动替换');
    }

    final extractDir = Directory(
      p.join(downloadedArchive.parent.path, 'extracted'),
    );
    if (await extractDir.exists()) {
      await extractDir.delete(recursive: true);
    }
    await extractDir.create(recursive: true);

    final unzip = await Process.run(
      '/usr/bin/ditto',
      ['-xk', downloadedArchive.path, extractDir.path],
    );
    if (unzip.exitCode != 0) {
      throw StateError('解压更新包失败（ditto 退出码 ${unzip.exitCode}）');
    }

    Directory? extractedApp;
    await for (final entity in extractDir.list(followLinks: false)) {
      if (entity is Directory && entity.path.endsWith('.app')) {
        extractedApp = entity;
        break;
      }
    }
    if (extractedApp == null) {
      throw StateError('更新包内未找到有效的 .app 应用包');
    }

    final verify = await Process.run(
      '/usr/bin/codesign',
      ['--verify', '--deep', '--strict', extractedApp.path],
    );
    if (verify.exitCode != 0) {
      throw StateError('新版本应用签名校验未通过，已拒绝替换');
    }

    final backupPath = '$currentBundlePath.prev-rollback';
    final backupDir = Directory(backupPath);
    if (await backupDir.exists()) {
      await backupDir.delete(recursive: true);
    }

    await Directory(currentBundlePath).rename(backupPath);
    _rollbackBackupPath = backupPath;
    try {
      await extractedApp.rename(currentBundlePath);
      _swapped = true;
    } catch (e) {
      if (await Directory(backupPath).exists() &&
          !await Directory(currentBundlePath).exists()) {
        await Directory(backupPath).rename(currentBundlePath);
      }
      _swapped = false;
      rethrow;
    }
  }

  Future<void> rollback() async {
    final backupPath = _rollbackBackupPath;
    if (!_swapped || backupPath == null) return;
    final backupDir = Directory(backupPath);
    if (!await backupDir.exists()) return;
    final currentDir = Directory(currentBundlePath);
    if (await currentDir.exists()) {
      await currentDir.delete(recursive: true);
    }
    await backupDir.rename(currentBundlePath);
    _swapped = false;
  }
}

/// Manual-only GitHub Releases update manager with:
/// - Strict launcher tag prefix filtering (`launcher-v*`) so `apk-v*` / `firmware-*` are ignored
/// - Mandatory pre-update SHA-256 verified DB backup
/// - Fail-closed checksum verification & automatic binary + SQLite WAL-safe rollback
class UpdateManager {
  UpdateManager({
    http.Client? httpClient,
    DatabaseBackupService? backupService,
    this.installer,
    String? platformHint,
    String? archHint,
    this.launcherTagPrefix = 'launcher-v',
    this.healthCheckTimeout = const Duration(seconds: 25),
    this.healthCheckInterval = const Duration(milliseconds: 250),
  })  : _http = httpClient ?? http.Client(),
        _backupService = backupService ?? const DatabaseBackupService(),
        _platformHint = (platformHint ?? Platform.operatingSystem).toLowerCase(),
        _archHint = (archHint ?? _detectHostArch()).toLowerCase();

  final http.Client _http;
  final DatabaseBackupService _backupService;
  final UpdateInstaller? installer;
  final String _platformHint;
  final String _archHint;
  final String launcherTagPrefix;
  final Duration healthCheckTimeout;
  final Duration healthCheckInterval;

  bool get supportsAutoInstall => installer != null;

  static String _detectHostArch() {
    final ver = Platform.version.toLowerCase();
    if (ver.contains('arm64') || ver.contains('aarch64')) return 'arm64';
    if (ver.contains('x64') || ver.contains('x86_64') || ver.contains('amd64')) {
      return 'x86_64';
    }
    return '';
  }

  Future<UpdateResult> checkForUpdate({
    required String currentVersion,
    required String githubRepo,
    Uri? overrideEndpoint,
  }) async {
    final endpoint = overrideEndpoint ??
        Uri.parse('https://api.github.com/repos/$githubRepo/releases?per_page=100');
    http.Response resp;
    try {
      resp = await _http.get(
        endpoint,
        headers: const {
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'AllDayRec-Launcher',
        },
      ).timeout(const Duration(seconds: 10));
    } catch (_) {
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        message: '检查更新失败：无法连接 GitHub，请检查网络连接后重试',
      );
    }

    if (resp.statusCode != 200) {
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        message: '检查更新失败（GitHub 返回 HTTP ${resp.statusCode}）',
      );
    }

    Object? decoded;
    try {
      decoded = jsonDecode(resp.body);
    } catch (_) {
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        message: '无法解析 GitHub Releases 响应格式',
      );
    }

    final List<Map<String, dynamic>> candidates;
    if (decoded is List) {
      candidates = decoded.whereType<Map<String, dynamic>>().toList();
    } else if (decoded is Map<String, dynamic>) {
      candidates = [decoded];
    } else {
      return UpdateResult(
        outcome: UpdateOutcome.failed,
        currentVersion: currentVersion,
        message: '无法解析 GitHub Releases 响应格式',
      );
    }

    // Select the highest valid release matching the launcher tag prefix (`launcher-v*`).
    ReleaseInfo? bestRelease;
    SemanticVersion? bestSemver;
    for (final item in candidates) {
      if (item['draft'] == true || item['prerelease'] == true) continue;
      final tag = (item['tag_name'] ?? '').toString();
      final parsed = SemanticVersion.tryParse(
        tag,
        requiredTagPrefix: launcherTagPrefix,
      );
      if (parsed == null) continue;
      if (bestSemver == null || parsed.compareTo(bestSemver) > 0) {
        bestSemver = parsed;
        bestRelease = _parseRelease(item, parsed.toString());
      }
    }

    if (bestRelease == null || bestSemver == null) {
      return UpdateResult(
        outcome: UpdateOutcome.upToDate,
        currentVersion: currentVersion,
        message: '暂无可用的桌面启动器正式发布版本（当前 $currentVersion）',
      );
    }

    final currentSemver = SemanticVersion.tryParse(currentVersion);
    if (currentSemver == null) {
      return UpdateResult(
        outcome: UpdateOutcome.upToDate,
        currentVersion: currentVersion,
        targetVersion: bestRelease.version,
        release: bestRelease,
        message: '无法比对当前版本号（$currentVersion），暂不自动提示更新',
      );
    }

    if (bestSemver.compareTo(currentSemver) <= 0) {
      return UpdateResult(
        outcome: UpdateOutcome.upToDate,
        currentVersion: currentVersion,
        targetVersion: bestRelease.version,
        release: bestRelease,
        message: '当前已是最新版本（$currentVersion）',
      );
    }

    return UpdateResult(
      outcome: UpdateOutcome.updateAvailable,
      currentVersion: currentVersion,
      targetVersion: bestRelease.version,
      release: bestRelease,
      message: '发现启动器新版本 ${bestRelease.version}（当前 $currentVersion）',
    );
  }

  /// Executes user-confirmed update:
  /// 1) Gracefully stop managed server so SQLite WAL flushes
  /// 2) Create & SHA-256 verify database backup (`live.db` + `tenants.json`)
  /// 3) Download, verify SHA-256 (fail-closed), and install release artifact
  /// 4) Restart server and run health check
  /// 5) On any error or failed health check, automatically roll back binary + DB (clearing WAL/SHM)
  Future<UpdateResult> performConfirmedUpdate({
    required ReleaseInfo release,
    required String currentVersion,
    required String dataDir,
    required Future<void> Function() stopServer,
    required Future<void> Function() startServer,
    required Future<bool> Function() verifyHealth,
    bool Function()? isProcessExited,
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

    // Step 3 & 4: Install + restart + poll health until ready, exited, or timed out.
    String? failureStage;
    try {
      final stagingDir = p.join(dataDir, 'update-staging', release.version);
      await activeInstaller.install(release, stagingDir: stagingDir);
      await startServer();
      final healthy = await _waitForHealthy(
        verifyHealth,
        isProcessExited: isProcessExited,
      );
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

    // Step 5: Automatic rollback (binary + WAL-clean database restore + restart previous version).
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
      restoredHealthy = await _waitForHealthy(
        verifyHealth,
        isProcessExited: isProcessExited,
      );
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

  Future<bool> _waitForHealthy(
    Future<bool> Function() verifyHealth, {
    bool Function()? isProcessExited,
  }) async {
    final deadline = DateTime.now().add(healthCheckTimeout);
    while (true) {
      try {
        if (await verifyHealth()) {
          return true;
        }
      } catch (_) {
        // Still booting.
      }
      if (isProcessExited != null && isProcessExited()) {
        return false;
      }
      if (!DateTime.now().isBefore(deadline)) {
        return false;
      }
      await Future<void>.delayed(healthCheckInterval);
    }
  }

  ReleaseInfo _parseRelease(Map<String, dynamic> json, String parsedVersion) {
    final tag = (json['tag_name'] ?? '').toString();
    final notes = (json['body'] ?? '').toString();
    final htmlUrl = (json['html_url'] ?? '').toString();
    final publishedAt = json['published_at'] is String
        ? DateTime.tryParse(json['published_at'] as String)
        : null;

    String? assetName;
    String? assetDownloadUrl;
    String? checksumAssetUrl;
    var bestScore = -1;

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
        final score = _scorePlatformAsset(lower);
        if (score > bestScore) {
          bestScore = score;
          assetName = name;
          assetDownloadUrl = url;
        }
      }
    }

    return ReleaseInfo(
      tagName: tag,
      version: parsedVersion,
      notes: notes,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      assetName: assetName,
      assetDownloadUrl: assetDownloadUrl,
      checksumAssetUrl: checksumAssetUrl,
    );
  }

  static final RegExp _macosTokenRe = RegExp(r'(?:^|[-_.])(macos|darwin)(?:[-_.]|$)');
  static final RegExp _windowsTokenRe =
      RegExp(r'(?:^|[-_.])(windows|win64|win32|win)(?:[-_.]|$)');
  static final RegExp _arm64TokenRe = RegExp(r'(?:^|[-_.])(arm64|aarch64)(?:[-_.]|$)');
  static final RegExp _x64TokenRe = RegExp(r'(?:^|[-_.])(x86_64|x64|amd64)(?:[-_.]|$)');
  static final RegExp _universalTokenRe = RegExp(r'(?:^|[-_.])universal(?:[-_.]|$)');

  int _scorePlatformAsset(String lowerName) {
    if (_platformHint == 'macos') {
      final isMac = _macosTokenRe.hasMatch(lowerName) || lowerName.endsWith('.dmg');
      if (!isMac || _windowsTokenRe.hasMatch(lowerName)) return -1;
      var score = 10;
      if (lowerName.endsWith('.zip')) score += 2; // preferred for in-place bundle swap
      if (_matchesArch(lowerName)) score += 5;
      if (_hasWrongArch(lowerName)) return -1;
      return score;
    }
    if (_platformHint == 'windows') {
      if (_macosTokenRe.hasMatch(lowerName) || lowerName.endsWith('.dmg')) {
        return -1;
      }
      final isWin = _windowsTokenRe.hasMatch(lowerName) ||
          lowerName.endsWith('.exe') ||
          lowerName.endsWith('.msi');
      if (!isWin) return -1;
      var score = 10;
      if (_matchesArch(lowerName)) score += 5;
      if (_hasWrongArch(lowerName)) return -1;
      return score;
    }
    return -1;
  }

  bool _matchesArch(String lowerName) {
    if (_universalTokenRe.hasMatch(lowerName)) return true;
    if (_archHint == 'arm64') return _arm64TokenRe.hasMatch(lowerName);
    if (_archHint == 'x86_64') return _x64TokenRe.hasMatch(lowerName);
    return false;
  }

  bool _hasWrongArch(String lowerName) {
    if (_universalTokenRe.hasMatch(lowerName)) return false;
    if (_archHint == 'arm64' && _x64TokenRe.hasMatch(lowerName)) return true;
    if (_archHint == 'x86_64' && _arm64TokenRe.hasMatch(lowerName)) return true;
    return false;
  }

  void dispose() {
    _http.close();
  }
}
