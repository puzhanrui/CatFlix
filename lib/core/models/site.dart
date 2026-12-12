import 'dart:convert';

/// R76：源内站点的业务形态（平台表点站路由依据）。
///
/// cat/TVBox 配置里 sites[] 没有统一的「直播/音乐」类型枚举：
/// type 多为数字（0/1 采集、3 蜘蛛），直播站/音乐站与普通点播站
/// 同为 type=3 蜘蛛，区别只在蜘蛛实现的方法面（直播站 home/
/// category 返回频道、音乐站返回专辑/曲目）与站名/key。个别配置
/// 会把 type 写成字符串（如 "live"），[Site.typeText] 原样保留
/// 供判定。判定只用源自己给的标记（type 原文/api 形态/站名/
/// key），不写死任何具体源。
enum SiteKind {
  /// 普通点播站：点按进该站作用域搜索。
  vod,

  /// 直播类站：点按进直播页拉频道（m3u/txt 列表或蜘蛛分类）。
  live,

  /// 音乐类站（如 Apple Music）：点按进该站作用域搜索，
  /// 结果走既有详情→播放链（音频直链由现有播放器播）。
  music,
}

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

  /// R76：type 字段原文（未做 int 解析）。数字 type 时与 [type]
  /// 同值字符串；字符串 type（如 "live"）旧版 int.tryParse 后
  /// 直接丢弃，直播/音乐判定无从依据，现原样保留。
  final String typeText;

  /// R28：站点 ext 原始串（TVBox 配置格式：字符串或 JSON 对象）。
  /// PY/JS 蜘蛛的 init 参数，派发时原样透传给 runner.call 的 ext。
  final String ext;

  /// R28：站点 jar 地址（TVBox 配置格式 `spider` 字段拆分或独立 jar 字段），透传保留。
  final String jar;

  /// R80：type=7（HTML 网页源）的网页入口（UZN 规范
  /// `homeUrl`，只在 type=7 生效，见 R38-修改说明）。
  /// 相对形态（/website/... 等）按源服务动态端口解析，
  /// 绝对 URL 原样。R79 前 fromJson/toJson 丢弃此字段，
  /// 豆儿 Apple Music 站（type=7）的网页入口在站点池
  /// 一层就没了，配置卡发现只能靠猜路径。空串=源未下发。
  final String homeUrl;

  const Site({
    required this.key,
    required this.name,
    required this.api,
    this.searchable,
    this.type,
    this.typeText = '',
    this.ext = '',
    this.jar = '',
    this.homeUrl = '',
  });

  /// R80：HTML 网页源（type=7）：api 是 POST 派发前缀，
  /// 网页入口看 [homeUrl]，GET api 不是页面。
  bool get isWebpage => type == 7;

  Site copyWith({
    String? key,
    String? name,
    String? api,
    int? searchable,
    int? type,
    String? typeText,
    String? ext,
    String? jar,
    String? homeUrl,
  }) =>
      Site(
        key: key ?? this.key,
        name: name ?? this.name,
        api: api ?? this.api,
        searchable: searchable ?? this.searchable,
        type: type ?? this.type,
        typeText: typeText ?? this.typeText,
        ext: ext ?? this.ext,
        jar: jar ?? this.jar,
        homeUrl: homeUrl ?? this.homeUrl,
      );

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

  /// R76：业务形态判定（见 [SiteKind]）。顺序：配置站名先排除
  /// （「直播配置」类站仍是配置站，归 ConfigPage.isConfigSite
  /// 管，本判定不抢）；再直播、后音乐。
  ///
  /// 直播命中任一：type 原文含 live；api 是 m3u/txt 频道列表
  /// 地址（与 live_source.isLiveListUrl 同口径，此处内联判定
  /// 避免模型层互相 import）；站名（去「X」角标后）含「直播」
  /// 或「轮播」；key 含独立 live 词元。判定看剥前缀后的
  /// [coreName]：注意「立播」类站名不含「直播」二字，不误判；
  /// 「直」多多的直是直连角标，核心名不含直播，不误判；
  /// 「直」直播核心名含直播，正确判直播站。显示仍用
  /// [fullName] 保留前缀，两者互不干扰。
  ///
  /// 音乐命中任一：type 原文含 music；站名含 music（不分大小
  /// 写）或「音乐」；key 含独立 music 词元。只认 music/音乐，
  /// 不认 apple——站名「苹果」是普通点播站，不误判。
  SiteKind get kind {
    final name = coreName.trim();
    if (name.contains('配置')) return SiteKind.vod;
    final typeLower = typeText.trim().toLowerCase();
    final nameLower = name.toLowerCase();
    final keyLower = key.trim().toLowerCase();
    if (typeLower.contains('live') ||
        _apiIsLiveList ||
        name.contains('直播') ||
        name.contains('轮播') ||
        _hasWordToken(keyLower, 'live')) {
      return SiteKind.live;
    }
    if (typeLower.contains('music') ||
        nameLower.contains('music') ||
        name.contains('音乐') ||
        _hasWordToken(keyLower, 'music')) {
      return SiteKind.music;
    }
    return SiteKind.vod;
  }

  bool get isLiveSite => kind == SiteKind.live;
  bool get isMusicSite => kind == SiteKind.music;

  /// api 是否 m3u/txt 频道列表地址（剥 query/fragment 后判后缀；
  /// .m3u8 是单流清单不是频道列表，不在此列）。
  bool get _apiIsLiveList {
    var path = api.trim();
    var end = path.length;
    for (final sep in const ['?', '#']) {
      final i = path.indexOf(sep);
      if (i >= 0 && i < end) end = i;
    }
    final lower = path.substring(0, end).toLowerCase();
    return lower.endsWith('.m3u') || lower.endsWith('.txt');
  }

  /// key 里是否含独立词元 [word]（前后为非字母或串边界），
  /// 防 liverpool/musicbox 类 key 子串误判。
  static bool _hasWordToken(String text, String word) {
    var from = 0;
    while (true) {
      final i = text.indexOf(word, from);
      if (i < 0) return false;
      final beforeOk =
          i == 0 || !_isAsciiLetter(text.codeUnitAt(i - 1));
      final after = i + word.length;
      final afterOk = after >= text.length ||
          !_isAsciiLetter(text.codeUnitAt(after));
      if (beforeOk && afterOk) return true;
      from = i + 1;
    }
  }

  static bool _isAsciiLetter(int code) =>
      (code >= 0x61 && code <= 0x7a) || (code >= 0x41 && code <= 0x5a);

  /// VIP/聚合前缀角标（PRD S04）：从 name 中解析「直/盘/采/荐」前缀。
  /// 例：「「盘」多多」-> categoryPrefix="盘", coreName="多多"。
  /// 前缀只是源自带的分类标记（直=直连、盘=网盘、采=采集、
  /// 荐=推荐、设=配置、推=推送），本身不决定 [kind]：如
  /// 「直」豆哔是普通点播站、「直」直播靠核心名含「直播」
  /// 才判直播站。
  String get categoryPrefix {
    final m = RegExp(r'^「([^」]{1,2})」').firstMatch(name.trim());
    return m?.group(1) ?? '';
  }

  /// R77：显示名 = 源自带全名原样（仅去首尾空白），保留
  /// 「荐/设/盘/直/采/推」等前缀角标。biecuile 平台表/
  /// 站点下拉/直播标题均原样保留前缀（帧实证：「盘」TG搜²、
  /// 「直」直播、Apple Music），旧版各显示层用 [displayName]
  /// 把前缀剥掉，与源清单对不上。凡给人看的站名一律用本
  /// getter；key/api 不受影响。
  String get fullName => name.trim();

  /// R77：核心名 = 剥掉「X」前缀角标后的站名，只供判定/
  /// 匹配用（[kind]、配置站判定、「豆瓣|首页」等值匹配），
  /// 不得直接拿去显示（会丢源自带前缀，见 [fullName]）。
  String get coreName {
    final trimmed = name.trim();
    final m = RegExp(r'^「[^」]{1,2}」\s*').firstMatch(trimmed);
    return m == null ? trimmed : trimmed.substring(m.end);
  }

  /// 旧名，语义 = [coreName]（剥前缀）。保留只为既有判定
  /// 代码（配置页 isConfigSite 等）不被迫改动；新显示代码
  /// 禁用本 getter 显示站名，改用 [fullName]。
  String get displayName => coreName;

  factory Site.fromJson(Map<String, dynamic> json) {
    return Site(
      key: (json['key'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      api: (json['api'] ?? '').toString(),
      searchable: json['searchable'] == null ? null : int.tryParse(json['searchable'].toString()),
      type: json['type'] == null ? null : int.tryParse(json['type'].toString()),
      // R76：type 原文保留（字符串 type 如 "live" 不再被 int 解析丢弃）。
      typeText: (json['type'] ?? '').toString(),
      // R28：ext 可能是字符串或 JSON 对象/数组，统一存原始串供蜘蛛 init 透传。
      ext: _extToString(json['ext']),
      jar: (json['jar'] ?? '').toString(),
      // R80：homeUrl 原样保留（相对/绝对不加工，解析在用处）。
      // 同类字段兜底：type=7 站个别源把入口写在 url/home，
      // homeUrl 缺失时才认（非 type7 的 url 语义不一，不抢）。
      homeUrl: _homeUrlOf(json),
    );
  }

  static String _homeUrlOf(Map<String, dynamic> json) {
    final homeUrl = (json['homeUrl'] ?? '').toString().trim();
    if (homeUrl.isNotEmpty) return homeUrl;
    if (int.tryParse((json['type'] ?? '').toString()) != 7) return '';
    for (final key in const ['url', 'home']) {
      final v = (json[key] ?? '').toString().trim();
      if (v.isNotEmpty) return v;
    }
    return '';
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
        // R76：type 原文优先回写（字符串 type 不丢）；无原文时
        // 回写数字 type，与旧持久化格式兼容（老数据读回 typeText
        // 为数字串，判定不受影响）。
        'type': typeText.isNotEmpty ? typeText : type,
        if (ext.isNotEmpty) 'ext': ext,
        if (jar.isNotEmpty) 'jar': jar,
        if (homeUrl.isNotEmpty) 'homeUrl': homeUrl,
      };

  @override
  bool operator ==(Object other) => other is Site && other.key == key;

  @override
  int get hashCode => key.hashCode;
}
