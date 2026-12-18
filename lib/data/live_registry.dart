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
///
/// R55：同一份持久化 JSON（live.current.v1）新增 composition
/// 字段（见 [SourceComposition]）——上次成功构建的源构成计数与
/// 启用站名。冷启动恢复尚未完成/失败时，首页直播胶囊可凭
/// 「构成已知且含直播」保底显示（点进直播页重新拉取构成），
/// 不再因 registry sources 暂时为空而整颗消失。构成所属条目
/// 与持久化 active 条目不一致时整体失效清空（见
/// [LiveRegistry.invalidateIfMismatch]），绝不拿旧源的直播
/// 入口冒充当前源。

/// R55：一次成功构建的源构成快照（随 live.current.v1 持久化）。
///
/// 计数口径：[total] = 配置 sites[] 总数（直给源为其站点数，
/// 直播直给源为 0）；[py]/[js] = 已启用（验活通过）的 PY/JS
/// 站数（JS 引擎源为其全部站点数）；[live] = 可用直播列表源
/// 数（与 registry sources 同口径，不含被过滤的 jar 直播）；
/// [jar] = 被过滤的 jar/csp 点播站数，[jarLive] = 被过滤的
/// jar 直播数；[api] = type 0/1 采集 API 站数；[other] = 其余
/// 未归类站数。[enabledNames] = 已启用站点名（封顶保存，见
/// 调用方截断）。[fetchedAt] = 构成构建时刻 epoch ms。
/// [known] = 本快照来自一次真实构建；老数据无 composition
/// 字段时整体为 null（未知），不伪造 known=false 的空构成。
class SourceComposition {
  const SourceComposition({
    required this.total,
    required this.py,
    required this.js,
    required this.live,
    required this.jar,
    required this.api,
    required this.other,
    this.jarLive = 0,
    this.enabledNames = const <String>[],
    required this.fetchedAt,
    this.known = true,
  });

  final int total;
  final int py;
  final int js;
  final int live;
  final int jar;
  final int api;
  final int other;
  final int jarLive;
  final List<String> enabledNames;
  final int fetchedAt;
  final bool known;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'total': total,
        'py': py,
        'js': js,
        'live': live,
        'jar': jar,
        'api': api,
        'other': other,
        'jarLive': jarLive,
        'enabledNames': enabledNames,
        'fetchedAt': fetchedAt,
        'known': known,
      };

  /// 宽容解析：字段缺失/类型不对按 0/空处理；顶层不是 Map
  /// 返回 null（未知构成，调用方按无缓存处理）。
  static SourceComposition? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    int count(String key) => (m[key] as num?)?.toInt() ?? 0;
    final rawNames = m['enabledNames'];
    return SourceComposition(
      total: count('total'),
      py: count('py'),
      js: count('js'),
      live: count('live'),
      jar: count('jar'),
      api: count('api'),
      other: count('other'),
      jarLive: count('jarLive'),
      enabledNames: <String>[
        if (rawNames is List)
          for (final n in rawNames) n.toString(),
      ],
      fetchedAt: count('fetchedAt'),
      known: m['known'] == true,
    );
  }

  /// 日志用一行摘要（构成统计/恢复日志共用口径）。
  String get summary =>
      'total=$total py=$py js=$js live=$live jar=$jar api=$api '
      'other=$other jarLive=$jarLive known=$known '
      'enabled=${enabledNames.join('/')}';
}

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

  /// R55：上次成功构建的构成快照（null = 未知，如 R54 老数据
  /// 无 composition 字段、或构成已失效清空）。
  SourceComposition? _composition;

  String get entryId => _entryId;
  String get entryName => _entryName;
  List<LiveSourceEntry> get sources => List.unmodifiable(_sources);
  int get jarLiveCount => _jarLiveCount;
  List<String> get jarLiveNames => List.unmodifiable(_jarLiveNames);
  bool get hasLive => _sources.isNotEmpty;
  SourceComposition? get composition => _composition;

  /// R55：构成缓存已知且含可用直播（冷启动恢复未完成/失败、
  /// sources 暂时为空时首页胶囊的保底依据）。
  bool get hasKnownLiveComposition =>
      _composition != null && _composition!.known && _composition!.live > 0;

  /// R55：首页直播胶囊是否显示——registry 有可用直播照旧显示；
  /// sources 空但构成缓存已知含直播时也显示（点进直播页可
  /// 重新拉取构成，见 live_page 空态）。构成与 active 条目
  /// 不一致时已在冷启动校验中整体清空，不会走到这里误显。
  bool get showLivePill => hasLive || hasKnownLiveComposition;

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
      // R55：构成快照还原（R54 老数据无此字段 → null 未知）。
      _composition = SourceComposition.fromJson(decoded['composition']);
      AppLogger.instance.info(
        '直播构成已恢复[stage=live-restore] entry=$_entryName '
        'entryId=$_entryId sources=${_sources.length} '
        'jarLive=$_jarLiveCount '
        'composition=${_composition?.summary ?? '未知（无缓存）'}',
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
  /// R55：[composition] 为本次构建的构成快照；不传即清空旧
  /// 快照——旧构成属于上一个条目，绝不残留冒充新源（各换源
  /// 路径现都传入自己的真实构成，见 source_swapper/main）。
  Future<void> replaceForEntry({
    required String entryId,
    required String entryName,
    required LiveExtract extract,
    List<String> extraWorkerIds = const <String>[],
    SourceComposition? composition,
  }) async {
    final oldWorkers = _extraWorkerIds;
    _entryId = entryId;
    _entryName = entryName;
    // R126：独立服务订阅源不随换源消失（服务常驻本地，
    // 与当前猫源构成无关），合并保留在列表末尾。
    final serviceSources =
        _sources.where((s) => s.origin == 'service').toList();
    _sources = <LiveSourceEntry>[
      ...extract.sources,
      ...serviceSources.where(
          (s) => !extract.sources.any((e) => e.url == s.url)),
    ];
    _jarLiveCount = extract.jarLiveCount;
    _jarLiveNames = extract.jarLiveNames;
    _extraWorkerIds = extraWorkerIds;
    _composition = composition;
    _channelCache.clear();
    notifyListeners();
    AppLogger.instance.info(
      '直播构成已更新[stage=live] entry=$entryName entryId=$entryId '
      'sources=${_sources.length} '
      'names=${_sources.map((s) => s.name).join('/')} '
      'jarLive=$_jarLiveCount'
      '${_jarLiveNames.isEmpty ? '' : '(${_jarLiveNames.join('/')})'} '
      'jsWorkers=${extraWorkerIds.length} '
      'composition=${composition?.summary ?? '未知'}',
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

  /// R55：冷启动校验——持久化构成所属条目与当前 active 条目
  /// 不一致时整体失效清空（内存 + 落盘 + 卸载子集 Worker），
  /// 首页胶囊不误显旧源直播。二选一口径选「清空」而非仅标记
  /// 未知：sources 本身就是旧源的，留着只会误导；构成缓存
  /// 保底（showLivePill）只对同条目有效。构成为空（从未换源）
  /// 或一致时无操作。返回是否发生了失效清空。
  Future<bool> invalidateIfMismatch(String activeEntryId) async {
    if (_entryId.isEmpty || _entryId == activeEntryId) return false;
    AppLogger.instance.warn(
      '直播构成与当前源不一致，已失效清空[stage=live-mismatch] '
      'registryEntry=$_entryName($_entryId) activeEntryId=$activeEntryId '
      'sources=${_sources.length} '
      'composition=${_composition?.summary ?? '未知'}',
      screen: '直播',
      operation: 'validate',
    );
    await _clearAll();
    return true;
  }

  /// R55：删除条目时若删的正是构成所属条目，清空构成（资源页
  /// 删除处调用），不留已删源的直播入口/构成缓存。
  Future<void> clearForDeletedEntry(String deletedEntryId) async {
    if (_entryId.isEmpty || _entryId != deletedEntryId) return;
    AppLogger.instance.info(
      '已删条目为直播构成所属源，清空构成[stage=live-delete] '
      'entry=$_entryName($_entryId)',
      screen: '直播',
      operation: 'delete',
    );
    await _clearAll();
  }

  /// 整体清空构成（内存 + 落盘 + 卸载子集 JS Worker）。
  /// R129：独立服务订阅源不随构成清空消失（与
  /// replaceForEntry 同口径）——此前删构成所属条目/
  /// 构成与 active 不一致时 _clearAll 把已添加的服务
  /// 订阅一并清掉，dong 反馈「已添加到直播订阅列表
  /// 没有添加成功」。
  Future<void> _clearAll() async {
    final oldWorkers = _extraWorkerIds;
    _entryId = '';
    _entryName = '';
    _sources =
        _sources.where((s) => s.origin == 'service').toList();
    _jarLiveCount = 0;
    _jarLiveNames = const <String>[];
    _extraWorkerIds = const <String>[];
    _composition = null;
    _channelCache.clear();
    notifyListeners();
    for (final id in oldWorkers) {
      await AppRuntime.instance.manager.unloadExtraWorker(id);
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
          // R55：构成快照同 JSON 落盘（无快照时不写字段，
          // 老版本读到多出的键自动忽略，双向兼容）。
          if (_composition != null) 'composition': _composition!.toJson(),
        }),
      );
    } catch (e) {
      AppLogger.instance.warn('直播构成持久化失败[stage=live-persist]: $e',
          screen: '直播', operation: 'persist');
    }
  }

  /// R126：服务页一键添加订阅地址：同名服务源更新地址
  /// （端口重启会变），不重复加；不动当前源构成快照。
  Future<void> addOrUpdateServiceSource(LiveSourceEntry source) async {
    final next = <LiveSourceEntry>[
      for (final s in _sources)
        if (!(s.origin == 'service' && s.name == source.name)) s,
      source,
    ];
    _sources = next;
    _channelCache.remove(source.url);
    notifyListeners();
    await _persist();
  }

  /// R126：删除服务时同步移除其直播订阅源。
  Future<void> removeServiceSource(String name) async {
    final next = _sources
        .where((s) => !(s.origin == 'service' && s.name == name))
        .toList();
    if (next.length == _sources.length) return;
    _sources = next;
    notifyListeners();
    await _persist();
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
      'groups=${channels.map((c) => c.group).toSet().length} '
      // R77 回放增补：catchup 支持数/总数定性（ysp-live 等
      // 无 catchup 声明的源为 0，UI 不画回看胶囊）。
      'catchup=${channels.where((c) => c.hasCatchup).length}'
      '/${channels.length}',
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
