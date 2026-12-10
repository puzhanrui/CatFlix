import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../api/douban_service.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/live_source.dart';
import '../engine/runtime.dart';

/// R54：当前源的直播构成注册表（单例，ChangeNotifier）。
///
/// 真相源口径：直播构成随「换源成功」整体替换——JSON 配置换源
/// （含 jar 子集、spider JS/PY 部署）带出配置里的 lives 提取结果；
/// 直给 .js/.md5/.py 换源时以 JS /config 的 video.lives 提取结果
/// 为准（无则清空，绝不残留上一个源的直播入口）；用户直加的
/// m3u/txt 列表地址换源即登记为单一直播源。换源失败不触碰本表，
/// 当前源直播入口保持不变（与站点清单同一回滚语义）。
///
/// 持久化：构成（entryId/源名/列表源/jar 计数）落 SharedPreferences，
/// 冷启动 load() 后首页直播胶囊立即可见，不等源恢复完成；频道
/// 列表本身不落盘，进直播页时按需拉取（内存缓存，同源重复进入
/// 不重复拉，手动刷新可强制重拉）。
///
/// 同时持有子集 JS 站的额外 Worker id（见 subset_js_deployer）：
/// 换源成功替换构成时先卸载旧 Worker，防 Node worker 泄漏与
/// 旧站端口被继续派发。冷启动不恢复 JS 子集 Worker（端口进程
/// 内有效，杀进程即失效；用户点卡片重新换源即重建，见说明）。
class LiveRegistry extends ChangeNotifier {
  LiveRegistry._();

  static final LiveRegistry instance = LiveRegistry._();

  static const String _prefsKey = 'live.current.v1';

  String _entryId = '';
  String _entryName = '';
  List<LiveSourceEntry> _sources = const <LiveSourceEntry>[];
  int _jarLiveCount = 0;
  List<String> _jarLiveNames = const <String>[];
  List<String> _extraWorkerIds = const <String>[];

  String get entryId => _entryId;
  String get entryName => _entryName;
  List<LiveSourceEntry> get sources => List.unmodifiable(_sources);
  int get jarLiveCount => _jarLiveCount;
  List<String> get jarLiveNames => List.unmodifiable(_jarLiveNames);
  bool get hasLive => _sources.isNotEmpty;

  /// 频道列表内存缓存：key = 列表地址，值 = 解析结果。
  final Map<String, List<LiveChannel>> _channelCache =
      <String, List<LiveChannel>>{};

  /// 冷启动恢复持久化的直播构成。读不到/损坏只留空态，绝不阻塞启动。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      _entryId = (decoded['entryId'] ?? '').toString();
      _entryName = (decoded['entryName'] ?? '').toString();
      final rawSources = decoded['sources'];
      _sources = <LiveSourceEntry>[
        if (rawSources is List)
          for (final s in rawSources)
            if (s is Map)
              LiveSourceEntry.fromJson(Map<String, dynamic>.from(s)),
      ].where((s) => s.url.isNotEmpty).toList();
      _jarLiveCount = (decoded['jarLiveCount'] as num?)?.toInt() ?? 0;
      final rawNames = decoded['jarLiveNames'];
      _jarLiveNames = <String>[
        if (rawNames is List)
          for (final n in rawNames) n.toString(),
      ];
      AppLogger.instance.info(
        '直播构成已恢复[stage=live-restore] entry=$_entryName '
        'sources=${_sources.length} jarLive=$_jarLiveCount',
        screen: '直播',
        operation: 'restore',
      );
      notifyListeners();
    } catch (e) {
      AppLogger.instance.warn('直播构成恢复失败[stage=live-restore]: $e',
          screen: '直播', operation: 'restore');
    }
  }

  /// 换源成功后整体替换直播构成并持久化。[extraWorkerIds] 为本次
  /// 子集部署的 JS 站 Worker（无则空）；旧 Worker 在此卸载。
  Future<void> replaceForEntry({
    required String entryId,
    required String entryName,
    required LiveExtract extract,
    List<String> extraWorkerIds = const <String>[],
  }) async {
    final oldWorkers = _extraWorkerIds;
    _entryId = entryId;
    _entryName = entryName;
    _sources = extract.sources;
    _jarLiveCount = extract.jarLiveCount;
    _jarLiveNames = extract.jarLiveNames;
    _extraWorkerIds = extraWorkerIds;
    _channelCache.clear();
    notifyListeners();
    AppLogger.instance.info(
      '直播构成已更新[stage=live] entry=$entryName '
      'sources=${_sources.length} '
      'names=${_sources.map((s) => s.name).join('/')} '
      'jarLive=$_jarLiveCount'
      '${_jarLiveNames.isEmpty ? '' : '(${_jarLiveNames.join('/')})'} '
      'jsWorkers=${extraWorkerIds.length}',
      screen: '直播',
      operation: 'replace',
    );
    for (final id in oldWorkers) {
      if (!extraWorkerIds.contains(id)) {
        await AppRuntime.instance.manager.unloadExtraWorker(id);
      }
    }
    await _persist();
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode(<String, dynamic>{
          'entryId': _entryId,
          'entryName': _entryName,
          'sources': _sources.map((s) => s.toJson()).toList(),
          'jarLiveCount': _jarLiveCount,
          'jarLiveNames': _jarLiveNames,
        }),
      );
    } catch (e) {
      AppLogger.instance.warn('直播构成持久化失败[stage=live-persist]: $e',
          screen: '直播', operation: 'persist');
    }
  }

  /// 拉取并解析一个直播源的频道列表。内存缓存命中直接返回
  /// （[force] 时重拉）；失败抛带 stage 的字符串错误，UI 原样展示。
  /// 请求头：条目自带优先，缺 UA 时补现有 iPhone UA 约定
  /// （DoubanService.userAgent，与全局 HttpOverrides 同一串）。
  Future<List<LiveChannel>> fetchChannels(
    LiveSourceEntry source, {
    bool force = false,
  }) async {
    final cached = _channelCache[source.url];
    if (!force && cached != null) {
      AppLogger.instance.info(
        '频道列表缓存命中[stage=live-cache] name=${source.name} '
        'channels=${cached.length}',
        screen: '直播',
        operation: 'fetchChannels',
      );
      return cached;
    }
    final headers = <String, String>{...source.requestHeaders};
    headers.putIfAbsent('User-Agent', () => DoubanService.userAgent);
    String text;
    final isRemote = source.url.startsWith('http://') ||
        source.url.startsWith('https://');
    try {
      if (isRemote) {
        final resp = await http
            .get(Uri.parse(source.url), headers: headers)
            .timeout(AppConfig.sourceDownloadTimeout);
        if (resp.statusCode != 200) {
          throw '频道列表下载失败[stage=live-fetch] HTTP ${resp.statusCode}';
        }
        text = utf8.decode(resp.bodyBytes, allowMalformed: true);
      } else {
        // 本地配置的兄弟列表文件（绝对路径）。
        final file = File(source.url);
        if (!await file.exists()) {
          throw '频道列表文件不存在[stage=live-fetch]（本地配置未带上该文件）';
        }
        text = await file.readAsString();
      }
    } on String {
      rethrow;
    } catch (e) {
      throw '频道列表拉取失败[stage=live-fetch]：$e';
    }
    final channels = parseLivePlaylist(text);
    AppLogger.instance.info(
      '频道列表解析完成[stage=live-parse] name=${source.name} '
      'bytes=${text.length} channels=${channels.length} '
      'groups=${channels.map((c) => c.group).toSet().length}',
      screen: '直播',
      operation: 'fetchChannels',
    );
    if (channels.isEmpty) {
      throw '该直播源没有解析出频道[stage=live-parse]'
          '（列表为空或格式不支持，内容 ${text.length} 字符）';
    }
    _channelCache[source.url] = channels;
    return channels;
  }
}
