import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../core/logging/app_logger.dart';
import '../../widgets/theme.dart';
import '../../widgets/glass_surface.dart';

/// R64：运行日志（按启动会话落盘）。
///
/// - 列表页 [LogSessionsPage]：每次 App 启动一个会话，按时间倒序；
///   每行显示会话时间、行数、大小与起止时间；点进查看详情；每行可
///   导出（系统分享 txt，文件名含会话时间）与删除；顶部「清空全部」
///   二次确认后删除全部会话。
/// - 详情页 [LogSessionDetailPage]：分页/滚动读，单会话过大时只加载
///   尾部 [AppLogger.detailTailLines] 行并提示。
///
/// 导出说明：系统分享走 MethodChannel `catflix/share`（原生
/// UIActivityViewController）；原生侧未接通时退回全文复制到剪贴板，
/// 提示如实说明，不假装已分享。
class LogSessionsPage extends StatefulWidget {
  const LogSessionsPage({super.key});

  @override
  State<LogSessionsPage> createState() => _LogSessionsPageState();
}

class _LogSessionsPageState extends State<LogSessionsPage> {
  Future<List<LogSessionInfo>>? _sessionsFuture;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    setState(() {
      _sessionsFuture = AppLogger.instance.listSessions();
    });
  }

  Future<void> _confirmClearAll() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空全部日志'),
        content: const Text('将删除全部会话的日志文件（含本次启动的会话），此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('清空', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await AppLogger.instance.clearAllSessions();
    if (!mounted) return;
    showAppToast(context, '全部运行日志已清空');
    _reload();
  }

  Future<void> _share(BuildContext context, LogSessionInfo info) async {
    final outcome = await AppLogger.instance.shareSession(info.id);
    if (!context.mounted) return;
    switch (outcome) {
      case SessionShareOutcome.shared:
        break;
      case SessionShareOutcome.copiedToClipboard:
        showAppToast(context, '系统分享未接通，已复制日志到剪贴板');
      case SessionShareOutcome.fileMissing:
        showAppToast(context, '会话文件不存在', isError: true);
      case SessionShareOutcome.failed:
        showAppToast(context, '导出失败', isError: true);
    }
  }

  Future<void> _delete(BuildContext context, LogSessionInfo info) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除该次会话日志'),
        content: Text('将删除 ${AppLogger.displayTimeForId(info.id)} 的日志文件，此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final ok = await AppLogger.instance.deleteSession(info.id);
    if (!context.mounted) return;
    showAppToast(context, ok ? '已删除该次会话日志' : '删除失败', isError: !ok);
    _reload();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: context.pageBg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('运行日志'),
        actions: [
          TextButton(
            onPressed: _confirmClearAll,
            child: const Text('清空全部', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
      body: AmbientPage(topInset: true, child: FutureBuilder<List<LogSessionInfo>>(
        future: _sessionsFuture,
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snap.hasError) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('读取会话列表失败'),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: _reload,
                    child: const Text('重试'),
                  ),
                ],
              ),
            );
          }
          final sessions = snap.data ?? const <LogSessionInfo>[];
          if (sessions.isEmpty) {
            return const Center(child: Text('暂无会话日志'));
          }
          return RefreshIndicator(
            onRefresh: () async => _reload(),
            child: ListView.separated(
              itemCount: sessions.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final info = sessions[index];
                return ListTile(
                  title: Row(
                    children: [
                      Expanded(
                        child: Text(
                          AppLogger.displayTimeForId(info.id),
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                      if (info.isCurrent)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.primary,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Text('本次',
                              style: TextStyle(
                                  fontSize: 12, color: Colors.white)),
                        ),
                    ],
                  ),
                  subtitle: Text(_subtitleFor(info)),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.share),
                        tooltip: '导出（分享 txt）',
                        onPressed: () => _share(context, info),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline),
                        tooltip: '删除',
                        onPressed: () => _delete(context, info),
                      ),
                    ],
                  ),
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            LogSessionDetailPage(sessionId: info.id),
                      ),
                    );
                    _reload();
                  },
                );
              },
            ),
          );
        },
      )),
    );
  }

  String _subtitleFor(LogSessionInfo info) {
    final range = (info.startTime == null || info.endTime == null)
        ? '起止时间未知'
        : '${_clockOf(info.startTime!)} — ${_clockOf(info.endTime!)}';
    return '${info.lineCount} 行 · ${_formatSize(info.sizeBytes)} · $range';
  }

  String _clockOf(DateTime value) {
    String p2(int n) => n.toString().padLeft(2, '0');
    return '${p2(value.hour)}:${p2(value.minute)}:${p2(value.second)}';
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// 某次会话的日志详情：滚动读；文件超过
/// [AppLogger.detailTailLines] 行时只显示尾部并提示。
class LogSessionDetailPage extends StatelessWidget {
  const LogSessionDetailPage({super.key, required this.sessionId});

  final String sessionId;

  Future<void> _share(BuildContext context) async {
    final outcome = await AppLogger.instance.shareSession(sessionId);
    if (!context.mounted) return;
    switch (outcome) {
      case SessionShareOutcome.shared:
        break;
      case SessionShareOutcome.copiedToClipboard:
        showAppToast(context, '系统分享未接通，已复制日志到剪贴板');
      case SessionShareOutcome.fileMissing:
        showAppToast(context, '会话文件不存在', isError: true);
      case SessionShareOutcome.failed:
        showAppToast(context, '导出失败', isError: true);
    }
  }

  Future<void> _delete(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除该次会话日志'),
        content: Text(
            '将删除 ${AppLogger.displayTimeForId(sessionId)} 的日志文件，此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final ok = await AppLogger.instance.deleteSession(sessionId);
    if (!context.mounted) return;
    if (ok) {
      // 先提示再 pop：pop 后本页 context 已失效，提示挂根 messenger，
      // 切回列表页后仍可见。
      showAppToast(context, '已删除该次会话日志');
      Navigator.of(context).pop();
    } else {
      showAppToast(context, '删除失败', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: context.pageBg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(AppLogger.displayTimeForId(sessionId)),
        actions: [
          IconButton(
            icon: const Icon(Icons.share),
            tooltip: '导出（分享 txt）',
            onPressed: () => _share(context),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: '删除',
            onPressed: () => _delete(context),
          ),
        ],
      ),
      body: AmbientPage(topInset: true, child: FutureBuilder<LogSessionContent>(
        future: AppLogger.instance.readSession(sessionId),
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final content = snap.data ??
              const LogSessionContent(lines: [], totalLines: 0, truncated: false);
          if (content.lines.isEmpty) {
            return const Center(child: Text('该会话暂无日志'));
          }
          final text = content.lines.join('\n');
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (content.truncated)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  color: context.chip,
                  child: Text(
                    '该会话共 ${content.totalLines} 行，仅显示尾部 '
                    '${AppLogger.detailTailLines} 行',
                    style: TextStyle(fontSize: 13, color: context.text2),
                  ),
                ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(
                    text,
                    style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        color: context.text1),
                  ),
                ),
              ),
            ],
          );
        },
      )),
    );
  }
}
