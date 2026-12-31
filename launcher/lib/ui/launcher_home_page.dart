import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/launcher_models.dart';
import '../services/launcher_controller.dart';
import 'logs_dialog.dart';
import 'update_dialog.dart';

/// Minimal desktop management console for AllDayRec.
///
/// Intentionally does NOT embed a browser: all web console pages open in the
/// user's default system browser.
class LauncherHomePage extends StatefulWidget {
  const LauncherHomePage({super.key, required this.controller});

  final LauncherController controller;

  @override
  State<LauncherHomePage> createState() => _LauncherHomePageState();
}

class _LauncherHomePageState extends State<LauncherHomePage> {
  @override
  void initState() {
    super.initState();
    widget.controller.onRequestOpenLogs = _openLogsDialog;
    widget.controller.onRequestCheckUpdates = _handleCheckUpdates;
  }

  @override
  void dispose() {
    if (widget.controller.onRequestOpenLogs == _openLogsDialog) {
      widget.controller.onRequestOpenLogs = null;
    }
    if (widget.controller.onRequestCheckUpdates == _handleCheckUpdates) {
      widget.controller.onRequestCheckUpdates = null;
    }
    super.dispose();
  }

  Future<void> _copyDiagnostics() async {
    final text = widget.controller.buildDiagnosticPrompt();
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('已复制白名单脱敏诊断摘要（不含 API Key、token 与录音内容），可粘贴给 AI Agent'),
      ),
    );
  }

  void _openLogsDialog() {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (_) => LogsDialog(controller: widget.controller),
    );
  }

  Future<void> _handleCheckUpdates() async {
    if (!mounted || widget.controller.checkingUpdate) return;
    final res = await widget.controller.checkForUpdates();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => UpdateDialog(
        controller: widget.controller,
        initialResult: res,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        final sup = ctrl.supervisor;
        final state = sup.state;
        final status = ctrl.statusSnapshot;
        final pairings = ctrl.pairingController.requests;

        return Scaffold(
          backgroundColor: theme.colorScheme.surface,
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
              children: [
                _buildHeader(theme, state, ctrl),
                const SizedBox(height: 16),

                // Pending phone pairing cards (always usable even when OS notifications are off).
                if (pairings.isNotEmpty) ...[
                  for (final req in pairings) ...[
                    _buildPairingCard(theme, ctrl, req),
                    const SizedBox(height: 12),
                  ],
                ],

                // Pairing action feedback banner.
                if (ctrl.pairingController.lastFeedback != null) ...[
                  _buildInlineBanner(
                    theme,
                    icon: Icons.devices_rounded,
                    color: theme.colorScheme.primaryContainer,
                    onColor: theme.colorScheme.onPrimaryContainer,
                    message: ctrl.pairingController.lastFeedback!,
                    onDismiss: ctrl.pairingController.clearFeedback,
                  ),
                  const SizedBox(height: 12),
                ],

                // Setup required / Port 8770 conflict / external running / crash / restart banner.
                if (state == ServerRunState.setupRequired ||
                    state == ServerRunState.externalRunning ||
                    state == ServerRunState.portConflict ||
                    state == ServerRunState.failed ||
                    state == ServerRunState.restarting) ...[
                  _buildAlertBanner(theme, ctrl),
                  const SizedBox(height: 12),
                ],

                if (ctrl.bannerNotice != null) ...[
                  _buildInlineBanner(
                    theme,
                    icon: Icons.info_outline_rounded,
                    color: theme.colorScheme.secondaryContainer,
                    onColor: theme.colorScheme.onSecondaryContainer,
                    message: ctrl.bannerNotice!,
                  ),
                  const SizedBox(height: 12),
                ],

                // Core status metrics (4 required indicators).
                _buildStatusGrid(theme, ctrl, state, status),
                const SizedBox(height: 14),

                // Action buttons (打开网页 / 连接手机 / 启动停止 / 查看日志 / 检查更新).
                _buildActionsCard(theme, ctrl, state),
                const SizedBox(height: 14),

                // Settings toggles (开机启动 / 运行时防止电脑休眠).
                _buildSettingsCard(theme, ctrl),
                const SizedBox(height: 14),

                // Tray behavior note + open-source licenses + Quit.
                _buildFooter(theme, ctrl),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(
    ThemeData theme,
    ServerRunState state,
    LauncherController ctrl,
  ) {
    final (bg, fg, dot) = _statusColors(theme, state);
    return Row(
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(
            Icons.graphic_eq_rounded,
            color: theme.colorScheme.onPrimaryContainer,
            size: 22,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'AllDayRec',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                '全天录桌面启动器 · 端口 ${ctrl.settings.port}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        Container(
          key: const Key('status-pill'),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              Text(
                state.labelZh,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPairingCard(
    ThemeData theme,
    LauncherController ctrl,
    PairingRequest req,
  ) {
    final now = DateTime.now();
    final remaining = req.remainingSeconds(now);
    final mm = (remaining ~/ 60).toString().padLeft(2, '0');
    final ss = (remaining % 60).toString().padLeft(2, '0');
    final busy = ctrl.pairingController.isBusy(req.id);

    return Card(
      key: Key('pairing-card-${req.id}'),
      elevation: 0,
      color: theme.colorScheme.tertiaryContainer.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: theme.colorScheme.tertiary, width: 1.5),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.phonelink_ring_rounded,
                  size: 18,
                  color: theme.colorScheme.onTertiaryContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '手机请求连接：${req.deviceName}',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: theme.colorScheme.onTertiaryContainer,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface.withValues(alpha: 0.8),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '剩余 $mm:$ss',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '来源地址：${req.remoteIp} · 请核对手机屏幕上显示的相同数字（只核对，不输入）',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onTertiaryContainer,
              ),
            ),
            const SizedBox(height: 10),
            Center(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: theme.colorScheme.outlineVariant),
                ),
                child: Text(
                  req.formattedCode,
                  key: Key('pairing-code-${req.id}'),
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontFamily: 'Menlo',
                    fontFamilyFallback: const ['Consolas', 'Courier New', 'monospace'],
                    fontWeight: FontWeight.w700,
                    letterSpacing: 3,
                  ),
                ),
              ),
            ),
            if (!ctrl.pairingController.notificationsGranted) ...[
              const SizedBox(height: 8),
              Text(
                '提示：系统通知当前未开启，你仍可在此窗口直接允许或拒绝。',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onTertiaryContainer,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: Key('pairing-reject-${req.id}'),
                    onPressed: busy
                        ? null
                        : () => ctrl.pairingController.reject(req.id),
                    child: const Text('拒绝'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    key: Key('pairing-allow-${req.id}'),
                    onPressed: busy
                        ? null
                        : () => ctrl.pairingController.approve(req.id),
                    child: busy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('允许连接'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAlertBanner(ThemeData theme, LauncherController ctrl) {
    final sup = ctrl.supervisor;
    final state = sup.state;

    final bool isError =
        state == ServerRunState.failed || state == ServerRunState.portConflict;
    final Color bg = isError
        ? theme.colorScheme.errorContainer
        : state == ServerRunState.setupRequired
            ? theme.colorScheme.primaryContainer
            : theme.colorScheme.secondaryContainer;
    final Color fg = isError
        ? theme.colorScheme.onErrorContainer
        : state == ServerRunState.setupRequired
            ? theme.colorScheme.onPrimaryContainer
            : theme.colorScheme.onSecondaryContainer;

    String title;
    String body;
    if (state == ServerRunState.setupRequired) {
      title = '等待首次配置';
      body = '本地服务已进入安全向导模式（仅监听本机回环）。请点击下方按钮在浏览器中填写 API Key 并开启局域网访问。';
    } else if (state == ServerRunState.externalRunning) {
      title = '端口 ${sup.port} 已有服务在运行';
      body = sup.conflictMessage ?? '检测到本地已有 AllDayRec 服务，未重复启动。';
    } else if (state == ServerRunState.portConflict) {
      title = '端口 ${sup.port} 被其他程序占用';
      body = sup.conflictMessage ?? '未拉起冲突进程，请释放端口后重试。';
    } else if (state == ServerRunState.restarting) {
      final retrySec = sup.nextRetryAt != null
          ? sup.nextRetryAt!.difference(DateTime.now()).inSeconds.clamp(0, 99)
          : 0;
      title =
          '服务意外退出，正在自动重启（第 ${sup.consecutiveFailures}/${sup.maxConsecutiveFailures} 次，${retrySec}s 后重试）';
      body = sup.failureReason ?? '请稍候或查看日志。';
    } else {
      title = '服务连续启动失败，已停止自动重试';
      body = sup.failureReason ?? '请查看脱敏日志或复制诊断信息给 AI Agent 协助排查。';
    }

    return Container(
      key: const Key('alert-banner'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isError
                    ? Icons.error_outline_rounded
                    : state == ServerRunState.setupRequired
                        ? Icons.tune_rounded
                        : Icons.info_outline_rounded,
                size: 18,
                color: fg,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: fg,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            body,
            style: theme.textTheme.bodySmall?.copyWith(color: fg),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (state == ServerRunState.setupRequired)
                FilledButton.icon(
                  key: const Key('open-setup-wizard-button'),
                  onPressed: ctrl.openWebConsole,
                  icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                  label: const Text('打开首次配置向导'),
                ),
              if (state == ServerRunState.externalRunning)
                FilledButton.tonalIcon(
                  onPressed: ctrl.openWebConsole,
                  icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                  label: const Text('直接打开网页'),
                ),
              if (state == ServerRunState.failed ||
                  state == ServerRunState.portConflict ||
                  state == ServerRunState.restarting)
                FilledButton.tonalIcon(
                  key: const Key('copy-to-ai-button'),
                  onPressed: _copyDiagnostics,
                  icon: const Icon(Icons.smart_toy_outlined, size: 16),
                  label: const Text('复制给 AI Agent'),
                ),
              if (state == ServerRunState.failed ||
                  state == ServerRunState.portConflict)
                OutlinedButton(
                  onPressed: ctrl.startServer,
                  child: const Text('重新尝试'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildInlineBanner(
    ThemeData theme, {
    required IconData icon,
    required Color color,
    required Color onColor,
    required String message,
    VoidCallback? onDismiss,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: onColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(color: onColor),
            ),
          ),
          if (onDismiss != null)
            IconButton(
              onPressed: onDismiss,
              icon: Icon(Icons.close_rounded, size: 16, color: onColor),
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }

  Widget _buildStatusGrid(
    ThemeData theme,
    LauncherController ctrl,
    ServerRunState state,
    ServerStatusSnapshot status,
  ) {
    final uptimeText = state.isServiceReachable
        ? (LauncherController.formatDuration(ctrl.supervisor.uptime).isEmpty
            ? '00:00:01'
            : LauncherController.formatDuration(ctrl.supervisor.uptime))
        : '—';
    final uptimeSubtitle = state == ServerRunState.externalRunning
        ? '已发现时长（外部服务）'
        : state.labelZh;

    final String versionValue;
    final String versionSubtitle;
    if (status.serverVersion != null && status.serverVersion!.isNotEmpty) {
      versionValue = status.serverVersion!;
      versionSubtitle = status.commit != null && status.commit!.isNotEmpty
          ? '提交 ${status.commit} · 启动器 ${ctrl.launcherVersion}'
          : '启动器 ${ctrl.launcherVersion}';
    } else if (status.commit != null && status.commit!.isNotEmpty) {
      versionValue = '提交 ${status.commit}';
      versionSubtitle = '启动器 ${ctrl.launcherVersion}';
    } else {
      versionValue = '启动器 ${ctrl.launcherVersion}';
      versionSubtitle = status.available ? '服务端版本未上报' : '服务端状态未连接';
    }

    final String lastPhoneText = status.available
        ? _formatLastConnected(status.phoneLastConnectedAt)
        : '—';
    final String networkSubtitle = status.lanEnabled == true
        ? '局域网已开启'
        : status.lanEnabled == false
            ? '本机回环监听'
            : (state == ServerRunState.setupRequired
                ? '仅本机回环（等待配置）'
                : '网络状态见网页');

    final String pendingText;
    final String pendingSubtitle;
    if (!status.available || status.pendingRecordings == null) {
      pendingText = '—';
      pendingSubtitle = state == ServerRunState.running
          ? '状态读取中或需认证'
          : state.labelZh;
    } else {
      pendingText = status.isRecording
          ? '${status.pendingRecordings} 条 · 录音中'
          : '${status.pendingRecordings} 条';
      pendingSubtitle = status.summariesPending > 0
          ? '待摘要 ${status.summariesPending} 段'
          : '队列正常';
    }

    return GridView.count(
      crossAxisCount: 2,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 10,
      crossAxisSpacing: 10,
      childAspectRatio: 2.05,
      children: [
        _MetricTile(
          icon: Icons.schedule_rounded,
          label: '已运行时长',
          value: uptimeText,
          subtitle: uptimeSubtitle,
        ),
        _MetricTile(
          icon: Icons.tag_rounded,
          label: '当前版本',
          value: versionValue,
          subtitle: versionSubtitle,
        ),
        _MetricTile(
          icon: Icons.smartphone_rounded,
          label: '手机最近连接',
          value: lastPhoneText,
          subtitle: networkSubtitle,
        ),
        _MetricTile(
          icon: Icons.audio_file_outlined,
          label: '待处理录音',
          value: pendingText,
          subtitle: pendingSubtitle,
        ),
      ],
    );
  }

  Widget _buildActionsCard(
    ThemeData theme,
    LauncherController ctrl,
    ServerRunState state,
  ) {
    final bool canOpenWeb = state.isServiceReachable;
    final bool canConnectPhone =
        state == ServerRunState.running || state == ServerRunState.externalRunning;
    final bool isUpdating =
        state == ServerRunState.updating || ctrl.applyingUpdate;

    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('btn-open-web'),
                    onPressed: canOpenWeb ? ctrl.openWebConsole : null,
                    icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                    label: Text(
                      state == ServerRunState.setupRequired ? '打开向导' : '打开网页',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.tonalIcon(
                    key: const Key('btn-connect-phone'),
                    onPressed: canConnectPhone ? ctrl.openConnectPhone : null,
                    icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                    label: const Text('连接手机'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('btn-toggle-service'),
                    onPressed: isUpdating ? null : ctrl.toggleServer,
                    icon: Icon(
                      state.canStart
                          ? Icons.play_arrow_rounded
                          : Icons.stop_rounded,
                      size: 18,
                    ),
                    label: Text(state.canStart ? '启动服务' : '停止服务'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('btn-view-logs'),
                    onPressed: _openLogsDialog,
                    icon: const Icon(Icons.article_outlined, size: 18),
                    label: const Text('查看日志'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('btn-check-updates'),
                    onPressed: ctrl.checkingUpdate || ctrl.applyingUpdate
                        ? null
                        : _handleCheckUpdates,
                    icon: ctrl.checkingUpdate
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.update_rounded, size: 18),
                    label: const Text('检查更新'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSettingsCard(ThemeData theme, LauncherController ctrl) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        children: [
          SwitchListTile(
            key: const Key('switch-auto-start'),
            value: ctrl.settings.autoStart,
            onChanged: ctrl.setAutoStart,
            title: const Text('开机启动'),
            subtitle: const Text('登录电脑后自动在系统托盘启动'),
            dense: true,
          ),
          Divider(height: 1, color: theme.colorScheme.outlineVariant),
          SwitchListTile(
            key: const Key('switch-prevent-sleep'),
            value: ctrl.settings.preventSleep,
            onChanged: ctrl.setPreventSleep,
            title: const Text('运行时防止电脑休眠'),
            subtitle: const Text('服务运行期间阻止系统休眠，停止后自动恢复'),
            dense: true,
          ),
        ],
      ),
    );
  }

  Widget _buildFooter(ThemeData theme, LauncherController ctrl) {
    final isWindows =
        ctrl.runtimeInfo?.platform == 'windows' || Platform.isWindows;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          isWindows
              ? '关闭窗口后启动器会缩到系统托盘，后台服务继续运行；仅在托盘菜单或此处选择「退出」时才停止服务。'
              : '关闭窗口后启动器会留在顶部菜单栏，后台服务继续运行；仅在菜单栏或此处选择「退出」时才停止服务。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            TextButton.icon(
              onPressed: _copyDiagnostics,
              icon: const Icon(Icons.smart_toy_outlined, size: 16),
              label: const Text('复制给 AI Agent'),
            ),
            TextButton(
              onPressed: () {
                showLicensePage(
                  context: context,
                  applicationName: 'AllDayRec Launcher',
                  applicationVersion: ctrl.launcherVersion,
                  applicationLegalese:
                      'AllDayRec (MIT) · 随包捆绑的 FFmpeg 及第三方组件遵循各自开源许可。',
                );
              },
              child: const Text('开源许可'),
            ),
            const Spacer(),
            TextButton.icon(
              key: const Key('btn-quit'),
              onPressed: ctrl.quitLauncher,
              icon: Icon(
                Icons.power_settings_new_rounded,
                size: 16,
                color: theme.colorScheme.error,
              ),
              label: Text(
                '退出',
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          ],
        ),
      ],
    );
  }

  (Color, Color, Color) _statusColors(ThemeData theme, ServerRunState state) {
    switch (state) {
      case ServerRunState.running:
      case ServerRunState.externalRunning:
        return (
          const Color(0xFFDCFCE7),
          const Color(0xFF166534),
          const Color(0xFF16A34A),
        );
      case ServerRunState.setupRequired:
        return (
          const Color(0xFFDBEAFE),
          const Color(0xFF1E40AF),
          const Color(0xFF2563EB),
        );
      case ServerRunState.starting:
      case ServerRunState.restarting:
      case ServerRunState.updating:
        return (
          const Color(0xFFFEF3C7),
          const Color(0xFF92400E),
          const Color(0xFFD97706),
        );
      case ServerRunState.portConflict:
      case ServerRunState.failed:
        return (
          theme.colorScheme.errorContainer,
          theme.colorScheme.onErrorContainer,
          theme.colorScheme.error,
        );
      case ServerRunState.stopped:
        return (
          theme.colorScheme.surfaceContainerHighest,
          theme.colorScheme.onSurfaceVariant,
          theme.colorScheme.outline,
        );
    }
  }

  String _formatLastConnected(DateTime? dt) {
    if (dt == null) return '尚未连接';
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '${dt.month}/${dt.day} $hh:$mm';
  }
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    required this.icon,
    required this.label,
    required this.value,
    required this.subtitle,
  });

  final IconData icon;
  final String label;
  final String value;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Text(
                label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
