import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/launcher_models.dart';
import 'diagnostic_redactor.dart';
import 'port_probe.dart';

/// Abstraction over an OS child process for deterministic unit testing.
abstract interface class ManagedProcess {
  int get pid;
  Stream<String> get stdoutLines;
  Stream<String> get stderrLines;
  Future<int> get exitCode;
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]);
}

class IoManagedProcess implements ManagedProcess {
  IoManagedProcess(this._process);

  final Process _process;

  @override
  int get pid => _process.pid;

  @override
  Stream<String> get stdoutLines =>
      _process.stdout.transform(utf8.decoder).transform(const LineSplitter());

  @override
  Stream<String> get stderrLines =>
      _process.stderr.transform(utf8.decoder).transform(const LineSplitter());

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _process.kill(signal);
}

class ProcessLaunchSpec {
  const ProcessLaunchSpec({
    required this.executable,
    required this.arguments,
    required this.environment,
    this.workingDirectory,
  });

  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String? workingDirectory;
}

abstract interface class ProcessLauncher {
  Future<ManagedProcess> start(ProcessLaunchSpec spec);
}

class IoProcessLauncher implements ProcessLauncher {
  @override
  Future<ManagedProcess> start(ProcessLaunchSpec spec) async {
    final proc = await Process.start(
      spec.executable,
      spec.arguments,
      workingDirectory: spec.workingDirectory,
      environment: spec.environment,
    );
    return IoManagedProcess(proc);
  }
}

class FfmpegResolution {
  const FfmpegResolution({
    required this.available,
    required this.source,
    this.binaryPath,
  });

  final bool available;

  /// 'bundled' | 'system' | 'missing'
  final String source;
  final String? binaryPath;

  String get displayStatus {
    switch (source) {
      case 'bundled':
        return '已使用随应用捆绑版本';
      case 'system':
        return '已使用系统 PATH 中的 ffmpeg';
      default:
        return '未检测到 ffmpeg（请使用打包脚本捆绑或安装 ffmpeg）';
    }
  }
}

class ServerCommandResolver {
  ServerCommandResolver({
    this.bundledServerPath = '',
    this.bundledFfmpegPath = '',
    this.fileExists,
    this.whichLookup,
  });

  final String bundledServerPath;
  final String bundledFfmpegPath;
  final bool Function(String path)? fileExists;
  final String? Function(String executable)? whichLookup;

  bool _exists(String path) {
    if (path.isEmpty) return false;
    return (fileExists ?? (String f) => File(f).existsSync())(path);
  }

  String? _which(String name) {
    if (whichLookup != null) return whichLookup!(name);
    final envPath = Platform.environment['PATH'] ?? '';
    final sep = Platform.isWindows ? ';' : ':';
    final candidates = <String>[
      ...envPath.split(sep).where((e) => e.isNotEmpty),
      if (Platform.isMacOS) p.join('/', 'opt', 'homebrew', 'bin'),
      if (Platform.isMacOS) '/usr/local/bin',
      if (Platform.isMacOS)
        p.join(Platform.environment['HOME'] ?? '', '.local', 'bin'),
    ];
    for (final dir in candidates) {
      final candidate = p.join(dir, Platform.isWindows ? '$name.exe' : name);
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    return null;
  }

  FfmpegResolution resolveFfmpeg() {
    if (_exists(bundledFfmpegPath)) {
      return FfmpegResolution(
        available: true,
        source: 'bundled',
        binaryPath: bundledFfmpegPath,
      );
    }
    final sys = _which('ffmpeg');
    if (sys != null) {
      return FfmpegResolution(
        available: true,
        source: 'system',
        binaryPath: sys,
      );
    }
    return const FfmpegResolution(available: false, source: 'missing');
  }

  ProcessLaunchSpec resolveServerSpec({
    required int port,
    required String dataDir,
    String? customCommand,
  }) {
    final env = Map<String, String>.from(Platform.environment);
    env['DATA_DIR'] = dataDir;
    env['PORT'] = '$port';

    final ffmpeg = resolveFfmpeg();
    if (ffmpeg.binaryPath != null) {
      final ffmpegDir = p.dirname(ffmpeg.binaryPath!);
      final sep = Platform.isWindows ? ';' : ':';
      final currentPath = env['PATH'] ?? '';
      env['PATH'] =
          currentPath.isEmpty ? ffmpegDir : '$ffmpegDir$sep$currentPath';
    }

    if (customCommand != null && customCommand.trim().isNotEmpty) {
      final parts = customCommand.trim().split(RegExp(r'\s+'));
      return ProcessLaunchSpec(
        executable: parts.first,
        arguments: [...parts.skip(1), '--port', '$port'],
        environment: env,
      );
    }

    if (_exists(bundledServerPath)) {
      return ProcessLaunchSpec(
        executable: bundledServerPath,
        arguments: ['--port', '$port'],
        environment: env,
      );
    }

    final installed = _which('alldayrec');
    if (installed != null) {
      return ProcessLaunchSpec(
        executable: installed,
        arguments: ['--port', '$port'],
        environment: env,
      );
    }

    final uvx = _which('uvx') ?? 'uvx';
    return ProcessLaunchSpec(
      executable: uvx,
      arguments: ['alldayrec', '--port', '$port'],
      environment: env,
    );
  }
}

typedef HealthCheckFn = Future<bool> Function(int port);
typedef NowFn = DateTime Function();

/// Manages the local AllDayRec backend process:
/// - Port 8770 conflict detection (never launches a duplicate process)
/// - Unexpected exit auto-restart with exponential backoff & circuit breaker
/// - Sanitized rolling log buffer + file log writer
class ServerSupervisor extends ChangeNotifier {
  ServerSupervisor({
    required this.portProbe,
    required this.processLauncher,
    required this.commandResolver,
    required this.healthCheck,
    required String dataDir,
    int port = 8770,
    String? customServerCommand,
    this.maxConsecutiveFailures = 5,
    this.initialBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    this.stableRunThreshold = const Duration(seconds: 60),
    this.healthPollInterval = const Duration(milliseconds: 300),
    this.healthTimeout = const Duration(seconds: 20),
    this.gracefulStopTimeout = const Duration(seconds: 5),
    this.maxLogLines = 500,
    NowFn? now,
    File? logFile,
  })  : _dataDir = dataDir,
        _port = port,
        _customServerCommand = customServerCommand,
        _now = now ?? DateTime.now,
        _logFile = logFile ?? File(p.join(dataDir, 'logs', 'launcher-server.log'));

  final PortProbe portProbe;
  final ProcessLauncher processLauncher;
  final ServerCommandResolver commandResolver;
  final HealthCheckFn healthCheck;
  final NowFn _now;
  final File _logFile;

  final int maxConsecutiveFailures;
  final Duration initialBackoff;
  final Duration maxBackoff;
  final Duration stableRunThreshold;
  final Duration healthPollInterval;
  final Duration healthTimeout;
  final Duration gracefulStopTimeout;
  final int maxLogLines;

  String _dataDir;
  int _port;
  String? _customServerCommand;

  ServerRunState _state = ServerRunState.stopped;
  ManagedProcess? _process;
  DateTime? _startedAt;
  DateTime? _nextRetryAt;
  int _consecutiveFailures = 0;
  int? _lastExitCode;
  String? _failureReason;
  String? _conflictMessage;
  Uri? _internalBootstrapUrl;
  bool _manualStopRequested = false;
  bool _disposed = false;
  Timer? _restartTimer;
  int _generation = 0;

  final List<String> _logBuffer = <String>[];
  final List<StreamSubscription<String>> _logSubs =
      <StreamSubscription<String>>[];

  ServerRunState get state => _state;
  int get port => _port;
  String get dataDir => _dataDir;
  DateTime? get startedAt => _startedAt;
  DateTime? get nextRetryAt => _nextRetryAt;
  int get consecutiveFailures => _consecutiveFailures;
  int? get lastExitCode => _lastExitCode;
  String? get failureReason => _failureReason;
  String? get conflictMessage => _conflictMessage;
  String get logFilePath => _logFile.path;
  int? get pid => _process?.pid;
  FfmpegResolution get ffmpegResolution => commandResolver.resolveFfmpeg();

  /// One-time bootstrap URL parsed from server stdout (only used to open browser, never logged).
  Uri? get bootstrapLoginUrl => _internalBootstrapUrl;

  /// Always returns sanitized logs with secrets and recording text stripped.
  List<String> get sanitizedLogs => List<String>.unmodifiable(_logBuffer);

  Duration get uptime {
    final start = _startedAt;
    if (start == null || !_state.isServiceReachable) {
      return Duration.zero;
    }
    final diff = _now().difference(start);
    return diff.isNegative ? Duration.zero : diff;
  }

  void configure({
    int? port,
    String? dataDir,
    String? customServerCommand,
  }) {
    if (port != null) _port = port;
    if (dataDir != null && dataDir.isNotEmpty) _dataDir = dataDir;
    if (customServerCommand != null) {
      _customServerCommand = customServerCommand;
    }
  }

  Duration computeBackoff(int failureCount) {
    if (failureCount <= 0) return Duration.zero;
    final multiplier = math.pow(2, failureCount - 1).toInt();
    final ms = initialBackoff.inMilliseconds * multiplier;
    return Duration(milliseconds: math.min(ms, maxBackoff.inMilliseconds));
  }

  Future<void> start({bool resetFailures = true}) async {
    if (_disposed) return;
    if (_state == ServerRunState.starting || _state == ServerRunState.running) {
      return;
    }
    _restartTimer?.cancel();
    _restartTimer = null;
    _manualStopRequested = false;
    _nextRetryAt = null;
    _conflictMessage = null;
    if (resetFailures) {
      _consecutiveFailures = 0;
      _failureReason = null;
      _lastExitCode = null;
    }

    // Step 1: Check port 8770 before spawning anything.
    final probe = await portProbe.check(_port);
    if (_disposed) return;

    if (probe == PortProbeResult.alldayrecRunning) {
      _state = ServerRunState.externalRunning;
      _startedAt ??= _now();
      _conflictMessage =
          '检测到 $_port 端口已有 AllDayRec 服务在运行，启动器未重复拉起进程。你可以直接打开网页或连接手机。';
      _appendLog('[launcher] port $_port already hosts an AllDayRec server; skipping duplicate start');
      notifyListeners();
      return;
    }

    if (probe == PortProbeResult.occupiedByOther) {
      _state = ServerRunState.portConflict;
      _conflictMessage =
          '$_port 端口已被其他程序占用，未启动冲突进程。请先关闭占用 $_port 端口的程序后重试。';
      _failureReason = _conflictMessage;
      _appendLog('[launcher] port $_port is occupied by another process; aborting start');
      notifyListeners();
      return;
    }

    // Step 2: Launch the managed server process.
    _state = ServerRunState.starting;
    _generation += 1;
    final gen = _generation;
    notifyListeners();

    final spec = commandResolver.resolveServerSpec(
      port: _port,
      dataDir: _dataDir,
      customCommand: _customServerCommand,
    );
    _appendLog('[launcher] starting server on port $_port via ${spec.executable}');

    ManagedProcess proc;
    try {
      proc = await processLauncher.start(spec);
    } catch (e) {
      _handleUnexpectedExit(
        gen,
        exitCode: -1,
        explicitReason: '无法拉起服务端进程（${spec.executable}）：$e',
      );
      return;
    }

    if (_disposed || gen != _generation || _manualStopRequested) {
      proc.kill(ProcessSignal.sigterm);
      return;
    }

    _process = proc;
    final launchTime = _now();
    _startedAt = launchTime;

    _attachProcessStreams(proc);

    // Watch unexpected exit asynchronously.
    unawaited(
      proc.exitCode.then((code) {
        _handleUnexpectedExit(gen, exitCode: code);
      }),
    );

    // Wait for HTTP health check so UI transitions cleanly to `running`.
    final healthy = await _waitForHealth(gen);
    if (_disposed || gen != _generation || _manualStopRequested) return;
    if (healthy && _state == ServerRunState.starting) {
      _state = ServerRunState.running;
      _failureReason = null;
      _appendLog('[launcher] server healthy on http://127.0.0.1:$_port');
      notifyListeners();
    }
  }

  Future<bool> _waitForHealth(int gen) async {
    final deadline = _now().add(healthTimeout);
    while (_now().isBefore(deadline)) {
      if (_disposed || gen != _generation || _manualStopRequested) {
        return false;
      }
      if (_state != ServerRunState.starting) {
        return _state == ServerRunState.running;
      }
      try {
        if (await healthCheck(_port)) {
          return true;
        }
      } catch (_) {
        // Still booting.
      }
      await Future<void>.delayed(healthPollInterval);
    }
    return false;
  }

  void _attachProcessStreams(ManagedProcess proc) {
    _clearLogSubs();
    _logSubs.add(
      proc.stdoutLines.listen(
        (line) => _handleProcessLine(line, isError: false),
        onError: (_) {},
      ),
    );
    _logSubs.add(
      proc.stderrLines.listen(
        (line) => _handleProcessLine(line, isError: true),
        onError: (_) {},
      ),
    );
  }

  static final RegExp _bootstrapUrlPattern = RegExp(
    r'http://127\.0\.0\.1:\d+/(?:connect|setup)\?token=[A-Za-z0-9._~+/=-]+',
  );

  void _handleProcessLine(String rawLine, {required bool isError}) {
    // Capture first-start login link in memory only; scrub before storing in logs.
    final match = _bootstrapUrlPattern.firstMatch(rawLine);
    if (match != null) {
      _internalBootstrapUrl = Uri.tryParse(match.group(0)!);
    }
    final prefix = isError ? '[stderr] ' : '[stdout] ';
    _appendLog('$prefix$rawLine');
  }

  void _handleUnexpectedExit(
    int gen, {
    required int exitCode,
    String? explicitReason,
  }) {
    if (_disposed || gen != _generation) return;

    _clearLogSubs();
    _process = null;
    _lastExitCode = exitCode;

    if (_manualStopRequested) {
      _state = ServerRunState.stopped;
      _startedAt = null;
      _appendLog('[launcher] server stopped gracefully (exit=$exitCode)');
      notifyListeners();
      return;
    }

    final ranFor = _startedAt != null
        ? _now().difference(_startedAt!)
        : Duration.zero;
    _startedAt = null;

    if (ranFor >= stableRunThreshold) {
      _consecutiveFailures = 0;
    }
    _consecutiveFailures += 1;

    final reason = DiagnosticRedactor.redactText(
      explicitReason ?? _inferFailureReason(exitCode),
    );
    _failureReason = reason;
    _appendLog(
      '[launcher] server exited unexpectedly (code=$exitCode, failure=$_consecutiveFailures/$maxConsecutiveFailures): $reason',
    );

    if (_consecutiveFailures > maxConsecutiveFailures) {
      _state = ServerRunState.failed;
      _nextRetryAt = null;
      notifyListeners();
      return;
    }

    final delay = computeBackoff(_consecutiveFailures);
    _state = ServerRunState.restarting;
    _nextRetryAt = _now().add(delay);
    notifyListeners();

    _restartTimer?.cancel();
    _restartTimer = Timer(delay, () {
      if (_disposed || _manualStopRequested) return;
      unawaited(start(resetFailures: false));
    });
  }

  String _inferFailureReason(int exitCode) {
    final recent = _logBuffer.reversed.take(15).join('\n');
    final lower = recent.toLowerCase();
    if (lower.contains('ffmpeg is not on path')) {
      return '未找到 ffmpeg，请确认已捆绑或安装 ffmpeg。';
    }
    if (lower.contains('not set:')) {
      final line = _logBuffer.reversed.firstWhere(
        (l) => l.toLowerCase().contains('not set:'),
        orElse: () => '缺少必要的 API Key 或模型配置。',
      );
      return line;
    }
    if (lower.contains('address already in use') || lower.contains('errno 48')) {
      return '端口 $_port 已被占用。';
    }
    for (final line in _logBuffer.reversed.take(10)) {
      if (!line.startsWith('[launcher]') && line.trim().isNotEmpty) {
        return '服务端异常退出（退出码 $exitCode）：$line';
      }
    }
    return '服务端异常退出（退出码 $exitCode）。';
  }

  Future<void> stop() async {
    _manualStopRequested = true;
    _restartTimer?.cancel();
    _restartTimer = null;
    _nextRetryAt = null;
    _generation += 1;

    final proc = _process;
    if (proc == null) {
      if (_state != ServerRunState.externalRunning) {
        _state = ServerRunState.stopped;
        _startedAt = null;
      }
      notifyListeners();
      return;
    }

    _appendLog('[launcher] stopping server process (pid=${proc.pid})');
    proc.kill(ProcessSignal.sigterm);
    try {
      await proc.exitCode.timeout(gracefulStopTimeout);
    } on TimeoutException {
      _appendLog('[launcher] server did not exit in time; sending SIGKILL');
      proc.kill(ProcessSignal.sigkill);
      try {
        await proc.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }

    _clearLogSubs();
    _process = null;
    _startedAt = null;
    _state = ServerRunState.stopped;
    notifyListeners();
  }

  /// Marks state as `updating` (stopping managed process first) so UI & tray reflect it.
  Future<void> enterUpdateMode() async {
    await stop();
    _state = ServerRunState.updating;
    notifyListeners();
  }

  void _appendLog(String raw) {
    final sanitized = DiagnosticRedactor.redactText(raw);
    _logBuffer.add(sanitized);
    if (_logBuffer.length > maxLogLines) {
      _logBuffer.removeRange(0, _logBuffer.length - maxLogLines);
    }
    _writeLogToDisk(sanitized);
  }

  void _writeLogToDisk(String line) {
    try {
      if (!_logFile.parent.existsSync()) {
        _logFile.parent.createSync(recursive: true);
      }
      final ts = _now().toIso8601String();
      _logFile.writeAsStringSync(
        '$ts $line\n',
        mode: FileMode.append,
        flush: false,
      );
    } catch (_) {
      // Never block server supervision on disk logging failure.
    }
  }

  void _clearLogSubs() {
    for (final sub in _logSubs) {
      unawaited(sub.cancel());
    }
    _logSubs.clear();
  }

  @override
  void dispose() {
    _disposed = true;
    _restartTimer?.cancel();
    _clearLogSubs();
    super.dispose();
  }
}
