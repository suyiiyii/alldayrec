import 'package:alldayrec_launcher/platform/desktop_host.dart';
import 'package:alldayrec_launcher/platform/windows_desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WindowsHostUtils - registry quoting & paths', () {
    test('quotes Windows executable paths containing spaces safely', () {
      expect(
        WindowsHostUtils.formatRegistryRunValue(
          r'C:\Program Files\AllDayRec\alldayrec_launcher.exe',
        ),
        r'"C:\Program Files\AllDayRec\alldayrec_launcher.exe"',
      );
      expect(
        WindowsHostUtils.formatRegistryRunValue(
          r'D:\Users\demo\AppData\Local\Programs\AllDayRec\alldayrec_launcher.exe',
        ),
        r'"D:\Users\demo\AppData\Local\Programs\AllDayRec\alldayrec_launcher.exe"',
      );
    });

    test('rejects quotes, control characters, empty and relative paths', () {
      final invalid = <String>[
        '',
        r'alldayrec_launcher.exe',
        r'\relative\path.exe',
        'C:\\Program Files\\AllDayRec\\app.exe" /c calc.exe',
        'C:\\AllDayRec\\app.exe\r\ncalc.exe',
        'C:\\AllDayRec\\app.exe\u0000extra',
      ];
      for (final path in invalid) {
        expect(
          () => WindowsHostUtils.formatRegistryRunValue(path),
          throwsArgumentError,
          reason: 'Should reject unsafe registry path: $path',
        );
      }
    });

    test('resolves %LOCALAPPDATA%\\AllDayRec with case-insensitive fallback', () {
      expect(
        WindowsHostUtils.resolveDefaultDataDir(const {
          'LOCALAPPDATA': r'C:\Users\demo\AppData\Local',
          'APPDATA': r'C:\Users\demo\AppData\Roaming',
        }),
        r'C:\Users\demo\AppData\Local\AllDayRec',
      );
      expect(
        WindowsHostUtils.resolveDefaultDataDir(const {
          'LocalAppData': r'D:\LocalData',
        }),
        r'D:\LocalData\AllDayRec',
      );
      expect(
        WindowsHostUtils.resolveDefaultDataDir(const {
          'USERPROFILE': r'C:\Users\demo',
        }),
        r'C:\Users\demo\AppData\Local\AllDayRec',
      );
    });

    test('matches HKCU Run value against current executable path and rejects moved portable paths (P2-2)', () {
      const currentExe =
          r'C:\Program Files\AllDayRec\alldayrec_launcher.exe';
      expect(
        WindowsHostUtils.isRegistryRunValueForExecutable(
          '"$currentExe"',
          currentExe,
        ),
        isTrue,
      );
      expect(
        WindowsHostUtils.isRegistryRunValueForExecutable(
          r'"c:\program files\alldayrec\alldayrec_launcher.exe"',
          currentExe,
        ),
        isTrue,
      );
      expect(
        WindowsHostUtils.isRegistryRunValueForExecutable(
          currentExe,
          currentExe,
        ),
        isTrue,
      );
      // Portable folder moved: stale Run entry pointing elsewhere must NOT report enabled.
      expect(
        WindowsHostUtils.isRegistryRunValueForExecutable(
          r'"D:\OldPortable\AllDayRec\alldayrec_launcher.exe"',
          currentExe,
        ),
        isFalse,
      );
      expect(
        WindowsHostUtils.isRegistryRunValueForExecutable('', currentExe),
        isFalse,
      );
    });
  });

  group('WindowsHostUtils - URL allowlist (ShellExecuteW protection)', () {
    test('allows loopback HTTP and allowlisted HTTPS project URLs', () {
      final allowed = <String>[
        'http://127.0.0.1:8770/',
        'http://127.0.0.1:8770/setup#session-token-123',
        'http://127.0.0.1:8770/connect?lang=zh',
        'http://localhost:8770/',
        'http://[::1]:8770/connect',
        'https://alldayrec.suyiiyii.top/',
        'https://alldayrec.suyiiyii.top/start',
        'https://suyiiyii.github.io/alldayrec/en/start',
        'https://github.com/suyiiyii/alldayrec/releases/tag/launcher-v0.2.0',
      ];
      for (final raw in allowed) {
        expect(
          WindowsHostUtils.isAllowedExternalUrl(Uri.parse(raw)),
          isTrue,
          reason: 'Expected allowlisted URL to pass: $raw',
        );
      }
    });

    test('rejects dangerous schemes, non-allowlisted hosts, userinfo, and injection payloads', () {
      final rejected = <String>[
        'file:///C:/Windows/System32/cmd.exe',
        'javascript:alert(1)',
        'cmd://calc.exe',
        'ms-msdt:/id',
        'ftp://127.0.0.1/file',
        'http://example.com/',
        'http://alldayrec.suyiiyii.top/', // must be https, not http
        'https://evil.example/start',
        'https://alldayrec.suyiiyii.top.evil.example/',
        'https://github.com/other/repo',
        'https://suyiiyii.github.io/other',
        ['https://user:pass', 'alldayrec.suyiiyii.top/'].join('@'),
        'http://127.0.0.1:8770/path|calc',
        'http://127.0.0.1:8770/path`whoami`',
      ];
      for (final raw in rejected) {
        final uri = Uri.tryParse(raw);
        if (uri != null) {
          expect(
            WindowsHostUtils.isAllowedExternalUrl(uri),
            isFalse,
            reason: 'Expected URL to be blocked: $raw',
          );
        }
      }
    });
  });

  group('WindowsHostUtils - tasklist argv helper', () {
    test('builds safe argument vector without shell strings and parses tasklist CSV', () {
      expect(
        WindowsHostUtils.buildTasklistArgs(4242),
        ['/FI', 'PID eq 4242', '/FO', 'CSV', '/NH'],
      );
      expect(
        () => WindowsHostUtils.buildTasklistArgs(0),
        throwsArgumentError,
      );

      expect(
        WindowsHostUtils.parseTasklistAlive(
          '"python.exe","4242","Console","1","45,120 K"\r\n',
          4242,
        ),
        isTrue,
      );
      expect(
        WindowsHostUtils.parseTasklistAlive(
          'INFO: No tasks are running which match the specified criteria.\r\n',
          4242,
        ),
        isFalse,
      );
      expect(
        WindowsHostUtils.parseTasklistAlive(
          '"python.exe","42420","Console","1","45,120 K"\r\n',
          4242,
        ),
        isFalse,
      );
    });

    test('terminateManagedProcessTree fails closed when native bridge is missing (no raw-PID taskkill)', () async {
      const unbound = MethodChannel('com.alldayrec.launcher/desktop-missing-test');
      final unboundHost = WindowsDesktopHost(channel: unbound);
      addTearDown(unboundHost.dispose);

      expect(
        await unboundHost.terminateManagedProcessTree(4242, force: true),
        isFalse,
      );
    });
  });

  group('WindowsDesktopHost - MethodChannel contract', () {
    const channel = MethodChannel(WindowsDesktopHost.channelName);
    late List<MethodCall> calls;
    late WindowsDesktopHost host;

    setUp(() {
      calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        calls.add(call);
        switch (call.method) {
          case 'isAutoStartEnabled':
            return true;
          case 'requestNotificationPermission':
          case 'showPairingNotification':
          case 'openUrl':
          case 'revealPath':
          case 'assignProcessToJob':
          case 'isProcessAlive':
          case 'terminateProcessTree':
            return true;
          case 'getRuntimeInfo':
            return <String, Object>{
              'platform': 'windows',
              'osVersion': 'Windows 11 Pro (Build 26100)',
              'bundlePath': r'C:\Program Files\AllDayRec',
              'bundledFfmpegPath': r'C:\Program Files\AllDayRec\bin\ffmpeg.exe',
              'bundledServerPath':
                  r'C:\Program Files\AllDayRec\server\python\python.exe',
              'defaultDataDir': r'C:\Users\demo\AppData\Local\AllDayRec',
            };
          default:
            return null;
        }
      });
      host = WindowsDesktopHost(channel: channel);
    });

    tearDown(() async {
      await host.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('invokes all native Win32 methods and blocks disallowed URLs before channel call', () async {
      await host.updateTray(
        const TraySnapshot(
          statusKey: 'running',
          statusLabel: '运行中',
          uptime: '00:05:10',
          pendingRecordings: 2,
          pendingPairings: 1,
          canStart: false,
          autoStartEnabled: true,
        ),
      );
      await host.setCloseToTray(true);
      await host.setPreventSleep(true);
      expect(await host.isAutoStartEnabled(), isTrue);
      await host.setAutoStart(true);
      expect(await host.requestNotificationPermission(), isTrue);
      expect(
        await host.showPairingNotification(
          requestId: 'req-win-1',
          deviceName: 'Phone',
          verificationCode: '123 456',
        ),
        isTrue,
      );
      await host.clearPairingNotification('req-win-1');

      // Disallowed URL must be rejected in Dart and never cross the MethodChannel.
      expect(
        await host.openUrl(Uri.parse('file:///C:/Windows/System32/calc.exe')),
        isFalse,
      );
      expect(
        calls.where((c) => c.method == 'openUrl'),
        isEmpty,
      );

      // Allowlisted URL reaches native ShellExecuteW handler.
      expect(
        await host.openUrl(Uri.parse('http://127.0.0.1:8770/')),
        isTrue,
      );
      expect(
        await host.revealPath(r'C:\Users\demo\AppData\Local\AllDayRec\logs'),
        isTrue,
      );

      // Job Object & Windows process tree hooks.
      expect(await host.attachManagedProcess(1234), isTrue);
      expect(await host.isProcessAlive(1234), isTrue);
      expect(await host.terminateManagedProcessTree(1234, force: true), isTrue);

      final info = await host.getRuntimeInfo();
      expect(info.platform, 'windows');
      expect(info.defaultDataDir, r'C:\Users\demo\AppData\Local\AllDayRec');
      expect(info.bundledServerPath, endsWith(r'python\python.exe'));
      expect(info.bundledFfmpegPath, endsWith(r'bin\ffmpeg.exe'));

      expect(
        calls.map((c) => c.method),
        containsAll(<String>[
          'updateTray',
          'setCloseToTray',
          'setPreventSleep',
          'isAutoStartEnabled',
          'setAutoStart',
          'requestNotificationPermission',
          'showPairingNotification',
          'clearPairingNotification',
          'openUrl',
          'revealPath',
          'assignProcessToJob',
          'isProcessAlive',
          'terminateProcessTree',
          'getRuntimeInfo',
        ]),
      );
    });

    test('dispatches native onTrayAction and onPairingNotificationAction callbacks', () async {
      final trayEvents = <TrayAction>[];
      final notifEvents = <PairingNotificationEvent>[];
      final traySub = host.trayActions.listen(trayEvents.add);
      final notifSub = host.notificationEvents.listen(notifEvents.add);
      addTearDown(() async {
        await traySub.cancel();
        await notifSub.cancel();
      });

      const codec = StandardMethodCodec();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      for (final actionName in const [
        'openWindow',
        'restartService',
        'copyDiagnostics',
        'toggleAutoStart',
        'quit',
      ]) {
        await messenger.handlePlatformMessage(
          WindowsDesktopHost.channelName,
          codec.encodeMethodCall(
            MethodCall('onTrayAction', {'action': actionName}),
          ),
          (_) {},
        );
      }

      await messenger.handlePlatformMessage(
        WindowsDesktopHost.channelName,
        codec.encodeMethodCall(
          const MethodCall('onPairingNotificationAction', {
            'requestId': 'pair-win-9',
            'action': 'open',
          }),
        ),
        (_) {},
      );

      expect(trayEvents, <TrayAction>[
        TrayAction.openWindow,
        TrayAction.restartService,
        TrayAction.copyDiagnostics,
        TrayAction.toggleAutoStart,
        TrayAction.quit,
      ]);
      expect(notifEvents.length, 1);
      expect(notifEvents.single.requestId, 'pair-win-9');
      expect(notifEvents.single.action, PairingNotificationAction.open);
    });
  });
}
