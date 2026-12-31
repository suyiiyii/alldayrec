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
    this.includeParentEnvironment = true,
  });

  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String? workingDirectory;
  final bool includeParentEnvironment;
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
      includeParentEnvironment: spec.includeParentEnvironment,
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
        return '未检测到 ffmpeg（请使用打包脚本捆绑或安装静态 ffmpeg）';
    }
  }
}

class ServerCommandResolver {
  ServerCommandResolver({
    this.bundledServerPath = '',
    this.bundledPythonPath = '',
    this.bundledFfmpegPath = '',
    this.fileExists,
    this.dirExists,
    this.whichLookup,
    bool? isWindows,
    Map<String, String>? environment,
  })  : _isWindows = isWindows ?? Platform.isWindows,
        _environment = environment;

  final String bundledServerPath;
  final String bundledPythonPath;
  final String bundledFfmpegPath;
  final bool Function(String path)? fileExists;
  final bool Function(String path)? dirExists;
  final String? Function(String executable)? whichLookup;
  final bool _isWindows;
  final Map<String, String>? _environment;

  p.Context get _path => _isWindows ? p.windows : p.posix;

  Map<String, String> get _baseEnv => _environment ?? Platform.environment;

  bool _exists(String path) {
    if (path.isEmpty) return false;
    return (fileExists ?? (String f) => File(f).existsSync())(path);
  }

  bool _directoryExists(String path) {
    if (path.isEmpty) return false;
    return (dirExists ?? (String d) => Directory(d).existsSync())(path);
  }

  String? _envValue(Map<String, String> env, String name) {
    if (!_isWindows) return env[name];
    final direct = env[name];
    if (direct != null) return direct;
    final lower = name.toLowerCase();
    for (final entry in env.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  void _removeEnvIgnoreCase(Map<String, String> env, String name) {
    final lower = name.toLowerCase();
    env.removeWhere((key, _) => key.toLowerCase() == lower);
  }

  void _prependPath(Map<String, String> env, String dir) {
    if (dir.isEmpty) return;
    final sep = _isWindows ? ';' : ':';
    String pathKey = 'PATH';
    if (_isWindows) {
      for (final key in env.keys) {
        if (key.toLowerCase() == 'path') {
          pathKey = key;
          break;
        }
      }
    }
    final current = env[pathKey] ?? '';
    env[pathKey] = current.isEmpty ? dir : '$dir$sep$current';
  }

  String? _which(String name) {
    if (whichLookup != null) return whichLookup!(name);
    final env = _baseEnv;
    final envPath = _envValue(env, 'PATH') ?? '';
    final sep = _isWindows ? ';' : ':';
    final candidates = <String>[
      ...envPath.split(sep).where((e) => e.isNotEmpty),
      if (!_isWindows && Platform.isMacOS) p.posix.join('/', 'opt', 'homebrew', 'bin'),
      if (!_isWindows && Platform.isMacOS) '/usr/local/bin',
      if (!_isWindows && Platform.isMacOS)
        p.posix.join(_envValue(env, 'HOME') ?? '', '.local', 'bin'),
      if (_isWindows && (_envValue(env, 'USERPROFILE') ?? '').isNotEmpty)
        p.windows.join(_envValue(env, 'USERPROFILE')!, '.local', 'bin'),
      if (_isWindows && (_envValue(env, 'LOCALAPPDATA') ?? '').isNotEmpty)
        p.windows.join(
          _envValue(env, 'LOCALAPPDATA')!,
          'Programs',
          'AllDayRec',
          'server',
          'python',
        ),
    ];
    final binaryName = _isWindows && !name.toLowerCase().endsWith('.exe')
        ? '$name.exe'
        : name;
    for (final dir in candidates) {
      final candidate = _path.join(dir, binaryName);
      if (_exists(candidate)) {
        return candidate;
      }
    }
    return null;
  }

  /// Splits a custom command line into an argv list without invoking a shell.
  /// Supports double-quoted paths containing spaces (e.g. `"C:\Program Files\...\python.exe" -m alldayrec`).
  static List<String> splitCommandLine(String command) {
    final result = <String>[];
    final current = StringBuffer();
    var inQuotes = false;
    var hasToken = false;

    for (var i = 0; i < command.length; i++) {
      final ch = command[i];
      if (ch == '"') {
        inQuotes = !inQuotes;
        hasToken = true;
        continue;
      }
      if (!inQuotes && (ch == ' ' || ch == '\t')) {
        if (hasToken) {
          result.add(current.toString());
          current.clear();
          hasToken = false;
        }
        continue;
      }
      current.write(ch);
      hasToken = true;
    }
    if (hasToken) {
      result.add(current.toString());
    }
    return result;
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

  bool _isPythonExecutable(String path) {
    final base = _path.basename(path).toLowerCase();
    return base == 'python.exe' ||
        base == 'pythonw.exe' ||
        base == 'python' ||
        base == 'python3';
  }

  ProcessLaunchSpec _buildPythonLaunchSpec({
    required String pythonExe,
    required int port,
    required Map<String, String> env,
  }) {
    env['PYTHONDONTWRITEBYTECODE'] = '1';
    env['PYTHONUTF8'] = '1';
    env['PYTHONIOENCODING'] = 'utf-8';
    env['PYTHONNOUSERSITE'] = '1';

    final parentDir = _path.dirname(pythonExe);
    final parentName = _path.basename(parentDir).toLowerCase();
    var isolateParentEnv = false;
    if (parentName == 'python') {
      // Relocatable standalone Windows bundle: server\python\python.exe + server\site-packages
      // Strictly strip any parent-inherited VIRTUAL_ENV/PYTHONPATH/PYTHONHOME
      // and disable parent env merging so host venvs cannot pollute the bundle.
      isolateParentEnv = true;
      _removeEnvIgnoreCase(env, 'VIRTUAL_ENV');
      _removeEnvIgnoreCase(env, 'PYTHONPATH');
      _removeEnvIgnoreCase(env, 'PYTHONHOME');

      env['PYTHONHOME'] = parentDir;
      _prependPath(env, parentDir);

      final sitePackages = _path.join(_path.dirname(parentDir), 'site-packages');
      if (_directoryExists(sitePackages)) {
        env['PYTHONPATH'] = sitePackages;
      }
    } else if (parentName == 'scripts' || parentName == 'bin') {
      final venvDir = _path.dirname(parentDir);
      env['VIRTUAL_ENV'] = venvDir;
      _prependPath(env, parentDir);

      final siblingPythonHome = _path.join(_path.dirname(venvDir), 'python');
      if (_directoryExists(siblingPythonHome)) {
        env['PYTHONHOME'] = siblingPythonHome;
        _prependPath(env, siblingPythonHome);
      }
    }

    return ProcessLaunchSpec(
      executable: pythonExe,
      arguments: <String>['-m', 'alldayrec', '--port', '$port'],
      environment: env,
      includeParentEnvironment: !isolateParentEnv,
    );
  }

  ProcessLaunchSpec resolveServerSpec({
    required int port,
    required String dataDir,
    String? customCommand,
  }) {
    final env = Map<String, String>.from(_baseEnv);
    env['DATA_DIR'] = dataDir;
    env['PORT'] = '$port';
    env['PYTHONDONTWRITEBYTECODE'] = '1';
    if (_isWindows) {
      env['PYTHONUTF8'] = '1';
      env['PYTHONIOENCODING'] = 'utf-8';
    }

    final ffmpeg = resolveFfmpeg();
    if (ffmpeg.binaryPath != null) {
      _prependPath(env, _path.dirname(ffmpeg.binaryPath!));
    }

    if (customCommand != null && customCommand.trim().isNotEmpty) {
      final parts = splitCommandLine(customCommand.trim());
      if (parts.isNotEmpty) {
        return ProcessLaunchSpec(
          executable: parts.first,
          arguments: <String>[...parts.skip(1), '--port', '$port'],
          environment: env,
        );
      }
    }

    if (_exists(bundledPythonPath)) {
      return _buildPythonLaunchSpec(
        pythonExe: bundledPythonPath,
        port: port,
        env: env,
      );
    }

    if (_exists(bundledServerPath)) {
      if (_isPythonExecutable(bundledServerPath)) {
        return _buildPythonLaunchSpec(
          pythonExe: bundledServerPath,
          port: port,
          env: env,
        );
      }
      return ProcessLaunchSpec(
        executable: bundledServerPath,
        arguments: <String>['--port', '$port'],
        environment: env,
      );
    }

    final installed = _which('alldayrec');
    if (installed != null) {
      return ProcessLaunchSpec(
        executable: installed,
        arguments: <String>['--port', '$port'],
        environment: env,
      );
    }

    final uvx = _which('uvx') ?? (_isWindows ? 'uvx.exe' : 'uvx');
    return ProcessLaunchSpec(
      executable: uvx,
      arguments: <String>['alldayrec', '--port', '$port'],
      environment: env,
    );
  }
}

typedef HealthProbeFn = Future<ServerHealthStatus> Function(int port);
typedef BoolHealthCheckFn = Future<bool> Function(int port);
typedef NowFn = DateTime Function();
typedef ProcessStartedHook = Future<bool> Function(int pid);
typedef ProcessTreeTerminateHook = Future<bool> Function(int pid, {bool force});

/// Manages the local AllDayRec backend process:
/// - Port 8770 conflict detection (never launches a duplicate process)
/// - Continuous health monitoring (handles slow cold starts > 20s and setup->running transitions)
/// - External 8770 server disappearance detection (recovers back to `stopped`)
/// - Unexpected exit auto-restart with exponential backoff & circuit breaker
/// - Sanitized rolling log buffer + owner-only (0600) size-rotated disk log
class ServerSupervisor extends ChangeNotifier {
  ServerSupervisor({
    required this.portProbe,
    required this.processLauncher,
    required this.commandResolver,
    HealthProbeFn? healthProbe,
    BoolHealthCheckFn? healthCheck,
    required String dataDir,
    int port = 8770,
    String? customServerCommand,
    this.maxConsecutiveFailures = 5,
    this.initialBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    this.stableRunThreshold = const Duration(seconds: 60),
    this.healthPollInterval = const Duration(milliseconds: 300),
    this.gracefulStopTimeout = const Duration(seconds: 12),
    this.forceStopTimeout = const Duration(seconds: 2),
    this.maxLogLines = 500,
    this.maxLogFileBytes = 2 * 1024 * 1024,
    this.onProcessStarted,
    this.requireProcessAttachment = false,
    this.terminateProcessTree,
    NowFn? now,
    File? logFile,
  })  : assert(
          healthProbe != null || healthCheck != null,
          'Provide either healthProbe or healthCheck',
        ),
        healthProbe = healthProbe ??
            ((int p) async => (await healthCheck!(p))
                ? ServerHealthStatus.running
                : ServerHealthStatus.down),
        _dataDir = dataDir,
        _port = port,
        _customServerCommand = customServerCommand,
        _now = now ?? DateTime.now,
        _logFile = logFile ?? File(p.join(dataDir, 'logs', 'launcher-server.log'));

  final PortProbe portProbe;
  final ProcessLauncher processLauncher;
  final ServerCommandResolver commandResolver;
  final HealthProbeFn healthProbe;
  final NowFn _now;
  final File _logFile;

  final int maxConsecutiveFailures;
  final Duration initialBackoff;
  final Duration maxBackoff;
  final Duration stableRunThreshold;
  final Duration healthPollInterval;
  final Duration gracefulStopTimeout;
  final Duration forceStopTimeout;
  final int maxLogLines;
  final int maxLogFileBytes;
  final ProcessStartedHook? onProcessStarted;
  final bool requireProcessAttachment;
  final ProcessTreeTerminateHook? terminateProcessTree;

  String _dataDir;
  int _port;
  String? _customServerCommand;

  ServerRunState _state = ServerRunState.stopped;
  ManagedProcess? _process;
  Future<ManagedProcess>? _pendingLaunch;
  bool _treeStopUnverified = false;
  DateTime? _startedAt;
  DateTime? _nextRetryAt;
  int _consecutiveFailures = 0;
  int? _lastExitCode;
  String? _failureReason;
  String? _conflictMessage;
  Uri? _internalBootstrapUrl;
  bool _manualStopRequested = false;
  bool _disposed = false;
  bool _logModeApplied = false;
  Timer? _restartTimer;
  Timer? _healthMonitorTimer;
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
  bool get hasStuckProcess =>
      (_process != null || _treeStopUnverified) &&
      _state == ServerRunState.failed;
  FfmpegResolution get ffmpegResolution => commandResolver.resolveFfmpeg();

  /// One-time setup or login URL parsed from server stdout (kept in memory only, never logged).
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
    if (_state == ServerRunState.starting ||
        _state == ServerRunState.running ||
        _state == ServerRunState.setupRequired) {
      return;
    }
    if (_process != null || _treeStopUnverified) {
      _state = ServerRunState.failed;
      _failureReason = _process != null
          ? '上一个服务端进程（PID ${_process!.pid}）尚未退出，已阻止重复启动，请先在任务管理器中确认并结束该进程。'
          : '上一次托管进程树终止未确认成功，已阻止重复启动，请先在任务管理器中确认并清理残余进程。';
      _appendLog(
        '[launcher] refusing to start duplicate server while previous process/tree stop is unverified',
      );
      notifyListeners();
      return;
    }
    _restartTimer?.cancel();
    _restartTimer = null;
    _healthMonitorTimer?.cancel();
    _healthMonitorTimer = null;
    _manualStopRequested = false;
    _nextRetryAt = null;
    _conflictMessage = null;
    _internalBootstrapUrl = null;
    if (resetFailures) {
      _consecutiveFailures = 0;
      _failureReason = null;
      _lastExitCode = null;
    }

    // Reserve generation BEFORE awaiting port probe so a concurrent stop() cancels cleanly.
    _generation += 1;
    final gen = _generation;
    _state = ServerRunState.starting;
    notifyListeners();

    // Step 1: Check port 8770 before spawning anything.
    final probe = await portProbe.check(_port);
    if (_disposed || _manualStopRequested || gen != _generation) {
      return;
    }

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
    final spec = commandResolver.resolveServerSpec(
      port: _port,
      dataDir: _dataDir,
      customCommand: _customServerCommand,
    );
    _appendLog('[launcher] starting server on port $_port via ${spec.executable}');

    ManagedProcess proc;
    final launchFuture = processLauncher.start(spec);
    _pendingLaunch = launchFuture;
    try {
      proc = await launchFuture;
    } catch (_) {
      if (identical(_pendingLaunch, launchFuture)) {
        _pendingLaunch = null;
      }
      _handleUnexpectedExit(
        gen,
        exitCode: -1,
        explicitReason: '无法拉起服务端进程（${p.basename(spec.executable)}），请检查运行环境。',
      );
      return;
    }
    if (identical(_pendingLaunch, launchFuture)) {
      _pendingLaunch = null;
    }

    if (_disposed || gen != _generation || _manualStopRequested) {
      // When stop() was requested concurrently, stop() awaits `launchFuture`
      // and owns verified termination; only dispose() without stop() kills here.
      if (_disposed && !_manualStopRequested) {
        proc.kill(ProcessSignal.sigkill);
      }
      return;
    }

    _process = proc;
    _startedAt = _now();
    _attachProcessStreams(proc);

    // Observe early exit during async OS Job Object attachment so a crash-on-boot
    // is diagnosed normally instead of misreported as an OS binding error.
    var exitedDuringAttach = false;
    int? earlyExitCode;
    unawaited(
      proc.exitCode.then((code) {
        exitedDuringAttach = true;
        earlyExitCode = code;
      }),
    );

    if (onProcessStarted != null) {
      var attached = false;
      try {
        attached = await onProcessStarted!(proc.pid);
      } catch (_) {
        attached = false;
      }

      if (_disposed || gen != _generation || _manualStopRequested) {
        if (!exitedDuringAttach) {
          if (attached && terminateProcessTree != null) {
            try {
              await terminateProcessTree!(proc.pid, force: true);
            } catch (_) {}
          }
          proc.kill(ProcessSignal.sigkill);
        }
        return;
      }

      if (exitedDuringAttach) {
        _handleUnexpectedExit(gen, exitCode: earlyExitCode ?? -1);
        return;
      }

      if (!attached && requireProcessAttachment) {
        // Fail closed: never leave an unmanaged server process running outside
        // the Windows Job Object (would risk orphan python.exe on crash/quit).
        _generation += 1;
        _appendLog(
          '[launcher] failed to attach server process (pid=${proc.pid}) to OS job object; terminating process and aborting start',
        );
        proc.kill(ProcessSignal.sigkill);
        var abortedCleanly = false;
        try {
          await proc.exitCode.timeout(forceStopTimeout);
          abortedCleanly = true;
        } on TimeoutException {
          abortedCleanly = false;
        }
        _clearLogSubs();
        _startedAt = null;
        _state = ServerRunState.failed;
        _nextRetryAt = null;
        if (abortedCleanly) {
          _process = null;
          _failureReason = '无法将服务端进程绑定到 Windows Job Object，已立即终止进程以防止孤儿进程。';
        } else {
          _failureReason =
              '无法将服务端进程绑定到 Windows Job Object，且终止进程（PID ${proc.pid}）超时，请在任务管理器中检查并结束该进程。';
          unawaited(
            proc.exitCode.then((_) {
              if (!_disposed && identical(_process, proc)) {
                _process = null;
                notifyListeners();
              }
            }),
          );
        }
        notifyListeners();
        return;
      }
    }

    // Watch unexpected exit asynchronously.
    if (exitedDuringAttach) {
      _handleUnexpectedExit(gen, exitCode: earlyExitCode ?? -1);
      return;
    }
    unawaited(
      proc.exitCode.then((code) {
        _handleUnexpectedExit(gen, exitCode: code);
      }),
    );

    // Probe health once immediately, then keep monitoring until ready or stopped
    // (never gets stuck in `starting` even if cold model download takes > 20s).
    await _probeManagedHealth(gen);
    _startHealthMonitor(gen);
  }

  void _startHealthMonitor(int gen) {
    _healthMonitorTimer?.cancel();
    _healthMonitorTimer = null;
    if (_disposed ||
        gen != _generation ||
        _manualStopRequested ||
        (_state != ServerRunState.starting &&
            _state != ServerRunState.setupRequired)) {
      return;
    }
    _healthMonitorTimer = Timer.periodic(healthPollInterval, (_) {
      if (_disposed || gen != _generation || _manualStopRequested) {
        _healthMonitorTimer?.cancel();
        _healthMonitorTimer = null;
        return;
      }
      if (_state == ServerRunState.starting ||
          _state == ServerRunState.setupRequired) {
        unawaited(_probeManagedHealth(gen));
      } else {
        _healthMonitorTimer?.cancel();
        _healthMonitorTimer = null;
      }
    });
  }

  Future<void> _probeManagedHealth(int gen) async {
    if (_disposed || gen != _generation || _manualStopRequested) return;
    ServerHealthStatus health;
    try {
      health = await healthProbe(_port);
    } catch (_) {
      return;
    }
    if (_disposed || gen != _generation || _manualStopRequested) return;

    if (health == ServerHealthStatus.setup) {
      if (_state != ServerRunState.setupRequired) {
        _state = ServerRunState.setupRequired;
        _failureReason = null;
        _appendLog('[launcher] server ready for first-run setup on http://127.0.0.1:$_port/setup');
        notifyListeners();
      }
      return;
    }

    if (health == ServerHealthStatus.running) {
      final wasSetup = _state == ServerRunState.setupRequired;
      if (_state != ServerRunState.running) {
        _state = ServerRunState.running;
        _failureReason = null;
        if (wasSetup) {
          // Setup session completed; clear expired setup fragment URL.
          _internalBootstrapUrl = null;
        }
        _appendLog('[launcher] server healthy on http://127.0.0.1:$_port');
        notifyListeners();
      }
    }
  }

  /// Rechecks port 8770 while in `externalRunning` so stopping the external server
  /// cleanly transitions the launcher back to `stopped` (allowing local start).
  Future<void> recheckExternalServer() async {
    if (_disposed || _state != ServerRunState.externalRunning) return;
    final probe = await portProbe.check(_port);
    if (_disposed || _state != ServerRunState.externalRunning) return;

    if (probe == PortProbeResult.free) {
      _state = ServerRunState.stopped;
      _startedAt = null;
      _conflictMessage = null;
      _appendLog('[launcher] external server on port $_port stopped; launcher ready to start');
      notifyListeners();
    } else if (probe == PortProbeResult.occupiedByOther) {
      _state = ServerRunState.portConflict;
      _startedAt = null;
      _conflictMessage =
          '$_port 端口已被其他程序占用，未启动冲突进程。请先关闭占用 $_port 端口的程序后重试。';
      _failureReason = _conflictMessage;
      notifyListeners();
    }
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

  // Matches both PR #636 setup link (`/setup#<session>`) and legacy `?token=` links.
  static final RegExp _bootstrapUrlPattern = RegExp(
    r'http://127\.0\.0\.1:\d+(?:/setup#[A-Za-z0-9._~+/=-]+|/(?:connect|setup)\?token=[A-Za-z0-9._~+/=-]+)',
  );

  void _handleProcessLine(String rawLine, {required bool isError}) {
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

    _healthMonitorTimer?.cancel();
    _healthMonitorTimer = null;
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

  /// Classifies unexpected process exit strictly from allowlisted categories.
  /// Never copies raw stdout/stderr lines into `failureReason` or `[launcher]` logs.
  String _inferFailureReason(int exitCode) {
    final recent = _logBuffer.reversed.take(20).join('\n');
    final lower = recent.toLowerCase();
    if (lower.contains('ffmpeg is not on path')) {
      return '未找到 ffmpeg，请确认已捆绑或安装静态 ffmpeg。';
    }
    if (lower.contains('not set:')) {
      final line = _logBuffer.reversed.firstWhere(
        (l) => l.toLowerCase().contains('not set:'),
        orElse: () => '',
      );
      final vars = RegExp(r'\b[A-Z][A-Z0-9_]{2,}\b')
          .allMatches(line)
          .map((m) => m.group(0)!)
          .toSet()
          .join(', ');
      return vars.isNotEmpty
          ? '缺少必要配置变量：$vars。'
          : '缺少必要的 API Key 或模型配置。';
    }
    if (lower.contains('address already in use') ||
        lower.contains('errno 48') ||
        lower.contains('winerror 10048') ||
        lower.contains('only one usage of each socket address')) {
      return '端口 $_port 已被占用。';
    }
    if (DiagnosticBuilder.isUpstreamAuthError(recent)) {
      return '上游 API 鉴权失败（401/403），请检查 API Key 配置。';
    }
    if (lower.contains('chmod 600 required')) {
      return '密钥文件权限必须为 0600。';
    }
    if (lower.contains('no space left on device') || lower.contains('disk full')) {
      return '磁盘空间不足。';
    }
    if (lower.contains('modulenotfounderror') ||
        lower.contains('command not found') ||
        lower.contains('no such file or directory')) {
      return '服务端运行环境或依赖缺失（退出码 $exitCode）。';
    }
    return '未识别错误（退出码 $exitCode）';
  }

  Future<void> stop() async {
    _manualStopRequested = true;
    _restartTimer?.cancel();
    _restartTimer = null;
    _healthMonitorTimer?.cancel();
    _healthMonitorTimer = null;
    _nextRetryAt = null;
    _generation += 1;

    var proc = _process;
    if (proc == null && _pendingLaunch != null) {
      final inflight = _pendingLaunch!;
      try {
        proc = await inflight;
        _process = proc;
      } catch (_) {
        proc = null;
      }
    }
    if (proc == null) {
      if (_treeStopUnverified) {
        _state = ServerRunState.failed;
      } else if (_state != ServerRunState.externalRunning) {
        _state = ServerRunState.stopped;
        _startedAt = null;
      }
      notifyListeners();
      return;
    }

    _appendLog('[launcher] stopping server process (pid=${proc.pid})');
    var exited = false;
    var treeConfirmed = true;
    if (terminateProcessTree != null) {
      var softSent = false;
      try {
        softSent = await terminateProcessTree!(proc.pid, force: false);
      } catch (_) {}
      if (softSent) {
        try {
          await proc.exitCode.timeout(gracefulStopTimeout);
          exited = true;
        } on TimeoutException {
          exited = false;
        }
      }
      if (!exited) {
        _appendLog('[launcher] terminating managed server process tree (pid=${proc.pid})');
        var forceOk = false;
        try {
          forceOk = await terminateProcessTree!(proc.pid, force: true);
        } catch (_) {
          forceOk = false;
        }
        treeConfirmed = forceOk;
        if (!forceOk) {
          _appendLog(
            '[launcher] native process-tree termination failed (pid=${proc.pid}); trying direct root kill without marking tree clean',
          );
          proc.kill(ProcessSignal.sigkill);
        }
        try {
          await proc.exitCode.timeout(forceStopTimeout);
          exited = true;
        } on TimeoutException {
          exited = false;
        }
      }
    } else {
      proc.kill(ProcessSignal.sigterm);
      try {
        await proc.exitCode.timeout(gracefulStopTimeout);
        exited = true;
      } on TimeoutException {
        _appendLog('[launcher] server did not exit in time; sending SIGKILL');
        proc.kill(ProcessSignal.sigkill);
        try {
          await proc.exitCode.timeout(forceStopTimeout);
          exited = true;
        } on TimeoutException {
          exited = false;
        }
      }
    }

    if (!exited || !treeConfirmed) {
      // Fail closed: never falsely report `stopped` when either root exit timed
      // out or Job Object process-tree termination was not confirmed.
      _state = ServerRunState.failed;
      if (!treeConfirmed) {
        _treeStopUnverified = true;
      }
      _failureReason = !exited
          ? '停止服务端进程失败或超时（PID ${proc.pid} 仍未退出），已阻止重复启动，请在任务管理器中确认并结束该进程。'
          : '托管进程树终止未确认成功（PID ${proc.pid}），为防止孤儿进程残留已阻止重启，请在任务管理器中确认并清理残余进程。';
      _appendLog(
        '[launcher] failed to verify server stop (pid=${proc.pid}, exited=$exited, treeConfirmed=$treeConfirmed); refusing to report stopped',
      );
      if (exited) {
        _clearLogSubs();
        _process = null;
        _startedAt = null;
      } else {
        unawaited(
          proc.exitCode.then((_) {
            if (!_disposed && identical(_process, proc)) {
              _clearLogSubs();
              _process = null;
              _startedAt = null;
              if (_manualStopRequested &&
                  !_treeStopUnverified &&
                  _state == ServerRunState.failed) {
                _state = ServerRunState.stopped;
                _failureReason = null;
              }
              notifyListeners();
            }
          }),
        );
      }
      notifyListeners();
      return;
    }

    _clearLogSubs();
    _process = null;
    _treeStopUnverified = false;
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

  /// Ensures the supervisor never remains trapped in `updating` after a failed or aborted update.
  void exitUpdateMode() {
    if (_state == ServerRunState.updating) {
      _state = ServerRunState.stopped;
      notifyListeners();
    }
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
        _chmodPosix(_logFile.parent.path, '700');
      }
      if (_logFile.existsSync() && _logFile.lengthSync() >= maxLogFileBytes) {
        final rotated = File('${_logFile.path}.1');
        if (rotated.existsSync()) {
          rotated.deleteSync();
        }
        _logFile.renameSync(rotated.path);
        _logModeApplied = false;
      }
      final existed = _logFile.existsSync();
      final ts = _now().toIso8601String();
      _logFile.writeAsStringSync(
        '$ts $line\n',
        mode: FileMode.append,
        flush: false,
      );
      if (!existed || !_logModeApplied) {
        _chmodPosix(_logFile.path, '600');
        _logModeApplied = true;
      }
    } catch (_) {
      // Never block server supervision on disk logging failure.
    }
  }

  void _chmodPosix(String path, String mode) {
    if (Platform.isWindows) return;
    try {
      Process.runSync('/bin/chmod', [mode, path]);
    } catch (_) {
      // Ignore on systems without /bin/chmod.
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
    _healthMonitorTimer?.cancel();
    _clearLogSubs();
    super.dispose();
  }
}
