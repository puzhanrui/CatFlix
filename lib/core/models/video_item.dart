/// 影视条目（搜索/首页/详情通用），对齐 TVBox Vod 字段。
class VideoItem {
  final String id;
  final String title;
  final String pic;
  ///  remarks：源返回的副标题/年份/评分等附注。
  final String remarks;
  /// 来源站点 key（MatchCollector 写入，用于角标前缀与 fallbackByKey 分组）。
  final String siteKey;
  /// 站点分类角标前缀（如「直」「盘」「采」「荐」，PRD S04）。
  final String categoryPrefix;
  /// 防重复用的分组键：同名片归一，v63 fallbackByKey 用。
  final String groupKey;
  /// 同片名的跨源命中条目（R14 详情页）：每个源都已由搜索阶段拿到自己的
  /// siteKey + id，详情页据此直接 detail→play，避免对全源重复 search 触发限流。
  /// 首元素通常是本条目自身；为空时详情页回退为单源探测。
  final List<VideoItem> allSources;

  /// R34 §九.2：年份（TMDB 的 release_date/first_air_date 前 4 位；
  /// 豆瓣搜索接口不给年份，猫源搜索走 remarks，缺失为空，不编造）。
  final String year;

  /// R34 §九.2：TMDB 评分（vote_average；豆瓣评分仍在 remarks 里，
  /// 猫源条目无此字段，为 null 时不渲染 TMDB 芯片）。
  final double? tmdbScore;

  const VideoItem({
    required this.id,
    required this.title,
    this.pic = '',
    this.remarks = '',
    this.siteKey = '',
    this.categoryPrefix = '',
    String? groupKey,
    this.allSources = const <VideoItem>[],
    this.year = '',
    this.tmdbScore,
  }) : groupKey = groupKey ?? title;

  factory VideoItem.fromJson(Map<String, dynamic> json, {String siteKey = '', String categoryPrefix = ''}) {
    final title = (json['title'] ?? json['name'] ?? json['vod_name'] ?? '').toString();
    return VideoItem(
      id: (json['id'] ?? json['vod_id'] ?? '').toString(),
      title: title,
      pic: (json['pic'] ?? json['cover'] ?? json['vod_pic'] ?? '').toString(),
      remarks: (json['remarks'] ?? json['note'] ?? json['year'] ?? json['vod_remarks'] ?? '').toString(),
      siteKey: siteKey,
      categoryPrefix: categoryPrefix,
      year: (json['year'] ?? '').toString(),
      tmdbScore: (json['tmdbScore'] as num?)?.toDouble(),
    );
  }

  VideoItem copyWith({
    String? siteKey,
    String? categoryPrefix,
    String? groupKey,
    List<VideoItem>? allSources,
    String? year,
    double? tmdbScore,
  }) => VideoItem(
        id: id,
        title: title,
        pic: pic,
        remarks: remarks,
        siteKey: siteKey ?? this.siteKey,
        categoryPrefix: categoryPrefix ?? this.categoryPrefix,
        groupKey: groupKey ?? this.groupKey,
        allSources: allSources ?? this.allSources,
        year: year ?? this.year,
        tmdbScore: tmdbScore ?? this.tmdbScore,
      );

  @override
  bool operator ==(Object other) =>
      other is VideoItem && other.siteKey == siteKey && other.id == id;

  @override
  int get hashCode => Object.hash(siteKey, id);
}
