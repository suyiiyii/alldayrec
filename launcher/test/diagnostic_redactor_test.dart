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

    test('redacts recording transcripts, summaries and private home paths', () {
      final sample = [
        '[stdout] {"transcript": "今天下午三点去签保密合同", "summary": "机密讨论内容"}',
        '[stdout] utterance=这是一段私密录音原文',
        '[stderr] failed reading $fakeMacHome/Library/Application Support/alldayrec/live.db',
        r'[stderr] win path C:\Users\bob\AppData\Roaming\alldayrec\live.db',
      ].join('\n');

      final cleaned = DiagnosticRedactor.redactText(sample);

      expect(cleaned, isNot(contains('今天下午三点去签保密合同')));
      expect(cleaned, isNot(contains('机密讨论内容')));
      expect(cleaned, isNot(contains('这是一段私密录音原文')));
      expect(cleaned, isNot(contains(fakeMacHome)));
      expect(cleaned, isNot(contains(r'C:\Users\bob')));
      expect(cleaned, contains('[REDACTED_RECORDING_CONTENT]'));
      expect(cleaned, contains('~/Library/Application Support/alldayrec/live.db'));
    });

    test('DiagnosticBuilder produces AI-ready prompt without leaking secrets or audio text', () {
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
            '[stderr] Authorization: Bearer $fakeHeaderTok',
            '[stdout] {"sentence": "私人谈话内容不能泄露"}',
            '[stderr] address already in use on port 8770',
          ],
        ),
      );

      expect(prompt, contains('AllDayRec'));
      expect(prompt, contains('8770'));
      expect(prompt, contains('alldayrec diagnose'));
      expect(prompt, isNot(contains(fakeCrashKey)));
      expect(prompt, isNot(contains(fakeTokXyz)));
      expect(prompt, isNot(contains(fakeHeaderTok)));
      expect(prompt, isNot(contains('私人谈话内容不能泄露')));
      expect(prompt, isNot(contains(fakeMacHome)));
    });
  });
}
