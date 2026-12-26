import 'dart:async';

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/search_entry.dart';
import '../core/models/site.dart';
import '../core/models/video_item.dart';

/// 搜索 fan-out 收集器（PRD S01-S08）。
///
/// 行为（照 v63 MatchCollector）：全源并发、快源先出、单源失败只弃该源；
/// 软降权全展示（不因片名分数硬删）；无结果站点保持无结果，绝不拿别站条目冒充；
/// 404/失效源不刷屏；进度实时回传，两段文案。
class MatchCollector {
  MatchCollector();

  /// 搜索池隔离（S06）：排除 searchable=0 / 配置站 / 冷却源，全量 node 源兜底。
  ///
  /// R76：[forceIncludeKey] 为平台表点站进来的作用域站点——用户
  /// 明确点了这个站，即使它 searchable=0（如浏览型音乐站）也
  /// 必须进池被搜、出现在左栏，否则作用域搜索对该站必空。
  /// 只豁免 searchable/站名两条过滤，冷却与空 key 仍排除；
  /// 全源通用搜索不传此参，池口径与旧版完全一致。
  List<Site> buildSearchPool(List<Site> all,
      {Set<String>? cooldownKeys, String? forceIncludeKey}) {
    final cooling = cooldownKeys ?? const <String>{};
    return all.where((s) {
      if (s.key.isEmpty) return false;
      if (cooling.contains(s.key)) return false;
      if (forceIncludeKey != null && s.key == forceIncludeKey) return true;
      if (!s.isSearchable) return false;
      if (s.name.contains('配置') || s.name.contains('中心')) return false;
      return true;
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
    String? forceIncludeKey,
  }) async* {
    final pool = buildSearchPool(sites,
        cooldownKeys: cooldownKeys, forceIncludeKey: forceIncludeKey);
    final total = pool.length;
    final buckets = <String, List<VideoItem>>{};
    var searched = 0;
    var found = 0;

    // 代次保护（S08）：起始即校验一次。
    if (currentSerial != null && serial != currentSerial()) return;

    yield const SearchProgress(searched: 0, total: 0, found: 0, finished: false);

    if (total == 0) {
      yield const SearchProgress(searched: 0, total: 0, found: 0, finished: true);
      return;
    }

    // This stream has exactly one consumer. A single-subscription controller
    // buffers fast-source results until the async* consumer attaches; broadcast
    // would silently drop any event emitted before its first listener.
    final controller = StreamController<SearchEntry>();
    var nextIndex = 0;

    // 固定数量 worker 拉取任务，而不是为全部猫源同时创建请求。
    // 旧搜索代次失效后，worker 不再启动新源；已发出的网络请求由单源
    // timeout 收口，迟到结果不再写入结果流。
    Future<void> runWorker() async {
      while (true) {
        if (currentSerial != null && serial != currentSerial()) return;
        if (nextIndex >= pool.length) return;
        final site = pool[nextIndex++];
        try {
          final items = await fetcher(site).timeout(AppConfig.searchTimeout);
          if (currentSerial == null || serial == currentSerial()) {
            controller.add(SearchEntry(siteKey: site.key, items: items));
            // 日志位于 add 之后：即便日志链路异常也不影响本源结果入流。
            AppLogger.instance.info('源[${site.name}] 命中${items.length}条', screen: '搜索', operation: 'site');
          }
        } catch (e) {
          // 单源失败只弃该源，不刷错误满屏；旧代次结果直接丢弃。
          if (currentSerial == null || serial == currentSerial()) {
            controller.add(SearchEntry(siteKey: site.key, error: 'failed'));
            AppLogger.instance.warn('源[${site.name}] 失败/超时: $e', screen: '搜索', operation: 'site-fail');
          }
        }
      }
    }

    final workerCount = total < AppConfig.searchConcurrency
        ? total
        : AppConfig.searchConcurrency;
    final workers = List<Future<void>>.generate(workerCount, (_) => runWorker());

    // 所有 worker 完成后关闭流；保留快源先返回、逐源增量展示的行为。
    unawaited(Future.wait(workers).whenComplete(() => controller.close()));

    await for (final entry in controller.stream) {
      // 代次保护：迟到回调直接丢弃。
      if (currentSerial != null && serial != currentSerial()) continue;
      searched++;
      final prefix = _prefixOf(entry.siteKey, sites);
      final items = entry.items
          // R116：与引擎层同口径，只丢无 id 且无名条目。
          .where((it) => it.title.isNotEmpty || it.id.isNotEmpty)
          .map((it) => it.copyWith(siteKey: entry.siteKey, categoryPrefix: prefix))
          .toList();

      // 软降权全展示（S03）：源返回即入桶，不按片名打分硬删。
      final bucket = buckets.putIfAbsent(entry.siteKey, () => <VideoItem>[]);
      bucket.addAll(items);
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

    // R42：删除旧 fallbackByKey「每源保底」注入。旧逻辑会把别站
    // 条目 copyWith(siteKey: 本站) 塞进无结果/超时/500 的站点桶，
    // id 仍是别站的；用户点开后 detail 必然空/错片/500，网盘站
    // 最常搜索失败、也最常被冒充，正是「集数有时空」毒源之一。
    // 无结果就诚实无结果，不伪造该站命中，found 也不虚增。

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
