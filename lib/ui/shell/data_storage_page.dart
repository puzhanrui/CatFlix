import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/cache_store.dart';
import '../../data/subscription_script_cache.dart';
import '../../widgets/theme.dart';

/// R33 修订版：数据与存储子页（biecuile 设置页「数据」组下的
/// 「数据与存储」行）。
///
/// 只含本机真实存在的数据清理项，不写备份恢复、下载管理、观看历史
/// （CatFlix 没有这些功能）：
/// - 脚本缓存：SubscriptionScriptCache 的实时总大小 + 一键清除，
///   逻辑与 v1 设置页上的「脚本缓存」行完全一致，只是从设置页主列
///   表移入本页（v1 行的 totalSizeBytes/formattedSize/clearCache
///   调用原样保留）。
///   R38 追加：行副标题显示缓存源数（index.json 项数）+ 总大小；下方
///   「已缓存的源」组逐条列 host、大小、缓存时间（只显示 host，完整
///   地址可能带签名参数）；清空缓存后条目随之一并消失。
/// - 搜索历史：SearchPage 以 SharedPreferences 键 search_history_v1
///   存的关键词列表（最多 20 条），显示实时条数 + 一键清除；清除后
///   搜索页下次打开重新读键，历史即为空。
/// - 首页快照缓存（R41）：CacheStore 已接磁盘（SharedPreferencesPrefs，
///   main() 经 App 注入 HomePage），显示实时条数 + 总大小 + 一键清除。
/// 搜索结果缓存仍不列：saveSearch/loadSearch 尚无调用方（见 R38 结论），
/// 本轮只接首页。
/// 日志导出仍在「日志中心」，不在此重复。
class DataStoragePage extends StatefulWidget {
  const DataStoragePage({super.key});

  @override
  State<DataStoragePage> createState() => _DataStoragePageState();
}

class _DataStoragePageState extends State<DataStoragePage> {
  late final SubscriptionScriptCache _cache;
  String _cacheSize = '—';
  int _cacheCount = 0;
  List<Map<String, dynamic>> _cacheEntries = const <Map<String, dynamic>>[];
  int _historyCount = 0;
  String _homeCacheSize = '—';
  int _homeCacheCount = 0;

  @override
  void initState() {
    super.initState();
    _cache = SubscriptionScriptCache();
    _refresh();
  }

  Future<void> _refresh() async {
    final size = await _cache.totalSizeBytes();
    final entries = await _cache.entries();
    final prefs = await SharedPreferences.getInstance();
    final history = prefs.getStringList(_historyKey) ?? <String>[];
    // R41：首页快照缓存的实时条数与大小（与 HomePage 用同一份 prefs）。
    final homeCache = CacheStore(SharedPreferencesPrefs(prefs));
    final homeBytes = homeCache.bytesOfPrefix(CacheStore.homePrefix);
    final homeCount = homeCache.countOfPrefix(CacheStore.homePrefix);
    if (!mounted) return;
    setState(() {
      _cacheSize = _cache.formattedSize(size);
      _cacheCount = entries.length;
      _cacheEntries = entries;
      _historyCount = history.length;
      _homeCacheSize = _cache.formattedSize(homeBytes);
      _homeCacheCount = homeCount;
    });
  }

  /// 与 lib/ui/search/search_page.dart:39 的 _historyKey 同值；该键
  /// 在 SearchPage 内是私有的，此处按字面值复用（改键需两处同步）。
  static const String _historyKey = 'search_history_v1';

  Color _surfaceColor() => Theme.of(context).brightness == Brightness.dark
      ? AppTheme.darkSurface
      : AppTheme.lightSurface;

  Future<void> _clearHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_historyKey);
    await _refresh();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('搜索历史已清除')));
  }

  Future<void> _clearCache() async {
    await _cache.clearCache();
    await _refresh();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('脚本缓存已清除')));
  }

  /// R41：清除全部首页快照（douban + tmdb），清除后首页下次打开重新拉取。
  Future<void> _clearHomeCache() async {
    final prefs = await SharedPreferences.getInstance();
    await CacheStore(SharedPreferencesPrefs(prefs)).clearHomeCache();
    await _refresh();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('首页快照缓存已清除')));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('数据与存储')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        children: [
          _buildSectionHeader('本机数据'),
          Container(
            decoration: BoxDecoration(
              color: _surfaceColor(),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              children: [
                _buildRow(
                  color: const Color(0xFFAF52DE),
                  icon: Icons.storage,
                  title: '脚本缓存',
                  subtitle:
                      '订阅下发的源脚本字节，当前 $_cacheCount 个源 · 共 $_cacheSize',
                  trailing: TextButton(
                    onPressed: _clearCache,
                    child: const Text('清除'),
                  ),
                ),
                const Divider(height: 1, indent: 72, endIndent: 0),
                _buildRow(
                  color: const Color(0xFF4A90E2),
                  icon: Icons.history,
                  title: '搜索历史',
                  subtitle: '搜索页保存的关键词，当前 $_historyCount 条',
                  trailing: TextButton(
                    onPressed: _historyCount == 0 ? null : _clearHistory,
                    child: const Text('清除'),
                  ),
                ),
                const Divider(height: 1, indent: 72, endIndent: 0),
                _buildRow(
                  color: const Color(0xFF34C759),
                  icon: Icons.photo_library,
                  title: '首页快照缓存',
                  subtitle:
                      '首页栏目上次内容（秒显用），当前 $_homeCacheCount 条 · 共 $_homeCacheSize',
                  trailing: TextButton(
                    onPressed: _homeCacheCount == 0 ? null : _clearHomeCache,
                    child: const Text('清除'),
                  ),
                ),
              ],
            ),
          ),
          _buildSectionHeader('已缓存的源'),
          if (_cacheEntries.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 2, 16, 0),
              child: Text(
                '暂无缓存：换源成功后这里会列出已缓存的源（地址 host、大小、缓存时间）。',
                style: TextStyle(color: Colors.grey, fontSize: 12),
              ),
            )
          else
            Container(
              decoration: BoxDecoration(
                color: _surfaceColor(),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Column(
                children: [
                  for (var i = 0; i < _cacheEntries.length; i++) ...[
                    if (i > 0) const Divider(height: 1, indent: 72, endIndent: 0),
                    _buildRow(
                      color: const Color(0xFFAF52DE),
                      icon: Icons.description,
                      title: _cacheHost(
                        _cacheEntries[i]['address']?.toString() ?? '',
                      ),
                      subtitle:
                          '${_cache.formattedSize(_cacheEntries[i]['size'] as int? ?? 0)} · 缓存于 ${_formatCachedAt(_cacheEntries[i]['ts']?.toString() ?? '')}',
                      trailing: const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// index.json 的 ts 是 UTC ISO 字符串，转本地时间只取到分钟。
  /// 解析失败时原样截断前 16 字符，绝不抛错。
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
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 8),
      child: Text(
        text,
        style: const TextStyle(fontSize: 13, color: Colors.grey),
      ),
    );
  }

  Widget _buildRow({
    required Color color,
    required IconData icon,
    required String title,
    required String subtitle,
    required Widget trailing,
  }) {
    return Padding(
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
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.bold)),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, color: Colors.grey),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          trailing,
        ],
      ),
    );
  }
}
