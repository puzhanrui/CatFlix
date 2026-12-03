import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/models/play_result.dart';
import '../core/models/site.dart';
import '../core/models/video_item.dart';
import '../engine/source_manager.dart';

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
