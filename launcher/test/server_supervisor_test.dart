import 'dart:async';
import 'dart:io';

import 'package:alldayrec_launcher/models/launcher_models.dart';
import 'package:alldayrec_launcher/services/port_probe.dart';
import 'package:alldayrec_launcher/services/server_supervisor.dart';
import 'package:flutter_test/flutter_test.dart';

class FakePortProbe implements PortProbe {
  FakePortProbe(this.result);

  PortProbeResult result;
  int checkCount = 0;

  @override
  Future<PortProbeResult> check(int port) async {
    checkCount += 1;
    return result;
  }
}

class FakeManagedProcess implements ManagedProcess {
  FakeManagedProcess({this.pid = 4242});

  @override
  final int pid;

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
    completeExit(0);
    return true;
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

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('alldayrec_sup_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Port 8770 conflict detection', () {
    test('detects existing AllDayRec server and never spawns duplicate process', () async {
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

    test('LocalPortProbe distinguishes free, AllDayRec health, and other HTTP server', () async {
      final probe = LocalPortProbe();

      // 1. AllDayRec health server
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

      // 2. Non-AllDayRec server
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

      // 3. Free port after closing
      expect(await probe.check(freedPort), PortProbeResult.free);
    });
  });

  group('Process supervision, backoff & circuit breaker', () {
    test('restarts with exponential backoff and trips circuit breaker after max failures', () async {
      final probe = FakePortProbe(PortProbeResult.free);
      final fakeCrashKey = ['sk', 'crashdemo1234567890'].join('-');
      final processes = <FakeManagedProcess>[];
      final launcher = FakeProcessLauncher((_, attempt) {
        final proc = FakeManagedProcess(pid: 1000 + attempt);
        processes.add(proc);
        // Simulate immediate crash after launch.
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
        healthTimeout: const Duration(milliseconds: 50),
        healthPollInterval: const Duration(milliseconds: 10),
      );
      addTearDown(sup.dispose);

      expect(sup.computeBackoff(1), const Duration(milliseconds: 25));
      expect(sup.computeBackoff(2), const Duration(milliseconds: 50));
      expect(sup.computeBackoff(3), const Duration(milliseconds: 100));
      expect(sup.computeBackoff(4), const Duration(milliseconds: 100));

      await sup.start();

      // Wait for initial launch + 2 auto-restarts -> 3rd crash opens circuit breaker.
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(launcher.specs.length, 3);
      expect(sup.state, ServerRunState.failed);
      expect(sup.consecutiveFailures, 3);
      expect(sup.failureReason, isNotNull);
      expect(sup.failureReason, isNot(contains(fakeCrashKey)));
      expect(sup.sanitizedLogs.join('\n'), isNot(contains(fakeCrashKey)));
    });

    test('captures bootstrap URL in memory while redacting token from logs and stops cleanly', () async {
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
}
