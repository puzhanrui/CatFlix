import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_toast.dart';
import '../../core/logging/app_logger.dart';
import '../../data/cache_store.dart';
import '../../data/download_manager.dart';
import '../../data/local_source_store.dart';
import '../../data/store.dart';
import '../../data/subscription_script_cache.dart';
import '../../data/user_library.dart';
import '../../player/media_badge.dart';
import '../../services/trakt/trakt_service.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../settings/backup_restore_page.dart';
import '../settings/download_settings_page.dart';
import '../settings/downloads_page.dart';
import '../settings/media_badge_settings_page.dart';

/// R43 对照修正：数据与存储整页。
///
/// 对照参考视频：设置 → 数据与存储，首组「数据」按参考顺序排列
/// 备份与恢复 / 下载管理 / 下载设置 / 媒体徽章包（参考的源图标包
/// CatFlix 无对应功能，以真实存在的媒体徽章包映射）/ 清除图片缓存 /
/// 清理 TMDB 缓存 / 清空观看历史，均为真实数据与真实动作。
/// CatFlix 特有的脚本缓存、首页快照、搜索历史、日志、收藏/追剧/
/// Trakt 与已缓存的源保留在下方分组，不编造占用数字。
/// 清理均为破坏性动作，全部底部弹层二次确认。
class DataStoragePage extends StatefulWidget {
  const DataStoragePage({super.key, this.store});

  /// 全局 Store（离线播放续播用）；未传时下载页用兜底 Store。
  final Store? store;

  @override
  State<DataStoragePage> createState() => _DataStoragePageState();
}

class _DataStoragePageState extends State<DataStoragePage> {
  late final SubscriptionScriptCache _cache;

  /// 与 lib/ui/search/search_page.dart 的 _historyKey 同值；该键在
  /// SearchPage 内是私有的，此处按字面值复用（改键需两处同步）。
  static const String _historyKey = 'search_history_v1';

  bool _loaded = false;
  bool _busy = false;
  int _refreshGen = 0;

  // 以下字节/条数均为真实读取结果；null = 读取失败（不编数字、
  // 不计入总览），加载完成前由 _loaded 区分占位文案。
  int? _scriptBytes;
  int? _scriptCount;
  int? _localSourceBytes;
  int? _localSourceCount;
  List<Map<String, dynamic>> _cacheEntries = const <Map<String, dynamic>>[];
  int? _homeBytes;
  int? _homeCount;
  int? _tmdbBytes;
  int? _tmdbCount;
  int? _historyCount;
  int? _historyBytes;
  int? _badgeBytes;
  int? _badgePackCount;
  int? _downloadBytes;
  int? _downloadCount;
  int? _libHistoryCount;
  int? _libFavoritesCount;
  int? _libFollowingCount;
  bool? _traktLoggedIn;
  String? _traktUsername;
  int _logMemoryLines = 0;

  @override
  void initState() {
    super.initState();
    _cache = SubscriptionScriptCache();
    _refresh();
  }

  Future<void> _refresh() async {
    final gen = ++_refreshGen;

    int? scriptBytes;
    int? scriptCount;
    var entries = const <Map<String, dynamic>>[];
    try {
      scriptBytes = await _cache.totalSizeBytes();
      entries = await _cache.entries();
      scriptCount = entries.length;
    } catch (_) {}

    int? localSourceBytes;
    int? localSourceCount;
    try {
      final stats = await LocalSourceStore.stats();
      localSourceCount = stats.count;
      localSourceBytes = stats.bytes;
    } catch (_) {}

    int? homeBytes;
    int? homeCount;
    int? tmdbBytes;
    int? tmdbCount;
    int? historyCount;
    int? historyBytes;
    try {
      final prefs = await SharedPreferences.getInstance();
      final store = CacheStore(SharedPreferencesPrefs(prefs));
      final tmdbPrefix = '${CacheStore.homePrefix}tmdb.';
      homeBytes = store.bytesOfPrefix(CacheStore.homePrefix);
      tmdbBytes = store.bytesOfPrefix(tmdbPrefix);
      // 条数只数栏目快照本身，不数伴随的 .ts 时间戳键（字节含 .ts）。
      homeCount = _snapshotCount(prefs, CacheStore.homePrefix);
      tmdbCount = _snapshotCount(prefs, tmdbPrefix);
      final history = prefs.getStringList(_historyKey) ?? <String>[];
      historyCount = history.length;
      historyBytes =
          history.fold<int>(0, (sum, s) => sum + utf8.encode(s).length);
    } catch (_) {}

    int? badgeBytes;
    int? badgePackCount;
    try {
      // load() 重读 prefs 并解析文档目录，deletePack 依赖它定位文件。
      await MediaBadgeSettings.instance.load();
      badgePackCount = MediaBadgeSettings.instance.packs.length;
      badgeBytes = await _badgePacksBytes();
    } catch (_) {}

    int? downloadBytes;
    int? downloadCount;
    try {
      // load() 由协调员在 main 接；此处兜底调用，假设幂等。
      await DownloadManager.instance.load();
      downloadBytes = await DownloadManager.instance.totalStorageBytes();
      downloadCount = DownloadManager.instance.tasks.length;
    } catch (_) {}

    int? libHistory;
    int? libFavorites;
    int? libFollowing;
    try {
      await UserLibrary.instance.load();
      libHistory = UserLibrary.instance.history.length;
      libFavorites = UserLibrary.instance.favorites.length;
      libFollowing = UserLibrary.instance.following.length;
    } catch (_) {}

    bool? traktLoggedIn;
    String? traktUsername;
    try {
      await TraktService.instance.load();
      traktLoggedIn = TraktService.instance.isLoggedIn;
      traktUsername = TraktService.instance.username;
    } catch (_) {}

    if (!mounted || gen != _refreshGen) return;
    setState(() {
      _loaded = true;
      _scriptBytes = scriptBytes;
      _scriptCount = scriptCount;
      _localSourceBytes = localSourceBytes;
      _localSourceCount = localSourceCount;
      _cacheEntries = entries;
      _homeBytes = homeBytes;
      _homeCount = homeCount;
      _tmdbBytes = tmdbBytes;
      _tmdbCount = tmdbCount;
      _historyCount = historyCount;
      _historyBytes = historyBytes;
      _badgeBytes = badgeBytes;
      _badgePackCount = badgePackCount;
      _downloadBytes = downloadBytes;
      _downloadCount = downloadCount;
      _libHistoryCount = libHistory;
      _libFavoritesCount = libFavorites;
      _libFollowingCount = libFollowing;
      _traktLoggedIn = traktLoggedIn;
      _traktUsername = traktUsername;
      _logMemoryLines = AppLogger.instance.memoryLines.length;
    });
  }

  int _snapshotCount(SharedPreferences prefs, String prefix) => prefs
      .getKeys()
      .where((k) => k.startsWith(prefix) && !k.endsWith('.ts'))
      .length;

  /// Documents/badge_packs 下全部文件的真实字节（导入包图标）。
  Future<int> _badgePacksBytes() async {
    final docs = (await getApplicationDocumentsDirectory()).path;
    final dir = Directory('$docs/badge_packs');
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final entity
        in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        try {
          total += await entity.length();
        } catch (_) {}
      }
    }
    return total;
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// 「N 条 · 共 X」；未加载完显示占位，读取失败明说。
  String _countSize(int? count, int? bytes, String unit) {
    if (!_loaded) return '统计中…';
    if (count == null || bytes == null) return '读取失败';
    return '$count $unit · 共 ${_formatBytes(bytes)}';
  }

  String _countOnly(int? count, String unit) {
    if (!_loaded) return '统计中…';
    if (count == null) return '读取失败';
    return '$count $unit';
  }

  /// 破坏性清理的统一入口：底部弹层二次确认 → 执行 → 刷新 → toast。
  Future<void> _confirmAndClear({
    required String title,
    required String content,
    required String confirmLabel,
    required Future<void> Function() action,
    required String successToast,
  }) async {
    if (_busy) return;
    final confirm = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: Colors.transparent,
      // R46：原实心黑底确认 sheet 改毛玻璃；R87 浅色白玻璃 + 深字。
      builder: (sheetContext) => GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(28)),
        tintOpacity: 0.42,
        // R87：浅色改白玻璃罩 + 深边，深色保持默认黑罩白边。
        tintColor: sheetContext.isDark ? Colors.black : Colors.white,
        borderColor: sheetContext.isDark ? Colors.white : Colors.black,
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
                  Expanded(
                    child: Text(title,
                        style: TextStyle(
                            color: context.text1,
                            fontSize: 26,
                            fontWeight: FontWeight.bold)),
                  ),
                  IconButton(
                    icon: Icon(Icons.close, color: context.text2),
                    onPressed: () => Navigator.of(sheetContext).pop(false),
                  ),
                ],
              ),
              const SizedBox(height: 8),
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
                        onPressed: () =>
                            Navigator.of(sheetContext).pop(false),
                        style: FilledButton.styleFrom(
                          // R87：取消钮面随主题，字色随主题
                          // （深色白字与原默认一致）。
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
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await action();
      await _refresh();
      if (!mounted) return;
      showAppToast(context, successToast);
    } catch (_) {
      if (!mounted) return;
      showAppToast(context, '清理失败，请重试', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _trailingValue(String value) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(value, style: TextStyle(color: context.text2, fontSize: 15)),
        const SizedBox(width: 4),
        Icon(Icons.chevron_right, color: context.text3),
      ],
    );
  }

  Widget _clearButton({
    required bool enabled,
    required VoidCallback onPressed,
  }) {
    return TextButton(
      onPressed: enabled && !_busy ? onPressed : null,
      child: const Text('清除'),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.pageBg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 16, 0),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(Icons.chevron_left,
                        color: context.text1, size: 30),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  Text('数据与存储',
                      style: TextStyle(
                          color: context.text1,
                          fontSize: 24,
                          fontWeight: FontWeight.bold)),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                children: [
                  _buildSectionHeader('数据'),
                  _buildCard([
                    _buildRow(
                      icon: Icons.folder,
                      color: const Color(0xFF0A84FF),
                      title: '备份与恢复',
                      subtitle: '把资源、收藏等导出成文件，或从文件恢复',
                      trailing: Icon(Icons.chevron_right,
                          color: context.text3),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const BackupRestorePage(),
                        ),
                      ),
                    ),
                    _buildRow(
                      icon: Icons.download,
                      color: AppTheme.pink,
                      title: '下载管理',
                      trailing:
                          _trailingValue(_countOnly(_downloadCount, '个')),
                      onTap: () async {
                        await Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => DownloadsPage(store: widget.store),
                          ),
                        );
                        if (mounted) _refresh();
                      },
                    ),
                    _buildRow(
                      icon: Icons.tune,
                      color: const Color(0xFFBF5AF2),
                      title: '下载设置',
                      subtitle: '同时下载数、限速、重试',
                      trailing: Icon(Icons.chevron_right,
                          color: context.text3),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const DownloadSettingsPage(),
                        ),
                      ),
                    ),
                    _buildRow(
                      icon: Icons.workspace_premium,
                      color: const Color(0xFF5E5CE6),
                      title: '媒体徽章包',
                      subtitle: '导入 JSON 徽章包、开关与显示位置，${_countSize(_badgePackCount, _badgeBytes, '个导入包')}',
                      trailing: Icon(Icons.chevron_right,
                          color: context.text3),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const MediaBadgeSettingsPage(),
                        ),
                      ),
                    ),
                    _buildRow(
                      icon: Icons.image,
                      color: const Color(0xFF64D2FF),
                      title: '清除图片缓存',
                      trailing: Icon(Icons.chevron_right,
                          color: context.text3),
                      onTap: () => _confirmAndClear(
                        title: '清除图片缓存？',
                        content: '清除内存中的图片缓存，海报下次显示时会重新加载。',
                        confirmLabel: '清除',
                        action: () async {
                          PaintingBinding.instance.imageCache.clear();
                          PaintingBinding.instance.imageCache
                              .clearLiveImages();
                        },
                        successToast: '图片缓存已清除',
                      ),
                    ),
                    _buildRow(
                      icon: Icons.movie_filter,
                      color: const Color(0xFFFF9F0A),
                      title: '清理 TMDB 缓存',
                      subtitle: 'TMDB 首页快照；清理后下次打开会重新拉取',
                      trailing: _trailingValue(!_loaded ? '统计中…' : _tmdbBytes == null ? '读取失败' : _formatBytes(_tmdbBytes!)),
                      onTap: () => _confirmAndClear(
                        title: '清理 TMDB 缓存？',
                        content: 'TMDB 首页快照将被删除，下次打开媒体页会重新拉取。',
                        confirmLabel: '清理',
                        action: () async {
                          final prefs =
                              await SharedPreferences.getInstance();
                          await CacheStore(SharedPreferencesPrefs(prefs))
                              .clearTmdbHomeCache();
                        },
                        successToast: 'TMDB 缓存已清理',
                      ),
                    ),
                    _buildRow(
                      icon: Icons.history,
                      color: const Color(0xFF30D158),
                      title: '清空观看历史',
trailing: _trailingValue(_countOnly(_libHistoryCount, '条')),
                      onTap: () => _confirmAndClear(
                        title: '清空观看历史？',
                        content: '观看历史将被删除，收藏和追剧不会受影响。',
                        confirmLabel: '清空',
                        action: UserLibrary.instance.clearHistory,
                        successToast: '观看历史已清空',
                      ),
                    ),
                  ]),
                  const SizedBox(height: 24),
                  _buildSectionHeader('缓存与数据'),
                  _buildCard([
                    _buildRow(
                      icon: Icons.code,
                      color: const Color(0xFFBF5AF2),
                      title: '脚本缓存',
                      subtitle: '订阅下发的源脚本，${_countSize(_scriptCount, _scriptBytes, '个源')}',
                      trailing: _clearButton(
                        enabled: (_scriptCount ?? 0) > 0,
                        onPressed: () => _confirmAndClear(
                          title: '清理脚本缓存？',
                          content: '已缓存的源脚本将被删除，下次切换该源时需重新下载。',
                          confirmLabel: '清理',
                          action: _cache.clearCache,
                          successToast: '脚本缓存已清理',
                        ),
                      ),
                    ),
                    _buildRow(
                      icon: Icons.folder_open,
                      color: const Color(0xFFFF9F0A),
                      title: '本地源',
                      subtitle: '本地导入源文件，${_countSize(_localSourceCount, _localSourceBytes, '个')}；在资源页删除条目连带删除',
                      trailing: const SizedBox.shrink(),
                    ),
                    _buildRow(
                      icon: Icons.home,
                      color: const Color(0xFF0A84FF),
                      title: '首页快照缓存',
                      subtitle: '首页栏目上次内容（秒显用，含 TMDB），${_countSize(_homeCount, _homeBytes, '条')}',
                      trailing: _clearButton(
                        enabled: (_homeCount ?? 0) > 0,
                        onPressed: () => _confirmAndClear(
                          title: '清理首页快照？',
                          content: '首页快照将被删除，下次打开媒体页会重新加载。',
                          confirmLabel: '清理',
                          action: () async {
                          final prefs =
                              await SharedPreferences.getInstance();
                          await CacheStore(SharedPreferencesPrefs(prefs))
                              .clearHomeCache();
                        },
                          successToast: '首页快照已清理',
                        ),
                      ),
                    ),
                    _buildRow(
                      icon: Icons.search,
                      color: const Color(0xFF64D2FF),
                      title: '搜索历史',
                      subtitle: '搜索页保存的关键词，${_countSize(_historyCount, _historyBytes, '条')}',
                      trailing: _clearButton(
                        enabled: (_historyCount ?? 0) > 0,
                        onPressed: () => _confirmAndClear(
                          title: '清空搜索历史？',
                          content: '搜索记录将被删除。',
                          confirmLabel: '清空',
                          action: () async {
                          final prefs =
                              await SharedPreferences.getInstance();
                          await prefs.remove(_historyKey);
                        },
                          successToast: '搜索历史已清空',
                        ),
                      ),
                    ),
                    _buildRow(
                      icon: Icons.article,
                      color: const Color(0xFF8E8E93),
                      title: '日志',
                      subtitle: _loaded ? '内存中 $_logMemoryLines 条（上限 500），查看与导出在日志中心' : '统计中…',
                      trailing: Icon(Icons.chevron_right,
                          color: context.text3),
                      onTap: () =>
                          Navigator.of(context).pushNamed('/logs'),
                    ),
                    _buildRow(
                      icon: Icons.favorite,
                      color: AppTheme.pink,
                      title: '收藏',
                      subtitle: _countOnly(_libFavoritesCount, '条'),
                      trailing: const SizedBox.shrink(),
                    ),
                    _buildRow(
                      icon: Icons.bookmark,
                      color: const Color(0xFF5E5CE6),
                      title: '追剧',
                      subtitle: _countOnly(_libFollowingCount, '部'),
                      trailing: const SizedBox.shrink(),
                    ),
                    _buildRow(
                      icon: Icons.account_circle,
                      color: const Color(0xFFFF453A),
                      title: 'Trakt',
                      subtitle: !_loaded
                          ? '统计中…'
                          : _traktLoggedIn == null
                              ? '读取失败'
                              : _traktLoggedIn!
                                  ? '已登录${_traktUsername != null && _traktUsername!.isNotEmpty ? '：$_traktUsername' : ''}'
                                  : '未登录',
                      trailing: const SizedBox.shrink(),
                    ),
                  ]),
                  const SizedBox(height: 24),
                  _buildSectionHeader('已缓存的源'),
                  _buildCard([
                    if (_cacheEntries.isEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
                        child: Text('暂无已缓存的源',
                            style:
                                TextStyle(color: context.text2, fontSize: 15)),
                      )
                    else
                      for (final entry in _cacheEntries)
                        _buildRow(
                          icon: Icons.cloud,
                          color: const Color(0xFF0A84FF),
                          title: _cacheHost(entry['address']?.toString() ?? ''),
                          subtitle:
                              '${_formatBytes(entry['size'] as int? ?? 0)} · 缓存于 ${_formatCachedAt(entry['ts']?.toString() ?? '')}',
                          trailing: const SizedBox.shrink(),
                        ),
                  ]),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatCachedAt(String ts) {
    final dt = DateTime.tryParse(ts)?.toLocal();
    if (dt == null) return ts.length > 16 ? ts.substring(0, 16) : ts;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  /// 缓存条目只展示地址的 host：完整地址可能带签名参数，绝不显示。
  String _cacheHost(String address) {
    final host = Uri.tryParse(address)?.host ?? '';
    return host.isEmpty ? '未知地址' : host;
  }

  Widget _buildSectionHeader(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text,
        style: TextStyle(fontSize: 13, color: context.text2),
      ),
    );
  }

  Widget _buildCard(List<Widget> rows) {
    return Container(
      decoration: BoxDecoration(
        color: context.surface,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const Divider(height: 1, indent: 72, endIndent: 0),
            rows[i],
          ],
        ],
      ),
    );
  }

  Widget _buildRow({
    required Color color,
    required IconData icon,
    required String title,
    String subtitle = '',
    required Widget trailing,
    VoidCallback? onTap,
  }) {
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            child: Icon(icon, color: Colors.white, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        color: context.text1,
                        fontSize: 18,
                        fontWeight: FontWeight.w600)),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: context.text2),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          trailing,
        ],
      ),
    );
    if (onTap == null) return row;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(24),
      child: row,
    );
  }
}
