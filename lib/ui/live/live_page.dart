import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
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
import '../../widgets/theme.dart';
import '../player/player_page.dart';

/// R77：直播页改 biecuile 分类标签 + 卡片网格（帧 f085-f088：
/// 标题「直」直播 → 大字分类标签横排 → 次级胶囊（全部/…）→
/// 3 列红色海报卡，组名居中、橙色角标、频道名在卡下）。
/// 数据映射：registry 模式一级标签 = 直播源（ysp-live 服务型
/// PY 源 / m3u 源名），次级胶囊 = 全部 + 频道分组；蜘蛛模式
/// 一级标签 = home 分类（央视频/YueChan/…），次级胶囊 =
/// 全部 + 频道 remarks（源给才有）。海报有 tvg-logo/pic 真图
/// 用真图，无图用分组色占位 + 组名文字，不造假图。搜索框
/// 保留在顶部，输入时跨分组全量匹配当前源/站。点播、合并
/// 线路、重启服务、构成重拉等既有链路不变，只换列表呈现。
///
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

  /// R77：registry 模式次级分组筛选（null = 全部；分组来自
  /// m3u group-title / txt #genre#，无分组源不画次级标签）。
  String? _groupFilter;

  /// R77：蜘蛛模式一级分类标签选中的分组（home 分类名，
  /// 如央视频；null/失效时取首个分组，与 biecuile 进页默认
  /// 停在首个分类一致）。搜索时忽略本筛选全站匹配。
  String? _spiderGroup;

  /// R77：蜘蛛模式次级标签筛选（频道 remarks，如源给的
  /// 「直播源/回看 日期」；null = 全部。remarks 无区分度时
  /// 不画次级标签，不编造回看等源未给的分类）。
  String? _spiderRemark;

  /// R77 回放增补：m3u catchup 回看日期选择（null = 直播；
  /// 0 = 今天、1 = 昨天…）。仅当前源/站有 catchup 频道时
  /// 画日期胶囊行（ysp-live 等未声明 catchup 的源不画，
  /// 不画假回放）；换源/切源时重置回直播。
  int? _catchupDaysAgo;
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

  /// R99：本地服务型源频道预热记录（源 playlist 地址 → 上轮
  /// 预热时刻），同一源 5 分钟内只预热一轮，跨页面保留。
  static final Map<String, DateTime> _prewarmAt = <String, DateTime>{};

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
      _groupFilter = null;
      _catchupDaysAgo = null;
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
      _prewarmLoopback(source, channels);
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

  /// R99：本地服务型源频道预热。源高码率拉取要十几秒，
  /// 点开才拉必然等；进直播页先对前 8 个 loopback 频道
  /// 后台依次请求 playlist（间隔约 1 秒启动、单请求
  /// 超时 25 秒、失败静默），触发源提前拉取，用户点
  /// 频道时等待显著缩短。不阻塞 UI、不弹框；同一源
  /// 5 分钟内只预热一轮。非 loopback 源不预热。
  void _prewarmLoopback(
      LiveSourceEntry source, List<LiveChannel> channels) {
    final targets = channels
        .where((c) {
          final uri = Uri.tryParse(c.url);
          return uri != null &&
              (uri.host == '127.0.0.1' || uri.host == 'localhost');
        })
        .take(8)
        .toList(growable: false);
    if (targets.isEmpty) return;
    final last = _prewarmAt[source.url];
    final now = DateTime.now();
    if (last != null && now.difference(last).inMinutes < 5) return;
    _prewarmAt[source.url] = now;
    unawaited(() async {
      for (final channel in targets) {
        unawaited(_prewarmOne(channel));
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }());
  }

  Future<void> _prewarmOne(LiveChannel channel) async {
    try {
      final response = await http
          .get(Uri.parse(channel.url), headers: channel.headers)
          .timeout(const Duration(seconds: 25));
      AppLogger.instance.info(
        '[stage=live-prewarm] channel=${channel.name} '
        'status=${response.statusCode}',
        screen: '直播',
        operation: 'livePrewarm',
      );
    } catch (e) {
      AppLogger.instance.info(
        '[stage=live-prewarm] channel=${channel.name} '
        'status=error error=${e.runtimeType}',
        screen: '直播',
        operation: 'livePrewarm',
      );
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
      _logSpiderShape(site, channels);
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
      name: site.fullName,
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
          // R77 回放增补：api=m3u 形态透传 catchup，回看
          // 日期胶囊与 registry 模式同一套。
          catchup: c.catchup,
          catchupSource: c.catchupSource,
          catchupDays: c.effectiveCatchupDays,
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
              _SpiderChannel(
                  item: item, group: cls.typeName, typeId: cls.typeId),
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

  /// R77 回放增补：回看/日期形态判定（只判形态不猜内容）。
  static final RegExp _dateLikePattern = RegExp(
      r'\d{4}[-/]\d{1,2}[-/]\d{1,2}|\d{1,2}[-/]\d{1,2}|\d{1,2}月\d{1,2}日');

  static bool _hasCatchupWord(String text) =>
      text.contains('回看') || text.contains('回放');

  static bool _looksDateLike(String text) =>
      _dateLikePattern.hasMatch(text);

  /// R77 回放增补：蜘蛛直播站形态摘要日志（只记形态计数，
  /// 不记频道名/地址）。回看形态未定性，靠本日志区分：
  /// 分类名/remarks 含回看词或日期（独立条目形态）、
  /// remarks 去重数（次级胶囊区分度）；detail 多集/回看
  /// flag 形态见 _playSpider 的 live-detail-shape。
  void _logSpiderShape(Site site, List<_SpiderChannel> channels) {
    final groups = channels.map((c) => c.group).toSet();
    final remarks = channels
        .map((c) => c.item.remarks.trim())
        .where((r) => r.isNotEmpty)
        .toSet();
    AppLogger.instance.info(
      '蜘蛛直播形态[stage=live-spider-shape] siteKey=${site.key} '
      'channels=${channels.length} groups=${groups.length} '
      'groupCatchupWord=${groups.where(_hasCatchupWord).length} '
      'groupDateLike=${groups.where(_looksDateLike).length} '
      'remarksDistinct=${remarks.length} '
      'remarksCatchupWord=${remarks.where(_hasCatchupWord).length} '
      'remarksDateLike=${remarks.where(_looksDateLike).length} '
      'm3uCatchup=${channels.where((c) => c.hasCatchup).length}',
      screen: '直播',
      operation: 'spiderLoad',
    );
  }

  /// R77 回放增补：集是否回看集判定（写清口径）：
  /// flag 含回看/回放、集名含回看/回放或日期形态 → 回看集
  /// （isLive:false 点播形态，可拖动/断点）；集名含「直播」
  /// → 直播集（isLive:true）；其余多集线路的集按回看集
  /// 处理（节目单形态），单集非回看线保持直播。
  bool _isCatchupEpisode(DetailLine line, DetailEpisode episode) {
    if (_hasCatchupWord(line.flag) ||
        _hasCatchupWord(episode.name) ||
        _looksDateLike(episode.name)) {
      return true;
    }
    if (episode.name.contains('直播')) return false;
    return line.episodes.length > 1;
  }

  /// R77 回放增补：detail 多集/回看 flag 时的集/日期选择
  /// 底单（集名列表原样展示，flag 与集名拼标题；选中后
  /// play(site, flag, episode.token) 原样传）。取消返回 null。
  Future<_SpiderEpChoice?> _pickSpiderEpisode(
      _SpiderChannel channel, List<DetailLine> detailLines) {
    final choices = <_SpiderEpChoice>[
      for (final line in detailLines)
        for (final episode in line.episodes)
          _SpiderEpChoice(
            line: line,
            episode: episode,
            isCatchup: _isCatchupEpisode(line, episode),
          ),
    ];
    return showModalBottomSheet<_SpiderEpChoice>(
      context: context,
      backgroundColor: context.surface,
      isScrollControlled: true,
      builder: (sheetContext) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetContext).size.height * 0.62,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                  child: Text(
                    '${channel.item.title} · 选择直播/回看',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: sheetContext.text1,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: choices.length,
                    itemBuilder: (context, index) {
                      final choice = choices[index];
                      final epName = choice.episode.name.trim().isEmpty
                          ? '第${choice.episode.index + 1}集'
                          : choice.episode.name.trim();
                      final flag = choice.line.flag.trim();
                      return ListTile(
                        dense: true,
                        title: Text(
                          flag.isEmpty ? epName : '$flag · $epName',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: context.text1, fontSize: 15),
                        ),
                        trailing: Text(
                          choice.isCatchup ? '回看' : '直播',
                          style: TextStyle(
                            color: choice.isCatchup
                                ? const Color(0xFFF59E0B)
                                : context.text2,
                            fontSize: 12,
                          ),
                        ),
                        onTap: () =>
                            Navigator.of(sheetContext).pop(choice),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }

  /// R76/R77：点蜘蛛频道——解析流地址后进现有播放器。
  ///
  /// 解析链：条目 id 本身是 http(s) 直链（列表形态/部分蜘蛛）
  /// 直接播（选了回看日期且频道声明 catchup 时走回放生成）；
  /// 否则 detail 取线路：出现多集（episodes>1）或回看 flag
  /// 线时弹集/日期选择底单，选中集 play 原样传 token，回看
  /// 集 isLive:false、直播集 isLive:true（判定见
  /// [_isCatchupEpisode]）；无多集/回看线时逐条直播线 play
  /// 解析（最多试 3 条直播线，回看线不混入 liveLines 备选、
  /// 也不占 take(3) 名额），解析地址全交给会话自动依次试。
  /// 频道 remarks/分组含回看或日期（独立回看条目形态）时
  /// 单集也按回放播（isLive:false）。play 失败但 token 本身
  /// 是直链时回退 token。detail 形态记 live-detail-shape
  /// 日志定性（只记形态计数）。
  Future<void> _playSpider(_SpiderChannel channel) async {
    final site = widget.spiderSite;
    if (site == null || _resolvingId != null) return;
    final item = channel.item;
    // R77 回放增补：api=m3u 形态选了回看日期 → catchup 生成。
    final daysAgo = _catchupDaysAgo;
    if (daysAgo != null &&
        channel.hasCatchup &&
        daysAgo < channel.catchupDays) {
      _startCatchup(
        channelName: item.title,
        group: channel.group,
        liveUrl: item.id,
        catchupType: channel.catchup,
        template: channel.catchupSource,
        headers: channel.headers,
        daysAgo: daysAgo,
        sourceName: site.fullName,
      );
      return;
    }
    setState(() => _resolvingId = item.id);
    try {
      final lines = <PlayResult>[];
      var webParseOnly = 0;
      void addLine(String url, Map<String, String> headers,
          {bool needsWebParse = false, String flag = '直播'}) {
        if (url.isEmpty || !checkPlayUrl(url).ok) return;
        final candidate = PlayResult(
          url: url,
          headers: headers,
          flag: flag,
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

      // 独立回看条目形态：remarks/分组含回看词或日期。
      var replay = _hasCatchupWord(item.remarks) ||
          _hasCatchupWord(channel.group) ||
          _looksDateLike(item.remarks);
      var episodeLabel = site.fullName;
      var sessionSuffix = '';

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
        // R77 回放增补：detail 形态摘要（每线集数/回看 flag/
        // 集名日期形态计数），定性回看是多集还是回看线。
        final allEpisodes = <DetailEpisode>[
          for (final line in detailLines) ...line.episodes,
        ];
        AppLogger.instance.info(
          '蜘蛛直播详情形态[stage=live-detail-shape] '
          'siteKey=${site.key} lines=${detailLines.length} '
          'flagCatchupWord='
          '${detailLines.where((l) => _hasCatchupWord(l.flag)).length} '
          'episodesPerLine='
          '${detailLines.map((l) => l.episodes.length).join('/')} '
          'epNameDateLike='
          '${allEpisodes.where((e) => _looksDateLike(e.name)).length}'
          '/${allEpisodes.length} '
          'epNameCatchupWord='
          '${allEpisodes.where((e) => _hasCatchupWord(e.name)).length}',
          screen: '直播',
          operation: 'spiderPlay',
        );
        final hasMultiEpisode =
            detailLines.any((l) => l.episodes.length > 1);
        final hasCatchupLine =
            detailLines.any((l) => _hasCatchupWord(l.flag));
        if (hasMultiEpisode || hasCatchupLine) {
          if (!mounted) return;
          final choice = await _pickSpiderEpisode(channel, detailLines);
          if (!mounted || choice == null) return;
          replay = choice.isCatchup;
          episodeLabel = choice.episode.name.trim().isEmpty
              ? site.fullName
              : choice.episode.name.trim();
          sessionSuffix =
              '::${choice.line.flag}::${choice.episode.name}';
          try {
            final results = await _spiderClient.play(
                site, choice.line.flag, choice.episode.token);
            for (final r in results) {
              addLine(r.url, r.headers,
                  needsWebParse: r.needsWebParse,
                  flag: replay ? '回看' : '直播');
            }
          } catch (e) {
            AppLogger.instance.warn(
              '蜘蛛回看集解析失败[stage=live-spider-resolve] '
              'siteKey=${site.key} line=${choice.line.line} error=$e',
              screen: '直播',
              operation: 'spiderPlay',
            );
            if (choice.episode.token.startsWith('http://') ||
                choice.episode.token.startsWith('https://')) {
              addLine(choice.episode.token,
                  const <String, String>{},
                  flag: replay ? '回看' : '直播');
            }
          }
          // 直播集补其余直播线首集作备选（回看线不混入）；
          // 回看集只播选中一条（liveLines 传了也会被会话丢弃）。
          if (!replay) {
            for (final line in detailLines
                .where((l) =>
                    l.line != choice.line.line &&
                    !_hasCatchupWord(l.flag))
                .take(2)) {
              try {
                final results =
                    await _spiderClient.play(site, line.flag, line.token);
                for (final r in results) {
                  addLine(r.url, r.headers,
                      needsWebParse: r.needsWebParse);
                }
              } catch (_) {
                // 备选线失败不影响已选直播集。
              }
            }
          }
        } else {
          // 无多集/回看线：只试直播线（回看 flag 线已在上方
          // 底单分支处理，这里再过滤一遍保 take(3) 不被占）。
          for (final line in detailLines
              .where((l) => !_hasCatchupWord(l.flag))
              .take(3)) {
            try {
              final results =
                  await _spiderClient.play(site, line.flag, line.token);
              for (final r in results) {
                addLine(r.url, r.headers,
                    needsWebParse: r.needsWebParse,
                    flag: replay ? '回看' : '直播');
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
                addLine(line.token, const <String, String>{},
                    flag: replay ? '回看' : '直播');
              }
            }
          }
        }
      }
      if (!mounted) return;
      if (lines.isEmpty) {
        AppLogger.instance.warn(
          '蜘蛛直播无可播地址[stage=live-spider-play] '
          'siteKey=${site.key} group=${channel.group} '
          'webParseOnly=$webParseOnly replay=$replay',
          screen: '直播',
          operation: 'spiderPlay',
        );
        showAppToast(
            context,
            webParseOnly > 0
                ? '该频道需要网页嗅探解析，暂不支持直接播放'
                : replay
                    ? '该回看没有解析出可播地址，回放可能已过期或源不支持'
                    : '该频道没有解析出可播地址',
            isError: true);
        return;
      }
      AppLogger.instance.info(
        '蜘蛛直播点播[stage=live-spider-play] siteKey=${site.key} '
        'channel=${item.title} group=${channel.group} '
        'lines=${lines.length} replay=$replay '
        'hosts=${lines.map((l) => Uri.tryParse(l.url)?.host ?? '?').join(',')}',
        screen: '直播',
        operation: 'spiderPlay',
      );
      final session = PlayerSession.instance;
      session.start(
        line: lines.first,
        // 回放不传 liveLines（会话点播形态本就丢弃，只选一条）。
        liveLines: replay ? const <PlayResult>[] : lines,
        sessionKey: replay
            ? 'catchup-spider::${site.key}::${channel.group}::'
                '${item.title}$sessionSuffix'
            : 'live-spider::${site.key}::${channel.group}::${item.title}',
        store: widget.store,
        title: item.title,
        episodeName: episodeLabel,
        isLive: !replay,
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

  /// R77 回放增补：回看日期（daysAgo 天前，本地日期）。
  DateTime _catchupDay(int daysAgo) {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day)
        .subtract(Duration(days: daysAgo));
  }

  String _dateText(DateTime day) =>
      '${day.year}-${day.month.toString().padLeft(2, '0')}-'
      '${day.day.toString().padLeft(2, '0')}';

  /// R77 回放增补：回看胶囊标签（带实际日期，照 biecuile
  /// 帧「回看 2026-12-11」形态；今/昨加口语前缀）。
  String _catchupLabel(int daysAgo) {
    final date = _dateText(_catchupDay(daysAgo));
    if (daysAgo == 0) return '回看 今天 $date';
    if (daysAgo == 1) return '回看 昨天 $date';
    return '回看 $date';
  }

  /// R77 回放增补：当前模式 catchup 最大可回看天数
  /// （registry 合并频道 / 蜘蛛 api=m3u 频道；0 = 无
  /// catchup 频道，不画回看胶囊行，如 ysp-live）。
  int get _maxCatchupDays {
    var max = 0;
    if (_spiderMode) {
      for (final c in _spiderChannels) {
        if (c.catchupDays > max) max = c.catchupDays;
      }
    } else {
      for (final c in _channels) {
        if (c.effectiveCatchupDays > max) max = c.effectiveCatchupDays;
      }
    }
    return max > 7 ? 7 : max;
  }

  /// R77 回放增补：回看日期胶囊行（分组/remarks 胶囊之后）。
  /// 仅当前源有 catchup 频道才画；标签 直播/回看 今天/
  /// 回看 昨天…上限 catchupDays 最大值封顶 7 天。选回看后
  /// 网格只留支持回看频道（见 _body/_spiderBody 过滤）。
  Widget _catchupPills() {
    if (_loading || _error != null) return const SizedBox.shrink();
    final maxDays = _maxCatchupDays;
    if (maxDays <= 0) return const SizedBox.shrink();
    // 选中日期超出当前源可回看窗（换源/重拉）时回落直播。
    final selected =
        (_catchupDaysAgo != null && _catchupDaysAgo! < maxDays)
            ? _catchupDaysAgo! + 1
            : 0;
    return _secondaryPills(
      labels: <String>[
        '直播',
        for (var i = 0; i < maxDays; i++) _catchupLabel(i),
      ],
      selected: selected,
      onTap: (index) {
        setState(() => _catchupDaysAgo = index == 0 ? null : index - 1);
        _logFilter(
          index == 0
              ? 'catchup:live'
              : 'catchup:${_dateText(_catchupDay(index - 1))}',
          0,
        );
      },
    );
  }

  /// R77 回放增补：m3u catchup 回放点播（registry 与蜘蛛
  /// api=m3u 共用）。按 catchup 类型生成 URL（见
  /// buildCatchupUrl 业界约定），isLive:false 点播形态进
  /// 会话（可拖动/断点），sessionKey 含日期隔离断点，
  /// 只选一条回看线不传 liveLines。stage 日志记回放来源
  /// m3u-catchup+日期+模板占位形态，不记完整 URL。
  void _startCatchup({
    required String channelName,
    required String group,
    required String liveUrl,
    required String catchupType,
    required String template,
    required Map<String, String> headers,
    required int daysAgo,
    required String sourceName,
  }) {
    final day = _catchupDay(daysAgo);
    final dateText = _dateText(day);
    final url = buildCatchupUrl(
      liveUrl: liveUrl,
      catchupType: catchupType,
      template: template,
      day: day,
    );
    AppLogger.instance.info(
      '回放点播[stage=live-catchup-play] source=m3u-catchup '
      'channel=$channelName group=$group date=$dateText '
      'type=$catchupType '
      'placeholders=${catchupPlaceholders(template).join('/')} '
      'host=${Uri.tryParse(url)?.host ?? '?'}',
      screen: '直播',
      operation: 'catchupPlay',
    );
    if (!checkPlayUrl(url).ok) {
      showAppToast(context, '该频道回放地址不合法，无法播放',
          isError: true);
      return;
    }
    final session = PlayerSession.instance;
    session.start(
      line: PlayResult(url: url, headers: headers, flag: '回看'),
      sessionKey:
          'catchup::$sourceName::$group::$channelName::$dateText',
      store: widget.store,
      title: channelName,
      episodeName: '回看 $dateText',
      isLive: false,
    );
    session.beginFullscreen();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage.session(session),
    ));
  }

  /// R77 回放增补：registry 合并频道回看点播——选首条声明
  /// catchup 的线路，headers 沿用合并（源级为底、频道级覆盖，
  /// 与直播 _play 同口径）。
  void _playCatchup(MergedLiveChannel channel, int daysAgo) {
    final line = channel.catchupLine;
    if (line == null) return;
    final source = _currentSource;
    _startCatchup(
      channelName: channel.name,
      group: channel.group,
      liveUrl: line.url,
      catchupType: line.catchup,
      template: line.catchupSource.isNotEmpty
          ? line.catchupSource
          : channel.catchupSource,
      headers: <String, String>{
        if (source != null) ...source.requestHeaders,
        ...line.headers,
      },
      daysAgo: daysAgo,
      sourceName: source?.name ?? '',
    );
  }

  /// R77：保序去重分组名（跳过空分组；空分组频道归「全部」）。
  List<String> _orderedGroups(Iterable<String> groups) {
    final seen = <String>{};
    return <String>[
      for (final g in groups)
        if (g.isNotEmpty && seen.add(g)) g,
    ];
  }

  /// R77：标签/筛选切换 stage 日志（只记模式与计数，不记地址）。
  void _logFilter(String what, int shown) {
    AppLogger.instance.info(
      '直播列表筛选[stage=live-ui-filter] mode='
      '${_spiderMode ? 'spider' : 'registry'} filter=$what shown=$shown',
      screen: '直播',
      operation: 'liveUiFilter',
    );
  }

  @override
  Widget build(BuildContext context) {
    final sources = _registry.sources;
    return Scaffold(
      backgroundColor: context.pageBg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(),
            _searchField(),
            // R77：一级大字分类标签 + 次级胶囊（对标 biecuile
            // 帧 f085：央视频/YueChan/… + 全部/直播源/回看…）。
            // registry：一级 = 直播源，次级 = 全部 + 分组；
            // 蜘蛛：一级 = home 分类，次级 = 全部 + remarks。
            if (!_spiderMode && sources.isNotEmpty) _sourceTabs(sources),
            if (!_spiderMode) _registryGroupPills(),
            if (_spiderMode) ..._spiderTabRows(),
            // R77 回放增补：回看日期胶囊行（分组/remarks 胶囊
            // 之后；无 catchup 频道不画，如 ysp-live）。
            _catchupPills(),
            Expanded(child: _spiderMode ? _spiderBody() : _body()),
            if (!_spiderMode && _registry.jarLiveCount > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: Text(
                  '另有 ${_registry.jarLiveCount} 个 jar 直播源'
                  '${_registry.jarLiveNames.isEmpty ? '' : '（${_registry.jarLiveNames.join('、')}）'}'
                  '为 Android 插件，iOS 不支持，已过滤',
                  style:
                      TextStyle(color: context.text3, fontSize: 12),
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
            icon: Icon(Icons.arrow_back_ios_new,
                color: context.text1, size: 20),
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
                  // R77：蜘蛛站模式标题为源自带全名（如「直」直播，
                  // 保留前缀，与 biecuile 帧一致），副标题为当前
                  // 源名；registry 模式标题「直播」+ 构成源名。
                  _spiderMode ? widget.spiderSite!.fullName : '直播',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: context.text1,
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
                    style: TextStyle(color: context.text2, fontSize: 12),
                  ),
              ],
            ),
          ),
          IconButton(
            icon: Icon(Icons.refresh, color: context.text1, size: 22),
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

  /// R77：一级大字分类标签行（对标帧：选中白字粗体约 23pt，
  /// 未选灰字约 19pt，横向滚动）。
  Widget _primaryTabs({
    required List<String> labels,
    required int selected,
    required ValueChanged<int> onTap,
  }) {
    return SizedBox(
      height: 46,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: labels.length,
        separatorBuilder: (_, __) => const SizedBox(width: 20),
        itemBuilder: (context, index) {
          final isSelected = index == selected;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onTap(index),
            child: Center(
              child: Text(
                labels[index],
                maxLines: 1,
                style: TextStyle(
                  color: isSelected ? context.text1 : context.text2,
                  fontSize: isSelected ? 23 : 19,
                  fontWeight:
                      isSelected ? FontWeight.bold : FontWeight.normal,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// R77：次级胶囊行（对标帧：选中蓝底白字，未选深灰底，
  /// 圆角约 9pt）。
  Widget _secondaryPills({
    required List<String> labels,
    required int selected,
    required ValueChanged<int> onTap,
  }) {
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
        itemCount: labels.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final isSelected = index == selected;
          return GestureDetector(
            onTap: () => onTap(index),
            child: Container(
              alignment: Alignment.center,
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              decoration: BoxDecoration(
                color: isSelected
                    ? const Color(0xFF0A84FF)
                    : context.chip,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                labels[index],
                maxLines: 1,
                style: TextStyle(
                  color: isSelected ? Colors.white : context.text2,
                  fontSize: 14,
                  fontWeight:
                      isSelected ? FontWeight.bold : FontWeight.normal,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// R77：registry 一级标签 = 直播源清单（ysp-live 服务型 PY
  /// 源、m3u/txt 源名，构成原序）；点按切换源并重拉频道，
  /// 与旧胶囊行同一行为，只换呈现。
  Widget _sourceTabs(List<LiveSourceEntry> sources) {
    return _primaryTabs(
      labels: <String>[for (final s in sources) s.name],
      selected: _sourceIndex.clamp(0, sources.length - 1),
      onTap: (index) {
        if (index == _sourceIndex) return;
        setState(() {
          _sourceIndex = index;
          _groupFilter = null;
          _catchupDaysAgo = null;
          _channels = const <LiveChannel>[];
          _error = null;
        });
        _logFilter('source', 0);
        unawaited(_load(force: false));
      },
    );
  }

  /// R77：registry 次级胶囊 = 全部 + 当前源频道分组
  /// （group-title / #genre# 保序）；无分组（如 ysp-live
  /// 63 频道无分组）或未拉到频道时不画，不编造分组。
  Widget _registryGroupPills() {
    if (_loading || _error != null || _channels.isEmpty) {
      return const SizedBox.shrink();
    }
    final groups =
        _orderedGroups(mergeLiveChannels(_channels).map((c) => c.group));
    if (groups.isEmpty) return const SizedBox.shrink();
    final selected =
        _groupFilter == null ? 0 : groups.indexOf(_groupFilter!) + 1;
    return _secondaryPills(
      labels: <String>['全部', ...groups],
      selected: selected < 0 ? 0 : selected,
      onTap: (index) {
        setState(() => _groupFilter = index == 0 ? null : groups[index - 1]);
        _logFilter(
          index == 0 ? 'group:all' : 'group:${groups[index - 1]}',
          mergeLiveChannels(_channels)
              .where((c) => _groupFilter == null || c.group == _groupFilter)
              .length,
        );
      },
    );
  }

  /// R77：蜘蛛模式两级标签。一级 = home 分类（央视频/…）；
  /// 只有一类/无分类时一级退为站全名单标签（与标题同名，
  /// 明示当前站，不编造分类）。次级 = 全部 + remarks 去重
  /// （源给的「直播源/回看 日期」类标记）；remarks 为空或
  /// 全同（无区分度）时不画次级行，种类再多也横滚画
  /// （R77 回放增补放宽旧 >8 整行消失上限）。
  List<Widget> _spiderTabRows() {
    if (_loading || _error != null || _spiderChannels.isEmpty) {
      return const <Widget>[];
    }
    final groups = _orderedGroups(_spiderChannels.map((c) => c.group));
    final rows = <Widget>[];
    if (groups.length > 1) {
      final effective = _effectiveSpiderGroup(groups);
      rows.add(_primaryTabs(
        labels: groups,
        selected: groups.indexOf(effective),
        onTap: (index) {
          setState(() {
            _spiderGroup = groups[index];
            _spiderRemark = null;
          });
          _logFilter(
            'spider-group:${groups[index]}',
            _spiderChannels.where((c) => c.group == groups[index]).length,
          );
        },
      ));
    } else {
      rows.add(_primaryTabs(
        labels: <String>[widget.spiderSite!.fullName],
        selected: 0,
        onTap: (_) {},
      ));
    }
    // 次级 remarks 只取当前一级分类内的（跨分类的标记点了
    // 会筛空当前分类）；单分类时即全站。
    final inGroup = groups.length <= 1
        ? _spiderChannels
        : _spiderChannels
            .where((c) => c.group == _effectiveSpiderGroup(groups))
            .toList();
    final remarks =
        _orderedGroups(inGroup.map((c) => c.item.remarks.trim()));
    // R77 回放增补：remarks 胶囊上限放宽——横滚行本就能装
    // 多种标记（回看日期逐日一种时轻松超 8），旧上限会让
    // 整行消失、回看入口跟着没。只要有区分度（>1）就画。
    if (remarks.length > 1) {
      final selected =
          _spiderRemark == null ? 0 : remarks.indexOf(_spiderRemark!) + 1;
      rows.add(_secondaryPills(
        labels: <String>['全部', ...remarks],
        selected: selected < 0 ? 0 : selected,
        onTap: (index) {
          setState(
              () => _spiderRemark = index == 0 ? null : remarks[index - 1]);
          _logFilter(
            index == 0 ? 'remark:all' : 'remark:${remarks[index - 1]}',
            _spiderChannels
                .where((c) =>
                    _spiderRemark == null ||
                    c.item.remarks.trim() == _spiderRemark)
                .length,
          );
        },
      ));
    }
    return rows;
  }

  /// R77：蜘蛛当前生效分类（选中失效/未选时取首个分类）。
  String _effectiveSpiderGroup(List<String> groups) {
    final picked = _spiderGroup;
    if (picked != null && groups.contains(picked)) return picked;
    return groups.isEmpty ? '' : groups.first;
  }

  Widget _searchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: TextField(
        controller: _search,
        style: TextStyle(color: context.text1, fontSize: 15),
        decoration: InputDecoration(
          hintText: '搜索频道',
          hintStyle: TextStyle(color: context.text3, fontSize: 15),
          prefixIcon:
              Icon(Icons.search, color: context.text2, size: 20),
          suffixIcon: _query.isEmpty
              ? null
              : IconButton(
                  icon: Icon(Icons.close, color: context.text2, size: 18),
                  tooltip: '清除搜索',
                  onPressed: () {
                    _search.clear();
                    setState(() => _query = '');
                  },
                ),
          filled: true,
          fillColor: context.chip,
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

  /// R77：频道卡片网格（3 列适配 414pt：边距 16、列距 12，
  /// 卡宽约 119pt；海报约 119×163 + 卡下频道名/副文案，
  /// 对标帧 f085 比例）。
  Widget _channelGrid(List<_LiveCardData> cards) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 14,
        crossAxisSpacing: 12,
        childAspectRatio: 0.58,
      ),
      itemCount: cards.length,
      itemBuilder: (context, index) => _channelCard(cards[index]),
    );
  }

  /// R77：单张频道卡——海报区（真图 logo/pic 优先，无图为
  /// 分组色占位 + 组名居中 + 「直播」小字，右上橙色角标）
  /// + 卡下频道名（居中）+ 副文案（分组/线路数/remarks）。
  Widget _channelCard(_LiveCardData card) {
    return GestureDetector(
      onTap: card.onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(color: card.posterColor),
                  if (card.logo.isNotEmpty &&
                      (card.logo.startsWith('http://') ||
                          card.logo.startsWith('https://')))
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Image.network(
                        card.logo,
                        fit: BoxFit.contain,
                        errorBuilder: (context, error, stackTrace) =>
                            _posterText(card),
                      ),
                    )
                  else
                    _posterText(card),
                  if (card.badge.isNotEmpty)
                    Positioned(
                      top: 8,
                      right: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF59E0B),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          card.badge,
                          maxLines: 1,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                  if (card.resolving)
                    Container(
                      color: Colors.black45,
                      alignment: Alignment.center,
                      child: const SizedBox(
                        width: 26,
                        height: 26,
                        child: CircularProgressIndicator(
                            color: Colors.white, strokeWidth: 2.5),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            card.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(color: context.text1, fontSize: 14),
          ),
          SizedBox(
            height: 15,
            child: Text(
              card.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(color: context.text3, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }

  /// R77：无图海报文字（组名居中大字 + 小字，如帧「央视频 /
  /// 直播·回看」；回看等源未给的信息不写，小字只用真实
  /// 副文案或「直播」）。
  Widget _posterText(_LiveCardData card) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              card.posterLabel,
              maxLines: 1,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 22,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            card.posterSub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white70, fontSize: 11),
          ),
        ],
      ),
    );
  }

  /// R77：分组海报色（首组红色对标帧，其余分组依次换深色，
  /// 无分组全红；只是占位底色，不冒充频道图）。
  Color _posterColor(int groupIndex) {
    const palette = <Color>[
      Color(0xFFC8102E),
      Color(0xFF1E40AF),
      Color(0xFF0F766E),
      Color(0xFF6D28D9),
      Color(0xFFC2410C),
      Color(0xFF15803D),
      Color(0xFF334155),
      Color(0xFFA21CAF),
    ];
    if (groupIndex < 0) return palette.first;
    return palette[groupIndex % palette.length];
  }

  /// R76/R77：蜘蛛站模式主体——加载/失败重试/空态保留，
  /// 频道改卡片网格；一级分类/次级 remarks/搜索三重过滤
  /// （搜索时跨分类全站匹配）。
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
    final groups = _orderedGroups(_spiderChannels.map((c) => c.group));
    final effectiveGroup = _effectiveSpiderGroup(groups);
    // remarks 筛选失效（重拉后标记消失）时回落全部，不筛空。
    final effectiveRemark = _spiderRemark != null &&
            _spiderChannels
                .any((c) => c.item.remarks.trim() == _spiderRemark)
        ? _spiderRemark
        : null;
    final query = _query.toLowerCase();
    // R77 回放增补：选了回看日期（api=m3u catchup 形态）时
    // 网格只留支持回看频道，搜索也在该子集内。
    final catchupDaysAgo =
        (_catchupDaysAgo != null && _catchupDaysAgo! < _maxCatchupDays)
            ? _catchupDaysAgo
            : null;
    final pool = catchupDaysAgo == null
        ? _spiderChannels
        : _spiderChannels.where((c) => c.hasCatchup).toList();
    final filtered = query.isNotEmpty
        ? pool
            .where((c) => c.item.title.toLowerCase().contains(query))
            .toList()
        : pool
            .where((c) =>
                catchupDaysAgo != null ||
                ((groups.length <= 1 || c.group == effectiveGroup) &&
                    (effectiveRemark == null ||
                        c.item.remarks.trim() == effectiveRemark)))
            .toList();
    if (filtered.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_outlined,
        title: _query.isEmpty ? '暂无频道' : '没有匹配「$_query」的频道',
        message: _query.isEmpty ? '该分类下没有频道。' : '换个关键词试试。',
      );
    }
    return _channelGrid(<_LiveCardData>[
      for (final channel in filtered)
        _LiveCardData(
          title: channel.item.title,
          posterLabel: channel.group.isNotEmpty
              ? channel.group
              : widget.spiderSite!.coreName,
          posterSub: catchupDaysAgo == null ? '直播' : '回看',
          badge: catchupDaysAgo != null
              ? '回看·${_dateText(_catchupDay(catchupDaysAgo)).substring(5)}'
              : channel.item.remarks.trim().isNotEmpty
                  ? channel.item.remarks.trim()
                  : '直播源',
          subtitle: channel.group,
          logo: channel.item.pic,
          posterColor: _posterColor(groups.indexOf(channel.group)),
          resolving:
              _resolvingId != null && _resolvingId == channel.item.id,
          onTap: () => unawaited(_playSpider(channel)),
        ),
    ]);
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
    // 同一频道多条线路只占一卡（副文案/角标明示线路数）。
    // R77：搜索时跨分组匹配；无搜索时按次级分组胶囊过滤。
    final merged = mergeLiveChannels(_channels);
    final groups = _orderedGroups(merged.map((c) => c.group));
    // 分组筛选失效（换源/重拉后分组消失）时回落全部。
    final effectiveFilter =
        groups.contains(_groupFilter) ? _groupFilter : null;
    final query = _query.toLowerCase();
    // R77 回放增补：选了回看日期时网格只留支持 catchup 的
    // 合并频道（角标「回看·日期」），搜索也在该子集内；
    // 无 catchup 频道（如 ysp-live）日期胶囊本就不画，
    // 这里 catchupDaysAgo 恒 null 保持直播原样。
    final catchupDaysAgo =
        (_catchupDaysAgo != null && _catchupDaysAgo! < _maxCatchupDays)
            ? _catchupDaysAgo
            : null;
    final pool = catchupDaysAgo == null
        ? merged
        : merged.where((c) => c.hasCatchup).toList();
    final filtered = query.isNotEmpty
        ? pool.where((c) => c.name.toLowerCase().contains(query)).toList()
        : pool
            .where((c) =>
                catchupDaysAgo != null ||
                effectiveFilter == null ||
                c.group == effectiveFilter)
            .toList();
    if (filtered.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_outlined,
        title: _query.isEmpty ? '暂无频道' : '没有匹配「$_query」的频道',
        message: _query.isEmpty ? '该直播源列表为空。' : '换个关键词试试。',
      );
    }
    final sourceName = _currentSource?.name ?? '';
    return _channelGrid(<_LiveCardData>[
      for (final channel in filtered)
        _LiveCardData(
          title: channel.name,
          posterLabel:
              channel.group.isNotEmpty ? channel.group : sourceName,
          posterSub: catchupDaysAgo != null
              ? '回看'
              : channel.lineCount > 1
                  ? '直播 · ${channel.lineCount} 条线路'
                  : '直播',
          badge: catchupDaysAgo != null
              ? '回看·${_dateText(_catchupDay(catchupDaysAgo)).substring(5)}'
              : channel.lineCount > 1
                  ? '${channel.lineCount} 条线路'
                  : '直播源',
          subtitle: catchupDaysAgo != null
              ? '回看 ${_dateText(_catchupDay(catchupDaysAgo))}'
              : channel.group.isNotEmpty
                  ? channel.group
                  : (channel.lineCount > 1
                      ? '${channel.lineCount} 条线路'
                      : ''),
          logo: channel.logo,
          posterColor: _posterColor(groups.indexOf(channel.group)),
          resolving: false,
          onTap: () => catchupDaysAgo != null
              ? _playCatchup(channel, catchupDaysAgo)
              : _play(channel),
        ),
    ]);
  }
}

/// R77：频道卡呈现数据（registry 合并频道与蜘蛛频道统一
/// 映射到此形态渲染网格；点播回调各自接既有链路，传参
/// 与旧行列表完全一致）。
class _LiveCardData {
  const _LiveCardData({
    required this.title,
    required this.posterLabel,
    required this.posterSub,
    required this.badge,
    required this.subtitle,
    required this.logo,
    required this.posterColor,
    required this.resolving,
    required this.onTap,
  });

  /// 卡下频道名（如 CCTV-1高清）。
  final String title;

  /// 海报居中组名（分组名；无分组时源名/站核心名）。
  final String posterLabel;

  /// 海报小字（「直播」/「直播 · N 条线路」）。
  final String posterSub;

  /// 右上橙色角标（直播源/线路数/源给的 remarks）。
  final String badge;

  /// 卡下副文案（分组/线路数；可空，高度占位保对齐）。
  final String subtitle;

  /// tvg-logo/pic 真图地址；空或加载失败用文字占位海报。
  final String logo;
  final Color posterColor;

  /// 蜘蛛频道解析中（海报上转圈，防连点见 _playSpider）。
  final bool resolving;
  final VoidCallback onTap;
}

/// R76：蜘蛛直播站的一个频道（category 条目或列表频道转换）。
class _SpiderChannel {
  const _SpiderChannel({
    required this.item,
    required this.group,
    this.headers = const <String, String>{},
    this.typeId = '',
    this.catchup = '',
    this.catchupSource = '',
    this.catchupDays = 0,
  });

  /// 频道条目（id 为蜘蛛 detail 入参，或列表形态下的直链）。
  final VideoItem item;

  /// 分组（home 分类名 / m3u group-title）；无分组为空串。
  final String group;

  /// 列表形态的频道级请求头（蜘蛛形态为空，play 结果自带）。
  final Map<String, String> headers;

  /// R77 回放增补：所属 home 分类 typeId（category 拉取时
  /// 保留；home 推荐/列表形态为空串）。回看形态定性与后续
  /// 按分类重拉可用，不据此编造分类。
  final String typeId;

  /// R77 回放增补：api=m3u 形态透传的 catchup 声明
  /// （蜘蛛浏览形态恒空，回看走 remarks/detail 形态）。
  final String catchup;
  final String catchupSource;

  /// 已封顶 7 天的展示天数（见 LiveChannel.effectiveCatchupDays）。
  final int catchupDays;

  bool get hasCatchup => catchup.isNotEmpty;
}

/// R77 回放增补：集/日期选择底单的选中项（线路 + 集 +
/// 是否回看集，判定见 _LivePageState._isCatchupEpisode）。
class _SpiderEpChoice {
  const _SpiderEpChoice({
    required this.line,
    required this.episode,
    required this.isCatchup,
  });

  final DetailLine line;
  final DetailEpisode episode;
  final bool isCatchup;
}
