import 'dart:async';

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/search_entry.dart';
import '../core/models/site.dart';
import '../core/models/video_item.dart';

/// 搜索 fan-out 收集器（PRD S01-S08）。
///
/// 行为（照 v63 MatchCollector）：全源并发、快源先出、单源失败只弃该源；
/// 软降权全展示（不因片名分数硬删）、fallbackByKey 每源保底 1 条；
/// 404/失效源不刷屏；进度实时回传，两段文案。
class MatchCollector {
  MatchCollector();

  /// 搜索池隔离（S06）：排除 searchable=0 / 配置站 / 冷却源，全量 node 源兜底。
  List<Site> buildSearchPool(List<Site> all, {Set<String>? cooldownKeys}) {
    final cooling = cooldownKeys ?? const <String>{};
    return all.where((s) {
      if (!s.isSearchable) return false;
      if (cooling.contains(s.key)) return false;
      if (s.name.contains('配置') || s.name.contains('中心')) return false;
      return s.key.isNotEmpty;
    }).toList();
  }

  /// 给每个条目挂上「同片名跨源条目」列表（R14 详情页一次拿全源 id）。
  ///
  /// 按 groupKey 归组；仅在条目跨 ≥2 个源命中时填充（单源无需注入）。
  /// 不修改原 buckets，返回新列表，避免影响软排序与计数。
  List<VideoItem> _withAllSources(List<VideoItem> flat) {
    final byGroup = <String, List<VideoItem>>{};
    for (final it in flat) {
      byGroup.putIfAbsent(it.groupKey, () => <VideoItem>[]).add(it);
    }
    return flat.map((it) {
      final peers = byGroup[it.groupKey] ?? const <VideoItem>[];
      // 只保留不同站点的条目（每源一个 id），命中源自身排首位。
      final seen = <String>{};
      final unique = <VideoItem>[];
      if (it.siteKey.isNotEmpty && it.id.isNotEmpty) {
        seen.add(it.siteKey);
        unique.add(it);
      }
      for (final p in peers) {
        if (seen.add(p.siteKey) && p.id.isNotEmpty) unique.add(p);
      }
      return it.copyWith(allSources: List<VideoItem>.unmodifiable(unique));
    }).toList(growable: false);
  }

  /// 全并发 fan-out，返回进度流（S01/S02）。单源独立超时（S07）。
  Stream<SearchProgress> fanOut(
    List<Site> sites,
    String keyword, {
    required Future<List<VideoItem>> Function(Site site) fetcher,
    Set<String> cooldownKeys = const {},
    int serial = 0,
    int Function()? currentSerial,
  }) async* {
    final pool = buildSearchPool(sites, cooldownKeys: cooldownKeys);
    final total = pool.length;
    final buckets = <String, List<VideoItem>>{};
    final fallbackByKey = <String, VideoItem>{};
    var searched = 0;
    var found = 0;

    // 代次保护（S08）：起始即校验一次。
    if (currentSerial != null && serial != currentSerial()) return;

    yield const SearchProgress(searched: 0, total: 0, found: 0, finished: false);

    if (total == 0) {
      yield const SearchProgress(searched: 0, total: 0, found: 0, finished: true);
      return;
    }

    final controller = StreamController<SearchEntry>.broadcast();
    final complete = <Future<void>>[];

    for (final site in pool) {
      // 代次保护：每个 Task 启动前校验，旧词不再发起。
      if (currentSerial != null && serial != currentSerial()) break;
      complete.add(() async {
        try {
          final items = await fetcher(site).timeout(AppConfig.searchTimeout);
          controller.add(SearchEntry(siteKey: site.key, items: items));
          // 日志位于 add 之后：即便日志链路异常也不影响本源结果入流。
          AppLogger.instance.info('源[${site.name}] 命中${items.length}条', screen: '搜索', operation: 'site');
        } catch (e) {
          // 单源失败只弃该源，不刷 15s 错误满屏（G3）。
          controller.add(SearchEntry(siteKey: site.key, error: 'failed'));
          AppLogger.instance.warn('源[${site.name}] 失败/超时: $e', screen: '搜索', operation: 'site-fail');
        }
      }());
    }

    // 关闭控制器：所有 Task 完成后。
    unawaited(Future.wait(complete).whenComplete(() => controller.close()));

    await for (final entry in controller.stream) {
      // 代次保护：迟到回调直接丢弃。
      if (currentSerial != null && serial != currentSerial()) continue;
      searched++;
      final prefix = _prefixOf(entry.siteKey, sites);
      final items = entry.items
          .where((it) => it.title.isNotEmpty)
          .map((it) => it.copyWith(siteKey: entry.siteKey, categoryPrefix: prefix))
          .toList();

      // 软降权全展示（S03）：源返回即入桶，不按片名打分硬删。
      final bucket = buckets.putIfAbsent(entry.siteKey, () => <VideoItem>[]);
      bucket.addAll(items);
      for (final it in items) {
        final prev = fallbackByKey[it.groupKey];
        if (prev == null) fallbackByKey[it.groupKey] = it;
      }
      found += items.length;

      yield SearchProgress(
        searched: searched,
        total: total,
        found: found,
        entries: List<VideoItem>.unmodifiable(
          _withAllSources(buckets.values.expand((b) => b).toList())
              .take(AppConfig.searchDefaultLimit)
              .toList(growable: false),
        ),
        finished: false,
      );
    }

    // fallbackByKey 保底（S03）：搜索池内每源至少 1 条，避免整源消失。
    for (final site in pool) {
      if (buckets[site.key]?.isNotEmpty == true) continue;
      final prefix = _prefixOf(site.key, sites);
      final candidate = fallbackByKey.values.firstWhere(
        (it) => it.siteKey != site.key,
        orElse: () => VideoItem(id: '', title: '', siteKey: site.key),
      );
      if (candidate.title.isNotEmpty) {
        buckets[site.key] = [candidate.copyWith(siteKey: site.key, categoryPrefix: prefix)];
        found++;
      }
    }

    yield SearchProgress(
      searched: searched,
      total: total,
      found: found,
      entries: List<VideoItem>.unmodifiable(
        _withAllSources(softRank(buckets))
            .take(AppConfig.searchDefaultLimit)
            .toList(growable: false),
      ),
      finished: true,
    );
  }

  /// 软降权排序（S03）：按站点分桶交错，快源/多结果源优先，但保留全部条目。
  List<VideoItem> softRank(Map<String, List<VideoItem>> buckets) {
    final result = <VideoItem>[];
    final keys = buckets.keys.toList();
    var round = 0;
    var added = true;
    while (added) {
      added = false;
      for (final key in keys) {
        final bucket = buckets[key]!;
        final start = round * AppConfig.searchPerSourceLimit;
        if (start < bucket.length) {
          final end = (start + AppConfig.searchPerSourceLimit) > bucket.length
              ? bucket.length
              : start + AppConfig.searchPerSourceLimit;
          result.addAll(bucket.sublist(start, end));
          added = true;
        }
      }
      round++;
    }
    return result;
  }

  /// 站点角标前缀（S04/S05），从站点名解析「直/盘/采/荐」。
  String _prefixOf(String siteKey, List<Site> sites) {
    for (final s in sites) {
      if (s.key == siteKey) return s.categoryPrefix;
    }
    return '';
  }
}
