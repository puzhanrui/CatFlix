/// 站点（来自 /config -> video.sites[]，与 v63 NodeCatClient.Site 对齐）。
class Site {
  /// 站点 key，用于 /spider/{key}/{type} 与 fallbackByKey 分组。
  final String key;
  final String name;
  /// api 形如 /spider/xxx/3（部分源为绝对 URL），拼在动态端口 base 之后。
  final String api;
  /// 0 = 配置站/不可搜索，搜索池须剔除（PRD S06）。
  final int? searchable;
  /// 站点类型（数字串或字符串），透传。
  final int? type;

  const Site({
    required this.key,
    required this.name,
    required this.api,
    this.searchable,
    this.type,
  });

  bool get isSearchable => searchable != 0;

  /// VIP/聚合前缀角标（PRD S04）：从 name 中解析「直/盘/采/荐」前缀。
  /// 例：「「盘」多多」-> categoryPrefix="盘", displayName="多多"。
  String get categoryPrefix {
    final m = RegExp(r'^「([^」]{1,2})」').firstMatch(name);
    return m?.group(1) ?? '';
  }

  String get displayName {
    final m = RegExp(r'^「[^」]{1,2}」\s*').firstMatch(name);
    return m == null ? name : name.substring(m.end);
  }

  factory Site.fromJson(Map<String, dynamic> json) {
    return Site(
      key: (json['key'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      api: (json['api'] ?? '').toString(),
      searchable: json['searchable'] == null ? null : int.tryParse(json['searchable'].toString()),
      type: json['type'] == null ? null : int.tryParse(json['type'].toString()),
    );
  }

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'api': api,
        'searchable': searchable,
        'type': type,
      };

  @override
  bool operator ==(Object other) => other is Site && other.key == key;

  @override
  int get hashCode => key.hashCode;
}
