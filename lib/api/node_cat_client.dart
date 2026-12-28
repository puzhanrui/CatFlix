import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/play_result.dart';
import '../core/models/site.dart';
import '../core/models/video_item.dart';
import '../engine/node_host_client.dart';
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

/// R76：蜘蛛首页的一个分类（home 返回的 class[] 一项）。
class SiteClass {
  const SiteClass({required this.typeId, required this.typeName});

  /// 分类 id（category 的 tid 入参，原样回传蜘蛛）。
  final String typeId;

  /// 分类名（直播站多为频道分组名，音乐站多为榜单/歌单名）。
  final String typeName;
}

/// R76：蜘蛛 home 解析结果（分类 + 首页推荐列表，两者可任一为空）。
class SiteHomeResult {
  const SiteHomeResult({
    this.classes = const <SiteClass>[],
    this.list = const <VideoItem>[],
  });

  final List<SiteClass> classes;
  final List<VideoItem> list;
}

/// R76：蜘蛛 category 解析结果（一页条目 + 分页信息）。
class SiteCategoryResult {
  const SiteCategoryResult({
    this.list = const <VideoItem>[],
    this.page = 1,
    this.pageCount = 1,
  });

  final List<VideoItem> list;
  final int page;
  final int pageCount;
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

  /// R76：业务请求自愈包装。连接被拒（宿主/Worker 已死）→
  /// SourceManager.healActiveWorker 重启宿主并重载 active 源
  /// → 重发一次（send 闭包每次重算 URI，自动用上新端口）。
  /// 绝对 api 站（额外 Worker 子集站）不走此自愈：其 Worker
  /// 不归 active 重载管，healable=false 时原样抛错。
  Future<http.Response> _sendWithHeal(
    Future<http.Response> Function() send, {
    required bool healable,
    required String context,
  }) async {
    // R173：死闩已置时不再逐站真发请求撞连接被拒（全局搜
    // 64 站各撞一次、各打一条日志）；先走节流自愈复检，
    // 复活并重载成功才发原请求，否则直接报引擎已停止。
    if (healable && manager.hostDeadLatched) {
      final healed = await manager.healActiveWorker(reason: context);
      if (!healed) {
        throw HttpFailure(
          '源引擎已停止且自动恢复失败，请完全关闭 App 后重新打开',
        );
      }
      return send();
    }
    try {
      return await send();
    } catch (e) {
      if (!healable || !NodeHostClient.isHostDownError(e)) rethrow;
      // 并发首批多站同时被拒时只记第一条量级即可，但此处
      // 无法跨请求去重；死闩已置（已被并发自愈确认死亡）
      // 的后续被拒不再打日志，靠自愈单飞合并其余噪声。
      if (!manager.hostDeadLatched) {
        AppLogger.instance.warn(
          '业务请求连接被拒[stage=node-host-business-refused] '
          'context=$context error=$e',
          screen: '蜘蛛',
          operation: 'hostHeal',
        );
      }
      final healed = await manager.healActiveWorker(reason: context);
      if (!healed) {
        throw HttpFailure(
          '源引擎已停止且自动恢复失败，请完全关闭 App 后重新打开（原始错误：$e）',
        );
      }
      final resp = await send();
      AppLogger.instance.info(
        '业务请求自愈重试[stage=node-host-business-retry] '
        'context=$context status=${resp.statusCode} port=${manager.activePort}',
        screen: '蜘蛛',
        operation: 'hostHeal',
      );
      return resp;
    }
  }

  /// GET /config -> video.sites[]（全量，含 searchable=0）。
  Future<List<Site>> fetchAllSites({bool filterSearchable = false}) async {
    final resp = await _sendWithHeal(
      () => _client
          .get(Uri.parse('$_base/config'))
          .timeout(AppConfig.detailTimeout),
      healable: true,
      context: 'fetchAllSites',
    );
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
  /// R115：api 形态类别（日志定性 Invalid URL 用，
  /// 只记类别不记完整地址）：empty/absolute/
  /// protocol-relative/absolute-path/relative。
  static String _apiCategory(String api) {
    final a = api.trim();
    if (a.isEmpty) return 'empty';
    if (a.startsWith('http://') || a.startsWith('https://')) {
      return Uri.tryParse(a)?.host.isNotEmpty == true
          ? 'absolute'
          : 'absolute-empty-host';
    }
    if (a.startsWith('//')) return 'protocol-relative';
    if (a.startsWith('/')) return 'absolute-path';
    return 'relative';
  }

  Uri _spiderUri(Site site, String method) {
    var api = site.api.trim();
    if (api.isEmpty) api = '/spider/${site.key}/3';
    // R115：协议相对 //host/path 补 https；相对路径
    // 补源 base（动态端口）；尾斜杠去重；路径段编码
    // 防站名/中文拼出 Invalid URL。
    if (api.startsWith('//')) api = 'https:$api';
    if (api.startsWith('http://') || api.startsWith('https://')) {
      var base = api.endsWith('/')
          ? api.substring(0, api.length - 1)
          : api;
      // R116：绝对 api 带空格/中文/查询串时直接拼 /method 会
      // 产出 Invalid URL 或把 method 拼进 query（TG搜² 500
      // 定性方向）。只在含非 ASCII/空格时逐段编码路径，
      // 查询串/片段不属于蜘蛛端点路径，拼 method 前剥掉；
      // 正常绝对 api 原样不动，不影响已工作的站。
      final q = base.indexOf('?');
      final frag = base.indexOf('#');
      var cut = base.length;
      if (q >= 0 && q < cut) cut = q;
      if (frag >= 0 && frag < cut) cut = frag;
      if (cut < base.length) {
        base = base.substring(0, cut);
        if (base.endsWith('/')) base = base.substring(0, base.length - 1);
      }
      if (base.codeUnits.any((c) => c > 127 || c == 32)) {
        final schemeEnd = base.indexOf('://') + 3;
        final pathStart = base.indexOf('/', schemeEnd);
        if (pathStart >= 0) {
          final head = base.substring(0, pathStart);
          final encodedPath = base
              .substring(pathStart)
              .split('/')
              .map((seg) =>
                  seg.isEmpty ? seg : Uri.encodeComponent(seg))
              .join('/');
          base = '$head$encodedPath';
        } else {
          base = base.replaceAll(' ', '%20');
        }
      }
      return Uri.parse('$base/$method');
    }
    if (!api.startsWith('/')) api = '/$api';
    final encoded = api
        .split('/')
        .map((seg) => seg.isEmpty ? seg : Uri.encodeComponent(seg))
        .join('/');
    return Uri.parse('$_base$encoded/$method');
  }

  /// 统一 POST /spider/{key}/{type}/{method}，body JSON。
  Future<dynamic> post(
    Site site,
    String method,
    Map<String, dynamic> body, {
    Duration? timeout,
  }) async {
    // R76：search/detail/play/home/category 全经此统一入口，
    // 连接被拒统一走宿主自愈重试（绝对 api 子集站除外）。
    final healable =
        !site.api.startsWith('http://') && !site.api.startsWith('https://');
    // R117：站点 ext 此前只给 PY/JS 子集，猫源蜘蛛拿不到。
    // TG搜 类站的频道/规则配置常在 ext 里，缺了就搜空。
    // body 无 ext 且站点 ext 非空时原样透传（字符串形态）。
    if (site.ext.isNotEmpty && !body.containsKey('ext')) {
      body = {...body, 'ext': site.ext};
    }
    final resp = await _sendWithHeal(
      () => _client
          .post(
            _spiderUri(site, method),
            headers: {'content-type': 'application/json; charset=utf-8'},
            body: jsonEncode(body),
          )
          .timeout(timeout ?? AppConfig.detailTimeout),
      healable: healable,
      context: 'spider-$method',
    );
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

  /// R117：搜索空结果时拉源 Worker 出站摘要一轮定性：
  /// 没请求=源没发/配置缺失；t.me 非 200 或字节极小=被拦；
  /// 200 大字节仍空=源解析/关键词形态问题。
  Future<void> _logOutbound(Site site, int sinceMs) async {
    final list = await manager.outboundSince(sinceMs);
    if (list.isEmpty) {
      AppLogger.instance.info(
        '[stage=engine-outbound] site=${site.name} count=0 '
        'note=no-outbound-request',
        screen: '搜索',
        operation: 'engine-outbound',
      );
      return;
    }
    // R118: 全局搜时 62 个源共用一个 Worker,出站记录混在一起,
    // TG搜 的 t.me 请求会被刷掉。Telegram 域单独拎出来排前面并计数:
    // tg=0 说明源根本没请求 t.me(配置/ext 问题),tg>0 看状态与字节定性。
    bool isTg(Map<String, dynamic> r) {
      final h = '${r['host']}';
      return h == 't.me' ||
          h == 'telegram.me' ||
          h == 'telegram.org' ||
          h.endsWith('.telegram.org');
    }

    final tg = list.where(isTg).toList();
    final other = list.where((r) => !isTg(r)).toList();
    final shown = <Map<String, dynamic>>[
      ...tg.take(10),
      ...other.take(5),
    ];
    final summary = shown
        .map((r) => '${r['host']}/${r['pathCat']} ${r['method']} '
            'status=${r['status']} bytes=${r['bytes']} '
            'ua=${r['hasUA']}${r['uaAdded'] == true ? '+added' : ''} '
            'cookie=${r['hasCookie']} via=${r['via']} ms=${r['ms']}'
            '${(r['hop'] as num? ?? 0) > 0 ? ' hop=${r['hop']}' : ''}'
            '${r['err'] != null ? ' err=${r['err']}' : ''}'
            '${r['locScheme'] != null ? ' loc=${r['locScheme']}:${r['locAction']}' : ''}'
            '${r['locHost'] != null ? '->${r['locHost']}/${r['locPathCat']}' : ''}')
        .join(' | ');
    AppLogger.instance.info(
      '[stage=engine-outbound] site=${site.name} '
      'count=${list.length} tg=${tg.length} other=${other.length} '
      '$summary',
      screen: '搜索',
      operation: 'engine-outbound',
    );
  }

  /// 搜索：POST /spider/{key}/{type}/search {kw,wd,key}。
  /// 猫源生态不同版本分别读取 body.wd / body.key / body.kw，三者同时携带以兼容。
  Future<List<VideoItem>> search(Site site, String keyword) async {
    // R115：引擎搜索日志（站名/关键词长度/请求类别/
    // 状态/条数/空原因），不记完整带参 URL/cookie。
    final searchStartMs = DateTime.now().millisecondsSinceEpoch;
    final apiCat = _apiCategory(site.api);
    String hostCat;
    try {
      hostCat = _spiderUri(site, 'search').host;
    } catch (_) {
      hostCat = 'invalid-uri';
    }
    void logSearch(String status, int count, String emptyReason) {
      AppLogger.instance.info(
        '[stage=engine-search] site=${site.name} '
        'kwLen=${keyword.length} apiCat=$apiCat '
        'host=$hostCat pathCat=spider-search '
        'status=$status count=$count '
        'emptyReason=$emptyReason',
        screen: '搜索',
        operation: 'engine-search',
      );
    }

    // R28：PY 源走 Python 桥（运行时不可用时桥抛明确错误，收集器只弃该源）。
    if (site.isPython) {
      try {
        final items = await _python.search(site, keyword);
        logSearch('py-ok', items.length,
            items.isEmpty ? 'py-empty' : 'none');
        return items;
      } catch (e) {
        logSearch('py-error', 0, 'error:${e.runtimeType}');
        rethrow;
      }
    }
    final dynamic data;
    try {
      data = await post(
          site,
          'search',
          {
            'kw': keyword,
            'wd': keyword,
            'key': keyword,
          },
          timeout: AppConfig.searchTimeout);
    } catch (e) {
      final msg = e.toString();
      // R173：引擎已停止时全池同因失败，不逐站打 engine-search。
      if (!msg.contains('引擎已停止')) {
        logSearch('error', 0,
            msg.contains('Invalid URL')
                ? 'invalid-url apiCat=$apiCat host=$hostCat'
                : 'error:${e.runtimeType}');
      }
      rethrow;
    }
    // R116：返回形态兼容放宽——顶层直接是 List、list/data/
    // result/results/items 任一字段、data 再嵌一层 list，
    // 盘搜类蜘蛛常见后几种；此前只认 data['list']，形态不符
    // 即整站返回空且无报错（TG搜 全局搜空的嫌疑之一）。
    List<dynamic>? rawList;
    var listKey = 'none';
    if (data is List) {
      rawList = data;
      listKey = 'top-list';
    } else if (data is Map) {
      for (final k in const ['list', 'data', 'result', 'results', 'items']) {
        final v = data[k];
        if (v is List) {
          rawList = v;
          listKey = k;
          break;
        }
        if (v is Map) {
          for (final k2 in const ['list', 'result', 'results', 'items']) {
            if (v[k2] is List) {
              rawList = v[k2] as List<dynamic>;
              listKey = '$k.$k2';
              break;
            }
          }
          if (rawList != null) break;
        }
      }
    }
    if (rawList == null) {
      final topKeys = data is Map
          ? data.keys.map((e) => e.toString()).take(12).join(',')
          : data.runtimeType.toString();
      logSearch('200', 0, 'no-list topKeys=$topKeys');
      await _logOutbound(site, searchStartMs);
      return const [];
    }
    final list = rawList;
    // 条目可能是 Map<dynamic,dynamic>（嵌套解码），统一转
    // Map<String,dynamic> 再解析，不因泛型不符整条丢弃。
    final items = list
        .whereType<Map>()
        .map((m) => VideoItem.fromJson(
            m.map((k, v) => MapEntry(k.toString(), v))))
        // R116：只丢真正无 id 且无名的条目；盘搜条目常只有
        // 链接 id 或只有文件名，此前 title 为空即丢过严。
        .where((it) => it.title.isNotEmpty || it.id.isNotEmpty)
        .toList();
    final firstKeys = list.whereType<Map>().isEmpty
        ? 'none'
        : list
            .whereType<Map>()
            .first
            .keys
            .map((e) => e.toString())
            .take(12)
            .join(',');
    logSearch(
        '200',
        items.length,
        'listKey=$listKey raw=${list.length} firstKeys=$firstKeys'
        '${items.isEmpty ? (list.isEmpty ? ' list-empty' : ' all-filtered') : ''}');
    if (items.isEmpty) await _logOutbound(site, searchStartMs);
    return items;
  }

  /// R76：蜘蛛首页：POST /spider/{key}/{type}/home {filter}。
  ///
  /// 此前 CatFlix 只调 search/detail/play，从不调 home/category——
  /// 浏览型蜘蛛（源自带「直播」站的频道分组、「Apple Music」站的
  /// 榜单/歌单）因此没有任何入口，平台表点站只能落到通用搜索。
  /// 返回 {class:[{type_id,type_name}], list:[vod...]} 为主流
  /// 形态，解析宽容兼容 id/name、tid/title 字段别名。每次调用
  /// 记一条形态摘要日志（只记顶层键/计数/首条键名，不记内容），
  /// 真机一轮即可定性该站真实返回形态。
  Future<SiteHomeResult> home(Site site) async {
    final dynamic data;
    if (site.isPython) {
      data = await _python.home(site);
    } else {
      data = await post(site, 'home', {'filter': true},
          timeout: AppConfig.searchTimeout);
    }
    AppLogger.instance.info(
      '蜘蛛 home 形态[stage=spider-home] siteKey=${site.key} '
      'kind=${site.kind.name} ${_shapeSummary(data)}',
      screen: '蜘蛛',
      operation: 'home',
    );
    return parseHome(site, data);
  }

  /// R76：蜘蛛分类列表：POST /spider/{key}/{type}/category。
  /// body 超集携带 id/tid/page/filter/extend（各版本蜘蛛读的
  /// 字段不一，与 search 的 kw/wd/key 超集同一口径）。
  Future<SiteCategoryResult> category(Site site, String tid,
      {int page = 1}) async {
    final dynamic data;
    if (site.isPython) {
      data = await _python.category(site, tid, page: '$page');
    } else {
      data = await post(
          site,
          'category',
          {
            'id': tid,
            'tid': tid,
            'page': page,
            'filter': true,
            'extend': <String, dynamic>{},
          },
          timeout: AppConfig.searchTimeout);
    }
    AppLogger.instance.info(
      '蜘蛛 category 形态[stage=spider-category] siteKey=${site.key} '
      'kind=${site.kind.name} page=$page ${_shapeSummary(data)}',
      screen: '蜘蛛',
      operation: 'category',
    );
    return parseCategory(site, data, page: page);
  }

  /// R76：响应形态摘要（结构定性用）：顶层键名、class/list 计数、
  /// 首条 list/class 的键名。只记结构，绝不记条目内容/URL/凭据。
  static String _shapeSummary(dynamic data) {
    if (data is! Map) return 'shape=${data.runtimeType}';
    final topKeys = data.keys.map((k) => k.toString()).join(',');
    String countAndKeys(String field) {
      final raw = data[field];
      if (raw is! List) return '$field=${raw == null ? 'absent' : raw.runtimeType}';
      var firstKeys = '';
      for (final item in raw) {
        if (item is Map) {
          firstKeys = item.keys.map((k) => k.toString()).join(',');
          break;
        }
      }
      return '$field=${raw.length} firstKeys=[$firstKeys]';
    }

    return 'topKeys=[$topKeys] ${countAndKeys('class')} '
        '${countAndKeys('list')}';
  }

  /// R122：home/category 响应解包——与 R116 搜索同口径放宽：
  /// 顶层 Map，或 data/result 再嵌一层 Map。旧版只认顶层
  /// class/list，形态不符即整站分类为空、打开空白。
  static Map? _unwrapMap(dynamic data) {
    if (data is! Map) return null;
    bool hasPayload(Map m) =>
        m['class'] is List ||
        m['classes'] is List ||
        m['types'] is List ||
        m['categories'] is List ||
        m['list'] is List ||
        m['items'] is List ||
        m['results'] is List;
    if (hasPayload(data)) return data;
    for (final k in const ['data', 'result']) {
      final v = data[k];
      if (v is Map && hasPayload(v)) return v;
    }
    return data;
  }

  /// R76：home JSON -> 分类 + 首页列表。条目预填 siteKey/角标，
  /// 调用方（直播页/详情）可直接按本站条目走 detail→play。
  /// R122：分类字段别名放宽（class/classes/types/categories，
  /// 项内 type_id/id/tid/value + type_name/name/title/label）；
  /// type_id 为数字 0 时 toString 为 "0" 仍是合法分类，不丢。
  static SiteHomeResult parseHome(Site site, dynamic data) {
    final map = _unwrapMap(data);
    if (map == null) return const SiteHomeResult();
    final classes = <SiteClass>[];
    dynamic rawClass;
    for (final k in const ['class', 'classes', 'types', 'categories']) {
      if (map[k] is List) {
        rawClass = map[k];
        break;
      }
    }
    if (rawClass is List) {
      for (final item in rawClass) {
        if (item is! Map) continue;
        final id = (item['type_id'] ??
                item['id'] ??
                item['tid'] ??
                item['value'] ??
                '')
            .toString()
            .trim();
        final name = (item['type_name'] ??
                item['name'] ??
                item['title'] ??
                item['label'] ??
                '')
            .toString()
            .trim();
        if (id.isEmpty || name.isEmpty) continue;
        if (classes.any((c) => c.typeId == id)) continue;
        classes.add(SiteClass(typeId: id, typeName: name));
      }
    }
    return SiteHomeResult(
      classes: List<SiteClass>.unmodifiable(classes),
      list: _parseVodList(site, _rawListOf(map)),
    );
  }

  /// R122：列表字段别名（list/items/results/data 任一为 List）。
  static dynamic _rawListOf(Map map) {
    for (final k in const ['list', 'items', 'results', 'data']) {
      if (map[k] is List) return map[k];
    }
    return null;
  }

  /// R76：category JSON -> 一页条目 + 分页（page/pagecount 宽容
  /// 解析，缺失按单页处理，不编造总页数）。
  /// R122：顶层直接是 List 时整表即一页（单页口径）。
  static SiteCategoryResult parseCategory(Site site, dynamic data,
      {int page = 1}) {
    if (data is List) {
      return SiteCategoryResult(
          list: _parseVodList(site, data), page: page, pageCount: page);
    }
    final map = _unwrapMap(data);
    if (map == null) return SiteCategoryResult(page: page);
    int parseInt(dynamic raw, int fallback) =>
        int.tryParse((raw ?? '').toString()) ?? fallback;
    return SiteCategoryResult(
      list: _parseVodList(site, _rawListOf(map)),
      page: parseInt(map['page'], page),
      pageCount: parseInt(
          map['pagecount'] ?? map['pageCount'] ?? map['totalPage'], page),
    );
  }

  static List<VideoItem> _parseVodList(Site site, dynamic raw) {
    if (raw is! List) return const <VideoItem>[];
    // R122：条目可能是 Map<dynamic,dynamic>（嵌套解码），统一
    // 转 Map<String,dynamic> 再解析（与 R116 搜索同口径），
    // 旧版 whereType<Map<String,dynamic>> 会整条丢弃。
    // 过滤与搜索一致：只丢无 id 且无名的条目。
    return raw
        .whereType<Map>()
        .map((m) => VideoItem.fromJson(
            m.map((k, v) => MapEntry(k.toString(), v)),
            siteKey: site.key,
            categoryPrefix: site.categoryPrefix))
        .where((it) => it.title.isNotEmpty || it.id.isNotEmpty)
        .toList(growable: false);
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
