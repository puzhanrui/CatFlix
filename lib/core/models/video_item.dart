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

  const VideoItem({
    required this.id,
    required this.title,
    this.pic = '',
    this.remarks = '',
    this.siteKey = '',
    this.categoryPrefix = '',
    String? groupKey,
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
    );
  }

  VideoItem copyWith({String? siteKey, String? categoryPrefix, String? groupKey}) => VideoItem(
        id: id,
        title: title,
        pic: pic,
        remarks: remarks,
        siteKey: siteKey ?? this.siteKey,
        categoryPrefix: categoryPrefix ?? this.categoryPrefix,
        groupKey: groupKey ?? this.groupKey,
      );

  @override
  bool operator ==(Object other) =>
      other is VideoItem && other.siteKey == siteKey && other.id == id;

  @override
  int get hashCode => Object.hash(siteKey, id);
}
