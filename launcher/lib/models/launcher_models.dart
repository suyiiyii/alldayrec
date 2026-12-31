import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Result of probing `GET /api/health` on the local AllDayRec server.
enum ServerHealthStatus {
  /// Server did not respond or returned non-AllDayRec payload.
  down,

  /// Server is healthy and running in normal mode (`{"ok": true}`).
  running,

  /// Server is healthy and waiting for first-run setup (`{"ok": true, "setup": true}`).
  setup,
}

/// Lifecycle state of the supervised local AllDayRec server.
enum ServerRunState {
  stopped,
  starting,
  setupRequired,
  running,
  externalRunning,
  restarting,
  portConflict,
  failed,
  updating,
}

extension ServerRunStateX on ServerRunState {
  String get key => name;

  String get labelZh {
    switch (this) {
      case ServerRunState.stopped:
        return '已停止';
      case ServerRunState.starting:
        return '正在启动';
      case ServerRunState.setupRequired:
        return '等待首次配置';
      case ServerRunState.running:
        return '运行中';
      case ServerRunState.externalRunning:
        return '已有服务运行中';
      case ServerRunState.restarting:
        return '自动重启中';
      case ServerRunState.portConflict:
        return '端口被占用';
      case ServerRunState.failed:
        return '启动失败';
      case ServerRunState.updating:
        return '正在更新';
    }
  }

  bool get isServiceReachable =>
      this == ServerRunState.running ||
      this == ServerRunState.setupRequired ||
      this == ServerRunState.externalRunning;

  bool get isManagedActive =>
      this == ServerRunState.starting ||
      this == ServerRunState.setupRequired ||
      this == ServerRunState.running ||
      this == ServerRunState.restarting;

  bool get canStart =>
      this == ServerRunState.stopped ||
      this == ServerRunState.failed ||
      this == ServerRunState.portConflict;
}

class LauncherSettings {
  const LauncherSettings({
    this.port = 8770,
    this.autoStart = false,
    this.preventSleep = true,
    this.dataDir,
    this.serverCommand,
    this.githubRepo = 'suyiiyii/alldayrec',
  });

  final int port;
  final bool autoStart;
  final bool preventSleep;
  final String? dataDir;
  final String? serverCommand;
  final String githubRepo;

  LauncherSettings copyWith({
    int? port,
    bool? autoStart,
    bool? preventSleep,
    String? dataDir,
    String? serverCommand,
    String? githubRepo,
  }) {
    return LauncherSettings(
      port: port ?? this.port,
      autoStart: autoStart ?? this.autoStart,
      preventSleep: preventSleep ?? this.preventSleep,
      dataDir: dataDir ?? this.dataDir,
      serverCommand: serverCommand ?? this.serverCommand,
      githubRepo: githubRepo ?? this.githubRepo,
    );
  }

  Map<String, Object?> toJson() => {
        'port': port,
        'autoStart': autoStart,
        'preventSleep': preventSleep,
        if (dataDir != null && dataDir!.isNotEmpty) 'dataDir': dataDir,
        if (serverCommand != null && serverCommand!.isNotEmpty)
          'serverCommand': serverCommand,
        'githubRepo': githubRepo,
      };

  factory LauncherSettings.fromJson(Map<String, dynamic> json) {
    return LauncherSettings(
      port: (json['port'] as num?)?.toInt() ?? 8770,
      autoStart: json['autoStart'] as bool? ?? false,
      preventSleep: json['preventSleep'] as bool? ?? true,
      dataDir: json['dataDir'] as String?,
      serverCommand: json['serverCommand'] as String?,
      githubRepo: json['githubRepo'] as String? ?? 'suyiiyii/alldayrec',
    );
  }
}

class LauncherSettingsStore {
  LauncherSettingsStore({required this.settingsFile});

  final File settingsFile;

  factory LauncherSettingsStore.inDataDir(String dataDir) {
    return LauncherSettingsStore(
      settingsFile: File(p.join(dataDir, 'launcher_settings.json')),
    );
  }

  Future<LauncherSettings> load() async {
    try {
      if (!await settingsFile.exists()) {
        return const LauncherSettings();
      }
      final raw = await settingsFile.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return LauncherSettings.fromJson(decoded);
      }
    } catch (_) {
      // Corrupt settings file: fall back to safe defaults without crashing.
    }
    return const LauncherSettings();
  }

  Future<void> save(LauncherSettings settings) async {
    await settingsFile.parent.create(recursive: true);
    final tmp = File('${settingsFile.path}.tmp');
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(settings.toJson()),
      flush: true,
    );
    await tmp.rename(settingsFile.path);
  }
}

class ServerStatusSnapshot {
  const ServerStatusSnapshot({
    this.available = false,
    this.serverVersion,
    this.commit,
    this.phoneLastConnectedAt,
    this.pendingRecordings,
    this.summariesPending = 0,
    this.isRecording = false,
    this.setupRequired = false,
    this.lanEnabled,
  });

  /// True only when `/api/status` succeeded recently; false renders "未知" instead of fake zeros.
  final bool available;
  final String? serverVersion;
  final String? commit;
  final DateTime? phoneLastConnectedAt;
  final int? pendingRecordings;
  final int summariesPending;
  final bool isRecording;
  final bool setupRequired;

  /// Nullable because existing `/api/status` may omit `lan_enabled`.
  final bool? lanEnabled;

  String get displayVersion {
    if (serverVersion != null && serverVersion!.isNotEmpty) {
      return serverVersion!;
    }
    if (commit != null && commit!.isNotEmpty) {
      return commit!;
    }
    return '未知';
  }
}

class PairingRequest {
  const PairingRequest({
    required this.id,
    required this.deviceName,
    required this.verificationCode,
    required this.remoteIp,
    required this.createdAt,
    required this.expiresAt,
  });

  final String id;
  final String deviceName;
  final String verificationCode;
  final String remoteIp;
  final DateTime createdAt;
  final DateTime expiresAt;

  bool isExpired(DateTime now) => !expiresAt.isAfter(now);

  int remainingSeconds(DateTime now) {
    final diff = expiresAt.difference(now).inSeconds;
    return diff > 0 ? diff : 0;
  }

  String get formattedCode {
    final digits = verificationCode.replaceAll(RegExp(r'\s+'), '');
    if (digits.length == 6) {
      return '${digits.substring(0, 3)} ${digits.substring(3)}';
    }
    return verificationCode;
  }

  factory PairingRequest.fromJson(
    Map<String, dynamic> json, {
    DateTime? fallbackNow,
  }) {
    final now = fallbackNow ?? DateTime.now();
    final created = _parseDateTime(json['created_at']) ?? now;
    final expires = _parseDateTime(json['expires_at']) ??
        created.add(const Duration(minutes: 2));
    final rawCode = (json['code'] ??
            json['verification_code'] ??
            json['digits'] ??
            json['pin'] ??
            '')
        .toString();
    return PairingRequest(
      id: (json['request_id'] ?? json['id'] ?? '').toString(),
      deviceName: (json['device_name'] ??
              json['device'] ??
              json['client_name'] ??
              '手机设备')
          .toString(),
      verificationCode: rawCode,
      remoteIp: (json['remote_ip'] ??
              json['client_ip'] ??
              json['ip'] ??
              '局域网设备')
          .toString(),
      createdAt: created,
      expiresAt: expires,
    );
  }

  static DateTime? _parseDateTime(Object? raw) {
    if (raw == null) return null;
    if (raw is int) {
      final ms = raw > 100000000000 ? raw : raw * 1000;
      return DateTime.fromMillisecondsSinceEpoch(ms);
    }
    if (raw is double) {
      final ms = raw > 100000000000 ? raw.round() : (raw * 1000).round();
      return DateTime.fromMillisecondsSinceEpoch(ms);
    }
    if (raw is String && raw.isNotEmpty) {
      return DateTime.tryParse(raw);
    }
    return null;
  }
}

class ReleaseInfo {
  const ReleaseInfo({
    required this.tagName,
    required this.version,
    required this.notes,
    required this.htmlUrl,
    this.publishedAt,
    this.assetName,
    this.assetDownloadUrl,
    this.checksumAssetUrl,
    this.expectedSha256,
  });

  final String tagName;
  final String version;
  final String notes;
  final String htmlUrl;
  final DateTime? publishedAt;
  final String? assetName;
  final String? assetDownloadUrl;
  final String? checksumAssetUrl;
  final String? expectedSha256;
}

enum UpdateOutcome {
  upToDate,
  updateAvailable,
  succeeded,
  rolledBack,
  failed,
}

class UpdateResult {
  const UpdateResult({
    required this.outcome,
    required this.currentVersion,
    required this.message,
    this.targetVersion,
    this.release,
    this.backupDir,
    this.rolledBack = false,
  });

  final UpdateOutcome outcome;
  final String currentVersion;
  final String? targetVersion;
  final ReleaseInfo? release;
  final String? backupDir;
  final bool rolledBack;
  final String message;
}
