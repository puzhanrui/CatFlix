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

  /// R64：hero 大图（TMDB 用 backdrop_path w780 横幅；无 backdrop
  /// 时回落 poster）。栏目卡片仍用 [pic]（竖版海报），hero 与卡片
  /// 共用同一 VideoItem 时靠本字段区分，不改 pic 语义。空 = 未提供，
  /// 轮播回落 pic。
  final String heroPic;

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
    this.heroPic = '',
  }) : groupKey = groupKey ?? title;

  static String _firstNonEmpty(
      Map<String, dynamic> json, List<String> keys) {
    for (final key in keys) {
      final value = (json[key] ?? '').toString().trim();
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  factory VideoItem.fromJson(Map<String, dynamic> json, {String siteKey = '', String categoryPrefix = ''}) {
    // R116：字段别名放宽（盘搜条目常见 file_name/filename
    // 作名、url/link 作 id）；取首个非空，不编造。
    final title = _firstNonEmpty(json, const <String>[
      'vod_name',
      'title',
      'name',
      'file_name',
      'filename',
      'vod_title',
    ]);
    return VideoItem(
      id: _firstNonEmpty(json, const <String>[
        'vod_id',
        'id',
        'url',
        'link',
        'share_url',
      ]),
      title: title,
      pic: (json['pic'] ?? json['cover'] ?? json['vod_pic'] ?? '').toString(),
      // R77 回放增补：vod_remarks 提前——它是 TVBox 标准附注字段
      // （直播站靠它标「直播源/回看 日期」），旧链把它排在 year
      // 之后被年份遮蔽，直播次级胶囊永远看不到回看标记。取首个
      // 非空值；影响评估：搜索卡/详情副文案显示的本就是源附注，
      // vod_remarks 优先更贴源意；豆瓣评分靠 remarks 数字解析处
      // （详情/首页）源若同时给 vod_remarks 非数字 + remarks 数字，
      // 评分芯片可能不显（详情有 detail remarks 兜底），属可接受
      // 取舍，换直播回看标记可见。
      remarks: _firstNonEmpty(json, const <String>[
        'vod_remarks',
        'remarks',
        'note',
        'year',
      ]),
      siteKey: siteKey,
      categoryPrefix: categoryPrefix,
      year: (json['year'] ?? '').toString(),
      tmdbScore: (json['tmdbScore'] as num?)?.toDouble(),
      // R64：老缓存无此键即空，轮播回落 pic，不影响旧数据读取。
      heroPic: (json['heroPic'] ?? '').toString(),
    );
  }

  VideoItem copyWith({
    String? siteKey,
    String? categoryPrefix,
    String? groupKey,
    List<VideoItem>? allSources,
    String? year,
    double? tmdbScore,
    String? heroPic,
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
        heroPic: heroPic ?? this.heroPic,
      );

  @override
  bool operator ==(Object other) =>
      other is VideoItem && other.siteKey == siteKey && other.id == id;

  @override
  int get hashCode => Object.hash(siteKey, id);
}
