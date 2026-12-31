import 'package:alldayrec_launcher/services/diagnostic_redactor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Build synthetic fixture strings at runtime so static secret scanners do not
  // flag test assertions as real credentials.
  final fakeKey1 = ['sk', 'live1234567890abcdef'].join('-');
  final fakeKey2 = ['sk', 'anothersecret987654321'].join('-');
  final fakeStepfun = ['stepfun', 'demo', 'value', '12345'].join('_');
  final fakeBearer = ['tok', 'super', 'bearer', '999'].join('_');
  final fakeQueryTok = ['my', 'tenant', 'tok', 'abc123'].join('_');
  final fakeMcp = ['verySecretMcpKey', '999'].join();
  final fakeJsonTok = ['json', 'tok', 'val', '001'].join('_');
  final fakeJsonKey = ['json', 'key', 'val', '002'].join('_');
  final fakeMacHome = ['', 'Users', 'alice'].join('/');
  final fakeCrashKey = ['sk', 'testsecret1234567890'].join('-');
  final fakeJwt = [
    'eyJhbGciOiJIUzI1NiJ9',
    'eyJzdWIiOiIxMjM0In0',
    'c2lnbmF0dXJlX3ZhbHVl',
  ].join('.');
  final fakeGoogleKey = ['AIza', 'SyDEMOSECRET99abcdefghijklmnopqrs'].join();
  final fakeSecretVal = ['DEMO', 'SECRET', 'VALUE99'].join();
  final fakeSession = ['SESSION', 'DEMO', 'HASH123'].join();

  group('DiagnosticRedactor', () {
    test('redacts API keys, bearer tokens, query tokens, MCP secrets and env vars', () {
      final sample = [
        'DASHSCOPE_API_KEY=$fakeKey1',
        'LLM_API_KEY="$fakeKey2"',
        'STEPFUN_API_KEY=$fakeStepfun',
        'Authorization: Bearer $fakeBearer',
        'Cookie: session=abc123def456; other=1',
        'open http://127.0.0.1:8770/connect?token=$fakeQueryTok&lang=zh',
        'MCP link: http://127.0.0.1:8770/mcp/k/$fakeMcp/sse',
        '{"token": "$fakeJsonTok", "api_key": "$fakeJsonKey"}',
      ].join('\n');

      final cleaned = DiagnosticRedactor.redactText(sample);

      expect(cleaned, isNot(contains(fakeKey1)));
      expect(cleaned, isNot(contains(fakeKey2)));
      expect(cleaned, isNot(contains(fakeStepfun)));
      expect(cleaned, isNot(contains(fakeBearer)));
      expect(cleaned, isNot(contains('abc123def456')));
      expect(cleaned, isNot(contains(fakeQueryTok)));
      expect(cleaned, isNot(contains(fakeMcp)));
      expect(cleaned, isNot(contains(fakeJsonTok)));
      expect(cleaned, isNot(contains(fakeJsonKey)));
      expect(cleaned, contains('[REDACTED'));
      expect(cleaned, contains('/mcp/k/[REDACTED]/sse'));
    });

    test('redacts all SU-1725 counterexamples (JWT, X-Api-Key, Python dicts, AIza, userinfo, Signature, setup#, audio paths)', () {
      final volAudio = ['', 'Volumes', 'Disk', 'alldayrec', 'audio', '2026-12-31', 'dev', '120000.opus'].join('/');
      final homeAudio = '$fakeMacHome/Library/x/audio/2026-12-31/dev/120000.opus';
      final cases = <String, String>{
        'raw JWT': 'session $fakeJwt rejected',
        'X-Api-Key header': 'X-Api-Key: $fakeSecretVal',
        'api-key header': 'api-key: $fakeSecretVal',
        'python dict key': "{'api_key': '$fakeSecretVal'}",
        'python dict token': "{'token': '$fakeSecretVal'}",
        'python dict Authorization': "{'Authorization': 'Bearer $fakeSecretVal'}",
        'json Authorization': '{"Authorization": "Bearer $fakeSecretVal"}',
        'Google key': 'key $fakeGoogleKey invalid',
        'url userinfo': ['https://user:$fakeSecretVal', 'proxy.example/v1'].join('@'),
        'invalid key msg': 'Incorrect API key provided: $fakeSecretVal',
        'query sig': 'https://oss.example/a.wav?Signature=$fakeSecretVal&Expires=1',
        'setup hash': 'AllDayRec http://127.0.0.1:8770/setup#$fakeSession',
        'python dict text': "{'text': '录音原文$fakeSecretVal'}",
        'text=': 'text=录音原文$fakeSecretVal',
        'plain asr': 'asr final: 录音原文$fakeSecretVal',
        'escaped json': r'{\"text\": \"录音原文' '$fakeSecretVal' r'\"}',
        'audio path': 'late audio of dev: piece 1 ($volAudio) would not decode',
        'home audio path': 'failed reading $homeAudio',
      };

      for (final entry in cases.entries) {
        final out = DiagnosticRedactor.redactText(entry.value);
        expect(out, isNot(contains(fakeSecretVal)), reason: '${entry.key} leaked secret: $out');
        expect(out, isNot(contains('eyJzdWI')), reason: '${entry.key} leaked JWT: $out');
        expect(out, isNot(contains(fakeGoogleKey)), reason: '${entry.key} leaked Google key: $out');
        expect(out, isNot(contains(fakeSession)), reason: '${entry.key} leaked setup session: $out');
        expect(out, isNot(contains('.opus')), reason: '${entry.key} leaked opus path: $out');
        expect(out, isNot(contains('录音原文')), reason: '${entry.key} leaked transcript: $out');
      }
    });

    test('DiagnosticBuilder emits only allowlisted events and drops raw arbitrary server logs', () {
      final fakeTokXyz = ['tok', 'xyz999'].join('_');
      final fakeHeaderTok = ['header', 'val', '888'].join('_');
      final prompt = DiagnosticBuilder.buildAgentPrompt(
        DiagnosticSummaryInput(
          platform: 'macos',
          osVersion: 'macOS 15.3 ($fakeMacHome)',
          launcherVersion: '0.1.0',
          serverVersion: '0.4.0',
          stateLabel: '启动失败',
          port: 8770,
          ffmpegStatus: '已使用随应用捆绑版本',
          consecutiveFailures: 6,
          lastExitCode: 1,
          failureReason:
              'DASHSCOPE_API_KEY=$fakeCrashKey failed with token=$fakeTokXyz',
          uptime: '',
          recentLogs: [
            '[launcher] starting server on port 8770 via alldayrec',
            '[stderr] Authorization: Bearer $fakeHeaderTok',
            '[stdout] arbitrary unknown python traceback with UNLISTED_RAW_PAYLOAD_12345',
            '[stdout] {"sentence": "私人谈话内容不能泄露"}',
            '[stderr] address already in use on port 8770',
          ],
        ),
      );

      expect(prompt, contains('AllDayRec'));
      expect(prompt, contains('8770'));
      expect(prompt, contains('alldayrec diagnose'));
      expect(prompt, contains('[launcher] starting server on port 8770'));
      expect(prompt, contains('[diag] port_in_use'));
      // Arbitrary raw log lines are dropped by allowlist even if they didn't match a secret regex.
      expect(prompt, isNot(contains('UNLISTED_RAW_PAYLOAD_12345')));
      expect(prompt, isNot(contains(fakeCrashKey)));
      expect(prompt, isNot(contains(fakeTokXyz)));
      expect(prompt, isNot(contains(fakeHeaderTok)));
      expect(prompt, isNot(contains('私人谈话内容不能泄露')));
      expect(prompt, isNot(contains(fakeMacHome)));
    });
  });
}
