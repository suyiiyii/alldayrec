import 'dart:async';
import 'dart:io';

import 'package:alldayrec_launcher/models/launcher_models.dart';
import 'package:alldayrec_launcher/services/port_probe.dart';
import 'package:alldayrec_launcher/services/server_supervisor.dart';
import 'package:flutter_test/flutter_test.dart';

class FakePortProbe implements PortProbe {
  FakePortProbe(this.result, [this.delay = Duration.zero]);

  PortProbeResult result;
  Duration delay;
  int checkCount = 0;

  @override
  Future<PortProbeResult> check(int port) async {
    checkCount += 1;
    if (delay > Duration.zero) {
      await Future<void>.delayed(delay);
    }
    return result;
  }
}

class FakeManagedProcess implements ManagedProcess {
  FakeManagedProcess({this.pid = 4242, this.ignoreKill = false});

  @override
  final int pid;
  final bool ignoreKill;

  final StreamController<String> _stdout = StreamController<String>.broadcast();
  final StreamController<String> _stderr = StreamController<String>.broadcast();
  final Completer<int> _exitCompleter = Completer<int>();
  final List<ProcessSignal> signals = <ProcessSignal>[];

  void emitStdout(String line) => _stdout.add(line);
  void emitStderr(String line) => _stderr.add(line);

  void completeExit(int code) {
    if (!_exitCompleter.isCompleted) {
      _exitCompleter.complete(code);
    }
    unawaited(_stdout.close());
    unawaited(_stderr.close());
  }

  @override
  Stream<String> get stdoutLines => _stdout.stream;

  @override
  Stream<String> get stderrLines => _stderr.stream;

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    if (!ignoreKill) {
      completeExit(0);
    }
    return !ignoreKill;
  }
}

class FakeProcessLauncher implements ProcessLauncher {
  FakeProcessLauncher(this.onStart);

  final FakeManagedProcess Function(ProcessLaunchSpec spec, int attempt) onStart;
  final List<ProcessLaunchSpec> specs = <ProcessLaunchSpec>[];

  @override
  Future<ManagedProcess> start(ProcessLaunchSpec spec) async {
    specs.add(spec);
    return onStart(spec, specs.length);
  }
}

class _DelayedProcessLauncher implements ProcessLauncher {
  _DelayedProcessLauncher(this.future);
  final Future<ManagedProcess> future;
  int startCalls = 0;

  @override
  Future<ManagedProcess> start(ProcessLaunchSpec spec) {
    startCalls += 1;
    return future;
  }
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('alldayrec_sup_test_');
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

  group('Port 8770 conflict detection & external recovery (P1-8, P2-3)', () {
    test('detects existing AllDayRec server, never duplicates, and recovers to stopped when external exits', () async {
      final probe = FakePortProbe(PortProbeResult.alldayrecRunning);
      final launcher = FakeProcessLauncher((_, _) => FakeManagedProcess());
      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
      );
      addTearDown(sup.dispose);

      await sup.start();
      expect(probe.checkCount, 1);
      expect(launcher.specs, isEmpty);
      expect(sup.state, ServerRunState.externalRunning);
      expect(sup.conflictMessage, contains('8770'));

      // External server stops -> recheck transitions cleanly back to stopped.
      probe.result = PortProbeResult.free;
      await sup.recheckExternalServer();
      expect(sup.state, ServerRunState.stopped);
      expect(sup.state.canStart, isTrue);
      expect(sup.conflictMessage, isNull);
    });

    test('detects unrelated port 8770 occupant and refuses to launch', () async {
      final probe = FakePortProbe(PortProbeResult.occupiedByOther);
      final launcher = FakeProcessLauncher((_, _) => FakeManagedProcess());
      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => false,
        dataDir: tempDir.path,
      );
      addTearDown(sup.dispose);

      await sup.start();

      expect(launcher.specs, isEmpty);
      expect(sup.state, ServerRunState.portConflict);
      expect(sup.conflictMessage, contains('已被其他程序占用'));
    });

    test('stop() during port probe cancels start cleanly without sticking in starting', () async {
      final probe = FakePortProbe(
        PortProbeResult.free,
        const Duration(milliseconds: 80),
      );
      final launcher = FakeProcessLauncher((_, _) => FakeManagedProcess());
      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
      );
      addTearDown(sup.dispose);

      final startFuture = sup.start();
      await sup.stop();
      await startFuture;

      expect(sup.state, ServerRunState.stopped);
      expect(sup.pid, isNull);
      expect(launcher.specs, isEmpty);
    });

    test('LocalPortProbe distinguishes free, AllDayRec health, and other HTTP server', () async {
      final probe = LocalPortProbe();

      final okServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      okServer.listen((req) {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"ok": true}')
          ..close();
      });
      final okPort = okServer.port;
      expect(await probe.check(okPort), PortProbeResult.alldayrecRunning);
      await okServer.close(force: true);

      final otherServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      otherServer.listen((req) {
        req.response
          ..statusCode = 404
          ..write('not alldayrec')
          ..close();
      });
      expect(await probe.check(otherServer.port), PortProbeResult.occupiedByOther);
      final freedPort = otherServer.port;
      await otherServer.close(force: true);

      expect(await probe.check(freedPort), PortProbeResult.free);
    });
  });

  group('Setup wizard, slow cold start, backoff & 0600 log rotation (P1-6, P1-7, P2-6)', () {
    test('captures PR #636 /setup#<session>, redacts disk/memory logs, and transitions setupRequired -> running', () async {
      final probe = FakePortProbe(PortProbeResult.free);
      var healthStatus = ServerHealthStatus.down;
      late FakeManagedProcess proc;
      final launcher = FakeProcessLauncher((_, _) {
        proc = FakeManagedProcess(pid: 8080);
        return proc;
      });

      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthProbe: (_) async => healthStatus,
        dataDir: tempDir.path,
        healthPollInterval: const Duration(milliseconds: 25),
      );
      addTearDown(sup.dispose);

      Future<void> waitForState(ServerRunState want) async {
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (sup.state != want && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
      }

      // Slow cold start: server stays down initially, then enters setup mode.
      await sup.start();
      expect(sup.state, ServerRunState.starting);

      final fakeSession = ['SESSION', 'DEMO', 'XYZ789'].join();
      proc.emitStdout('AllDayRec  http://127.0.0.1:8770/setup#$fakeSession');
      healthStatus = ServerHealthStatus.setup;
      await waitForState(ServerRunState.setupRequired);

      expect(sup.state, ServerRunState.setupRequired);
      expect(sup.bootstrapLoginUrl?.toString(), 'http://127.0.0.1:8770/setup#$fakeSession');
      expect(sup.sanitizedLogs.join('\n'), isNot(contains(fakeSession)));
      expect(File(sup.logFilePath).readAsStringSync(), isNot(contains(fakeSession)));

      if (!Platform.isWindows) {
        final mode = File(sup.logFilePath).statSync().mode & 0x1FF;
        expect(mode, 0x180, reason: 'log file must be 0600');
      }

      // User finishes setup in browser -> server transitions to regular running mode.
      healthStatus = ServerHealthStatus.running;
      await waitForState(ServerRunState.running);

      expect(sup.state, ServerRunState.running);
      expect(sup.bootstrapLoginUrl, isNull);

      await sup.stop();
      expect(sup.state, ServerRunState.stopped);
    });

    test('slow cold start becoming healthy after delay still reaches running (never stuck in starting)', () async {
      final probe = FakePortProbe(PortProbeResult.free);
      var healthy = false;
      final launcher = FakeProcessLauncher((_, _) => FakeManagedProcess(pid: 9002));

      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => healthy,
        dataDir: tempDir.path,
        healthPollInterval: const Duration(milliseconds: 20),
      );
      addTearDown(sup.dispose);

      await sup.start();
      expect(sup.state, ServerRunState.starting);

      // Simulate slow model download completing later.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      healthy = true;
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(sup.state, ServerRunState.running);
      await sup.stop();
    });

    test('rotates disk log when exceeding maxLogFileBytes', () async {
      final probe = FakePortProbe(PortProbeResult.free);
      late FakeManagedProcess proc;
      final launcher = FakeProcessLauncher((_, _) {
        proc = FakeManagedProcess(pid: 9003);
        return proc;
      });
      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
        maxLogFileBytes: 256,
      );
      addTearDown(sup.dispose);

      await sup.start();
      for (var i = 0; i < 12; i++) {
        proc.emitStdout('log-line-$i-${'x' * 40}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(File('${sup.logFilePath}.1').existsSync(), isTrue);
      await sup.stop();
    });

    test('restarts with exponential backoff and trips circuit breaker after max failures', () async {
      final probe = FakePortProbe(PortProbeResult.free);
      final fakeCrashKey = ['sk', 'crashdemo1234567890'].join('-');
      final processes = <FakeManagedProcess>[];
      final launcher = FakeProcessLauncher((_, attempt) {
        final proc = FakeManagedProcess(pid: 1000 + attempt);
        processes.add(proc);
        Future<void>.delayed(const Duration(milliseconds: 5), () {
          proc.emitStderr('DASHSCOPE_API_KEY=$fakeCrashKey missing');
          proc.completeExit(1);
        });
        return proc;
      });

      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => false,
        dataDir: tempDir.path,
        maxConsecutiveFailures: 2,
        initialBackoff: const Duration(milliseconds: 25),
        maxBackoff: const Duration(milliseconds: 100),
        healthPollInterval: const Duration(milliseconds: 10),
      );
      addTearDown(sup.dispose);

      expect(sup.computeBackoff(1), const Duration(milliseconds: 25));
      expect(sup.computeBackoff(2), const Duration(milliseconds: 50));
      expect(sup.computeBackoff(3), const Duration(milliseconds: 100));
      expect(sup.computeBackoff(4), const Duration(milliseconds: 100));

      await sup.start();
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (sup.state != ServerRunState.failed &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(launcher.specs.length, 3);
      expect(sup.state, ServerRunState.failed);
      expect(sup.consecutiveFailures, 3);
      expect(sup.failureReason, isNotNull);
      expect(sup.failureReason, isNot(contains(fakeCrashKey)));
      expect(sup.sanitizedLogs.join('\n'), isNot(contains(fakeCrashKey)));
    });

    test('never copies raw crash lines (transcript, unprefixed secret, KeyError name) into failureReason or launcher logs', () async {
      final rawUnprefixed = ['Z9xK2mQp', '7LwR4vN8tB'].join();
      final samples = <({String line, String forbidden})>[
        (line: '今天下午三点去医院复查核磁共振', forbidden: '医院复查'),
        (line: 'upstream rejected $rawUnprefixed unexpectedly', forbidden: rawUnprefixed),
        (line: "KeyError: '张伟'", forbidden: '张伟'),
      ];

      for (final sample in samples) {
        final probe = FakePortProbe(PortProbeResult.free);
        final launcher = FakeProcessLauncher((_, _) {
          final proc = FakeManagedProcess(pid: 5555);
          Future<void>.delayed(const Duration(milliseconds: 5), () {
            proc.emitStderr(sample.line);
            proc.completeExit(2);
          });
          return proc;
        });
        final sup = ServerSupervisor(
          portProbe: probe,
          processLauncher: launcher,
          commandResolver: ServerCommandResolver(),
          healthCheck: (_) async => false,
          dataDir: tempDir.path,
          maxConsecutiveFailures: 0,
        );
        addTearDown(sup.dispose);

        await sup.start();
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (sup.state != ServerRunState.failed &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        expect(sup.state, ServerRunState.failed);
        expect(sup.failureReason, '未识别错误（退出码 2）');
        expect(sup.failureReason, isNot(contains(sample.forbidden)));
        final launcherLogs = sup.sanitizedLogs
            .where((l) => l.startsWith('[launcher]'))
            .join('\n');
        expect(launcherLogs, isNot(contains(sample.forbidden)));
      }
    });

    test('prepends bundled ffmpeg dir to PATH and redacts legacy bootstrap token from logs', () async {
      final probe = FakePortProbe(PortProbeResult.free);
      late FakeManagedProcess proc;
      final launcher = FakeProcessLauncher((_, _) {
        proc = FakeManagedProcess(pid: 7777);
        return proc;
      });

      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(
          bundledFfmpegPath: '/bundle/Resources/bin/ffmpeg',
          fileExists: (path) => path == '/bundle/Resources/bin/ffmpeg',
        ),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
      );
      addTearDown(sup.dispose);

      await sup.start();
      expect(sup.state, ServerRunState.running);
      expect(launcher.specs.single.environment['PATH'], startsWith('/bundle/Resources/bin'));

      final fakeBootTok = ['boot', 'tok', '999'].join('_');
      proc.emitStdout('first start: open http://127.0.0.1:8770/connect?token=$fakeBootTok');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(sup.bootstrapLoginUrl?.queryParameters['token'], fakeBootTok);
      expect(sup.sanitizedLogs.join('\n'), isNot(contains(fakeBootTok)));

      await sup.stop();
      expect(sup.state, ServerRunState.stopped);
      expect(proc.signals, contains(ProcessSignal.sigterm));
    });
  });

  group('Windows command resolution, process tree hooks & auth error precision', () {
    test('resolves relocatable standalone server/python/python.exe + site-packages and strips parent VIRTUAL_ENV/PYTHONPATH/PYTHONHOME (P1-1)', () {
      final resolver = ServerCommandResolver(
        isWindows: true,
        bundledPythonPath:
            r'C:\Program Files\AllDayRec\server\python\python.exe',
        bundledFfmpegPath: r'C:\Program Files\AllDayRec\bin\ffmpeg.exe',
        fileExists: (path) =>
            path == r'C:\Program Files\AllDayRec\server\python\python.exe' ||
            path == r'C:\Program Files\AllDayRec\bin\ffmpeg.exe',
        dirExists: (path) =>
            path == r'C:\Program Files\AllDayRec\server\site-packages',
        environment: const <String, String>{
          'Path': r'C:\Windows\System32',
          'LOCALAPPDATA': r'C:\Users\demo\AppData\Local',
          'VIRTUAL_ENV': r'C:\Users\demo\other-venv',
          'PythonPath': r'C:\Users\demo\host-libs',
          'pythonhome': r'C:\Users\demo\host-python',
        },
      );

      final spec = resolver.resolveServerSpec(
        port: 8770,
        dataDir: r'C:\Users\demo\AppData\Local\AllDayRec',
      );

      expect(
        spec.executable,
        r'C:\Program Files\AllDayRec\server\python\python.exe',
      );
      expect(spec.arguments, ['-m', 'alldayrec', '--port', '8770']);
      expect(spec.includeParentEnvironment, isFalse);
      expect(spec.environment['DATA_DIR'], r'C:\Users\demo\AppData\Local\AllDayRec');
      expect(spec.environment['PYTHONDONTWRITEBYTECODE'], '1');
      expect(spec.environment['PYTHONUTF8'], '1');
      expect(spec.environment['PYTHONNOUSERSITE'], '1');
      expect(spec.environment['PYTHONHOME'], r'C:\Program Files\AllDayRec\server\python');
      expect(
        spec.environment['PYTHONPATH'],
        r'C:\Program Files\AllDayRec\server\site-packages',
      );
      expect(
        spec.environment.keys.map((k) => k.toLowerCase()),
        isNot(contains('virtual_env')),
      );
      expect(spec.environment['PYTHONPATH'], isNot(contains('host-libs')));
      expect(spec.environment.containsKey('PythonPath'), isFalse);
      expect(spec.environment.containsKey('pythonhome'), isFalse);
      // Must update existing `Path` key on Windows without creating a duplicate `PATH`.
      expect(spec.environment.containsKey('PATH'), isFalse);
      expect(
        spec.environment['Path'],
        allOf(
          contains(r'C:\Program Files\AllDayRec\bin;'),
          contains(r'C:\Program Files\AllDayRec\server\python;'),
          endsWith(r'C:\Windows\System32'),
        ),
      );
    });

    test('fails closed and terminates child immediately when Job Object attachment fails (P1-2)', () async {
      for (final throwError in [false, true]) {
        late FakeManagedProcess proc;
        final sup = ServerSupervisor(
          portProbe: FakePortProbe(PortProbeResult.free),
          processLauncher: FakeProcessLauncher((_, _) {
            proc = FakeManagedProcess(pid: 6150);
            return proc;
          }),
          commandResolver: ServerCommandResolver(),
          healthCheck: (_) async => true,
          dataDir: tempDir.path,
          requireProcessAttachment: true,
          onProcessStarted: (_) async {
            if (throwError) throw StateError('job bind error');
            return false;
          },
        );
        addTearDown(sup.dispose);

        await sup.start();

        expect(sup.state, ServerRunState.failed);
        expect(sup.pid, isNull);
        expect(sup.failureReason, contains('Job Object'));
        expect(proc.signals, contains(ProcessSignal.sigkill));
      }
    });

    test('cleans up child when stop() arrives during async Job Object attachment (P1-2)', () async {
      final attachGate = Completer<bool>();
      final terminated = <({int pid, bool force})>[];
      late FakeManagedProcess proc;
      final sup = ServerSupervisor(
        portProbe: FakePortProbe(PortProbeResult.free),
        processLauncher: FakeProcessLauncher((_, _) {
          proc = FakeManagedProcess(pid: 6151);
          return proc;
        }),
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
        requireProcessAttachment: true,
        onProcessStarted: (_) => attachGate.future,
        terminateProcessTree: (pid, {bool force = false}) async {
          terminated.add((pid: pid, force: force));
          if (force) {
            proc.completeExit(0);
            return true;
          }
          return false;
        },
      );
      addTearDown(sup.dispose);

      final startFuture = sup.start();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final stopFuture = sup.stop();
      attachGate.complete(true);
      await Future.wait([startFuture, stopFuture]);

      expect(sup.state, ServerRunState.stopped);
      expect(sup.pid, isNull);
      expect(terminated.any((t) => t.pid == 6151 && t.force), isTrue);
    });

    test('stop() awaits in-flight processLauncher.start() and verifies exit even when child ignores kill', () async {
      final launchCompleter = Completer<ManagedProcess>();
      final delayedLauncher = _DelayedProcessLauncher(launchCompleter.future);
      final sup = ServerSupervisor(
        portProbe: FakePortProbe(PortProbeResult.free),
        processLauncher: delayedLauncher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
        gracefulStopTimeout: const Duration(milliseconds: 25),
        forceStopTimeout: const Duration(milliseconds: 35),
      );
      addTearDown(sup.dispose);

      final startFuture = sup.start();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(delayedLauncher.startCalls, 1);

      var stopFinished = false;
      final stopFuture = sup.stop().then((_) => stopFinished = true);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      // Must NOT report stopped prematurely while start() is still in flight.
      expect(stopFinished, isFalse);

      final stuckProc = FakeManagedProcess(pid: 6188, ignoreKill: true);
      launchCompleter.complete(stuckProc);
      await Future.wait([startFuture, stopFuture]);

      expect(stopFinished, isTrue);
      expect(stuckProc.signals, contains(ProcessSignal.sigkill));
      expect(sup.state, ServerRunState.failed);
      expect(sup.hasStuckProcess, isTrue);
      expect(sup.pid, 6188);

      stuckProc.completeExit(0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sup.hasStuckProcess, isFalse);
      expect(sup.state, ServerRunState.stopped);
    });

    test('refuses to report stopped or respawn duplicate when force-stop times out and recovers on exit (P1-3)', () async {
      late FakeManagedProcess stuckProc;
      final launcher = FakeProcessLauncher((_, _) {
        stuckProc = FakeManagedProcess(pid: 6200, ignoreKill: true);
        return stuckProc;
      });
      final sup = ServerSupervisor(
        portProbe: FakePortProbe(PortProbeResult.free),
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
        gracefulStopTimeout: const Duration(milliseconds: 30),
        forceStopTimeout: const Duration(milliseconds: 40),
        terminateProcessTree: (pid, {bool force = false}) async => force,
      );
      addTearDown(sup.dispose);

      await sup.start();
      expect(sup.state, ServerRunState.running);

      await sup.stop();
      expect(sup.state, ServerRunState.failed);
      expect(sup.hasStuckProcess, isTrue);
      expect(sup.pid, 6200);
      expect(sup.failureReason, contains('停止服务端进程失败或超时'));

      // Refuses duplicate spawn while stuck process is still held.
      await sup.start();
      expect(launcher.specs.length, 1);
      expect(sup.state, ServerRunState.failed);
      expect(sup.pid, 6200);

      // Once the stuck process eventually exits, state recovers cleanly.
      stuckProc.completeExit(0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sup.hasStuckProcess, isFalse);
      expect(sup.pid, isNull);
      expect(sup.state, ServerRunState.stopped);
    });

    test('keeps failed/hasStuckProcess and blocks restart when terminateProcessTree returns false even if root kill exits (P1-3)', () async {
      late FakeManagedProcess rootProc;
      final launcher = FakeProcessLauncher((_, _) {
        rootProc = FakeManagedProcess(pid: 6201); // root kill succeeds immediately
        return rootProc;
      });
      final sup = ServerSupervisor(
        portProbe: FakePortProbe(PortProbeResult.free),
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
        gracefulStopTimeout: const Duration(milliseconds: 30),
        forceStopTimeout: const Duration(milliseconds: 40),
        terminateProcessTree: (pid, {bool force = false}) async => false,
      );
      addTearDown(sup.dispose);

      await sup.start();
      expect(sup.state, ServerRunState.running);

      await sup.stop();
      expect(rootProc.signals, contains(ProcessSignal.sigkill));
      // Even though root exited, process tree stop was NOT confirmed -> must NOT report stopped.
      expect(sup.state, ServerRunState.failed);
      expect(sup.hasStuckProcess, isTrue);
      expect(sup.failureReason, contains('托管进程树终止未确认成功'));

      // Restart must remain blocked until operator cleans up.
      await sup.start();
      expect(launcher.specs.length, 1);
      expect(sup.state, ServerRunState.failed);
      expect(sup.hasStuckProcess, isTrue);
    });

    test('parses quoted Windows custom command with spaces without shell splitting', () {
      final resolver = ServerCommandResolver(
        isWindows: true,
        fileExists: (_) => false,
        environment: const <String, String>{},
      );
      final spec = resolver.resolveServerSpec(
        port: 8770,
        dataDir: r'C:\Users\demo\AppData\Local\AllDayRec',
        customCommand: r'"C:\Program Files\Python312\python.exe" -m alldayrec',
      );
      expect(spec.executable, r'C:\Program Files\Python312\python.exe');
      expect(spec.arguments, ['-m', 'alldayrec', '--port', '8770']);
    });

    test('invokes Windows Job Object attach hook on start and process-tree terminate hook on stop', () async {
      final probe = FakePortProbe(PortProbeResult.free);
      final attached = <int>[];
      final terminated = <({int pid, bool force})>[];
      late FakeManagedProcess proc;
      final launcher = FakeProcessLauncher((_, _) {
        proc = FakeManagedProcess(pid: 6123);
        return proc;
      });

      final sup = ServerSupervisor(
        portProbe: probe,
        processLauncher: launcher,
        commandResolver: ServerCommandResolver(),
        healthCheck: (_) async => true,
        dataDir: tempDir.path,
        onProcessStarted: (pid) async {
          attached.add(pid);
          return true;
        },
        terminateProcessTree: (pid, {bool force = false}) async {
          terminated.add((pid: pid, force: force));
          if (force) {
            proc.completeExit(0);
            return true;
          }
          return false; // simulate consoleless Python process without HWND
        },
      );
      addTearDown(sup.dispose);

      await sup.start();
      expect(attached, [6123]);

      await sup.stop();
      expect(terminated, [
        (pid: 6123, force: false),
        (pid: 6123, force: true),
      ]);
      expect(sup.state, ServerRunState.stopped);
    });

    test('_inferFailureReason matches exact HTTP 401/403 and never misclassifies ports, PIDs, or timestamps', () async {
      final truePositives = <String>[
        'httpx.HTTPStatusError: Client error \'401 Unauthorized\' for url',
        'Upstream returned HTTP 403 Forbidden',
        'API failed with status_code=401',
        'HTTP/1.1 403 denied',
        'status: 401',
      ];
      for (final line in truePositives) {
        final sup = ServerSupervisor(
          portProbe: FakePortProbe(PortProbeResult.free),
          processLauncher: FakeProcessLauncher((_, _) {
            final proc = FakeManagedProcess(pid: 7001);
            Future<void>.delayed(const Duration(milliseconds: 5), () {
              proc.emitStderr(line);
              proc.completeExit(1);
            });
            return proc;
          }),
          commandResolver: ServerCommandResolver(),
          healthCheck: (_) async => false,
          dataDir: tempDir.path,
          maxConsecutiveFailures: 0,
        );
        addTearDown(sup.dispose);

        await sup.start();
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (sup.state != ServerRunState.failed &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          sup.failureReason,
          contains('401/403'),
          reason: 'Expected auth error classification for: $line',
        );
      }

      final falsePositives = <String>[
        '2027-01-01T04:01:23Z worker exited cleanly',
        '2027-01-01T14:03:05Z starting pipeline',
        'listening on http://127.0.0.1:4010 failed',
        'bound helper pid=40321 terminated',
        'ERROR 403 bytes remaining in buffer',
        'processed 401 audio frames before crash',
      ];
      for (final line in falsePositives) {
        final sup = ServerSupervisor(
          portProbe: FakePortProbe(PortProbeResult.free),
          processLauncher: FakeProcessLauncher((_, _) {
            final proc = FakeManagedProcess(pid: 7002);
            Future<void>.delayed(const Duration(milliseconds: 5), () {
              proc.emitStderr(line);
              proc.completeExit(1);
            });
            return proc;
          }),
          commandResolver: ServerCommandResolver(),
          healthCheck: (_) async => false,
          dataDir: tempDir.path,
          maxConsecutiveFailures: 0,
        );
        addTearDown(sup.dispose);

        await sup.start();
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (sup.state != ServerRunState.failed &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          sup.failureReason,
          '未识别错误（退出码 1）',
          reason: 'Must NOT misclassify as 401/403 auth failure: $line',
        );
      }
    });
  });
}
