import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/launcher_controller.dart';

class LogsDialog extends StatelessWidget {
  const LogsDialog({super.key, required this.controller});

  final LauncherController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final logs = controller.supervisor.sanitizedLogs;
        return AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.terminal_rounded, size: 20),
              SizedBox(width: 8),
              Text('服务端日志（已脱敏）'),
            ],
          ),
          content: SizedBox(
            width: 560,
            height: 360,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '敏感信息（API Key、token 与录音内容）已自动过滤。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest
                          .withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: theme.colorScheme.outlineVariant,
                      ),
                    ),
                    child: logs.isEmpty
                        ? Center(
                            child: Text(
                              '暂无日志输出',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          )
                        : SelectionArea(
                            child: ListView.builder(
                              reverse: true,
                              itemCount: logs.length,
                              itemBuilder: (context, index) {
                                final line = logs[logs.length - 1 - index];
                                return Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 1.5),
                                  child: Text(
                                    line,
                                    style: const TextStyle(
                                      fontFamily: 'Menlo',
                                      fontFamilyFallback: [
                                        'Consolas',
                                        'Courier New',
                                        'monospace',
                                      ],
                                      fontSize: 11.5,
                                      height: 1.35,
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () => controller.openLogsDirectory(),
              icon: const Icon(Icons.folder_open_rounded, size: 18),
              label: const Text('打开日志目录'),
            ),
            FilledButton.tonalIcon(
              onPressed: () async {
                final prompt = controller.buildDiagnosticPrompt();
                await Clipboard.setData(ClipboardData(text: prompt));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('已复制脱敏诊断摘要，可直接粘贴给 AI Agent'),
                    ),
                  );
                }
              },
              icon: const Icon(Icons.smart_toy_outlined, size: 18),
              label: const Text('复制给 AI Agent'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }
}
