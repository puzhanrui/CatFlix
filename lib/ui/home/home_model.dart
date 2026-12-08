import 'package:flutter/foundation.dart';

import '../../core/models/video_item.dart';
import '../../data/cache_store.dart';

/// 首页状态机（H05/H06）：骨架 → 缓存秒显 → 网络刷新；失败保留旧数据不清空。
class HomeModel extends ChangeNotifier {
  HomeModel(this._cache, {this.source = 'douban', this.category = 'all'});

  final CacheStore _cache;
  String source;
  String category;

  final Map<String, List<VideoItem>> _sections = <String, List<VideoItem>>{};
  List<VideoItem> section(String name) => List.unmodifiable(_sections[name] ?? const []);

  bool _loading = false;
  bool get loading => _loading;

  bool _hasLoaded = false;
  bool get hasLoaded => _hasLoaded;

  String? _error;
  String? get error => _error;

  /// 首屏：先读缓存秒显（H06），不触碰 Node（H05）。
  void restoreFromCache(List<String> sectionNames) {
    for (final name in sectionNames) {
      final key = '$source.$category.$name';
      final raw = _cache.loadHome(key);
      if (raw.isNotEmpty) {
        _sections[name] = raw.map((m) => VideoItem.fromJson(m)).toList();
      }
    }
    _hasLoaded = _sections.values.any((v) => v.isNotEmpty);
    notifyListeners();
  }

  /// 用网络结果刷新某栏目；失败时保留旧数据（不清空）。
  Future<void> refreshSection(
    String name,
    Future<List<VideoItem>> Function() fetcher,
  ) async {
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final items = await fetcher();
      if (items.isNotEmpty) {
        _sections[name] = items;
        final key = '$source.$category.$name';
        await _cache.saveHome(
          key,
          items.map((i) => {
                'id': i.id,
                'title': i.title,
                'pic': i.pic,
                'remarks': i.remarks,
                // R34 §九.2：年份/TMDB 评分随缓存持久化（老缓存缺键即空，
                // VideoItem.fromJson 已做缺省，不影响旧数据读取）。
                if (i.year.isNotEmpty) 'year': i.year,
                if (i.tmdbScore != null) 'tmdbScore': i.tmdbScore,
              }).toList(),
        );
      }
      // 空结果也保留旧数据（失败不清空）。
    } catch (e) {
      _error = e.toString();
    } finally {
      _loading = false;
      _hasLoaded = true;
      notifyListeners();
    }
  }

  /// 切换源/分类：归位轮播与栏目，清内存但缓存仍在磁盘。
  void switchContext({String? newSource, String? newCategory}) {
    if (newSource != null) source = newSource;
    if (newCategory != null) category = newCategory;
    _sections.clear();
    _hasLoaded = false;
    notifyListeners();
  }
}
