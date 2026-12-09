import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/play_result.dart';
import '../core/models/site.dart';
import '../core/models/video_item.dart';
import '../data/subscription_script_cache.dart';
import '../engine/python_bridge.dart';
import 'node_cat_client.dart';

/// R28：PY 源文件落地缓存。
///
/// runner.py 按「本地文件路径」加载蜘蛛（_module(path)），所以远程 .py 地址
/// 必须先下载落盘——与 biecuile 宿主把源文件放进 BCL_PY_HOME 的做法一致。
/// 按 URL 的 md5 命名 {md5}.py，同一地址只下一次；只做字节落盘，不执行。
class PyFileStore {
  PyFileStore({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  final Map<String, String> _memo = <String, String>{};

  /// api 已经是本地绝对路径时直接用；http(s) 地址下载（或命中缓存）后回路径。
  Future<String> localPathFor(Site site) => localPathForUrl(site.api);

  Future<String> localPathForUrl(String api) async {
    final trimmed = api.trim();
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      return trimmed; // 已是本地路径（或相对包内路径），交给 runner 按路径加载。
    }
    final cached = _memo[trimmed];
    if (cached != null) return cached;
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/pysources');
    if (!await dir.exists()) await dir.create(recursive: true);
    final name = SubscriptionScriptCache.md5Hex(utf8.encode(trimmed));
    final file = File('${dir.path}/$name.py');
    if (!await file.exists()) {
      final resp = await _client
          .get(Uri.parse(trimmed))
          // R30：与 JS 源下载统一走 sourceDownloadTimeout(30s)，
          // 不再误用详情页的 detailTimeout(8s)（慢源 .py 必断）。
          .timeout(AppConfig.sourceDownloadTimeout);
      if (resp.statusCode != 200) {
        throw PythonCallException('PY 源文件下载失败 HTTP ${resp.statusCode}: $trimmed');
      }
      await file.writeAsBytes(resp.bodyBytes, flush: true);
    }
    _memo[trimmed] = file.path;
    return file.path;
  }

  /// R48：只查已落盘的缓存路径，绝不联网下载（冷启动恢复用：
  /// 远程 PY 源只有之前换源下载过才恢复，没缓存就跳过等用户
  /// 点卡片）。本地绝对路径存在即返回自身；http(s) 按与
  /// [localPathForUrl] 相同的 md5 命名查 pysources 目录。
  Future<String?> cachedLocalPathForUrl(String api) async {
    final trimmed = api.trim();
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      return await File(trimmed).exists() ? trimmed : null;
    }
    final support = await getApplicationSupportDirectory();
    final name = SubscriptionScriptCache.md5Hex(utf8.encode(trimmed));
    final file = File('${support.path}/pysources/$name.py');
    return await file.exists() ? file.path : null;
  }

  void dispose() => _client.close();
}

/// R28：PY 蜘蛛业务客户端，表面与 [NodeCatClient] 对齐（search/detail/play），
/// 供 NodeCatClient 在站点 [Site.isPython] 时派发，调用方无需感知引擎差异。
///
/// 参数编组严格对 runner.call 的 method 表：
///   home=[filter] homeVideo=[] category=[tid,page,filter,extend]
///   detail=[id] search=[关键词,quick,page] player=[flag,id,vipFlags]
/// 返回值是 runner 统一成的 TVBox JSON 文本，解析口径与 Node 路径完全一致
/// （detail 复用 [NodeCatClient.parseDetailInfo]，保证线路/资源卡片行为不变）。
class PythonSpiderClient {
  PythonSpiderClient({PythonBridge? bridge, PyFileStore? files})
      : _bridge = bridge ?? PythonBridge.instance,
        _files = files ?? PyFileStore();

  final PythonBridge _bridge;
  final PyFileStore _files;

  Future<dynamic> _callJson(Site site, String method, List<dynamic> args) async {
    try {
      final path = await _files.localPathFor(site);
      final text = await _bridge.callSpider(
        key: site.key,
        path: path,
        ext: site.ext,
        method: method,
        args: args,
      );
      if (text.isEmpty) return null;
      return jsonDecode(text);
    } catch (e) {
      // R49：PY 业务调用失败带 method 记日志（home/category/
      // search/detail/player 哪一步坏一目了然），原样上抛不吞。
      AppLogger.instance.error(
        'PY 调用失败[stage=python-$method] site=${site.name} '
        'key=${site.key} $e',
        screen: '订阅',
        operation: 'pythonCall',
      );
      rethrow;
    }
  }

  /// 首页分类（runner method=home）。
  Future<Map<String, dynamic>?> home(Site site, {bool filter = true}) async {
    final data = await _callJson(site, 'home', <dynamic>[filter]);
    return data is Map<String, dynamic> ? data : null;
  }

  /// 分类列表（runner method=category）。
  Future<Map<String, dynamic>?> category(
    Site site,
    String tid, {
    String page = '1',
    bool filter = true,
    Map<String, dynamic> extend = const {},
  }) async {
    final data = await _callJson(site, 'category', <dynamic>[tid, page, filter, extend]);
    return data is Map<String, dynamic> ? data : null;
  }

  /// 搜索：searchContent(关键词, quick=false, page='1')。
  Future<List<VideoItem>> search(Site site, String keyword) async {
    final data = await _callJson(site, 'search', <dynamic>[keyword, false, '1']);
    if (data is! Map) return const [];
    final list = data['list'];
    if (list is! List) return const [];
    return list
        .whereType<Map<String, dynamic>>()
        .map((m) => VideoItem.fromJson(m))
        .where((it) => it.title.isNotEmpty)
        .toList();
  }

  /// 详情原始 JSON：detailContent([id])。
  Future<Map<String, dynamic>?> detail(Site site, String id) async {
    final data = await _callJson(site, 'detail', <dynamic>[id]);
    return data is Map<String, dynamic> ? data : null;
  }

  /// 一次 detail 同时产出元信息 + 线路 + 资源卡片（解析与 Node 路径共用）。
  Future<VideoDetailInfo?> fetchDetailInfo(Site site, String id) async {
    final data = await detail(site, id);
    if (data == null) return null;
    return NodeCatClient.parseDetailInfo(data);
  }

  /// 播放：playerContent(flag, id, vipFlags=[])；返回口径同 NodeCatClient.play。
  Future<List<PlayResult>> play(Site site, String flag, String id) async {
    final data = await _callJson(site, 'player', <dynamic>[flag, id, <dynamic>[]]);
    // R42：统一兼容 url/urls/list/顶层 List，url 为空串时继续看
    // urls/list，并保留 parse/header 的非标准形状。
    return PlayResult.listFromResponse(data);
  }

  void dispose() => _files.dispose();
}
