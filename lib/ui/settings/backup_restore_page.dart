import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../data/backup_service.dart';
import '../../data/download_manager.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';

/// R43 对照修正：备份与恢复页（数据与存储 → 备份与恢复）。
///
/// 对照参考视频：导出分类卡（每类条数/大小 + 开关，点按展开逐项
/// 勾选）+ 导出备份粉色大按钮 + 从文件恢复。只备份 CatFlix 真实
/// 数据；弹幕源/组件/WebDAV/网盘凭据/账号密钥不进备份，页面明说。
/// 导出到应用文档目录 backups/（文件 App 可见），恢复列出该目录
/// 的备份 JSON，恢复只新增不覆盖。
class BackupRestorePage extends StatefulWidget {
  const BackupRestorePage({super.key});

  @override
  State<BackupRestorePage> createState() => _BackupRestorePageState();
}

class _BackupRestorePageState extends State<BackupRestorePage> {
  List<BackupCategory> _categories = const <BackupCategory>[];
  List<BackupFileInfo> _files = const <BackupFileInfo>[];
  final Map<String, Set<String>> _selected = <String, Set<String>>{};
  final Set<String> _expanded = <String>{};
  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final categories = await BackupService.loadCategories();
      final files = await BackupService.listBackupFiles();
      if (!mounted) return;
      setState(() {
        _categories = categories;
        _files = files;
        _selected
          ..clear()
          ..addEntries(categories.map((c) => MapEntry<String, Set<String>>(
              c.id, c.items.map((i) => i.id).toSet())));
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
      showAppToast(context, '读取备份数据失败，请重试', isError: true);
    }
  }

  int get _selectedBytes {
    var total = 0;
    for (final category in _categories) {
      final picked = _selected[category.id] ?? const <String>{};
      for (final item in category.items) {
        if (picked.contains(item.id)) total += item.bytes;
      }
    }
    return total;
  }

  int get _selectedCount => _selected.values
      .fold<int>(0, (sum, ids) => sum + ids.length);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.pageBg,
      body: AmbientPage(topInset: false, child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            Row(
              children: [
                IconButton(
                  icon: Icon(Icons.chevron_left,
                      color: context.text1, size: 30),
                  onPressed: () => Navigator.of(context).pop(),
                ),
                Text('备份与恢复',
                    style: TextStyle(
                        color: context.text1,
                        fontSize: 24,
                        fontWeight: FontWeight.bold)),
              ],
            ),
            const SizedBox(height: 18),
            Text(
              _loading
                  ? '导出到文件 · 统计中…'
                  : '导出到文件 · 约 ${DownloadManager.formatBytes(_selectedBytes)}',
              style: TextStyle(color: context.text2, fontSize: 15),
            ),
            const SizedBox(height: 12),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 36),
                child: Center(child: CircularProgressIndicator()),
              )
            else
              _buildCategoryCard(_categories, _selected, _expanded,
                  onChanged: () => setState(() {})),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 14, 4, 0),
              child: Text(
                '点一类可以展开，看里面每一项占多大，单独去掉不需要的。'
                '备份文件是明文 JSON，资源地址可能带签名参数，请不要把它发给别人。'
                'Trakt/TMDB 密钥、网盘凭据和下载直链不会进入备份。'
                '本地导入的源文件在本机，也不进备份。',
                style: TextStyle(color: context.text2, fontSize: 14, height: 1.5),
              ),
            ),
            const SizedBox(height: 20),
            SizedBox(
              height: 56,
              child: FilledButton(
                onPressed:
                    _busy || _selectedCount == 0 ? null : _exportBackup,
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.pink,
                  disabledBackgroundColor: context.isDark
                      ? const Color(0xFF7A1038)
                      : AppTheme.pink.withValues(alpha: 0.35),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18)),
                  textStyle: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.bold),
                ),
                child: Text(_busy ? '处理中…' : '导出备份'),
              ),
            ),
            const SizedBox(height: 28),
            Text('从文件恢复',
                style: TextStyle(color: context.text2, fontSize: 15)),
            const SizedBox(height: 12),
            if (_files.isEmpty)
              Container(
                padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
                decoration: BoxDecoration(
                  color: context.surface,
                  borderRadius: BorderRadius.circular(24),
                ),
                child: Text(
                  'backups 文件夹里还没有备份文件。导出后会出现在这里；'
                  '也可以在「文件」App › 我的 iPhone › CatFlix › backups '
                  '里放入备份 JSON，再回来恢复。',
                  style: TextStyle(
                      color: context.text2, fontSize: 14, height: 1.5),
                ),
              )
            else
              Container(
                decoration: BoxDecoration(
                  color: context.surface,
                  borderRadius: BorderRadius.circular(24),
                ),
                child: Column(
                  children: [
                    for (var i = 0; i < _files.length; i++) ...[
                      if (i > 0)
                        const Divider(height: 1, indent: 74, endIndent: 0),
                      _buildFileRow(_files[i]),
                    ],
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 14, 4, 0),
              child: Text(
                '恢复只会新增本机没有的内容，不会删除或覆盖已有的资源、收藏和设置。',
                style: TextStyle(color: context.text2, fontSize: 14, height: 1.5),
              ),
            ),
          ],
        ),
      )),
    );
  }

  Widget _buildFileRow(BackupFileInfo info) {
    final dt = info.modifiedAt;
    String two(int n) => n.toString().padLeft(2, '0');
    return InkWell(
      borderRadius: BorderRadius.circular(24),
      onTap: _busy ? null : () => _restoreFrom(info),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: const BoxDecoration(
                color: Color(0xFF0A84FF),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.folder, color: Colors.white, size: 23),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(info.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: context.text1,
                          fontSize: 16,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 3),
                  Text(
                    '${DownloadManager.formatBytes(info.bytes)} · '
                    '${dt.year}-${two(dt.month)}-${two(dt.day)} '
                    '${two(dt.hour)}:${two(dt.minute)}',
                    style: TextStyle(color: context.text2, fontSize: 13),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, color: context.text3),
          ],
        ),
      ),
    );
  }

  Widget _buildCategoryCard(
    List<BackupCategory> categories,
    Map<String, Set<String>> selected,
    Set<String> expanded, {
    required VoidCallback onChanged,
  }) {
    return Container(
      decoration: BoxDecoration(
        // R87：本卡页面与恢复 sheet 共用，浅色用 chip 面
        // 在白玻璃 sheet 上仍有层次；深色保持 surface。
        color: context.isDark ? context.surface : context.chip,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        children: [
          for (var i = 0; i < categories.length; i++) ...[
            if (i > 0) const Divider(height: 1, indent: 18, endIndent: 18),
            _buildCategoryRow(categories[i], selected, expanded,
                onChanged: onChanged),
          ],
        ],
      ),
    );
  }

  Widget _buildCategoryRow(
    BackupCategory category,
    Map<String, Set<String>> selected,
    Set<String> expanded, {
    required VoidCallback onChanged,
  }) {
    final picked = selected.putIfAbsent(category.id, () => <String>{});
    final allPicked =
        category.items.isNotEmpty && picked.length == category.items.length;
    final isExpanded = expanded.contains(category.id);
    return Column(
      children: [
        InkWell(
          onTap: () {
            if (isExpanded) {
              expanded.remove(category.id);
            } else {
              expanded.add(category.id);
            }
            onChanged();
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 12, 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(category.title,
                          style: TextStyle(
                              color: context.text1,
                              fontSize: 18,
                              fontWeight: FontWeight.w600)),
                      const SizedBox(height: 3),
                      Text(
                        category.id == 'settings'
                            ? '当前设置 · ${DownloadManager.formatBytes(category.bytes)}'
                            : '${category.items.length} 项 · '
                                '${DownloadManager.formatBytes(category.bytes)}',
                        style:
                            TextStyle(color: context.text2, fontSize: 14),
                      ),
                    ],
                  ),
                ),
                Icon(isExpanded ? Icons.expand_less : Icons.expand_more,
                    color: context.text3),
                const SizedBox(width: 8),
                Switch(
                  value: picked.isNotEmpty,
                  activeColor: AppTheme.pink,
                  onChanged: category.items.isEmpty
                      ? null
                      : (value) {
                          if (value) {
                            picked
                              ..clear()
                              ..addAll(category.items.map((i) => i.id));
                          } else {
                            picked.clear();
                          }
                          onChanged();
                        },
                ),
              ],
            ),
          ),
        ),
        if (isExpanded)
          for (final item in category.items)
            InkWell(
              onTap: () {
                if (picked.contains(item.id)) {
                  picked.remove(item.id);
                } else {
                  picked.add(item.id);
                }
                onChanged();
              },
              child: Padding(
                padding: const EdgeInsets.fromLTRB(34, 9, 18, 9),
                child: Row(
                  children: [
                    Icon(
                      picked.contains(item.id)
                          ? Icons.check_circle
                          : Icons.radio_button_unchecked,
                      color:
                          picked.contains(item.id) ? AppTheme.pink : context.text2,
                      size: 22,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(item.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: context.text1, fontSize: 15)),
                    ),
                    Text(DownloadManager.formatBytes(item.bytes),
                        style:
                            TextStyle(color: context.text2, fontSize: 13)),
                  ],
                ),
              ),
            ),
        if (isExpanded && category.items.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(34, 4, 18, 14),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('暂无内容',
                  style: TextStyle(color: context.text2, fontSize: 14)),
            ),
          ),
        // allPicked 仅用于开关语义完整性（部分选中时开关仍为开）。
        if (allPicked) const SizedBox.shrink(),
      ],
    );
  }

  Future<void> _exportBackup() async {
    setState(() => _busy = true);
    try {
      final info = await BackupService.exportBackup(_categories, _selected);
      if (!mounted) return;
      showAppToast(context,
          '备份已导出：${info.name}（${DownloadManager.formatBytes(info.bytes)}），在文件 App › CatFlix › backups');
      await _load();
    } catch (_) {
      if (!mounted) return;
      showAppToast(context, '导出备份失败，请重试', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restoreFrom(BackupFileInfo info) async {
    final categories = await BackupService.readBackupCategories(info.file);
    if (!mounted) return;
    if (categories == null) {
      showAppToast(context, '不是有效的 CatFlix 备份文件', isError: true);
      return;
    }
    final selected = <String, Set<String>>{
      for (final c in categories)
        c.id: c.items.map((i) => i.id).toSet(),
    };
    final expanded = <String>{};
    final confirm = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => StatefulBuilder(
        // R46：原实心黑底 sheet 改毛玻璃；高度仍写死 0.86 屏高
        // （SizedBox 紧约束，内层 Expanded 不撑满失控）。
        builder: (context, setSheetState) => SizedBox(
          height: MediaQuery.of(context).size.height * 0.86,
          child: GlassSurface(
            borderRadius:
                const BorderRadius.vertical(top: Radius.circular(28)),
            tintOpacity: 0.42,
            // R87：浅色白玻璃罩 + 深边，深色保持默认。
            tintColor: context.isDark ? Colors.black : Colors.white,
            borderColor: context.isDark ? Colors.white : Colors.black,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
            child: SafeArea(
            top: false,
            child: Column(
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
                    Text('选择恢复内容',
                        style: TextStyle(
                            color: context.text1,
                            fontSize: 26,
                            fontWeight: FontWeight.bold)),
                    const Spacer(),
                    IconButton(
                      icon: Icon(Icons.close, color: context.text2),
                      onPressed: () => Navigator.of(context).pop(false),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(info.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: context.text2, fontSize: 14)),
                const SizedBox(height: 14),
                Expanded(
                  child: SingleChildScrollView(
                    child: _buildCategoryCard(categories, selected, expanded,
                        onChanged: () => setSheetState(() {})),
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  height: 56,
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(true),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.pink,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(18)),
                      textStyle: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.bold),
                    ),
                    child: const Text('恢复所选内容'),
                  ),
                ),
              ],
            ),
            ),
          ),
        ),
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final added = await BackupService.restoreBackup(info.file, selected);
      if (!mounted) return;
      showAppToast(context, '恢复完成，新增 $added 项');
      await _load();
    } catch (_) {
      if (!mounted) return;
      showAppToast(context, '恢复失败，备份文件可能已损坏', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}
