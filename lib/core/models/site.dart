import 'dart:convert';

/// 站点（来自 /config -> video.sites[]，与 v63 NodeCatClient.Site 对齐）。
class Site {
  /// 站点 key，用于 /spider/{key}/{type} 与 fallbackByKey 分组。
  final String key;
  final String name;
  /// api 形如 /spider/xxx/3（部分源为绝对 URL），拼在动态端口 base 之后。
  /// PY 源的 api 是 .py 文件地址（相对或绝对 URL），见 [isPython]。
  final String api;
  /// 0 = 配置站/不可搜索，搜索池须剔除（PRD S06）。
  final int? searchable;
  /// 站点类型（数字串或字符串），透传。
  final int? type;

  /// R28：站点 ext 原始串（TVBox 配置格式：字符串或 JSON 对象）。
  /// PY/JS 蜘蛛的 init 参数，派发时原样透传给 runner.call 的 ext。
  final String ext;

  /// R28：站点 jar 地址（TVBox 配置格式 `spider` 字段拆分或独立 jar 字段），透传保留。
  final String jar;

  const Site({
    required this.key,
    required this.name,
    required this.api,
    this.searchable,
    this.type,
    this.ext = '',
    this.jar = '',
  });

  bool get isSearchable => searchable != 0;

  /// R28：PY 源判定（对齐 biecuile 二进制里的 `\.py($|\?)` 检测）：
  /// api 去掉 query/fragment 后以 .py 结尾（不区分大小写）。
  bool get isPython {
    var a = api.trim();
    var end = a.length;
    for (final sep in const ['?', '#']) {
      final i = a.indexOf(sep);
      if (i >= 0 && i < end) end = i;
    }
    return a.substring(0, end).toLowerCase().endsWith('.py');
  }

  /// R28：类型角标文案（资源/站点列表展示用）。
  String get kindLabel => isPython ? 'PY' : 'JS';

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
      // R28：ext 可能是字符串或 JSON 对象/数组，统一存原始串供蜘蛛 init 透传。
      ext: _extToString(json['ext']),
      jar: (json['jar'] ?? '').toString(),
    );
  }

  static String _extToString(dynamic value) {
    if (value == null) return '';
    if (value is String) return value;
    try {
      return jsonEncode(value);
    } catch (_) {
      return value.toString();
    }
  }

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'api': api,
        'searchable': searchable,
        'type': type,
        if (ext.isNotEmpty) 'ext': ext,
        if (jar.isNotEmpty) 'jar': jar,
      };

  @override
  bool operator ==(Object other) => other is Site && other.key == key;

  @override
  int get hashCode => key.hashCode;
}
