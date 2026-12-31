/// Strict diagnostic sanitizer and allowlist-based AI diagnostic builder.
///
/// Guarantees that NO API keys, JWTs, bearer/query tokens, setup session hashes,
/// signed URL signatures, URL userinfo credentials, Python dict secrets,
/// recording transcripts, or audio file paths ever leak into logs or
/// "复制给 AI Agent" output.
class DiagnosticRedactor {
  DiagnosticRedactor._();

  static final List<({RegExp pattern, String Function(Match) replace})> _rules =
      [
    // 1. Setup wizard session hash (/setup#<session>) & MCP secret links (/mcp/k/<secret>)
    (
      pattern: RegExp(r'(/setup#)[^\s"&\x27\)]+', caseSensitive: false),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    (
      pattern: RegExp(r'(/mcp/k/)[^\s/"&?#\x27]+'),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    // 2. URL userinfo credentials (https://user:pass@host)
    (
      pattern: RegExp(r'(https?://)[^/\s@:]+:[^/\s@]+@', caseSensitive: false),
      replace: (m) => '${m.group(1)}[REDACTED]@',
    ),
    // 3. Raw JWT tokens (header.payload.signature)
    (
      pattern: RegExp(
        r'\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b',
      ),
      replace: (_) => '[REDACTED_JWT]',
    ),
    // 4. Provider API keys (sk-..., AIza..., ghp_..., github_pat_...)
    (
      pattern: RegExp(r'\bsk-[A-Za-z0-9_-]{8,}\b'),
      replace: (_) => '[REDACTED_API_KEY]',
    ),
    (
      pattern: RegExp(r'\bAIza[0-9A-Za-z_-]{15,}\b'),
      replace: (_) => '[REDACTED_API_KEY]',
    ),
    (
      pattern: RegExp(r'\b(?:ghp|gho|ghs|github_pat)_[A-Za-z0-9_]{10,}\b'),
      replace: (_) => '[REDACTED_TOKEN]',
    ),
    // 5. Provider error messages echoing API keys ("Incorrect API key provided: ...")
    (
      pattern: RegExp(
        r'(incorrect\s+api\s+key\s+provided|invalid\s+api\s+key)\s*[:=]\s*[^\s,;."\x27]+',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}: [REDACTED_API_KEY]',
    ),
    // 6. HTTP auth / API key / cookie headers (Authorization, X-Api-Key, api-key, X-Pair-Secret, Cookie)
    (
      pattern: RegExp(
        r'(authorization|proxy-authorization|x-api-key|api-key|x-auth-token|x-pair-secret)\s*[:=]\s*(?:bearer|basic|token)?\s*[^\s,;}"\x27]+',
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
    // 7. Bearer tokens anywhere in free text (including inside dicts/JSON)
    (
      pattern: RegExp(
        r'\bBearer\s+[A-Za-z0-9._~+/=-]{4,}',
        caseSensitive: false,
      ),
      replace: (_) => 'Bearer [REDACTED]',
    ),
    // 8. URL query parameters carrying secrets or pre-signed signatures
    (
      pattern: RegExp(
        r'([?&](?:token|access_token|api_key|apikey|key|secret|password|auth|signature|x-amz-signature|x-amz-credential|x-amz-security-token|ossaccesskeyid)=)[^&\s#"\x27]+',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}[REDACTED]',
    ),
    // 9. Escaped JSON secret fields (\"token\": \"...\", \"api_key\": \"...\")
    (
      pattern: RegExp(
        r'(\\"(?:[a-z0-9_-]*(?:token|api_key|apikey|secret|password|auth|authorization|key))\\"\s*:\s*)\\"(?:\\.|[^"\\])*\\"',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}\\"[REDACTED]\\"',
    ),
    // 10. Double-quoted JSON & single-quoted Python dict secret fields (incl. bytes b'...' and mixed quotes)
    (
      pattern: RegExp(
        r'(["\x27](?:[a-z0-9_-]*(?:token|api_key|apikey|secret|password|auth|authorization|key))["\x27]\s*:\s*)b?"(?:\\.|[^"\\])*"',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}"[REDACTED]"',
    ),
    (
      pattern: RegExp(
        r'(["\x27](?:[a-z0-9_-]*(?:token|api_key|apikey|secret|password|auth|authorization|key))["\x27]\s*:\s*)b?\x27(?:\\.|[^\x27\\])*\x27',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}"[REDACTED]"',
    ),
    // 11. Environment variable / key=value assignments for secrets
    (
      pattern: RegExp(
        r'\b([A-Z0-9_]*(?:API_KEY|ASR_KEY|TOKEN|SECRET|PASSWORD|PASSWD|BASIC_AUTH|PRIVATE_KEY)[A-Z0-9_]*)\s*([:=])\s*(?:"[^"]*"|'
        r"'[^']*'"
        r'|[^\s,;]+)',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}${m.group(2)}[REDACTED]',
    ),
    // 12. Escaped JSON recording / transcript fields (\"text\": \"...\")
    (
      pattern: RegExp(
        r'(\\"(?:transcript|text|sentence|utterance|summary|draft|audio_b64|pcm|speech|content)\\"\s*:\s*)\\"(?:\\.|[^"\\])*\\"',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}\\"[REDACTED_RECORDING_CONTENT]\\"',
    ),
    // 13. Double-quoted JSON & single-quoted Python dict recording / transcript / PII fields
    // Handles mixed quotes such as {'text': "it's ..."} and byte literals b'...'.
    (
      pattern: RegExp(
        r'(["\x27](?:transcript|text|sentence|utterance|summary|draft|audio_b64|pcm|speech|content|title|name)["\x27]\s*:\s*)b?"(?:\\.|[^"\\])*"',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}"[REDACTED_RECORDING_CONTENT]"',
    ),
    (
      pattern: RegExp(
        r'(["\x27](?:transcript|text|sentence|utterance|summary|draft|audio_b64|pcm|speech|content|title|name)["\x27]\s*:\s*)b?\x27(?:\\.|[^\x27\\])*\x27',
        caseSensitive: false,
      ),
      replace: (m) => '${m.group(1)}"[REDACTED_RECORDING_CONTENT]"',
    ),
    // 14. Key=value or ASR output lines containing transcript/speech text
    (
      pattern: RegExp(
        r'^(.*?\b(?:transcript|utterance|sentence|draft_text|asr_text|speech_text|text)\s*[:=]).*$',
        caseSensitive: false,
        multiLine: true,
      ),
      replace: (m) => '${m.group(1)} [REDACTED_RECORDING_CONTENT]',
    ),
    (
      pattern: RegExp(
        r'^(.*?\basr\s+(?:final|draft|partial|result)\s*[:=]).*$',
        caseSensitive: false,
        multiLine: true,
      ),
      replace: (m) => '${m.group(1)} [REDACTED_RECORDING_CONTENT]',
    ),
    // 15. Any audio recording file path (POSIX or Windows, including /Volumes/...)
    (
      pattern: RegExp(
        r'(?:[A-Za-z]:\\|/|~/)[^\s"\x27()\[\],;]*\.(?:opus|wav|m4a|mp3|ogg|flac|pcm)\b',
        caseSensitive: false,
      ),
      replace: (_) => '[REDACTED_AUDIO_PATH]',
    ),
    // 16. Scrub OS home directory usernames (/Users/<user>, /home/<user>, C:\Users\<user>)
    (
      pattern: RegExp(r'/(?:Users|home)/[^/\s:"\x27]+'),
      replace: (_) => '~',
    ),
    (
      pattern: RegExp(r'[A-Z]:\\Users\\[^\\\s:"\x27]+', caseSensitive: false),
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

  /// Precise HTTP 401/403 and API key auth failure matcher.
  /// Avoids false positives from ports (`:4010`), PIDs (`pid=403`), timestamps (`04:01`),
  /// or byte counts (`403 bytes`).
  static final RegExp upstreamAuthErrorPattern = RegExp(
    r'\b(?:http(?:/\d(?:\.\d)?)?|status(?:[_\s]+code)?|http[_\s]+status)\s*[:=]?\s*(?:401|403)\b'
    r'|\bclient\s+error\s+[\x27"]?(?:401|403)\b'
    r'|\b401\s+unauthorized\b'
    r'|\b403\s+forbidden\b'
    r'|\b(?:incorrect|invalid)\s+api\s+key\b',
    caseSensitive: false,
  );

  static bool isUpstreamAuthError(String text) =>
      upstreamAuthErrorPattern.hasMatch(text);

  /// Allowlist patterns for diagnostic events included in "复制给 AI Agent".
  /// Raw arbitrary server stdout/stderr lines are NEVER emitted verbatim; only
  /// launcher lifecycle events and recognized safe diagnostic classes are emitted.
  static String? classifySafeEvent(String rawLine) {
    final safe = DiagnosticRedactor.redactText(rawLine).trim();
    if (safe.isEmpty) return null;

    if (safe.startsWith('[launcher]')) {
      return safe;
    }

    final lower = safe.toLowerCase();
    if (lower.contains('ffmpeg is not on path')) {
      return '[diag] missing_ffmpeg: ffmpeg executable not found on PATH';
    }
    if (lower.contains('address already in use') ||
        lower.contains('errno 48') ||
        lower.contains('winerror 10048') ||
        lower.contains('only one usage of each socket address')) {
      return '[diag] port_in_use: local server port is already bound';
    }
    if (lower.contains('not set:')) {
      final match = RegExp(r'not set:\s*([A-Z0-9_,\s]+)').firstMatch(safe);
      final vars = match?.group(1)?.trim() ?? 'required env vars';
      return '[diag] missing_config: not set: $vars';
    }
    if (isUpstreamAuthError(safe)) {
      return '[diag] auth_error: upstream API rejected credentials (401/403)';
    }
    if (lower.contains('connection refused') ||
        lower.contains('timed out') ||
        lower.contains('network is unreachable') ||
        lower.contains('nodename nor servname')) {
      return '[diag] network_error: upstream connection failed or timed out';
    }
    if (lower.contains('no space left on device') || lower.contains('disk full')) {
      return '[diag] disk_full: insufficient free disk space';
    }
    if (lower.contains('chmod 600 required')) {
      return '[diag] permission_error: key file permissions must be 0600';
    }
    if (lower.contains('modulenotfounderror') ||
        lower.contains('command not found') ||
        lower.contains('no such file or directory')) {
      return '[diag] runtime_missing: server executable or Python module missing';
    }
    return null;
  }

  static const List<String> _knownSafeReasonPrefixes = [
    '未找到 ffmpeg',
    '缺少必要',
    '端口 ',
    '检测到 ',
    '上游 API 鉴权失败',
    '密钥文件权限必须为 0600',
    '磁盘空间不足',
    '服务端运行环境或依赖缺失',
    '无法拉起服务端进程',
    '未识别错误',
  ];

  static String _sanitizeAllowlistedReason(String? reason, int? exitCode) {
    if (reason == null || reason.trim().isEmpty) return '无';
    final classified = classifySafeEvent(reason);
    if (classified != null) return classified;
    final trimmed = reason.trim();
    for (final prefix in _knownSafeReasonPrefixes) {
      if (trimmed.startsWith(prefix)) {
        return DiagnosticRedactor.redactText(trimmed);
      }
    }
    return '未识别错误（退出码 ${exitCode?.toString() ?? "未知"}）';
  }

  /// Generates a strictly allowlisted, redacted, AI-Agent-ready diagnostic prompt.
  /// Never dumps raw arbitrary server logs or unclassified failure text so unknown
  /// secret formats, names, or speech text cannot leak.
  static String buildAgentPrompt(DiagnosticSummaryInput input) {
    final safeOs = DiagnosticRedactor.redactText(input.osVersion);
    final safeFfmpeg = DiagnosticRedactor.redactText(input.ffmpegStatus);
    final safeReason =
        _sanitizeAllowlistedReason(input.failureReason, input.lastExitCode);

    final events = <String>[];
    for (final line in input.recentLogs) {
      final classified = classifySafeEvent(line);
      if (classified != null) {
        events.add(classified);
      }
    }
    final tailEvents =
        events.length > 20 ? events.sublist(events.length - 20) : events;

    final buf = StringBuffer()
      ..writeln('请帮我排查 AllDayRec 本地服务端启动器的问题（以下仅包含白名单结构化状态与脱敏事件摘要，不含原始日志、API Key、token 与录音内容）：')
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
      ..writeln('- 错误分类/原因：$safeReason')
      ..writeln()
      ..writeln('## 白名单事件摘要（最多 20 条）')
      ..writeln('```text');

    if (tailEvents.isEmpty) {
      buf.writeln('(无匹配的诊断事件)');
    } else {
      for (final line in tailEvents) {
        buf.writeln(line);
      }
    }
    buf
      ..writeln('```')
      ..writeln()
      ..writeln('建议先运行 `alldayrec diagnose` 或 `alldayrec status` 检查端口、ffmpeg、磁盘与 API Key 配置，然后告诉我具体修复步骤。');

    return DiagnosticRedactor.redactText(buf.toString());
  }
}
