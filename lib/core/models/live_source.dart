import 'dart:convert';

/// R54：直播源模型与解析（TVBox lives[] / sites 直播条目 / m3u / txt）。
///
/// 两种真实形态（xiaobai 配置在 biecuile 里读出虎牙/斗鱼/B站/YY轮播，
/// 构成未实证，按两形态都设计）：
/// 1. 配置顶层 `lives[]`：`{name, url, type, playerType, ua, referer,
///    header}`，url 多为 m3u/txt 频道列表地址，少数是 csp_ 直播
///    spider（jar，iOS 跑不了，计数过滤明示）；
/// 2. `sites[]` 里 type 含 live、或 api 为 m3u/txt 列表地址的条目；
///    api 为 csp_ 且名称/key 带直播平台词（虎牙/斗鱼/B站/YY/直播）
///    的是 jar 直播 spider，同样计数过滤。
/// 另兼容 JS 猫源 /config 的 `video.lives[]`（见 source_probe）。
///
/// 本文件纯解析、无 IO：拉列表在 data/live_registry.dart。

/// 一个可用的直播列表源（url 指向 m3u/txt 频道列表，或单个直链流）。
class LiveSourceEntry {
  const LiveSourceEntry({
    required this.name,
    required this.url,
    this.userAgent = '',
    this.referer = '',
    this.headers = const <String, String>{},
    this.playerType = '',
    this.origin = 'lives',
  });

  /// 展示名（如「虎牙直播」）；配置未给时由调用方兜底，绝不编造平台名。
  final String name;

  /// 频道列表地址（http/https，或本地配置的兄弟文件绝对路径）。
  final String url;
  final String userAgent;
  final String referer;

  /// 条目自带请求头（header/headers 字段解析结果），拉列表与播放都带。
  final Map<String, String> headers;

  /// TVBox playerType 原样保留（日志/诊断用，不据此选内核）。
  final String playerType;

  /// 来源形态：lives / site / direct（用户直加的列表地址）。
  final String origin;

  /// 拉列表/播放时实际下发的请求头：自带 headers 为底，ua/referer
  /// 字段补齐（字段优先于 headers 里的同名项，与 TVBox 语义一致）。
  Map<String, String> get requestHeaders {
    final out = <String, String>{...headers};
    if (userAgent.isNotEmpty) out['User-Agent'] = userAgent;
    if (referer.isNotEmpty) out['Referer'] = referer;
    return out;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'url': url,
        if (userAgent.isNotEmpty) 'ua': userAgent,
        if (referer.isNotEmpty) 'referer': referer,
        if (headers.isNotEmpty) 'headers': headers,
        if (playerType.isNotEmpty) 'playerType': playerType,
        'origin': origin,
      };

  factory LiveSourceEntry.fromJson(Map<String, dynamic> json) {
    final rawHeaders = json['headers'];
    return LiveSourceEntry(
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      userAgent: (json['ua'] ?? '').toString(),
      referer: (json['referer'] ?? '').toString(),
      headers: rawHeaders is Map
          ? rawHeaders.map(
              (k, v) => MapEntry(k.toString(), (v ?? '').toString()))
          : const <String, String>{},
      playerType: (json['playerType'] ?? '').toString(),
      origin: (json['origin'] ?? 'lives').toString(),
    );
  }
}

/// 一个直播频道（列表解析结果）。
class LiveChannel {
  const LiveChannel({
    required this.name,
    required this.url,
    this.group = '',
    this.logo = '',
    this.headers = const <String, String>{},
    this.tvgId = '',
    this.catchup = '',
    this.catchupSource = '',
    this.catchupDays = 0,
  });

  final String name;
  final String url;

  /// 分组（m3u group-title / txt #genre# 分组名）；无分组为空串，
  /// UI 归入「全部频道」组，不编造分组名。
  final String group;
  final String logo;

  /// 频道级请求头（m3u #EXTVLCOPT / url 后 |Key=Value 后缀解析）。
  final Map<String, String> headers;

  /// m3u tvg-id（源给才有；回放模板不依赖它，留作定性/EPG 对齐）。
  final String tvgId;

  /// R77 回放增补：m3u catchup 类型（default/append/shift/
  /// flussonic/fs/xc 等源原样值，小写化）；空 = 源未声明回看，
  /// UI 不画回看入口，绝不替源编造回放。
  final String catchup;

  /// catchup-source 模板（可含 {utc}/{lutc}/{start}/{end} 等
  /// 占位，见 [buildCatchupUrl]）；空但 [catchup] 非空时按业界
  /// 默认拼 `?utc={utc}&lutc={lutc}`（shift 类列表常见形态）。
  final String catchupSource;

  /// 可回看天数（catchup-days，缺失回落 tvg-rec；仍缺失为 0，
  /// UI 按 [effectiveCatchupDays] 兜底展示窗）。
  final int catchupDays;

  bool get hasCatchup => catchup.isNotEmpty;

  /// 展示用回看天数：源给了天数按源（封顶 7 天画胶囊），
  /// 声明了 catchup 但没给天数时按业界常见 7 天窗展示，
  /// 超窗日期播放失败文案会明示可能已过期/源不支持。
  int get effectiveCatchupDays {
    if (!hasCatchup) return 0;
    if (catchupDays <= 0) return 7;
    return catchupDays > 7 ? 7 : catchupDays;
  }
}

/// R56：同组同名频道合并后的一条（多线路）。
///
/// 直播列表里同一频道常以同名多行出现（不同 CDN/清晰度线路），
/// 旧版逐行展示、点哪条播哪条，坏线路只能手动返回再点下一条。
/// 合并后 UI 一条一行并显示线路数，播放时由 PlayerSession 按
/// [lines] 顺序自动依次试（见 player_session 直播序列）。
class MergedLiveChannel {
  const MergedLiveChannel({
    required this.name,
    required this.group,
    required this.logo,
    required this.lines,
  });

  final String name;
  final String group;

  /// 首个非空 logo（各线路 logo 可能不一致，取先到且非空者）。
  final String logo;

  /// 去重后的线路（完全相同 URL 只留首条），顺序即列表原序。
  final List<LiveChannel> lines;

  int get lineCount => lines.length;
  LiveChannel get first => lines.first;

  /// R77 回放增补：合并频道回看能力（任一线路声明 catchup
  /// 即支持；模板取首个非空 catchup-source，天数取各线路
  /// 最大值）。回放只选一条声明回看的线路播（见
  /// [catchupLine]），不混直播备选线。
  bool get hasCatchup => lines.any((c) => c.hasCatchup);

  String get catchup {
    for (final c in lines) {
      if (c.catchup.isNotEmpty) return c.catchup;
    }
    return '';
  }

  String get catchupSource {
    for (final c in lines) {
      if (c.catchupSource.isNotEmpty) return c.catchupSource;
    }
    return '';
  }

  int get catchupDays {
    var max = 0;
    for (final c in lines) {
      if (c.effectiveCatchupDays > max) max = c.effectiveCatchupDays;
    }
    return max;
  }

  /// 首条声明回看的线路（回放 URL/headers 以它为准）；
  /// 无回看线路时为 null，UI 不应进入回放。
  LiveChannel? get catchupLine {
    for (final c in lines) {
      if (c.hasCatchup) return c;
    }
    return null;
  }
}

/// R77 回放增补：catchup 模板占位名清单（日志定性用，
/// 只记占位形态不记完整 URL）。
List<String> catchupPlaceholders(String template) {
  final seen = <String>{};
  return <String>[
    for (final m in RegExp(r'\{([A-Za-z]+)(?::[^}]*)?\}').allMatches(template))
      if (seen.add(m.group(1)!)) m.group(1)!,
  ];
}

/// R77 回放增补：按 m3u catchup 业界约定（Kodi IPTV Simple /
/// TiviMate 形态）生成某天回放 URL。窗口 = [day] 当天本地
/// 00:00:00–23:59:59（今天封顶到当前时刻，不请求未来）。
///
/// 占位替换：`{utc}`=窗始 epoch 秒、`{lutc}`=窗末 epoch 秒、
/// `{start}`/`{end}`=yyyyMMddHHmmss 本地时间、
/// `{utc:Y-m-d-H-M-S}`/`{lutc:...}`=按格式串拼窗始/窗末
/// （Y/m/d/H/M/S 分别年月日时分秒）、`{Y}{m}{d}{H}{M}{S}`=
/// 窗始分量、`{duration}`=窗口秒数。
///
/// 类型语义：append = 模板拼到直播 URL 后；shift/default/
/// flussonic/fs/xc 等 = 模板本身即回放地址（模板非 http(s)
/// 开头时退回拼接到直播 URL 后，兼容只给 query/path 的
/// 列表）；模板为空 = 直播 URL 拼 `?utc={utc}&lutc={lutc}`
/// 业界默认。模板以 `?` 开头且直播 URL 已带 query 时改 `&`。
String buildCatchupUrl({
  required String liveUrl,
  required String catchupType,
  required String template,
  required DateTime day,
}) {
  final start = DateTime(day.year, day.month, day.day);
  var end = start.add(const Duration(days: 1)).subtract(
        const Duration(seconds: 1),
      );
  final now = DateTime.now();
  if (end.isAfter(now)) end = now;

  String pad(int v, [int width = 2]) => v.toString().padLeft(width, '0');
  String stamp(DateTime t) =>
      '${pad(t.year, 4)}${pad(t.month)}${pad(t.day)}'
      '${pad(t.hour)}${pad(t.minute)}${pad(t.second)}';
  String format(DateTime t, String fmt) => fmt
      .replaceAll('Y', pad(t.year, 4))
      .replaceAll('m', pad(t.month))
      .replaceAll('d', pad(t.day))
      .replaceAll('H', pad(t.hour))
      .replaceAll('M', pad(t.minute))
      .replaceAll('S', pad(t.second));

  String fill(String raw) {
    var out = raw.replaceAllMapped(
      RegExp(r'\{(utc|lutc):([^}]*)\}'),
      (m) => format(m.group(1) == 'utc' ? start : end, m.group(2)!),
    );
    out = out
        .replaceAll('{utc}', '${start.millisecondsSinceEpoch ~/ 1000}')
        .replaceAll('{lutc}', '${end.millisecondsSinceEpoch ~/ 1000}')
        .replaceAll('{start}', stamp(start))
        .replaceAll('{end}', stamp(end))
        .replaceAll('{duration}', '${end.difference(start).inSeconds + 1}')
        .replaceAll('{Y}', pad(start.year, 4))
        .replaceAll('{m}', pad(start.month))
        .replaceAll('{d}', pad(start.day))
        .replaceAll('{H}', pad(start.hour))
        .replaceAll('{M}', pad(start.minute))
        .replaceAll('{S}', pad(start.second));
    return out;
  }

  String appendToLive(String suffix) {
    if (suffix.startsWith('?') && liveUrl.contains('?')) {
      return '$liveUrl&${suffix.substring(1)}';
    }
    return '$liveUrl$suffix';
  }

  final type = catchupType.trim().toLowerCase();
  final tpl = template.trim();
  if (tpl.isEmpty) {
    return appendToLive(
        fill('?utc={utc}&lutc={lutc}'));
  }
  final filled = fill(tpl);
  if (type == 'append') {
    return filled.startsWith('http://') || filled.startsWith('https://')
        ? filled
        : appendToLive(filled);
  }
  // shift/default/其余：模板即地址；非绝对地址退回拼接。
  if (filled.startsWith('http://') || filled.startsWith('https://')) {
    return filled;
  }
  return appendToLive(filled);
}

/// R56：按「分组 + 频道名」合并多线路，保序（首次出现位置）。
///
/// 名称归一只做保守处理：首尾空白、连续空白折叠、大小写不敏感
/// （英文台名 CCTV5/cctv5 同名）；不做繁简/别名猜测，不同写法
/// 仍是不同频道，绝不误并。分组不同不合并（同名台在不同分组
/// 语义不同）。完全相同 URL 去重（保留首条的 headers/logo）。
List<MergedLiveChannel> mergeLiveChannels(List<LiveChannel> channels) {
  String normalizeName(String raw) =>
      raw.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  final order = <String>[];
  final byKey = <String, List<LiveChannel>>{};
  final seenUrls = <String, Set<String>>{};
  for (final channel in channels) {
    final key = '${channel.group}\u0000${normalizeName(channel.name)}';
    final lines = byKey.putIfAbsent(key, () {
      order.add(key);
      return <LiveChannel>[];
    });
    final urls = seenUrls.putIfAbsent(key, () => <String>{});
    if (!urls.add(channel.url)) continue;
    lines.add(channel);
  }
  return <MergedLiveChannel>[
    for (final key in order)
      MergedLiveChannel(
        name: byKey[key]!.first.name,
        group: byKey[key]!.first.group,
        logo: byKey[key]!
            .map((c) => c.logo)
            .firstWhere((logo) => logo.isNotEmpty, orElse: () => ''),
        lines: List<LiveChannel>.unmodifiable(byKey[key]!),
      ),
  ];
}

/// 一份配置里提取出的直播构成（可用源 + 被过滤的 jar 直播计数）。
class LiveExtract {
  const LiveExtract({
    this.sources = const <LiveSourceEntry>[],
    this.jarLiveCount = 0,
    this.jarLiveNames = const <String>[],
  });

  final List<LiveSourceEntry> sources;

  /// csp_/jar 直播 spider 条数（iOS 无 jar 引擎，过滤并明示）。
  final int jarLiveCount;
  final List<String> jarLiveNames;

  bool get hasLive => sources.isNotEmpty;
  bool get isEmpty => sources.isEmpty && jarLiveCount == 0;
}

/// 地址是否像直播列表（.m3u/.txt 后缀，剥 query/fragment 后判）。
/// .m3u8 是单流清单不是频道列表，不在此列。
bool isLiveListUrl(String raw) {
  final path = _pathPart(raw.trim()).toLowerCase();
  return path.endsWith('.m3u') || path.endsWith('.txt');
}

String _pathPart(String raw) {
  var end = raw.length;
  for (final sep in const ['?', '#']) {
    final i = raw.indexOf(sep);
    if (i >= 0 && i < end) end = i;
  }
  return raw.substring(0, end);
}

/// 直播平台词（判 csp_ 站是否直播 spider 用；只用于计数归类，
/// 不据此生成任何可用源）。
const List<String> _livePlatformWords = <String>[
  '虎牙',
  '斗鱼',
  'b站',
  'bilibili',
  '哔哩',
  'yy',
  '直播',
  'live',
  '轮播',
];

bool _looksLiveNamed(String name, String key) {
  final text = '$name $key'.toLowerCase();
  return _livePlatformWords.any(text.contains);
}

/// 从一份 TVBox 配置 JSON 提取直播构成。
///
/// [baseUrl] 为远程配置地址（相对 url 按它 resolve）；[localBaseDir]
/// 为本地配置所在目录（相对 url 拼兄弟文件绝对路径，路径穿越条目
/// 直接丢弃并计入 jarLiveCount 之外的静默丢弃——本地配置是用户
/// 自己导入的，穿越路径只可能是坏数据）。
LiveExtract extractLiveFromConfig(
  Map<String, dynamic> configJson, {
  String? baseUrl,
  String? localBaseDir,
}) {
  final sources = <LiveSourceEntry>[];
  final jarNames = <String>[];
  var jarCount = 0;

  String? resolve(String raw) {
    final ref = raw.trim();
    if (ref.isEmpty) return null;
    if (ref.startsWith('http://') || ref.startsWith('https://')) return ref;
    if (baseUrl != null) {
      try {
        return Uri.parse(baseUrl).resolve(ref).toString();
      } catch (_) {
        return null;
      }
    }
    if (localBaseDir != null) {
      var rel = ref.replaceAll('\\', '/');
      while (rel.startsWith('./')) {
        rel = rel.substring(2);
      }
      if (rel.isEmpty ||
          rel.startsWith('/') ||
          rel.split('/').any((s) => s == '..' || s == '.' || s.isEmpty)) {
        return null;
      }
      return '$localBaseDir/$rel';
    }
    return null;
  }

  void consider({
    required String name,
    required String ref,
    required String origin,
    String userAgent = '',
    String referer = '',
    Map<String, String> headers = const <String, String>{},
    String playerType = '',
  }) {
    final trimmed = ref.trim();
    if (trimmed.isEmpty) return;
    final lower = trimmed.toLowerCase();
    // csp_ / jar 直播 spider：Android Java 插件，计数过滤明示。
    if (lower.startsWith('csp_') || _pathPart(lower).endsWith('.jar')) {
      jarCount++;
      if (name.isNotEmpty) jarNames.add(name);
      return;
    }
    final resolved = resolve(trimmed);
    if (resolved == null) return;
    // 同一列表地址去重（lives 与 sites 可能重复登记同一列表）。
    if (sources.any((s) => s.url == resolved)) return;
    sources.add(LiveSourceEntry(
      name: name.isEmpty ? '直播' : name,
      url: resolved,
      userAgent: userAgent,
      referer: referer,
      headers: headers,
      playerType: playerType,
      origin: origin,
    ));
  }

  // 形态 1：顶层 lives[]（也兼容 video.lives[]，JS 猫源 /config 形状）。
  final liveLists = <dynamic>[
    configJson['lives'],
    if (configJson['video'] is Map)
      (configJson['video'] as Map)['lives'],
  ];
  for (final rawList in liveLists) {
    if (rawList is! List) continue;
    for (final item in rawList) {
      if (item is String) {
        consider(name: '', ref: item, origin: 'lives');
        continue;
      }
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      // url 偶见数组（多线路），取首个非空字符串。
      var ref = '';
      final rawUrl = m['url'] ?? m['api'];
      if (rawUrl is List) {
        for (final v in rawUrl) {
          if (v != null && v.toString().trim().isNotEmpty) {
            ref = v.toString();
            break;
          }
        }
      } else if (rawUrl != null) {
        ref = rawUrl.toString();
      }
      consider(
        name: (m['name'] ?? '').toString().trim(),
        ref: ref,
        origin: 'lives',
        userAgent: (m['ua'] ?? m['userAgent'] ?? m['user-agent'] ?? '')
            .toString()
            .trim(),
        referer: (m['referer'] ?? m['referrer'] ?? '').toString().trim(),
        headers: parseHeaderField(m['header'] ?? m['headers']),
        playerType: (m['playerType'] ?? '').toString().trim(),
      );
    }
  }

  // 形态 2：sites[] 里的直播条目（TVBox 顶层 sites 与 JS 猫源
  // /config 的 video.sites 两处都扫）。
  final siteLists = <dynamic>[
    configJson['sites'],
    if (configJson['video'] is Map) (configJson['video'] as Map)['sites'],
  ];
  for (final rawSites in siteLists) {
    if (rawSites is! List) continue;
    for (final item in rawSites) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final api = (m['api'] ?? '').toString().trim();
      if (api.isEmpty) continue;
      final name = (m['name'] ?? '').toString().trim();
      final key = (m['key'] ?? '').toString().trim();
      final typeText = (m['type'] ?? '').toString().trim().toLowerCase();
      final lower = api.toLowerCase();
      final isCsp = lower.startsWith('csp_') ||
          _pathPart(lower).endsWith('.jar');
      if (isCsp) {
        // 只把带直播平台词的 csp_ 站计入 jar 直播；普通 csp_ 点播站
        // 已由子集逻辑的 jar/csp 总计数覆盖，这里不重复计。
        if (_looksLiveNamed(name, key)) {
          jarCount++;
          if (name.isNotEmpty) jarNames.add(name);
        }
        continue;
      }
      final typeIsLive = typeText.contains('live');
      if (typeIsLive || isLiveListUrl(api)) {
        consider(
          name: name,
          ref: api,
          origin: 'site',
          userAgent: (m['ua'] ?? m['userAgent'] ?? '').toString().trim(),
          referer: (m['referer'] ?? '').toString().trim(),
          headers: parseHeaderField(m['header'] ?? m['headers']),
          playerType: (m['playerType'] ?? '').toString().trim(),
        );
      }
    }
  }

  return LiveExtract(
    sources: sources,
    jarLiveCount: jarCount,
    jarLiveNames: jarNames,
  );
}

/// header/headers 字段宽容解析：Map / JSON 字符串 / `Key: Value` 多行。
Map<String, String> parseHeaderField(dynamic raw) {
  final out = <String, String>{};
  if (raw is Map) {
    raw.forEach((k, v) {
      if (v != null && v.toString().isNotEmpty) {
        out[k.toString()] = v.toString();
      }
    });
    return out;
  }
  if (raw is String && raw.trim().isNotEmpty) {
    final text = raw.trim();
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) return parseHeaderField(decoded);
    } catch (_) {
      // 非 JSON：按头文本逐行解析。
    }
    for (final line in text.split(RegExp(r'\r?\n'))) {
      final sep = line.indexOf(':');
      if (sep <= 0) continue;
      final k = line.substring(0, sep).trim();
      final v = line.substring(sep + 1).trim();
      if (k.isNotEmpty && v.isNotEmpty) out[k] = v;
    }
  }
  return out;
}

/// 内容嗅探：文本是否像 m3u/txt 直播列表（添加流程识别无后缀
/// 地址用）。只认强特征，避免把配置 JSON/脚本误判成直播。
bool looksLikeLivePlaylist(String text) {
  final head = text.length > 4096 ? text.substring(0, 4096) : text;
  if (head.contains('#EXTM3U') || head.contains('#EXTINF')) return true;
  if (head.contains('#genre#')) return true;
  // txt 形态：至少两行「名称,http(s)://…」。
  var hits = 0;
  for (final line in head.split('\n')) {
    final t = line.trim();
    final comma = t.indexOf(',');
    if (comma > 0) {
      final rest = t.substring(comma + 1).trim();
      if (rest.startsWith('http://') || rest.startsWith('https://')) {
        hits++;
        if (hits >= 2) return true;
      }
    }
  }
  return false;
}

/// 解析 m3u / txt 频道列表。两种格式按内容自动判（#EXTINF 出现
/// 即 m3u，否则 txt），不依赖文件后缀——列表地址常无后缀。
///
/// m3u：`#EXTINF:-1 tvg-logo="…" group-title="分组",频道名` +
/// 下一行 URL；`#EXTVLCOPT:http-user-agent=…` / `http-referrer=…`
/// 记为频道级请求头；URL 后 `|User-Agent=…&Referer=…` 后缀同理。
/// txt：`分组名,#genre#` 起分组，`频道名,URL` 一行一频道；
/// URL 后同样的 `|Key=Value` 后缀。无分组频道 group 为空串。
List<LiveChannel> parseLivePlaylist(String text) {
  if (text.contains('#EXTINF')) return _parseM3u(text);
  return _parseTxt(text);
}

/// 属性形态：`key="值"` 为主，兼容少数列表的无引号 `key=值`。
final RegExp _attrPattern =
    RegExp(r'''([A-Za-z0-9_-]+)=(?:"([^"]*)"|([^\s,]+))''');

Map<String, String> _parseAttrs(String text) {
  final out = <String, String>{};
  for (final match in _attrPattern.allMatches(text)) {
    out[match.group(1)!.toLowerCase()] =
        (match.group(2) ?? match.group(3) ?? '').trim();
  }
  return out;
}

/// 引号感知逗号切分：属性值（如 catchup-source 模板）内可含
/// 逗号，频道名分隔逗号是引号外的第一个逗号。
int _commaOutsideQuotes(String line) {
  var inQuotes = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (ch == '"') inQuotes = !inQuotes;
    if (ch == ',' && !inQuotes) return i;
  }
  return -1;
}

int _parseDays(String? raw) {
  final v = int.tryParse((raw ?? '').trim());
  return (v == null || v < 0) ? 0 : v;
}

List<LiveChannel> _parseM3u(String text) {
  final channels = <LiveChannel>[];
  String? pendingName;
  var pendingGroup = '';
  var pendingLogo = '';
  var pendingHeaders = <String, String>{};
  var pendingTvgId = '';
  var pendingCatchup = '';
  var pendingCatchupSource = '';
  var pendingCatchupDays = 0;
  // R77 回放增补：#EXTM3U 头行全局默认（catchup/catchup-source/
  // catchup-days/tvg-rec），频道未声明时继承。
  var globalCatchup = '';
  var globalCatchupSource = '';
  var globalCatchupDays = 0;

  void resetPending() {
    pendingName = null;
    pendingGroup = '';
    pendingLogo = '';
    pendingHeaders = <String, String>{};
    pendingTvgId = '';
    pendingCatchup = '';
    pendingCatchupSource = '';
    pendingCatchupDays = 0;
  }

  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXTM3U')) {
      final attrs = _parseAttrs(line);
      globalCatchup = (attrs['catchup'] ?? '').toLowerCase();
      globalCatchupSource = attrs['catchup-source'] ?? '';
      globalCatchupDays = _parseDays(attrs['catchup-days']);
      if (globalCatchupDays == 0) {
        globalCatchupDays = _parseDays(attrs['tvg-rec']);
      }
      continue;
    }
    if (line.startsWith('#EXTINF')) {
      final comma = _commaOutsideQuotes(line);
      resetPending();
      pendingName =
          comma >= 0 ? line.substring(comma + 1).trim() : '';
      final attrs =
          _parseAttrs(comma >= 0 ? line.substring(0, comma) : line);
      pendingGroup = attrs['group-title'] ?? '';
      pendingLogo = attrs['tvg-logo'] ?? '';
      pendingTvgId = attrs['tvg-id'] ?? '';
      if ((pendingName ?? '').isEmpty) {
        pendingName = attrs['tvg-name'] ?? '';
      }
      pendingCatchup = (attrs['catchup'] ?? '').toLowerCase();
      pendingCatchupSource = attrs['catchup-source'] ?? '';
      pendingCatchupDays = _parseDays(attrs['catchup-days']);
      if (pendingCatchupDays == 0) {
        pendingCatchupDays = _parseDays(attrs['tvg-rec']);
      }
      continue;
    }
    if (line.startsWith('#EXTVLCOPT:')) {
      final opt = line.substring('#EXTVLCOPT:'.length);
      final eq = opt.indexOf('=');
      if (eq > 0) {
        final k = opt.substring(0, eq).trim().toLowerCase();
        final v = opt.substring(eq + 1).trim();
        if (k == 'http-user-agent' && v.isNotEmpty) {
          pendingHeaders['User-Agent'] = v;
        } else if ((k == 'http-referrer' || k == 'http-referer') &&
            v.isNotEmpty) {
          pendingHeaders['Referer'] = v;
        }
      }
      continue;
    }
    if (line.startsWith('#')) continue;
    // URL 行：与最近一条 #EXTINF 配对；无配对的裸 URL 用 host 兜底名
    // 仍收录（列表里真实存在，不编造频道名）。
    final (url, suffixHeaders) = _splitUrlHeaderSuffix(line);
    if (!_isPlayableUrl(url)) {
      resetPending();
      continue;
    }
    final name = (pendingName ?? '').isNotEmpty
        ? pendingName!
        : (Uri.tryParse(url)?.host ?? '频道');
    channels.add(LiveChannel(
      name: name,
      url: url,
      group: pendingGroup,
      logo: pendingLogo,
      headers: <String, String>{...pendingHeaders, ...suffixHeaders},
      tvgId: pendingTvgId,
      catchup: pendingCatchup.isNotEmpty ? pendingCatchup : globalCatchup,
      catchupSource: pendingCatchupSource.isNotEmpty
          ? pendingCatchupSource
          : globalCatchupSource,
      catchupDays:
          pendingCatchupDays > 0 ? pendingCatchupDays : globalCatchupDays,
    ));
    resetPending();
  }
  return channels;
}

List<LiveChannel> _parseTxt(String text) {
  final channels = <LiveChannel>[];
  var group = '';
  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final comma = line.indexOf(',');
    if (comma <= 0) continue;
    final name = line.substring(0, comma).trim();
    final rest = line.substring(comma + 1).trim();
    if (rest == '#genre#' || rest.startsWith('#genre#')) {
      group = name;
      continue;
    }
    final (url, headers) = _splitUrlHeaderSuffix(rest);
    if (!_isPlayableUrl(url) || name.isEmpty) continue;
    channels.add(LiveChannel(
      name: name,
      url: url,
      group: group,
      headers: headers,
    ));
  }
  return channels;
}

bool _isPlayableUrl(String url) {
  final lower = url.toLowerCase();
  return lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('rtmp://') ||
      lower.startsWith('rtsp://');
}

/// URL 后 `|Key=Value&Key2=Value2` 请求头后缀（TVBox 直播惯例）。
(String, Map<String, String>) _splitUrlHeaderSuffix(String raw) {
  final bar = raw.indexOf('|');
  if (bar <= 0) return (raw.trim(), const <String, String>{});
  final url = raw.substring(0, bar).trim();
  final headers = <String, String>{};
  for (final pair in raw.substring(bar + 1).split('&')) {
    final eq = pair.indexOf('=');
    if (eq <= 0) continue;
    final k = pair.substring(0, eq).trim();
    final v = pair.substring(eq + 1).trim();
    if (k.isNotEmpty && v.isNotEmpty) headers[k] = v;
  }
  return (url, headers);
}
