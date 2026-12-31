/// Strict diagnostic sanitizer for the "复制给 AI Agent" workflow.
///
/// Guarantees that NO API keys, bearer/query tokens, MCP secrets, cookies,
/// passwords, private home usernames, or recording transcripts/audio payloads
/// ever leak into copied diagnostic bundles or UI error banners.
class DiagnosticRedactor {
  DiagnosticRedactor._();

  static final List<({RegExp pattern, String Function(Match) replace})> _rules =
      [
    // 1. Authorization / Cookie / Set-Cookie headers
    (
      pattern: RegExp(
        r'(authorization|proxy-authorization)\s*[:=]\s*(?:bearer|basic|token)?\s*[^\s,;"]+',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}: [REDACTED]',
    ),
    (
      pattern: RegExp(
        r'(cookie|set-cookie)\s*[:=]\s*[^\r\n]+',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}: [REDACTED]',
    ),
    // 2. Bearer tokens anywhere in free text
    (
      pattern: RegExp(
        r'\bBearer\s+[A-Za-z0-9._~+/=-]{6,}',
        caseSensitive: false,
      ),
      replace: (_) => 'Bearer [REDACTED]',
    ),
    // 3. Common provider API keys (sk-..., ghp_..., github_pat_...)
    (
      pattern: RegExp(r'\bsk-[A-Za-z0-9_-]{8,}\b'),
      replace: (_) => '[REDACTED_API_KEY]',
    ),
    (
      pattern: RegExp(r'\b(?:ghp|gho|ghs|github_pat)_[A-Za-z0-9_]{10,}\b'),
      replace: (_) => '[REDACTED_TOKEN]',
    ),
    // 4. MCP secret links (/mcp/k/<secret>)
    (
      pattern: RegExp(r'(/mcp/k/)[^\s/"&?#]+'),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    // 5. URL query parameters carrying secrets (?token=..., &api_key=..., &secret=...)
    (
      pattern: RegExp(
        r'([?&](?:token|access_token|api_key|apikey|key|secret|password|auth)=)[^&\s#"]+',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    // 6. Environment variable / key=value assignments for secrets
    (
      pattern: RegExp(
        r'\b([A-Z0-9_]*(?:API_KEY|ASR_KEY|TOKEN|SECRET|PASSWORD|PASSWD|BASIC_AUTH|PRIVATE_KEY)[A-Z0-9_]*)\s*([:=])\s*(?:"[^"]*"|'
        r"'[^']*'"
        r'|[^\s,;]+)',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}${m.group(2)}[REDACTED]',
    ),
    // 7. JSON secret fields ("token": "...", "api_key": "...", "secret": "...", "password": "...")
    (
      pattern: RegExp(
        r'("(?:[a-z0-9_-]*(?:token|api_key|apikey|secret|password|auth|key))"\s*:\s*)"[^"]*"',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}"[REDACTED]"',
    ),
    // 8. Recording / transcript / summary content in JSON payloads (never leak speech text)
    (
      pattern: RegExp(
        r'("(?:transcript|text|sentence|utterance|summary|draft|audio_b64|pcm|speech|content)"\s*:\s*)"(?:\\.|[^"\\])*"',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}"[REDACTED_RECORDING_CONTENT]"',
    ),
    // 9. Recording / transcript lines printed in logs (e.g. "transcript=...","utterance=...")
    (
      pattern: RegExp(
        r'^(.*?\b(?:transcript|utterance|sentence|draft_text|asr_text|speech_text)\s*[:=]).*$',
        caseSensitive: false,
        multiLine: true,
      ),
      replace: (m) => '${m.group(1)} [REDACTED_RECORDING_CONTENT]',
    ),
    // 10. Scrub OS home directory usernames (/Users/<user>, /home/<user>, C:\Users\<user>)
    (
      pattern: RegExp(r'/(?:Users|home)/[^/\s:"]+'),
      replace: (_) => '~',
    ),
    (
      pattern: RegExp(r'[A-Z]:\\Users\\[^\\\s:"]+', caseSensitive: false),
      replace: (_) => '~',
    ),
  ];

  static String redactText(String input) {
    if (input.isEmpty) return input;
    var out = input;
    for (final rule in _rules) {
      out = out.replaceAllMapped(rule.pattern, rule.replace);
    }
    return out;
  }

  static List<String> redactLines(Iterable<String> lines) {
    return lines.map(redactText).toList(growable: false);
  }
}

class DiagnosticSummaryInput {
  const DiagnosticSummaryInput({
    required this.platform,
    required this.osVersion,
    required this.launcherVersion,
    required this.serverVersion,
    required this.stateLabel,
    required this.port,
    required this.ffmpegStatus,
    required this.consecutiveFailures,
    required this.lastExitCode,
    required this.failureReason,
    required this.uptime,
    required this.recentLogs,
  });

  final String platform;
  final String osVersion;
  final String launcherVersion;
  final String serverVersion;
  final String stateLabel;
  final int port;
  final String ffmpegStatus;
  final int consecutiveFailures;
  final int? lastExitCode;
  final String? failureReason;
  final String uptime;
  final List<String> recentLogs;
}

class DiagnosticBuilder {
  DiagnosticBuilder._();

  /// Generates a sanitized, AI-Agent-ready diagnostic prompt.
  static String buildAgentPrompt(DiagnosticSummaryInput input) {
    final safeReason = input.failureReason == null || input.failureReason!.isEmpty
        ? '无'
        : DiagnosticRedactor.redactText(input.failureReason!);
    final safeLogs = DiagnosticRedactor.redactLines(
      input.recentLogs.length > 40
          ? input.recentLogs.sublist(input.recentLogs.length - 40)
          : input.recentLogs,
    );
    final safeOs = DiagnosticRedactor.redactText(input.osVersion);
    final safeFfmpeg = DiagnosticRedactor.redactText(input.ffmpegStatus);

    final buf = StringBuffer()
      ..writeln('请帮我排查 AllDayRec 本地服务端启动器的问题（以下内容已自动脱敏，不含 API Key、token 与录音内容）：')
      ..writeln()
      ..writeln('## 运行环境')
      ..writeln('- 平台：`${input.platform}` ($safeOs)')
      ..writeln('- 启动器版本：`${input.launcherVersion}`')
      ..writeln('- 服务端版本：`${input.serverVersion}`')
      ..writeln('- 监听端口：`${input.port}`')
      ..writeln('- ffmpeg 状态：$safeFfmpeg')
      ..writeln()
      ..writeln('## 当前状态')
      ..writeln('- 状态：${input.stateLabel}')
      ..writeln('- 已运行时长：${input.uptime.isEmpty ? "—" : input.uptime}')
      ..writeln('- 连续异常退出次数：${input.consecutiveFailures}')
      ..writeln('- 最近退出码：${input.lastExitCode?.toString() ?? "无"}')
      ..writeln('- 原因摘要：$safeReason')
      ..writeln()
      ..writeln('## 最近脱敏日志（最多 40 行）')
      ..writeln('```text');

    if (safeLogs.isEmpty) {
      buf.writeln('(暂无日志输出)');
    } else {
      for (final line in safeLogs) {
        buf.writeln(line);
      }
    }
    buf
      ..writeln('```')
      ..writeln()
      ..writeln('建议先运行 `alldayrec diagnose` 或检查 8770 端口、ffmpeg 与 API Key 配置，然后告诉我具体修复步骤。');

    return DiagnosticRedactor.redactText(buf.toString());
  }
}
