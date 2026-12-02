import 'video_item.dart';

/// 单个源的搜索结果条目（供 MatchCollector 汇总）。
class SearchEntry {
  final String siteKey;
  final List<VideoItem> items;
  /// 该源的错误（超时/404/解析失败）；只弃该源，不刷屏（PRD G3）。
  final String? error;
  /// 耗时毫秒。
  final int elapsedMs;

  const SearchEntry({
    required this.siteKey,
    this.items = const [],
    this.error,
    this.elapsedMs = 0,
  });

  bool get ok => error == null;
}

/// 搜索进度快照（PRD S02 两段文案的数据源）。
class SearchProgress {
  /// 已响应源数（含空结果/错误），对应「已匹配 X」。
  final int searched;
  /// 搜索池总源数，对应「/ Y」。
  final int total;
  /// 当前累计命中条目数，对应「已找到 N 条」。
  final int found;
  /// 当前最新条目快照（快源先出，供 UI 实时刷新）。
  final List<VideoItem> entries;
  /// 是否全部完成：UI 据此切「已搜完 Y 个源 · 共 N 条结果」。
  final bool finished;

  const SearchProgress({
    required this.searched,
    required this.total,
    required this.found,
    this.entries = const [],
    this.finished = false,
  });
}
