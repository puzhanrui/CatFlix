import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../core/models/play_result.dart';
import '../../data/download_manager.dart';
import '../../data/store.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../home/home_page.dart' show picHeadersFor;
import '../player/player_page.dart';
import 'download_settings_page.dart';

/// R43 对照修正：下载管理页（设置 → 数据与存储 → 下载管理）。
///
/// 对照参考视频/截图：黑底大标题 + 右上滑杆（下载设置）/ 文件夹
/// （下载位置）/ …（全部开始、全部暂停、多选、全部删除）三图标；
/// 任务按作品分组（海报 + 标题 + N 集 · N 已完成 · N 下载中 +
/// 总进度），点按展开/收起，集行显示状态 · 百分比 · 已下大小 ·
/// 速度与圆形暂停/继续按钮；长按任务进入多选。
///
/// 数据全部来自 DownloadManager 真实状态，不造假数。诚实边界：
/// 只支持直链文件，HLS/DASH 在入队时明确拒绝；只在应用打开期间
/// 下载。离线播放走本地 file:// 直喂内核。
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key, this.store});

  final Store? store;

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadGroup {
  const _DownloadGroup(this.key, this.title, this.posterUrl, this.tasks);
  final String key;
  final String title;
  final String posterUrl;
  final List<DownloadTask> tasks;
}

class _DownloadsPageState extends State<DownloadsPage> {
  static final Store _fallbackStore = Store();

  int _totalStorageBytes = 0;
  bool _refreshingStorage = false;
  bool _storageDirty = false;
  final Set<String> _expanded = <String>{};
  bool _expandedInitialized = false;
  bool _selecting = false;
  final Set<String> _selected = <String>{};

  DownloadManager get _manager => DownloadManager.instance;

  @override
  void initState() {
    super.initState();
    _manager.addListener(_onManagerChanged);
    unawaited(_manager.load().then((_) => _refreshStorage()));
    unawaited(_refreshStorage());
  }

  @override
  void dispose() {
    _manager.removeListener(_onManagerChanged);
    super.dispose();
  }

  void _onManagerChanged() {
    if (!mounted) return;
    // 已删除任务从多选集合里清掉，避免计数对不上。
    final ids = _manager.tasks.map((t) => t.id).toSet();
    _selected.removeWhere((id) => !ids.contains(id));
    setState(() {});
    unawaited(_refreshStorage());
  }

  Future<void> _refreshStorage() async {
    if (_refreshingStorage) {
      _storageDirty = true;
      return;
    }
    _refreshingStorage = true;
    try {
      do {
        _storageDirty = false;
        final bytes = await _manager.totalStorageBytes();
        if (!mounted) return;
        if (bytes != _totalStorageBytes) {
          setState(() => _totalStorageBytes = bytes);
        }
      } while (_storageDirty);
    } finally {
      _refreshingStorage = false;
    }
  }

  List<_DownloadGroup> get _groups {
    final byKey = <String, List<DownloadTask>>{};
    final order = <String>[];
    for (final task in _manager.tasks) {
      final key = '${task.title}|${task.posterUrl}';
      if (!byKey.containsKey(key)) {
        byKey[key] = <DownloadTask>[];
        order.add(key);
      }
      byKey[key]!.add(task);
    }
    return <_DownloadGroup>[
      for (final key in order)
        _DownloadGroup(
          key,
          byKey[key]!.first.title,
          byKey[key]!.first.posterUrl,
          List<DownloadTask>.of(byKey[key]!)
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final groups = _groups;
    if (!_expandedInitialized && groups.isNotEmpty) {
      _expandedInitialized = true;
      _expanded.add(groups.first.key);
    }
    return Scaffold(
      backgroundColor: context.pageBg,
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(),
            Expanded(
              child: groups.isEmpty
                  ? _buildEmptyState()
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                      children: [
                        for (final group in groups) ...[
                          _buildGroupCard(group),
                          const SizedBox(height: 14),
                        ],
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 2, 4, 0),
                          child: Text(
                            '只在应用打开期间下载，退出后任务会暂停，回来点继续即可接着下。'
                            '长按任务可以进入多选。',
                            style: TextStyle(
                                color: context.text2, fontSize: 14, height: 1.5),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                          child: Text(
                            '共 ${_manager.tasks.length} 个任务 · 占用 '
                            '${DownloadManager.formatBytes(_totalStorageBytes)}。'
                            '当前仅支持直链文件，HLS（m3u8）/ DASH 流暂不支持。',
                            style: TextStyle(
                                color: context.text2, fontSize: 13, height: 1.5),
                          ),
                        ),
                      ],
                    ),
            ),
            if (_selecting) _buildSelectionBar(),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 12, 4),
      child: Row(
        children: [
          IconButton(
            icon: Icon(Icons.chevron_left, color: context.text1, size: 30),
            onPressed: () => Navigator.of(context).pop(),
          ),
          Text('下载管理',
              style: TextStyle(
                  color: context.text1,
                  fontSize: 24,
                  fontWeight: FontWeight.bold)),
          const Spacer(),
          IconButton(
            icon: const Icon(Icons.tune, color: AppTheme.pink, size: 26),
            tooltip: '下载设置',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const DownloadSettingsPage()),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.folder_outlined,
                color: AppTheme.pink, size: 27),
            tooltip: '下载位置',
            onPressed: _showLocationSheet,
          ),
          IconButton(
            icon: const Icon(Icons.more_horiz, color: AppTheme.pink, size: 28),
            tooltip: '更多',
            onPressed: _showMoreSheet,
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 36),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.download_outlined, size: 48, color: context.text2),
            const SizedBox(height: 14),
            Text('暂无下载',
                style: TextStyle(
                    color: context.text1,
                    fontSize: 17,
                    fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(
              '在影片详情页点「下载」，选择要下载的集数，直链资源会下载到这里，完成后可离线播放。',
              textAlign: TextAlign.center,
              style: TextStyle(color: context.text2, fontSize: 14, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGroupCard(_DownloadGroup group) {
    final expanded = _expanded.contains(group.key);
    final completed =
        group.tasks.where((t) => t.status == DownloadStatus.completed).length;
    final downloading =
        group.tasks.where((t) => t.status == DownloadStatus.downloading).length;
    final queued =
        group.tasks.where((t) => t.status == DownloadStatus.queued).length;
    final activeText = downloading > 0
        ? ' · $downloading 下载中'
        : (queued > 0 ? ' · $queued 排队中' : '');
    return Container(
      decoration: BoxDecoration(
        color: context.surface,
        borderRadius: BorderRadius.circular(28),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(28),
            onTap: () => setState(() {
              if (expanded) {
                _expanded.remove(group.key);
              } else {
                _expanded.add(group.key);
              }
            }),
            onLongPress: () => _enterSelection(group.tasks),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildPoster(group.posterUrl),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(group.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: context.text1,
                                fontSize: 20,
                                fontWeight: FontWeight.bold)),
                        const SizedBox(height: 5),
                        Text(
                            '${group.tasks.length} 集 · $completed 已完成$activeText',
                            style: TextStyle(
                                color: context.text2, fontSize: 14)),
                        const SizedBox(height: 10),
                        _progressBar(_groupProgress(group)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(expanded ? Icons.expand_less : Icons.expand_more,
                      color: AppTheme.pink, size: 26),
                ],
              ),
            ),
          ),
          if (expanded)
            for (final task in group.tasks) ...[
              const Divider(height: 1, indent: 16, endIndent: 16),
              _buildTaskRow(task),
            ],
        ],
      ),
    );
  }

  Widget _buildPoster(String posterUrl) {
    final placeholder = Container(
      width: 54,
      height: 76,
      decoration: BoxDecoration(
        color: context.chip,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Icon(Icons.movie_outlined, color: context.text2, size: 26),
    );
    if (posterUrl.isEmpty) return placeholder;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: Image.network(
        posterUrl,
        width: 54,
        height: 76,
        fit: BoxFit.cover,
        headers: picHeadersFor(posterUrl),
        errorBuilder: (_, __, ___) => placeholder,
      ),
    );
  }

  double _groupProgress(_DownloadGroup group) {
    if (group.tasks.isEmpty) return 0;
    var total = 0;
    var downloaded = 0;
    var allKnown = true;
    for (final task in group.tasks) {
      if (task.totalBytes <= 0 &&
          task.status != DownloadStatus.completed) {
        allKnown = false;
      }
      total += task.totalBytes;
      downloaded += task.downloadedBytes;
    }
    if (allKnown && total > 0) {
      final value = downloaded / total;
      return value > 1 ? 1 : value;
    }
    final sum =
        group.tasks.fold<double>(0, (acc, t) => acc + t.progress);
    return sum / group.tasks.length;
  }

  Widget _progressBar(double value) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(2),
      child: LinearProgressIndicator(
        value: value,
        minHeight: 3,
        backgroundColor:
            context.isDark ? Colors.grey.shade800 : context.chip,
        valueColor: const AlwaysStoppedAnimation<Color>(AppTheme.pink),
      ),
    );
  }

  Widget _buildTaskRow(DownloadTask task) {
    final completed = task.status == DownloadStatus.completed;
    final selected = _selected.contains(task.id);
    return InkWell(
      onTap: _selecting
          ? () => setState(() {
                if (selected) {
                  _selected.remove(task.id);
                } else {
                  _selected.add(task.id);
                }
              })
          : (completed ? () => _play(task) : null),
      onLongPress: () => _enterSelection(<DownloadTask>[task]),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Row(
          children: [
            if (_selecting) ...[
              Icon(
                selected
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked,
                color: selected ? AppTheme.pink : context.text2,
                size: 26,
              ),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    task.episodeName.isEmpty ? task.title : task.episodeName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: context.text1,
                        fontSize: 18,
                        fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  Text(_statusLine(task),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: task.status == DownloadStatus.failed
                              ? const Color(0xFFFF6B6B)
                              : context.text2,
                          fontSize: 14)),
                  const SizedBox(height: 9),
                  _progressBar(task.progress),
                ],
              ),
            ),
            if (!_selecting) ...[
              const SizedBox(width: 14),
              _circleButton(task),
            ],
          ],
        ),
      ),
    );
  }

  String _statusLine(DownloadTask task) {
    final percent = '${(task.progress * 100).toStringAsFixed(0)}%';
    final downloaded = DownloadManager.formatBytes(task.downloadedBytes);
    switch (task.status) {
      case DownloadStatus.queued:
        return '排队中 · $percent · $downloaded';
      case DownloadStatus.downloading:
        final speed = task.speedBytesPerSecond > 0
            ? ' · ${DownloadManager.formatBytes(task.speedBytesPerSecond)}/s'
            : '';
        return task.totalBytes > 0
            ? '下载中 · $percent · $downloaded$speed'
            : '下载中 · $downloaded$speed';
      case DownloadStatus.paused:
        return '已暂停 · $percent · $downloaded';
      case DownloadStatus.completed:
        return '已完成 · ${DownloadManager.formatBytes(task.totalBytes > 0 ? task.totalBytes : task.downloadedBytes)} · 点按播放';
      case DownloadStatus.failed:
        return task.error ?? '下载失败，可重试';
    }
  }

  Widget _circleButton(DownloadTask task) {
    final IconData icon;
    final VoidCallback onPressed;
    switch (task.status) {
      case DownloadStatus.downloading:
      case DownloadStatus.queued:
        icon = Icons.pause;
        onPressed = () => unawaited(_pause(task));
        break;
      case DownloadStatus.paused:
        icon = Icons.play_arrow;
        onPressed = () => unawaited(_resume(task));
        break;
      case DownloadStatus.failed:
        icon = Icons.refresh;
        onPressed = () => unawaited(_resume(task));
        break;
      case DownloadStatus.completed:
        icon = Icons.play_arrow;
        onPressed = () => _play(task);
        break;
    }
    return Material(
      color: AppTheme.pink,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onPressed,
        child: SizedBox(
          width: 46,
          height: 46,
          child: Icon(icon, color: Colors.black, size: 24),
        ),
      ),
    );
  }

  void _enterSelection(List<DownloadTask> tasks) {
    setState(() {
      _selecting = true;
      _selected.addAll(tasks.map((t) => t.id));
      for (final task in tasks) {
        _expanded.add('${task.title}|${task.posterUrl}');
      }
    });
  }

  Widget _buildSelectionBar() {
    final allSelected =
        _selected.length == _manager.tasks.length && _selected.isNotEmpty;
    return Container(
      color: context.surface,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            Text('已选 ${_selected.length}',
                style: TextStyle(color: context.text1, fontSize: 15)),
            const Spacer(),
            TextButton(
              onPressed: () => setState(() {
                if (allSelected) {
                  _selected.clear();
                } else {
                  _selected
                    ..clear()
                    ..addAll(_manager.tasks.map((t) => t.id));
                }
              }),
              child: Text(allSelected ? '取消全选' : '全选'),
            ),
            TextButton(
              onPressed: _selected.isEmpty
                  ? null
                  : () async {
                      for (final id in List<String>.of(_selected)) {
                        await _manager.resume(id);
                      }
                    },
              child: const Text('开始'),
            ),
            TextButton(
              onPressed: _selected.isEmpty
                  ? null
                  : () async {
                      for (final id in List<String>.of(_selected)) {
                        await _manager.pause(id);
                      }
                    },
              child: const Text('暂停'),
            ),
            TextButton(
              onPressed: _selected.isEmpty
                  ? null
                  : () => _confirmDeleteSelected(),
              child: const Text('删除',
                  style: TextStyle(color: Color(0xFFFF453A))),
            ),
            TextButton(
              onPressed: () => setState(() {
                _selecting = false;
                _selected.clear();
              }),
              child: const Text('完成'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showMoreSheet() async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _sheetShell(
        title: '请选择',
        child: Container(
          decoration: BoxDecoration(
            // R87：sheet 内卡浅色用 chip 面与白玻璃拉开层次。
            color: context.isDark ? context.surface : context.chip,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _sheetRow(sheetContext, '全部开始', 'startAll'),
              const Divider(height: 1, indent: 18, endIndent: 18),
              _sheetRow(sheetContext, '全部暂停', 'pauseAll'),
              const Divider(height: 1, indent: 18, endIndent: 18),
              _sheetRow(sheetContext, '多选', 'select'),
              const Divider(height: 1, indent: 18, endIndent: 18),
              _sheetRow(sheetContext, '全部删除', 'deleteAll',
                  color: const Color(0xFFFF453A)),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'startAll':
        await _manager.startAll();
        if (mounted) showAppToast(context, '已全部开始');
        break;
      case 'pauseAll':
        await _manager.pauseAll();
        if (mounted) showAppToast(context, '已全部暂停');
        break;
      case 'select':
        setState(() => _selecting = true);
        break;
      case 'deleteAll':
        await _confirmDeleteAll();
        break;
    }
  }

  Widget _sheetRow(BuildContext sheetContext, String label, String value,
      {Color? color}) {
    return InkWell(
      onTap: () => Navigator.of(sheetContext).pop(value),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 17, 18, 17),
        child: Row(
          children: [
            Text(label,
                style: TextStyle(
                    color: color ?? sheetContext.text1, fontSize: 17)),
          ],
        ),
      ),
    );
  }

  Widget _sheetShell({required String title, required Widget child}) {
    // R46：原实心黑底 sheet 外壳改毛玻璃（更多/位置/确认三弹层共用）。
    // R87：浅色白玻璃罩 + 深边 + 深字；内层卡片实心作层次，
    // 不嵌套第二层模糊。
    return GlassSurface(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      tintOpacity: 0.42,
      tintColor: context.isDark ? Colors.black : Colors.white,
      borderColor: context.isDark ? Colors.white : Colors.black,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 44,
                height: 5,
                decoration: BoxDecoration(
                  color: context.isDark
                      ? Colors.grey.shade700
                      : Colors.black.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Text(title,
                    style: TextStyle(
                        color: context.text1,
                        fontSize: 26,
                        fontWeight: FontWeight.bold)),
                const Spacer(),
                IconButton(
                  icon: Icon(Icons.close, color: context.text2),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
  }

  Future<void> _showLocationSheet() async {
    final path = await _manager.directoryPath();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _sheetShell(
        title: '下载位置',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
              decoration: BoxDecoration(
                color: context.isDark ? context.surface : context.chip,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: const BoxDecoration(
                      color: Color(0xFF0A84FF),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.folder,
                        color: Colors.white, size: 26),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('文件 App › CatFlix › downloads',
                            style: TextStyle(
                                color: context.text1,
                                fontSize: 18,
                                fontWeight: FontWeight.bold)),
                        const SizedBox(height: 4),
                        Text(path,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: context.text2, fontSize: 13)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Text(
              '下载完成后保存在应用文档目录的 downloads 文件夹。在「文件」App › '
              '我的 iPhone › CatFlix › downloads 里可以看到、拷贝或用其他应用打开。',
              style: TextStyle(color: context.text2, fontSize: 14, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }

  Future<bool> _confirmSheet({
    required String title,
    required String content,
    required String confirmLabel,
  }) async {
    final result = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _sheetShell(
        title: title,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(content,
                style: TextStyle(
                    color: context.text2, fontSize: 15, height: 1.5)),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 54,
                    child: FilledButton(
                      onPressed: () => Navigator.of(sheetContext).pop(false),
                      style: FilledButton.styleFrom(
                        backgroundColor: sheetContext.isDark
                            ? sheetContext.surface
                            : sheetContext.chip,
                        foregroundColor: sheetContext.text1,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16)),
                      ),
                      child: const Text('取消'),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: SizedBox(
                    height: 54,
                    child: FilledButton(
                      onPressed: () => Navigator.of(sheetContext).pop(true),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFFF2D55),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16)),
                      ),
                      child: Text(confirmLabel),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    return result == true;
  }

  Future<void> _confirmDeleteSelected() async {
    final count = _selected.length;
    final confirm = await _confirmSheet(
      title: '删除所选下载？',
      content: '确定删除所选 $count 个任务吗？已下载的文件会一并删除。',
      confirmLabel: '删除',
    );
    if (!confirm || !mounted) return;
    await _manager.deleteMany(List<String>.of(_selected));
    if (!mounted) return;
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    showAppToast(context, '已删除');
  }

  Future<void> _confirmDeleteAll() async {
    if (_manager.tasks.isEmpty) {
      showAppToast(context, '暂无下载任务');
      return;
    }
    final confirm = await _confirmSheet(
      title: '全部删除？',
      content: '确定删除全部 ${_manager.tasks.length} 个下载任务吗？已下载的文件会一并删除。',
      confirmLabel: '全部删除',
    );
    if (!confirm || !mounted) return;
    await _manager.deleteAll();
    if (!mounted) return;
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    showAppToast(context, '已全部删除');
  }

  Future<void> _pause(DownloadTask task) async {
    await _manager.pause(task.id);
    if (!mounted) return;
    showAppToast(context, '已暂停，可随时继续');
  }

  Future<void> _resume(DownloadTask task) async {
    await _manager.resume(task.id);
    if (!mounted) return;
    showAppToast(context, '已继续下载');
  }

  Future<void> _play(DownloadTask task) async {
    final file = File(task.localPath);
    if (!await file.exists()) {
      if (!mounted) return;
      showAppToast(context, '文件已不存在，请删除后重新下载', isError: true);
      return;
    }
    if (!mounted) return;
    final title = task.episodeName.isEmpty
        ? task.title
        : '${task.title} · ${task.episodeName}';
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          line: PlayResult(url: Uri.file(task.localPath).toString()),
          sessionKey: 'download::${task.id}',
          store: widget.store ?? _fallbackStore,
          title: title,
        ),
      ),
    );
  }
}
