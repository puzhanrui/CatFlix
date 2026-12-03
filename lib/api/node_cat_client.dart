import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/models/play_result.dart';
import '../core/models/site.dart';
import '../core/models/video_item.dart';
import '../engine/source_manager.dart';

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
  const DetailEpisode({required this.name, required this.token, required this.index});
  final String name;
  final String token;
  final int index;
}

/// 影片详情聚合（R14）：一次 detail 同时产出元信息与播放线路。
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
    this.lines = const <DetailLine>[],
  });

  final String title;
  final String pic;
  final String year;
  final String area;
  final String actor;
  final String director;
  final String content;
  final String remarks;
  final List<DetailLine> lines;

  bool get hasLines => lines.isNotEmpty;
}

/// 猫源业务客户端（N01-S08 数据入口）。
///
/// 所有请求 URL 都基于 SourceManager.activePort（动态端口唯一真相源），
/// 任何方法不得缓存旧端口（架构 §9）。
class NodeCatClient {
  NodeCatClient({http.Client? client, required this.manager})
      : _client = client ?? http.Client();

  final http.Client _client;
  final SourceManager manager;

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
      throw HttpFailure('HTTP ${resp.statusCode}');
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is Map && decoded['message'] != null && decoded['list'] == null && decoded['url'] == null) {
      // Fastify 404/路由错误：{"message":"Route ... not found"}，只弃该源。
      throw HttpFailure(decoded['message'].toString());
    }
    return decoded;
  }

  /// 搜索：POST /spider/{key}/{type}/search {kw,wd,key}。
  /// 猫源生态不同版本分别读取 body.wd / body.key / body.kw，三者同时携带以兼容。
  Future<List<VideoItem>> search(Site site, String keyword) async {
    final data = await post(site, 'search', {
      'kw': keyword,
      'wd': keyword,
      'key': keyword,
    }, timeout: AppConfig.searchTimeout);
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
  Future<Map<String, dynamic>?> detail(Site site, String id) async {
    final data = await post(site, 'detail', {'id': id}, timeout: AppConfig.detailTimeout);
    return data is Map<String, dynamic> ? data : null;
  }

  /// 一次 detail 同时产出元信息 + 线路（R14 详情页，避免元信息与线路各请求一次）。
  Future<VideoDetailInfo?> fetchDetailInfo(Site site, String id) async {
    final data = await detail(site, id);
    if (data == null) return null;
    return parseDetailInfo(data);
  }

  /// 兼容 detail.list[0]（实测主流）或顶层的字段取出。
  static Map<String, dynamic> _detailRecord(Map<String, dynamic> data) {
    final list = data['list'];
    if (list is List && list.isNotEmpty) {
      final first = list.first;
      if (first is Map<String, dynamic>) return first;
      if (first is Map) return first.cast<String, dynamic>();
    }
    return data;
  }

  /// 纯解析：detail JSON -> VideoDetailInfo（元信息 + 每条线路的剧集列表）。
  ///
  /// 线路字段兼容 vod_play_from/play_from、vod_play_url/play_url；
  /// 每条线路 `$$$` 分隔，集用 `#`，每集 `集名$token`。
  static VideoDetailInfo parseDetailInfo(Map<String, dynamic> data) {
    final rec = _detailRecord(data);
    final rawFrom = (rec['vod_play_from'] ?? rec['play_from'] ?? '').toString();
    final rawUrl = (rec['vod_play_url'] ?? rec['play_url'] ?? '').toString();

    // raw string 中 $ 无需转义，分隔符为字面 "$$$"。
    final flags = rawFrom
        .split(r'$$$')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final blocks = rawUrl.split(r'$$$');
    final lines = <DetailLine>[];
    for (var i = 0; i < blocks.length && i < flags.length; i++) {
      final eps = blocks[i].split('#').where((s) => s.isNotEmpty).toList(growable: false);
      if (eps.isEmpty) continue;
      final episodes = <DetailEpisode>[];
      for (var j = 0; j < eps.length; j++) {
        final sep = eps[j].indexOf('\$');
        final name = sep >= 0 ? eps[j].substring(0, sep) : eps[j];
        final token = sep >= 0 ? eps[j].substring(sep + 1) : eps[j];
        if (token.isEmpty) continue;
        episodes.add(DetailEpisode(name: name, token: token, index: j));
      }
      if (episodes.isEmpty) continue;
      lines.add(DetailLine(
        flag: flags[i],
        name: episodes.first.name,
        token: episodes.first.token,
        line: i,
        episodes: List<DetailEpisode>.unmodifiable(episodes),
      ));
    }

    return VideoDetailInfo(
      title: (rec['vod_name'] ?? rec['name'] ?? '').toString(),
      pic: (rec['vod_pic'] ?? rec['pic'] ?? '').toString(),
      year: (rec['vod_year'] ?? rec['year'] ?? '').toString(),
      area: (rec['vod_area'] ?? rec['area'] ?? '').toString(),
      actor: (rec['vod_actor'] ?? rec['actor'] ?? '').toString(),
      director: (rec['vod_director'] ?? rec['director'] ?? '').toString(),
      content: (rec['vod_content'] ?? rec['content'] ?? '').toString(),
      remarks: (rec['vod_remarks'] ?? rec['remarks'] ?? '').toString(),
      lines: List<DetailLine>.unmodifiable(lines),
    );
  }

  /// 兼容旧调用：仅取线路（内部走一次 detail）。
  Future<List<DetailLine>> detailLines(Site site, String id) async {
    final info = await fetchDetailInfo(site, id);
    return info?.lines ?? const <DetailLine>[];
  }

  /// 播放：POST /spider/{key}/{type}/play {flag,id}（P04 多线路）。
  Future<List<PlayResult>> play(Site site, String flag, String id) async {
    final data = await post(site, 'play', {'flag': flag, 'id': id}, timeout: AppConfig.playTimeout);
    if (data is! Map) return const [];
    // 单条：{url,header,...}；多条：{urls:[...]} / {list:[...]}。
    if (data['url'] != null) return [PlayResult.fromJson(data.cast<String, dynamic>())];
    for (final key in const ['urls', 'list']) {
      final list = data[key];
      if (list is List) {
        return list
            .whereType<Map<String, dynamic>>()
            .map((m) => PlayResult.fromJson(m))
            .where((r) => r.url.isNotEmpty)
            .toList();
      }
    }
    return const [];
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
