import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../api/node_cat_client.dart';
import '../../core/app_toast.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/live_source.dart';
import '../../core/models/play_result.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/live_registry.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../engine/python_service_source.dart';
import '../../engine/runtime.dart';
import '../subscribe/source_swapper.dart';
import '../../player/play_url_guard.dart';
import '../../player/player_session.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../player/player_page.dart';

/// R54：直播频道列表页（biecuile 风格：黑底、毛玻璃胶囊、紧凑行）。
///
/// 结构：顶部返回 + 标题（当前源名）→ 直播源胶囊行（虎牙/斗鱼/
/// B站/YY轮播等，来自 LiveRegistry 当前构成）→ 搜索框（频道名
/// 过滤）→ 按分组（group-title / #genre#）分节的频道行。
/// 点频道以直链 + headers 进现有播放器（isLive 适配控件）。
/// R56：同组同名频道合并为一行并显示线路数，全部线路交给
/// 会话自动依次试（搜索/分组计数按合并后）。
/// 空/失败状态诚实呈现并给重试；jar 直播被过滤时在页脚明示。
///
/// R76：新增蜘蛛站模式（[spiderSite] 非空，平台表点源自带
/// 「直播」站进来）。真机日志实证：豆儿源 62 站全 JS、lives=0，
/// 「直」直播是 sites[] 里的普通蜘蛛站，不是 lives[] 列表——
/// 旧直播提取只认 lives[]/m3u-txt/type 含 live，蜘蛛形态直播站
/// 完全没被匹配（无直播胶囊、点站进通用搜索）。本模式按蜘蛛
/// 通用约定拉频道：home 分类（频道分组）→ category 条目
/// （频道）→ 点频道 detail→play 解析流地址进现有播放器；
/// api 本身是 m3u/txt 列表的站走 LiveRegistry.fetchChannels
/// 同一链。home/category 返回形态由 NodeCatClient 的
/// stage=spider-home/spider-category 摘要日志定性。
class LivePage extends StatefulWidget {
  const LivePage({super.key, required this.store, this.spiderSite});

  final Store store;

  /// R76：源自带直播站（蜘蛛形态）；为空时为既有 registry 模式
  ///（当前源 lives 构成），行为与旧版完全一致。
  final Site? spiderSite;

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  final TextEditingController _search = TextEditingController();
  String _query = '';
  int _sourceIndex = 0;
  bool _loading = false;

  /// R55：构成重新拉取（当前源全链换源）进行中。
  bool _refetching = false;

  /// R75：服务型 PY 源本页已自动重启过一次（防重启循环；
  /// 手动重启入口不受此限）。
  bool _autoRestartedService = false;
  bool _restartingService = false;
  String? _error;
  List<LiveChannel> _channels = const <LiveChannel>[];

  /// R76：蜘蛛站模式频道（home/category 拉取结果；api 为
  /// m3u/txt 列表时由 LiveChannel 转换而来，headers 保留）。
  List<_SpiderChannel> _spiderChannels = const <_SpiderChannel>[];

  /// R76：正在解析播放地址的频道 id（防连点重复 detail/play，
  /// 行内转圈明示解析中）。
  String? _resolvingId;

  NodeCatClient? _client;

  /// R76：蜘蛛频道内存缓存（key = 当前源 id + 站点 key；
  /// 同源重复进页不重拉，刷新强制重拉。换源后 activeSourceId
  /// 变化自动失效，不串源）。
  static final Map<String, List<_SpiderChannel>> _spiderCache =
      <String, List<_SpiderChannel>>{};

  LiveRegistry get _registry => LiveRegistry.instance;

  bool get _spiderMode => widget.spiderSite != null;

  NodeCatClient get _spiderClient =>
      _client ??= NodeCatClient(manager: AppRuntime.instance.manager);

  @override
  void initState() {
    super.initState();
    if (_spiderMode) {
      // 蜘蛛站模式不监听 registry 构成变化（与 lives 构成无关，
      // 换源后本页站点已失效，用户返回重进即可）。
      unawaited(_loadSpider(force: false));
    } else {
      _registry.addListener(_onRegistryChanged);
      unawaited(_load(force: false));
    }
  }

  @override
  void dispose() {
    _registry.removeListener(_onRegistryChanged);
    _search.dispose();
    _client?.dispose();
    super.dispose();
  }

  void _onRegistryChanged() {
    if (!mounted) return;
    // 换源后构成变化：回到第一个直播源重新拉频道。
    setState(() {
      _sourceIndex = 0;
      _channels = const <LiveChannel>[];
      _error = null;
    });
    unawaited(_load(force: false));
  }

  LiveSourceEntry? get _currentSource {
    final sources = _registry.sources;
    if (sources.isEmpty) return null;
    return sources[_sourceIndex.clamp(0, sources.length - 1)];
  }

  /// R75：服务型 PY 源进页先健康检查。服务崩了/冷启动恢复
  /// 未完成（构成里是旧端口）时自动重启一次：管理器有记录
  /// 走 restartCurrent（新端口重新登记构成），无记录走全链
  /// 换源重建。重启成功后构成通知触发本页重拉，这里返回
  /// true 表示本次 _load 已被重启接管。自动重启仍失败则
  /// 落回正常拉取报错 + 手动重启入口，不循环。
  Future<bool> _ensurePyServiceHealthy(LiveSourceEntry source) async {
    if (source.origin != 'py-service') return false;
    final manager = PythonServiceSource.instance;
    if (manager.manages(_registry.entryId) &&
        manager.running &&
        await manager.checkHealth()) {
      return false;
    }
    if (_autoRestartedService || _restartingService) return false;
    _autoRestartedService = true;
    AppLogger.instance.warn(
      '服务型 PY 源不健康，自动重启一次[stage=py-service-auto-restart] '
      'entry=${_registry.entryName} manages='
      '${manager.manages(_registry.entryId)} running=${manager.running}',
      screen: '直播',
      operation: 'pyService',
    );
    return _restartPyService(manual: false);
  }

  /// R75：重启服务型 PY 源（自动一次/手动入口共用）。
  Future<bool> _restartPyService({required bool manual}) async {
    if (_restartingService) return false;
    _restartingService = true;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final manager = PythonServiceSource.instance;
      var ok = false;
      if (manager.manages(_registry.entryId)) {
        ok = await manager.restartCurrent();
      }
      if (!ok) {
        // 无服务记录（冷启动恢复未完成/失败）：全链换源重建，
        // 激活链会重新启动服务并登记新端口构成。
        await _refetchComposition();
        ok = manager.manages(_registry.entryId) && manager.running;
      }
      if (ok && manual && mounted) {
        showAppToast(context, '直播服务已重启');
      }
      return ok;
    } catch (e) {
      AppLogger.instance.error(
        '服务型 PY 源重启失败[stage=py-service-restart] $e',
        screen: '直播',
        operation: 'pyService',
      );
      if (mounted) {
        setState(() {
          _channels = const <LiveChannel>[];
          _error = '直播服务重启失败：$e';
          _loading = false;
        });
      }
      return true; // 错误已呈现，本次加载到此为止。
    } finally {
      _restartingService = false;
    }
  }

  Future<void> _load({required bool force}) async {
    final source = _currentSource;
    if (source == null) return;
    if (await _ensurePyServiceHealthy(source)) return;
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final channels =
          await _registry.fetchChannels(source, force: force);
      if (!mounted) return;
      // 拉取期间用户切了直播源：结果作废，等新源自己的加载。
      if (_currentSource?.url != source.url) return;
      setState(() {
        _channels = channels;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      if (_currentSource?.url != source.url) return;
      setState(() {
        _channels = const <LiveChannel>[];
        _error = e.toString();
        _loading = false;
      });
    }
  }

  /// R76：拉取蜘蛛直播站频道。
  ///
  /// 链：api 是 m3u/txt 列表 → LiveRegistry.fetchChannels
  /// （与 lives 构成同一解析链）；否则 home 分类 → 逐分类
  /// category（每类最多 3 页、最多 16 类、4 并发，防本地
  /// Node 宿主被打爆）；无分类时用 home 推荐列表作频道；
  /// 分类全空但 home 列表非空时回退 home 列表。单分类失败
  /// 只弃该类并计数，全部失败/零频道才出错误态。形态摘要
  /// 日志在 NodeCatClient（stage=spider-home/category），
  /// 本处记汇总（stage=live-spider-load，只记计数）。
  Future<void> _loadSpider({required bool force}) async {
    final site = widget.spiderSite;
    if (site == null) return;
    final cacheKey = '${widget.store.activeSourceId}|${site.key}';
    if (!force) {
      final cached = _spiderCache[cacheKey];
      if (cached != null && cached.isNotEmpty) {
        AppLogger.instance.info(
          '蜘蛛直播频道缓存命中[stage=live-spider-cache] '
          'siteKey=${site.key} channels=${cached.length}',
          screen: '直播',
          operation: 'spiderLoad',
        );
        setState(() {
          _spiderChannels = cached;
          _error = null;
          _loading = false;
        });
        return;
      }
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final channels = isLiveListUrl(site.api)
          ? await _loadSpiderListChannels(site, force: force)
          : await _loadSpiderBrowseChannels(site);
      if (!mounted) return;
      if (channels.isEmpty) {
        throw '该直播站没有返回频道[stage=live-spider-load]'
            '（home/category 均为空，形态见 spider-home 日志）';
      }
      _spiderCache[cacheKey] = channels;
      AppLogger.instance.info(
        '蜘蛛直播频道拉取完成[stage=live-spider-load] '
        'siteKey=${site.key} channels=${channels.length} '
        'groups=${channels.map((c) => c.group).toSet().length}',
        screen: '直播',
        operation: 'spiderLoad',
      );
      setState(() {
        _spiderChannels = channels;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      AppLogger.instance.warn(
        '蜘蛛直播频道拉取失败[stage=live-spider-load] '
        'siteKey=${site.key} error=$e',
        screen: '直播',
        operation: 'spiderLoad',
      );
      setState(() {
        _spiderChannels = const <_SpiderChannel>[];
        _error = e.toString();
        _loading = false;
      });
    }
  }

  /// R76：api 为 m3u/txt 列表的直播站——走 registry 既有
  /// 拉取/解析/缓存链，结果转蜘蛛频道形态统一渲染与点播
  /// （频道 headers 保留，点播时 id 即直链）。
  Future<List<_SpiderChannel>> _loadSpiderListChannels(Site site,
      {required bool force}) async {
    final entry = LiveSourceEntry(
      name: site.displayName,
      url: site.api,
      origin: 'site',
    );
    final channels = await _registry.fetchChannels(entry, force: force);
    return <_SpiderChannel>[
      for (final c in channels)
        _SpiderChannel(
          item: VideoItem(
            id: c.url,
            title: c.name,
            pic: c.logo,
            siteKey: site.key,
          ),
          group: c.group,
          headers: c.headers,
        ),
    ];
  }

  /// R76：蜘蛛浏览形态拉频道（home 分类 → category 条目）。
  Future<List<_SpiderChannel>> _loadSpiderBrowseChannels(Site site) async {
    final home = await _spiderClient.home(site);
    if (home.classes.isEmpty) {
      return <_SpiderChannel>[
        for (final item in home.list)
          _SpiderChannel(item: item, group: ''),
      ];
    }
    const maxClasses = 16;
    const maxPagesPerClass = 3;
    final classes = home.classes.take(maxClasses).toList();
    var failedClasses = 0;
    final byClass = <int, List<_SpiderChannel>>{};

    Future<void> fetchClass(int index) async {
      final cls = classes[index];
      final out = <_SpiderChannel>[];
      try {
        for (var page = 1; page <= maxPagesPerClass; page++) {
          final result =
              await _spiderClient.category(site, cls.typeId, page: page);
          out.addAll(<_SpiderChannel>[
            for (final item in result.list)
              _SpiderChannel(item: item, group: cls.typeName),
          ]);
          if (page >= result.pageCount || result.list.isEmpty) break;
        }
      } catch (e) {
        failedClasses++;
        AppLogger.instance.warn(
          '蜘蛛直播分类拉取失败[stage=live-spider-category] '
          'siteKey=${site.key} classIndex=$index error=$e',
          screen: '直播',
          operation: 'spiderLoad',
        );
      }
      byClass[index] = out;
    }

    // 4 并发分批，保分类原序拼装（byClass 按下标取）。
    for (var start = 0; start < classes.length; start += 4) {
      final end = (start + 4).clamp(0, classes.length);
      await Future.wait(<Future<void>>[
        for (var i = start; i < end; i++) fetchClass(i),
      ]);
    }
    final channels = <_SpiderChannel>[
      for (var i = 0; i < classes.length; i++) ...?byClass[i],
    ];
    AppLogger.instance.info(
      '蜘蛛直播分类汇总[stage=live-spider-category] '
      'siteKey=${site.key} classes=${home.classes.length} '
      'fetched=${classes.length} failed=$failedClasses '
      'channels=${channels.length} homeList=${home.list.length}',
      screen: '直播',
      operation: 'spiderLoad',
    );
    if (channels.isEmpty && home.list.isNotEmpty) {
      return <_SpiderChannel>[
        for (final item in home.list)
          _SpiderChannel(item: item, group: ''),
      ];
    }
    return channels;
  }

  /// R76：点蜘蛛频道——解析流地址后进现有播放器（isLive）。
  ///
  /// 解析链：条目 id 本身是 http(s) 直链（列表形态/部分蜘蛛）
  /// 直接播；否则 detail 取线路，逐线 play 解析（最多试 3 条
  /// 线路，解析出的地址全交给会话自动依次试，与 registry
  /// 模式多线路同口径）；play 失败但线路 token 本身是直链时
  /// 回退 token 直播。detail 无线路/play 全空诚实报错，
  /// stage 日志记线路数与结果数定性，不记地址全文。
  Future<void> _playSpider(_SpiderChannel channel) async {
    final site = widget.spiderSite;
    if (site == null || _resolvingId != null) return;
    final item = channel.item;
    setState(() => _resolvingId = item.id);
    try {
      final lines = <PlayResult>[];
      var webParseOnly = 0;
      void addLine(String url, Map<String, String> headers,
          {bool needsWebParse = false}) {
        if (url.isEmpty || !checkPlayUrl(url).ok) return;
        final candidate = PlayResult(
          url: url,
          headers: headers,
          flag: '直播',
          needsWebParse: needsWebParse,
        );
        // parse=1 的网页地址内核播不了（见 PlayResult.isWebParseOnly），
        // 不喂播放器黑屏；计数进日志定性。
        if (candidate.isWebParseOnly) {
          webParseOnly++;
          return;
        }
        if (lines.any((l) => l.url == url)) return;
        lines.add(candidate);
      }

      if (item.id.startsWith('http://') || item.id.startsWith('https://')) {
        addLine(item.id, channel.headers);
      } else {
        final detail = await _spiderClient.fetchDetailInfo(site, item.id);
        final detailLines = detail?.lines ?? const <DetailLine>[];
        AppLogger.instance.info(
          '蜘蛛直播详情[stage=live-spider-resolve] siteKey=${site.key} '
          'detailLines=${detailLines.length} '
          'resources=${detail?.resources.length ?? 0}',
          screen: '直播',
          operation: 'spiderPlay',
        );
        for (final line in detailLines.take(3)) {
          try {
            final results =
                await _spiderClient.play(site, line.flag, line.token);
            for (final r in results) {
              addLine(r.url, r.headers, needsWebParse: r.needsWebParse);
            }
          } catch (e) {
            AppLogger.instance.warn(
              '蜘蛛直播线路解析失败[stage=live-spider-resolve] '
              'siteKey=${site.key} line=${line.line} error=$e',
              screen: '直播',
              operation: 'spiderPlay',
            );
            // token 本身是直链时回退直播，不因 play 报错整场判死。
            if (line.token.startsWith('http://') ||
                line.token.startsWith('https://')) {
              addLine(line.token, const <String, String>{});
            }
          }
        }
      }
      if (!mounted) return;
      if (lines.isEmpty) {
        AppLogger.instance.warn(
          '蜘蛛直播无可播地址[stage=live-spider-play] '
          'siteKey=${site.key} group=${channel.group} '
          'webParseOnly=$webParseOnly',
          screen: '直播',
          operation: 'spiderPlay',
        );
        showAppToast(
            context,
            webParseOnly > 0
                ? '该频道需要网页嗅探解析，暂不支持直接播放'
                : '该频道没有解析出可播地址',
            isError: true);
        return;
      }
      AppLogger.instance.info(
        '蜘蛛直播点播[stage=live-spider-play] siteKey=${site.key} '
        'channel=${item.title} group=${channel.group} '
        'lines=${lines.length} '
        'hosts=${lines.map((l) => Uri.tryParse(l.url)?.host ?? '?').join(',')}',
        screen: '直播',
        operation: 'spiderPlay',
      );
      final session = PlayerSession.instance;
      session.start(
        line: lines.first,
        liveLines: lines,
        sessionKey: 'live-spider::${site.key}::${channel.group}::${item.title}',
        store: widget.store,
        title: item.title,
        episodeName: site.displayName,
        isLive: true,
      );
      session.beginFullscreen();
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => PlayerPage.session(session),
      ));
    } catch (e) {
      if (!mounted) return;
      AppLogger.instance.warn(
        '蜘蛛直播解析失败[stage=live-spider-resolve] '
        'siteKey=${site.key} error=$e',
        screen: '直播',
        operation: 'spiderPlay',
      );
      showAppToast(context, '频道解析失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _resolvingId = null);
    }
  }

  /// R55：构成缓存已知含直播但 registry sources 为空（冷启动
  /// 恢复未完成/失败）时，空态「重新拉取」走当前源换源全链
  /// 重建构成；成功后 registry 通知触发本页重拉频道（见
  /// [_onRegistryChanged]），失败 toast 由换源链弹出、空态保留。
  Future<void> _refetchComposition() async {
    if (_refetching) return;
    setState(() => _refetching = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final subs = SubscriptionManager(prefs);
      final entry = subs.active;
      if (entry == null) {
        if (mounted) {
          showAppToast(context, '没有当前源，请先去资源页选择源',
              isError: true);
        }
        return;
      }
      AppLogger.instance.info(
        '直播构成重新拉取[stage=live-refetch] entry=${entry.name} '
        'entryId=${entry.id}',
        screen: '直播',
        operation: 'refetch',
      );
      if (!mounted) return;
      await SourceSwapper(store: widget.store).swap(context, entry, subs);
    } finally {
      if (mounted) setState(() => _refetching = false);
    }
  }

  /// R56：点合并频道——全部线路一并交给会话，播放时自动依次
  /// 试（MPV 直连优先，见 PlayerSession 直播序列），坏线路
  /// 不再需要用户返回手动点下一条。每条线路 headers = 源级
  /// 请求头为底、频道级覆盖。
  void _play(MergedLiveChannel channel) {
    final source = _currentSource;
    // R59：非法 scheme/缺 host 的线路先剔除（会话层守卫会
    // 整场判死，不能让一条坏线路拖死同频道其余好线路）。
    final lines = <PlayResult>[
      for (final line in channel.lines)
        if (checkPlayUrl(line.url).ok)
          PlayResult(
            url: line.url,
            headers: <String, String>{
              if (source != null) ...source.requestHeaders,
              ...line.headers,
            },
            flag: '直播',
          ),
    ];
    if (lines.isEmpty) {
      AppLogger.instance.warn(
        '直播线路全非法[stage=live-play] channel=${channel.name} '
        'rawLines=${channel.lines.length}',
        screen: '直播',
        operation: 'play',
      );
      showAppToast(context, '该频道线路地址不合法，无法播放', isError: true);
      return;
    }
    AppLogger.instance.info(
      '直播点播[stage=live-play] source=${source?.name ?? ''} '
      'channel=${channel.name} group=${channel.group} '
      'lines=${lines.length} '
      'hosts=${lines.map((l) => Uri.tryParse(l.url)?.host ?? '?').join(',')} '
      'headerKeys=${lines.first.headers.keys.join(',')}',
      screen: '直播',
      operation: 'play',
    );
    final session = PlayerSession.instance;
    session.start(
      line: lines.first,
      liveLines: lines,
      sessionKey:
          'live::${source?.name ?? ''}::${channel.group}::${channel.name}',
      store: widget.store,
      title: channel.name,
      episodeName: source?.name,
      isLive: true,
    );
    session.beginFullscreen();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage.session(session),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final sources = _registry.sources;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(),
            // R76：蜘蛛站模式无 lives 源胶囊/ jar 页脚（构成与
            // 本站无关，不混显）。
            if (!_spiderMode && sources.isNotEmpty)
              _sourceCapsules(sources),
            _searchField(),
            Expanded(child: _spiderMode ? _spiderBody() : _body()),
            if (!_spiderMode && _registry.jarLiveCount > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: Text(
                  '另有 ${_registry.jarLiveCount} 个 jar 直播源'
                  '${_registry.jarLiveNames.isEmpty ? '' : '（${_registry.jarLiveNames.join('、')}）'}'
                  '为 Android 插件，iOS 不支持，已过滤',
                  style:
                      const TextStyle(color: Colors.white38, fontSize: 12),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 16, 2),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_ios_new,
                color: Colors.white, size: 20),
            tooltip: '返回',
            onPressed: () => Navigator.of(context).pop(),
          ),
          const Icon(Icons.live_tv, color: AppTheme.pink, size: 22),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  // R76：蜘蛛站模式标题为站名（如「直播」），
                  // 副标题为当前源名；registry 模式与旧版一致。
                  _spiderMode
                      ? widget.spiderSite!.displayName
                      : '直播',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.bold),
                ),
                if ((_spiderMode
                        ? widget.store.activeSourceName
                        : _registry.entryName)
                    .isNotEmpty)
                  Text(
                    _spiderMode
                        ? widget.store.activeSourceName
                        : _registry.entryName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white54, fontSize: 12),
                  ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.refresh, color: Colors.white, size: 22),
            tooltip: '重新拉取频道列表',
            // R55：sources 为空时刷新键改走构成重新拉取（全链
            // 换源），不再是无反应的死按钮。
            onPressed: (_loading || _refetching)
                ? null
                : () => unawaited(_spiderMode
                    ? _loadSpider(force: true)
                    : _registry.sources.isEmpty
                        ? _refetchComposition()
                        : _load(force: true)),
          ),
        ],
      ),
    );
  }

  Widget _sourceCapsules(List<LiveSourceEntry> sources) {
    return SizedBox(
      height: 46,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        itemCount: sources.length,
        itemBuilder: (context, index) {
          final selected = index == _sourceIndex;
          return Padding(
            padding: const EdgeInsets.only(right: 8),
            child: GestureDetector(
              onTap: () {
                if (index == _sourceIndex) return;
                setState(() {
                  _sourceIndex = index;
                  _channels = const <LiveChannel>[];
                  _error = null;
                });
                unawaited(_load(force: false));
              },
              child: GlassSurface(
                borderRadius: const BorderRadius.all(Radius.circular(16)),
                tintOpacity: selected ? 0.85 : 0.32,
                tintColor: selected ? AppTheme.pink : Colors.black,
                borderOpacity: selected ? 0.0 : 0.18,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                child: Text(
                  sources[index].name,
                  style: TextStyle(
                    color: selected ? Colors.white : Colors.white70,
                    fontSize: 14,
                    fontWeight:
                        selected ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _searchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: TextField(
        controller: _search,
        style: const TextStyle(color: Colors.white, fontSize: 15),
        decoration: InputDecoration(
          hintText: '搜索频道',
          hintStyle: const TextStyle(color: Colors.white38, fontSize: 15),
          prefixIcon:
              const Icon(Icons.search, color: Colors.white54, size: 20),
          suffixIcon: _query.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.close,
                      color: Colors.white54, size: 18),
                  tooltip: '清除搜索',
                  onPressed: () {
                    _search.clear();
                    setState(() => _query = '');
                  },
                ),
          filled: true,
          fillColor: AppTheme.darkSurface,
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(20),
            borderSide: BorderSide.none,
          ),
        ),
        onChanged: (v) => setState(() => _query = v.trim()),
      ),
    );
  }

  /// R76：蜘蛛站模式主体——加载/失败重试/空态/按分组频道行，
  /// 与 registry 模式同一视觉口径（分组保序、搜索按频道名过滤）。
  Widget _spiderBody() {
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(color: AppTheme.pink),
      );
    }
    if (_error != null) {
      return EmptyState(
        icon: Icons.cloud_off_outlined,
        title: '频道拉取失败',
        message: _error!,
        actionLabel: '重试',
        onAction: () => unawaited(_loadSpider(force: true)),
      );
    }
    final query = _query.toLowerCase();
    final filtered = query.isEmpty
        ? _spiderChannels
        : _spiderChannels
            .where((c) => c.item.title.toLowerCase().contains(query))
            .toList();
    if (filtered.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_outlined,
        title: _query.isEmpty ? '暂无频道' : '没有匹配「$_query」的频道',
        message: _query.isEmpty ? '该直播站没有返回频道。' : '换个关键词试试。',
      );
    }
    final groups = <String, List<_SpiderChannel>>{};
    for (final channel in filtered) {
      final key = channel.group.isEmpty ? '全部频道' : channel.group;
      groups.putIfAbsent(key, () => <_SpiderChannel>[]).add(channel);
    }
    final rows = <Widget>[];
    for (final entry in groups.entries) {
      rows.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Row(
          children: [
            Expanded(
              child: Text(
                entry.key,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.bold),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${entry.value.length}',
              style: const TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ],
        ),
      ));
      for (final channel in entry.value) {
        rows.add(_spiderRow(channel));
      }
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: rows,
    );
  }

  /// R76：蜘蛛频道行（与 _channelRow 同款；logo 取条目 pic，
  /// remarks 有则小字明示，解析中行尾转圈）。
  Widget _spiderRow(_SpiderChannel channel) {
    final item = channel.item;
    final resolving = _resolvingId != null && _resolvingId == item.id;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 3, 16, 3),
      child: GestureDetector(
        onTap: () => unawaited(_playSpider(channel)),
        child: GlassSurface(
          borderRadius: const BorderRadius.all(Radius.circular(14)),
          tintOpacity: 0.32,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              _spiderLogo(item.pic),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 15),
                    ),
                    if (item.remarks.isNotEmpty)
                      Text(
                        item.remarks,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white38, fontSize: 12),
                      ),
                  ],
                ),
              ),
              if (resolving)
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                      color: AppTheme.pink, strokeWidth: 2),
                )
              else
                const Icon(Icons.play_circle_fill,
                    color: AppTheme.pink, size: 24),
            ],
          ),
        ),
      ),
    );
  }

  Widget _spiderLogo(String pic) {
    const fallback = Icon(Icons.live_tv, color: Colors.white54, size: 20);
    if (pic.isEmpty ||
        !(pic.startsWith('http://') || pic.startsWith('https://'))) {
      return const SizedBox(width: 36, height: 36, child: fallback);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Image.network(
        pic,
        width: 36,
        height: 36,
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) =>
            const SizedBox(width: 36, height: 36, child: fallback),
      ),
    );
  }

  Widget _body() {
    if (_registry.sources.isEmpty) {
      // R55：构成缓存已知含直播但当前未拉到构成（冷启动恢复
      // 未完成/失败）——诚实明示并给「重新拉取」action 走
      // 当前源换源链重建；构成未知/无直播时保持原空态文案。
      final composition = _registry.composition;
      if (_registry.hasKnownLiveComposition && composition != null) {
        return EmptyState(
          icon: Icons.live_tv_outlined,
          title: '直播构成尚未拉取',
          message: '上次构成含 ${composition.live} 个直播源'
              '（${_registry.entryName}），但当前未恢复完成。'
              '点重新拉取按当前源重新构建构成。',
          actionLabel: _refetching ? '重新拉取中…' : '重新拉取',
          onAction: () => unawaited(_refetchComposition()),
        );
      }
      return const EmptyState(
        icon: Icons.live_tv_outlined,
        title: '当前源没有直播',
        message: '换到含直播的源（配置 lives 或 m3u/txt 列表）后，'
            '这里会显示频道列表。',
      );
    }
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(color: AppTheme.pink),
      );
    }
    if (_error != null) {
      // R75：服务型 PY 源失败给「重启服务」入口（普通源保持
      // 重试拉取）；右上刷新键仍可只重试拉取。
      final isPyService = _currentSource?.origin == 'py-service';
      return EmptyState(
        icon: Icons.cloud_off_outlined,
        title: '频道列表拉取失败',
        message: isPyService
            ? '${_error!}\n本机直播服务可能已停止，点重启服务重新拉起。'
            : _error!,
        actionLabel: _restartingService
            ? '重启中…'
            : (isPyService ? '重启服务' : '重试'),
        onAction: () => unawaited(isPyService
            ? _restartPyService(manual: true)
            : _load(force: true)),
      );
    }
    // R56：搜索/分组计数都按同名多线路合并后的频道算，
    // 同一频道多条线路只占一行（行内显示线路数）。
    final merged = mergeLiveChannels(_channels);
    final query = _query.toLowerCase();
    final filtered = query.isEmpty
        ? merged
        : merged
            .where((c) => c.name.toLowerCase().contains(query))
            .toList();
    if (filtered.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_outlined,
        title: _query.isEmpty ? '暂无频道' : '没有匹配「$_query」的频道',
        message: _query.isEmpty ? '该直播源列表为空。' : '换个关键词试试。',
      );
    }
    // 按分组保序分节；无分组归「全部频道」。
    final groups = <String, List<MergedLiveChannel>>{};
    for (final channel in filtered) {
      final key = channel.group.isEmpty ? '全部频道' : channel.group;
      groups.putIfAbsent(key, () => <MergedLiveChannel>[]).add(channel);
    }
    final rows = <Widget>[];
    for (final entry in groups.entries) {
      rows.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Row(
          children: [
            Text(
              entry.key,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold),
            ),
            const SizedBox(width: 8),
            Text(
              '${entry.value.length}',
              style: const TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ],
        ),
      ));
      for (final channel in entry.value) {
        rows.add(_channelRow(channel));
      }
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: rows,
    );
  }

  Widget _channelRow(MergedLiveChannel channel) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 3, 16, 3),
      child: GestureDetector(
        onTap: () => _play(channel),
        child: GlassSurface(
          borderRadius: const BorderRadius.all(Radius.circular(14)),
          tintOpacity: 0.32,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              _logo(channel),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  channel.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(color: Colors.white, fontSize: 15),
                ),
              ),
              // R56：多线路明示条数（播放自动依次试，见 _play）。
              if (channel.lineCount > 1) ...[
                Text(
                  '${channel.lineCount} 条线路',
                  style:
                      const TextStyle(color: Colors.white38, fontSize: 12),
                ),
                const SizedBox(width: 8),
              ],
              const Icon(Icons.play_circle_fill,
                  color: AppTheme.pink, size: 24),
            ],
          ),
        ),
      ),
    );
  }

  Widget _logo(MergedLiveChannel channel) {
    const fallback = Icon(Icons.live_tv, color: Colors.white54, size: 20);
    if (channel.logo.isEmpty ||
        !(channel.logo.startsWith('http://') ||
            channel.logo.startsWith('https://'))) {
      return const SizedBox(width: 36, height: 36, child: fallback);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Image.network(
        channel.logo,
        width: 36,
        height: 36,
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) =>
            const SizedBox(width: 36, height: 36, child: fallback),
      ),
    );
  }
}

/// R76：蜘蛛直播站的一个频道（category 条目或列表频道转换）。
class _SpiderChannel {
  const _SpiderChannel({
    required this.item,
    required this.group,
    this.headers = const <String, String>{},
  });

  /// 频道条目（id 为蜘蛛 detail 入参，或列表形态下的直链）。
  final VideoItem item;

  /// 分组（home 分类名 / m3u group-title）；无分组为空串。
  final String group;

  /// 列表形态的频道级请求头（蜘蛛形态为空，play 结果自带）。
  final Map<String, String> headers;
}
