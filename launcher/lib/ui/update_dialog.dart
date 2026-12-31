import 'package:flutter/material.dart';

import '../models/launcher_models.dart';
import '../services/launcher_controller.dart';

/// Manual update dialog shown only after the user explicitly clicks "检查更新".
class UpdateDialog extends StatefulWidget {
  const UpdateDialog({
    super.key,
    required this.controller,
    required this.initialResult,
  });

  final LauncherController controller;
  final UpdateResult initialResult;

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  late UpdateResult _result;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _result = widget.initialResult;
  }

  Future<void> _confirmAndApply(ReleaseInfo release) async {
    setState(() => _running = true);
    final updated = await widget.controller.applyConfirmedUpdate(release);
    if (!mounted) return;
    setState(() {
      _running = false;
      _result = updated;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final release = _result.release;
    final supportsAuto = widget.controller.supportsAutoUpdate;
    final isUpdateAvailable = !_running &&
        _result.outcome == UpdateOutcome.updateAvailable &&
        release != null;
    final canApply = supportsAuto && isUpdateAvailable;

    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.system_update_alt_rounded, size: 20),
          SizedBox(width: 8),
          Text('检查更新'),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _result.message,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            if (_running) ...[
              const SizedBox(height: 16),
              const LinearProgressIndicator(),
              const SizedBox(height: 8),
              Text(
                '正在备份数据库并安装更新，完成后将自动执行健康检查…',
                style: theme.textTheme.bodySmall,
              ),
            ],
            if (isUpdateAvailable) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.secondaryContainer
                      .withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  supportsAuto
                      ? '安全保障：更新前会自动备份 live.db 数据库与配置文件。如果安装或启动后健康检查失败，将自动回滚到原版本并恢复数据库。'
                      : '手动升级说明：当前平台暂不支持应用内自动替换。请点击下方「打开 GitHub Release」下载新版本压缩包或安装程序，先从系统托盘退出启动器后再升级（数据保存在本地数据目录，升级前建议先手动备份 live.db）。',
                  style: theme.textTheme.bodySmall,
                ),
              ),
              if (release.notes.trim().isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '更新说明',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 160),
                  child: SingleChildScrollView(
                    child: Text(
                      release.notes.trim(),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ),
              ],
            ],
            if (_result.backupDir != null && _result.backupDir!.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                '数据库备份位置：${_result.backupDir}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (release != null && release.htmlUrl.isNotEmpty)
          supportsAuto
              ? TextButton(
                  key: const Key('btn-open-release'),
                  onPressed: _running
                      ? null
                      : () => widget.controller.host
                          .openUrl(Uri.parse(release.htmlUrl)),
                  child: const Text('打开 GitHub Release'),
                )
              : FilledButton(
                  key: const Key('btn-open-release'),
                  onPressed: _running
                      ? null
                      : () => widget.controller.host
                          .openUrl(Uri.parse(release.htmlUrl)),
                  child: const Text('打开 GitHub Release'),
                ),
        TextButton(
          onPressed: _running ? null : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        if (canApply)
          FilledButton(
            key: const Key('btn-apply-update'),
            onPressed: () => _confirmAndApply(release),
            child: const Text('备份并更新'),
          ),
      ],
    );
  }
}
