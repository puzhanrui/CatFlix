import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/play_result.dart';
import '../core/models/site.dart';
import '../core/models/video_item.dart';
import '../engine/source_manager.dart';
import 'python_spider_client.dart';

/// 从 detail 解析出的“一条线路 + 首集 token”。
///
/// 真实猫源协议（本地 Node18 + 真实源实测）：
///   detail -> {"list":[{"vod_play_from":"A$$$B",
///                       "vod_play_url":"第01集$token#第02集$token$$$..."}]}
///   play   -> {flag: "A", id: "token"} -> {url, header, ...}
/// 即 play 需要的 id 是 detail 里的集 token，不是搜索结果的 vod_id。
class DetailLine {
  const DetailLine({
    required this.flag,
    required this.name,
    required this.token,
    required this.line,
    this.episodes = const <DetailEpisode>[],
  });

  /// 线路名（对应 vod_play_from 的一段，play 的 flag）。
  final String flag;

  /// 首集名称（仅用于展示）。
  final String name;

  /// 首集 token（play 的 id）。
  final String token;

  /// 线路序号。
  final int line;

  /// 该线路全部剧集（R14 详情页选集）；为空表示仅首集。
  final List<DetailEpisode> episodes;
}

/// 单集（R14 详情页选集）。
class DetailEpisode {
  const DetailEpisode(
      {required this.name, required this.token, required this.index});
  final String name;
  final String token;
  final int index;
}

/// 资源卡片（R18）：detail 里一条「文件名$token」条目即一张卡片。
///
/// 网盘源（如 nodejs_duoduo 的「迅雷原画」）真实结构：
///   vod_play_from = "迅雷原画"
///   vod_play_url  = "[71.2MB]片头.mp4【...】$<base64 网盘凭证>"
///                   "#[55.9MB]片尾.mp4【...】$<base64 网盘凭证>#..."
/// token 并非直链，需点击时再 play(flag, token) 解析；因此展示层不能依赖
/// play 预解析成功与否来决定是否展示资源（未登录网盘时 play 会返回 500）。
class ResourceCard {
  const ResourceCard({
    required this.flag,
    required this.name,
    required this.fileName,
    required this.size,
    required this.token,
    required this.line,
    required this.index,
    this.cover = '',
  });

  /// 线路名 / 原始协议 flag（play 回传用，绝不拼展示后缀）。
  final String flag;

  /// 原始条目名（含大小与【】说明），如 "[71.2MB]片头.mp4【...】"。
  final String name;

  /// 提取的文件名，如 "片头.mp4"。
  final String fileName;

  /// 提取的大小标签，如 "71.2MB"；无则为空。
  final String size;

  /// play 的 id（网盘 base64 凭证或普通集 token）。
  final String token;

  /// 线路序号。
  final int line;

  /// 该线路内的条目序号。
  final int index;

  /// 卡片封面缩略图（detail.vod_pic，detail 无逐资源缩略图时兜底）。
  final String cover;
}

/// 影片详情聚合（R14/R18）：一次 detail 同时产出元信息、播放线路与资源卡片。
class VideoDetailInfo {
  const VideoDetailInfo({
    this.title = '',
    this.pic = '',
    this.year = '',
    this.area = '',
    this.actor = '',
    this.director = '',
    this.content = '',
    this.remarks = '',
    this.genres = const <String>[],
    this.lines = const <DetailLine>[],
    this.resources = const <ResourceCard>[],
  });

  final String title;
  final String pic;
  final String year;
  final String area;
  final String actor;
  final String director;
  final String content;
  final String remarks;

  /// R34：分类（vod_class，如「动画,奇幻,武侠」；源不给时为空，
  /// 详情页不渲染「分类」区，绝不编造）。
  final List<String> genres;

  final List<DetailLine> lines;

  /// 从线路条目展开的资源卡片（R18 详情页卡片网格数据源）。
  final List<ResourceCard> resources;

  bool get hasLines => lines.isNotEmpty;
  bool get hasResources => resources.isNotEmpty;
}

/// 猫源业务客户端（N01-S08 数据入口）。
///
/// 所有请求 URL 都基于 SourceManager.activePort（动态端口唯一真相源），
/// 任何方法不得缓存旧端口（架构 §9）。
class NodeCatClient {
  NodeCatClient({http.Client? client, required this.manager, PythonSpiderClient? python})
      : _client = client ?? http.Client(),
        _python = python ?? PythonSpiderClient();

  final http.Client _client;
  final SourceManager manager;

  /// R28：PY 源派发目标。站点 api 以 .py 结尾时 search/detail/play 走
  /// Python 桥，不再拼到 Node 宿主的 /spider/{key}/{type} 路径上注定 404，
  /// 也不会把 .py 文件地址当绝对 URL 直接 POST（旧行为，两条路都必失败）。
  final PythonSpiderClient _python;

  /// 当前业务基址：完全来自 /load 返回值。
  String get _base {
    final port = manager.activePort;
    if (port <= 0) throw StateError('源未就绪：activePort=0');
    return 'http://${AppConfig.loopbackHost}:$port';
  }

  /// GET /config -> video.sites[]（全量，含 searchable=0）。
  Future<List<Site>> fetchAllSites({bool filterSearchable = false}) async {
    final resp = await _client
        .get(Uri.parse('$_base/config'))
        .timeout(AppConfig.detailTimeout);
    if (resp.statusCode != 200) return const [];
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    final video = body['video'];
    if (video is! Map || video['sites'] is! List) return const [];
    var sites = (video['sites'] as List)
        .whereType<Map<String, dynamic>>()
        .map(Site.fromJson)
        .toList();
    if (filterSearchable) sites = sites.where((s) => s.isSearchable).toList();
    return sites;
  }

  /// site.api 形如 /spider/xxx/3；拼出 {type}/{method} 路径。
  /// 若 api 为绝对 URL，则直接用其 host/port（兼容历史源）。
  Uri _spiderUri(Site site, String method) {
    var api = site.api;
    if (api.isEmpty) api = '/spider/${site.key}/3';
    if (api.startsWith('http://') || api.startsWith('https://')) {
      return Uri.parse('$api/$method');
    }
    if (!api.startsWith('/')) api = '/$api';
    return Uri.parse('$_base$api/$method');
  }

  /// 统一 POST /spider/{key}/{type}/{method}，body JSON。
  Future<dynamic> post(
    Site site,
    String method,
    Map<String, dynamic> body, {
    Duration? timeout,
  }) async {
    final resp = await _client
        .post(
          _spiderUri(site, method),
          headers: {'content-type': 'application/json; charset=utf-8'},
          body: jsonEncode(body),
        )
        .timeout(timeout ?? AppConfig.detailTimeout);
    if (resp.statusCode != 200) {
      // R42：只提取响应 JSON 的 message/msg/error 摘要（脱敏截断），
      // 让 401/500 能区分需登录/cookie 失效/蜘蛛崩溃；不记录整包
      // body，避免把 token/cookie 带进日志。
      var detail = '';
      try {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map) {
          final raw = decoded['message'] ?? decoded['msg'] ?? decoded['error'];
          if (raw != null) {
            var text = AppLogger.redact(raw.toString().trim());
            if (text.length > 160) text = text.substring(0, 160);
            if (text.isNotEmpty) detail = '：$text';
          }
        }
      } catch (_) {
        // 非 JSON 错误体不记录原文。
      }
      throw HttpFailure('HTTP ${resp.statusCode}$detail');
    }
    // R40 F1：jsonDecode 是递归下降解析，蜘蛛 play 响应若嵌套极深会在
    // 此处抛 StackOverflowError（播放审计候选点 a，未定罪到单行——
    // 另见 log 递归候选点 b）。包一层 try/catch：解析失败时抛带上下文
    // 的错（body 长度 + 前 200 字符预览，经 redact 脱敏、截断后敏感键
    // 出现次数有界，不会再触发 redact 递归），不再让光秃秃的
    // `Stack Overflow` 一路冒到 _playEpisode 的 catch 里被误当成
    // “解析失败但已有直链”而回退到首集。
    late final dynamic decoded;
    try {
      decoded = jsonDecode(resp.body);
    } catch (e) {
      final preview = resp.body.length > 200
          ? resp.body.substring(0, 200)
          : resp.body;
      AppLogger.instance.warn(
        'play 响应解析失败 method=$method body=${resp.body.length}字节 '
        'error=$e preview=${AppLogger.redact(preview)}',
        screen: '蜘蛛',
        operation: 'post',
      );
      throw HttpFailure(
          'play 响应解析失败：body=${resp.body.length}字节，嵌套疑似过深');
    }
    if (decoded is Map &&
        decoded['message'] != null &&
        decoded['list'] == null &&
        decoded['url'] == null) {
      // Fastify 404/路由错误：{"message":"Route ... not found"}，只弃该源。
      throw HttpFailure(decoded['message'].toString());
    }
    return decoded;
  }

  /// 搜索：POST /spider/{key}/{type}/search {kw,wd,key}。
  /// 猫源生态不同版本分别读取 body.wd / body.key / body.kw，三者同时携带以兼容。
  Future<List<VideoItem>> search(Site site, String keyword) async {
    // R28：PY 源走 Python 桥（运行时不可用时桥抛明确错误，收集器只弃该源）。
    if (site.isPython) return _python.search(site, keyword);
    final data = await post(
        site,
        'search',
        {
          'kw': keyword,
          'wd': keyword,
          'key': keyword,
        },
        timeout: AppConfig.searchTimeout);
    if (data is! Map) return const [];
    final list = data['list'];
    if (list is! List) return const [];
    return list
        .whereType<Map<String, dynamic>>()
        .map((m) => VideoItem.fromJson(m))
        .where((it) => it.title.isNotEmpty)
        .toList();
  }

  /// 详情：POST /spider/{key}/{type}/detail {id}。
  /// R42：[timeout] 由详情页分步传入（首试/重试不同预算）；PY 路径同样
  /// 受此上限约束，旧版 PY detail 无超时、只靠外层 9s 截断。
  /// R65：[password] 为 fm.pan.play 带来的分享提取码（页面独立
  /// 字段，非 URL 一部分）；非空时以 `pwd` 字段随 body 发给蜘蛛，
  /// 蜘蛛不认该字段时忽略——不猜 id 拼接形态（蜘蛛约定未知，
  /// 见 R65 审计 P1）。PY 路径 detailContent 只取 [id] 一个
  /// 位置参数，无 pwd 通道，故 PY 站不传。
  Future<Map<String, dynamic>?> detail(Site site, String id,
      {Duration? timeout, String password = ''}) async {
    final budget = timeout ?? AppConfig.detailTimeout;
    // R28：PY 源走 Python 桥。
    if (site.isPython) return _python.detail(site, id).timeout(budget);
    final body = <String, dynamic>{'id': id};
    if (password.isNotEmpty) body['pwd'] = password;
    final data = await post(site, 'detail', body, timeout: budget);
    return data is Map<String, dynamic> ? data : null;
  }

  /// 一次 detail 同时产出元信息 + 线路（R14 详情页，避免元信息与线路各请求一次）。
  Future<VideoDetailInfo?> fetchDetailInfo(Site site, String id,
      {Duration? timeout, String password = ''}) async {
    final data = await detail(site, id, timeout: timeout, password: password);
    if (data == null) return null;
    return parseDetailInfo(data);
  }

  /// 兼容 detail.list[0]（实测主流）或顶层的字段取出。
  static Map<String, dynamic> _detailRecord(Map<String, dynamic> data) {
    final list = data['list'];
    if (list is List && list.isNotEmpty) {
      Map<String, dynamic>? firstRecord;
      for (final item in list) {
        Map<String, dynamic>? record;
        if (item is Map<String, dynamic>) {
          record = item;
        } else if (item is Map) {
          record = item.cast<String, dynamic>();
        }
        if (record == null) continue;
        firstRecord ??= record;
        // R42：多条记录时取首条真有播放/下载线路字段的记录，避免
        // list[0] 无线路、list[1] 有线路时整源误判空。
        final hasLines =
            _fieldText(record['vod_play_url'] ?? record['play_url'])
                    .isNotEmpty ||
                _fieldText(record['vod_down_url']).isNotEmpty;
        if (hasLines) return record;
      }
      if (firstRecord != null) return firstRecord;
    }
    return data;
  }

  /// detail 线路字段兼容 String / List / Map 形状；List 以 $$$ 拼接，
  /// 与标准多线路分隔口径一致。
  static String _fieldText(dynamic raw) {
    if (raw == null) return '';
    if (raw is List) {
      return raw.map((e) => e?.toString() ?? '').join(r'$$$');
    }
    if (raw is Map) {
      return raw.values.map((e) => e?.toString() ?? '').join(r'$$$');
    }
    return raw.toString();
  }

  /// 从「[71.2MB]片头.mp4【说明】」提取展示用文件名与大小标签。
  /// 保留“[size]”前缀在 name 内（与 MiraPlay 卡片一致），另给独立字段便于 UI 布局。
  static Map<String, String> _parseResourceLabel(String rawName) {
    final name = rawName.trim();
    final sizeMatch = RegExp(r'^\[([^\]]+)\]').firstMatch(name);
    final size = sizeMatch?.group(1) ?? '';
    // 去掉大小前缀与【...】说明，得到干净文件名。
    var fileName =
        sizeMatch != null ? name.substring(sizeMatch.end).trim() : name;
    final bracket = fileName.indexOf('【');
    if (bracket >= 0) fileName = fileName.substring(0, bracket).trim();
    return {'size': size, 'fileName': fileName.isEmpty ? name : fileName};
  }

  /// 纯解析：detail JSON -> VideoDetailInfo（元信息 + 每条线路的剧集列表 + 资源卡片）。
  ///
  /// 线路字段兼容 vod_play_from/play_from、vod_play_url/play_url；
  /// 下载/网盘线路兼容 vod_down_from/vod_down_url（R18：部分源把资源放这里）。
  /// 每条线路 `$$$` 分隔，集/资源用 `#`，每集 `集名$token`。
  static VideoDetailInfo parseDetailInfo(Map<String, dynamic> data) {
    final rec = _detailRecord(data);
    final pic = (rec['vod_pic'] ?? rec['pic'] ?? '').toString();

    // R18：优先播放线路；若为空则回退下载/网盘线路字段。
    var rawFrom = _fieldText(rec['vod_play_from'] ?? rec['play_from']);
    var rawUrl = _fieldText(rec['vod_play_url'] ?? rec['play_url']);
    if (rawFrom.isEmpty || rawUrl.isEmpty) {
      final downFrom = _fieldText(rec['vod_down_from']);
      final downUrl = _fieldText(rec['vod_down_url']);
      if (rawFrom.isEmpty) rawFrom = downFrom;
      if (rawUrl.isEmpty) rawUrl = downUrl;
    }

    // raw string 中 $ 无需转义，分隔符为字面 "$$$"。
    // R42：flags 与 blocks 必须按下标一一配对，绝不能先过滤空 flag
    // 再配对——空段一删，后面每条线路的 flag 都会错位到下一条的
    // 集数上，play 回传错 flag 直接解析失败。空块整段跳过，
    // line 下标保留原始位置。
    final flags = rawFrom.split(r'$$$');
    final blocks = rawUrl.split(r'$$$');
    final lines = <DetailLine>[];
    final resources = <ResourceCard>[];
    for (var i = 0; i < blocks.length; i++) {
      // R42：flag 缺失/为空段不再整线丢弃——集数先展示，flag 留空
      // 交给蜘蛛默认线路处理；有 flag 的后续线路仍按原下标对齐。
      final flag = i < flags.length ? flags[i].trim() : '';
      if (blocks[i].trim().isEmpty) continue;
      final eps = blocks[i]
          .split('#')
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      if (eps.isEmpty) continue;
      final episodes = <DetailEpisode>[];
      for (var j = 0; j < eps.length; j++) {
        final sep = eps[j].indexOf('\$');
        final name = sep >= 0 ? eps[j].substring(0, sep) : eps[j];
        final token = sep >= 0 ? eps[j].substring(sep + 1) : eps[j];
        if (token.isEmpty) continue;
        episodes.add(DetailEpisode(name: name, token: token, index: j));
        final label = _parseResourceLabel(name);
        resources.add(ResourceCard(
          flag: flag,
          name: name,
          fileName: label['fileName'] ?? name,
          size: label['size'] ?? '',
          token: token,
          line: i,
          index: j,
          cover: pic,
        ));
      }
      if (episodes.isEmpty) continue;
      lines.add(DetailLine(
        flag: flag,
        name: episodes.first.name,
        token: episodes.first.token,
        line: i,
        episodes: List<DetailEpisode>.unmodifiable(episodes),
      ));
    }

    if (lines.isEmpty || flags.length != blocks.length) {
      AppLogger.instance.warn(
          '[stage=detail-parse] lines=${lines.length} '
          'flagSegments=${flags.length} blockSegments=${blocks.length} '
          'rawFromLength=${rawFrom.length} rawUrlLength=${rawUrl.length}',
          screen: '蜘蛛',
          operation: 'detail-parse');
    }

    return VideoDetailInfo(
      title: (rec['vod_name'] ?? rec['name'] ?? '').toString(),
      pic: pic,
      year: (rec['vod_year'] ?? rec['year'] ?? '').toString(),
      area: (rec['vod_area'] ?? rec['area'] ?? '').toString(),
      actor: (rec['vod_actor'] ?? rec['actor'] ?? '').toString(),
      director: (rec['vod_director'] ?? rec['director'] ?? '').toString(),
      content: (rec['vod_content'] ?? rec['content'] ?? '').toString(),
      remarks: (rec['vod_remarks'] ?? rec['remarks'] ?? '').toString(),
      // R34：分类取源给的 vod_class（逗号/斜杠/顿号分隔）；只认 vod_class/class，
      // 不认 type（TVBox 里 type 常是数字分类 id，会把「1」印成分类）。
      genres: _parseGenres(
          (rec['vod_class'] ?? rec['class'] ?? '').toString()),
      lines: List<DetailLine>.unmodifiable(lines),
      resources: List<ResourceCard>.unmodifiable(resources),
    );
  }

  /// R34：vod_class 字符串 -> 分类列表（去空、去重、保序）。
  static List<String> _parseGenres(String raw) {
    final seen = <String>{};
    final out = <String>[];
    for (final part in raw.split(RegExp(r'[,/，、]'))) {
      final g = part.trim();
      if (g.isNotEmpty && seen.add(g)) out.add(g);
    }
    return out;
  }

  /// 兼容旧调用：仅取线路（内部走一次 detail）。
  Future<List<DetailLine>> detailLines(Site site, String id) async {
    final info = await fetchDetailInfo(site, id);
    return info?.lines ?? const <DetailLine>[];
  }

  /// 播放：POST /spider/{key}/{type}/play {flag,id}（P04 多线路）。
  Future<List<PlayResult>> play(Site site, String flag, String id) async {
    // R28：PY 源走 Python 桥（runner method 名为 player，客户端已对齐）。
    if (site.isPython) return _python.play(site, flag, id);
    final data = await post(site, 'play', {'flag': flag, 'id': id},
        timeout: AppConfig.playTimeout);
    // R42：统一兼容 url/urls/list/顶层 List，url 为空串时继续看
    // urls/list，并保留 parse/header 的非标准形状。
    return PlayResult.listFromResponse(data);
  }

  void dispose() => _client.close();
}

/// HTTP 失败（路由 404 / 非 200），供上层只弃该源。
class HttpFailure implements Exception {
  HttpFailure(this.message);
  final String message;
  @override
  String toString() => 'HttpFailure: $message';
}
