import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../api/node_cat_client.dart';
import '../../core/app_toast.dart';
import '../../core/config/app_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/download_manager.dart';
import '../../data/store.dart';
import '../../data/user_library.dart';
import '../../engine/runtime.dart';
import '../../player/media_badge.dart';
import '../../player/play_settings.dart';
import '../../player/player_session.dart';
import '../../services/trakt/trakt_models.dart';
import '../../services/trakt/trakt_service.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/theme.dart';
import '../player/player_page.dart';
import '../trakt/trakt_sheet.dart';
import '../home/home_page.dart' show picHeadersFor;
import '../match/match_group.dart';
import '../search/search_page.dart';

/// 一键播放首线路载体（普通类，兼容 Dart 2.17 分析环境与 Dart 3 真机）。
class _FirstLine {
  const _FirstLine(this.siteKey, this.line);
  final String siteKey;
  final PlayResult line;
}

/// R43 对照修正：下载选集弹层的一行。episode/card 二选一；
/// directResult 是无集数结构时已预解析的单条直链。
class _DownloadChoice {
  const _DownloadChoice({
    required this.name,
    this.episode,
    this.card,
    this.directResult,
  });
  final String name;
  final DetailEpisode? episode;
  final ResourceCard? card;
  final PlayResult? directResult;
}

/// R42：成功详情的内存缓存条目。只缓存 detail 解析结果（线路/集数/
/// 资源卡），不缓存预解析直链——签名直链会过期，点播时现场 play。
class _CachedDetail {
  const _CachedDetail(this.info, this.savedAt);
  final VideoDetailInfo info;
  final DateTime savedAt;
}

/// 单次详情探测状态袋（generation + 独立 session 隔离，沿用 R13-QA-01 机制）。
class _DetailSession {
  _DetailSession({required this.generation, required this.client});

  final int generation;
  final NodeCatClient client;
  bool cancelled = false;
  bool stop = false;
  int collectedLines = 0;
  Timer? timer;
}

/// 渐进骨架条：MiraPlay 式「封面/标题秒显 + 信息渐进填充」，带轻微呼吸动画。
class _SkeletonBar extends StatefulWidget {
  const _SkeletonBar({this.width, this.height = 12, this.radius = 6});

  final double? width;
  final double height;
  final double radius;

  @override
  State<_SkeletonBar> createState() => _SkeletonBarState();
}

class _SkeletonBarState extends State<_SkeletonBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (_, __) => Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: Color.lerp(
              Colors.grey.shade800, Colors.grey.shade600, _controller.value),
          borderRadius: BorderRadius.circular(widget.radius),
        ),
      ),
    );
  }
}

/// 影片详情页（R14/R19 结构，R34 按 biecuile 37 秒录像重排版）：
/// 模糊海报通底 + 大标题 + 豆瓣评分芯片 + 元信息行 + 2 行简介 +
/// 深色胶囊播放按钮 + 搜索/收藏/日历/… 四圆钮 + 选集（线路胶囊 /
/// 列表·方块切换 / 正序·倒序 / 20 集一页的范围胶囊 / 剧集行或 4 列方块）
/// + 演员阵容 + 分类 + 播放线路弹层 + 追更日历弹层。
///
/// R34 之前是 MiraPlay 式布局（白底大播放按钮 + 横滑资源卡片 + 线路下拉）；
/// 探测/播放逻辑（generation/session 隔离、flag/展示串隔离、R18 卡片
/// 兜底、R30 换源链）一律未动，只换了展示层与新增的选集/弹层状态。
/// 收藏/追剧不再是本地 State：经 UserLibrary 持久化（SharedPreferences），
/// 我的页三表即读它。下载、投屏、评论、剧照：CatFlix 无此功能，
/// 本页不画死按钮（见 R34 说明「诚实映射」）。
class VideoDetailPage extends StatefulWidget {
  const VideoDetailPage({super.key, required this.store, required this.target});

  final Store store;
  final VideoItem target;

  @override
  State<VideoDetailPage> createState() => _VideoDetailPageState();
}

class _VideoDetailPageState extends State<VideoDetailPage> {
  final List<MatchGroup> _groups = <MatchGroup>[];

  /// 线路标识 -> 该线路剧集列表（点线路时选集用）。
  final Map<String, List<DetailEpisode>> _lineEpisodes =
      <String, List<DetailEpisode>>{};

  /// 线路标识 -> DetailLine 原始协议 flag（R14-QA-01：回传 play 必须用原始值，
  /// 绝不能用带"（N集）"的展示串）。
  final Map<String, String> _lineFlags = <String, String>{};

  /// R18：detail 直接解析出的资源卡片（MiraPlay 式卡片网格数据源）。
  /// 与 _groups（play 预解析成功的线路）解耦：网盘线路 play 需登录，预解析
  /// 会失败，但 detail 已给出资源，仍应展示卡片供点击时再 play。
  final List<ResourceCard> _cards = <ResourceCard>[];

  VideoDetailInfo? _info;
  bool _loading = false;
  bool _sourceError = false; // 探测到源不可用（区别于片子本身无线路）

  /// R42：详情失败的明确原因（stage + 尝试次数），空态直接展示，
  /// 不再只有一句「该源暂时不可用」让用户猜是超时还是 500。
  String? _detailErrorMessage;

  /// R42：成功详情内存缓存（key = 当前源 id|siteKey|api|条目 id）。
  /// 同一片重进详情先秒显集数、后台刷新；刷新失败保留缓存，不再
  /// 一次超时就把上次能看的集数打回空页面。30 分钟过期、上限 20 条。
  static final Map<String, _CachedDetail> _detailCache =
      <String, _CachedDetail>{};
  static const Duration _detailCacheTtl = Duration(minutes: 10);

  // R40 F5/F6：选集解析进行中守卫——_playEpisode 入口置 true，
  // finally 置 false；进行中再次点按直接 return（防并发多推播放页），
  // 同时 _buildPlayButton 在此期间显示“正在打开播放器…”+转圈，
  // 解决视频实证“点 ▶ 播放后 1 秒内无任何反应”。

  bool _isPlayingEpisode = false;

  // ---- R34：biecuile 详情页纯 UI 状态，均不参与 generation/session 探测与播放逻辑 ----
  bool _descExpanded = false; // 简介展开/收起
  int _selectedLine = 0; // 当前线路（info.lines 下标）
  int _rangePage = 0; // 当前范围页（20 集一页）
  bool _gridView = false; // 方块视图（true）/ 列表视图（false）
  bool _descending = false; // 倒序（true）/ 正序（false）
  bool _favorite = false; // R34：UserLibrary 持久化收藏态
  bool _following = false; // R34：UserLibrary 持久化追剧态
  final GlobalKey _moreButtonKey = GlobalKey(); // 「…」菜单锚点

  // ---- R43：小窗停靠宿主状态 ----
  // 会话归属按 ownerKey 尾段 id 判断：sessionKey 里的 siteKey 是
  // 实际播放站点（多源时可能不是 target.siteKey），id 才是本片标识。
  bool get _sessionMine {
    final session = PlayerSession.instance;
    return session.active &&
        session.ownerKey.endsWith('::${widget.target.id}');
  }

  /// 下拉进小窗的累计下拉距离（overscroll/负偏移），驱动提示文案
  /// 与松手判定；_pullArmed 只在手指按下期间为 true，避免回弹
  /// 动画期间提示闪烁/误触发。
  double _pullDownDistance = 0;
  bool _pullArmed = false;

  int _generation = 0;
  _DetailSession? _session;

  @override
  void initState() {
    super.initState();
    final key = UserLibrary.keyFor(widget.target);
    _favorite = UserLibrary.instance.isFavorite(key);
    _following = UserLibrary.instance.isFollowing(key);
    // R43：会话状态变化（停靠/收起/停止/进度）驱动停靠窗显隐。
    PlayerSession.instance.addListener(_onSessionChanged);
    _load();
  }

  @override
  void dispose() {
    PlayerSession.instance.removeListener(_onSessionChanged);
    // R43 取舍：详情页销毁时若本标题会话还在（停靠/收起/全屏），
    // 真停止会话。停靠窗宿主就是本页，页面没了会话无处停靠，
    // 继续播只会音频泄漏且失败回调指向已销毁页面；用户从详情
    // 返回列表即视为结束观看，与旧版退出播放页停播一致。
    if (_sessionMine) PlayerSession.instance.stop();
    // R41/R42：收掉本页残留的提示药丸（视频实证：播放失败的报错条
    // 跟随页面返回、盖在搜索页底部一直不消失）。提示挂在根
    // ScaffoldMessenger 上，页面 pop 后仍按原时长停留。
    hideAppToast();
    final session = _session;
    if (session != null) {
      session.cancelled = true;
      session.stop = true;
      session.timer?.cancel();
      session.timer = null;
      session.client.dispose();
      _session = null;
    }
    super.dispose();
  }

  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  /// 展开停靠/收起中的会话到全屏：先 beginFullscreen 让停靠窗
  /// 卸载同一 GlobalKey 表面，等一帧再 push，避免 duplicate key。
  Future<void> _expandSession() async {
    final session = PlayerSession.instance;
    if (!session.active) return;
    session.beginFullscreen();
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage.session(session),
    ));
  }

  /// R43：详情页下拉进小窗。仅当本标题会话处于收起（hidden）
  /// 状态时响应：下拉显示「继续下拉进入小窗播放」，超过阈值
  /// 变「松手进入小窗播放」，松手停靠。iOS 弹性滚动下偏移为负，
  /// Android 钳制滚动走 OverscrollNotification，两路都累计。
  bool _onScrollNotification(ScrollNotification notification) {
    final session = PlayerSession.instance;
    if (!_pullArmed ||
        !_sessionMine ||
        session.dockState != DockState.hidden) {
      return false;
    }
    double? pull;
    if (notification is ScrollUpdateNotification &&
        notification.metrics.pixels <
            notification.metrics.minScrollExtent) {
      pull = notification.metrics.minScrollExtent -
          notification.metrics.pixels;
    } else if (notification is OverscrollNotification &&
        notification.overscroll < 0) {
      pull = _pullDownDistance - notification.overscroll;
    }
    if (pull != null && (pull - _pullDownDistance).abs() > 1) {
      setState(() => _pullDownDistance = pull!);
    }
    return false;
  }

  void _onPullPointerUp() {
    final session = PlayerSession.instance;
    if (_pullArmed &&
        _sessionMine &&
        session.dockState == DockState.hidden &&
        _pullDownDistance > 70) {
      session.showDock();
    }
    _pullArmed = false;
    if (_pullDownDistance != 0 && mounted) {
      setState(() => _pullDownDistance = 0);
    }
  }

  /// 收起状态的细条：标题 + 播放/暂停 + 展开 + 关闭。窗口虽
  /// 收起，会话仍在播，细条让用户随时能控制/找回（下拉同样恢复）。
  Widget _hiddenSessionBar(PlayerSession session) {
    return Container(
      height: 48,
      color: Colors.black.withOpacity(0.92),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          const Icon(Icons.graphic_eq, color: AppTheme.pink, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              session.episodeName == null
                  ? session.title
                  : '${session.title}  ${session.episodeName}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 14),
            ),
          ),
          IconButton(
            icon: Icon(
                session.isPlaying ? Icons.pause : Icons.play_arrow,
                color: Colors.white),
            tooltip: session.isPlaying ? '暂停' : '播放',
            onPressed: () => unawaited(session.togglePlay()),
          ),
          IconButton(
            icon: const Icon(Icons.fullscreen, color: Colors.white),
            tooltip: '全屏播放',
            onPressed: () => unawaited(_expandSession()),
          ),
          IconButton(
            icon: const Icon(Icons.close, color: Colors.white),
            tooltip: '关闭并停止播放',
            onPressed: session.stop,
          ),
        ],
      ),
    );
  }

  void _invalidateSession() {
    final session = _session;
    if (session == null) return;
    session.cancelled = true;
    session.stop = true;
    session.timer?.cancel();
    session.timer = null;
  }

  void _cancelLoad() {
    final session = _session;
    if (session == null) return;
    session.cancelled = true;
    session.stop = true;
    session.timer?.cancel();
    session.timer = null;
    if (mounted) {
      setState(() {
        _loading = false;
        if (_info == null) {
          _sourceError = true;
          _detailErrorMessage = '已取消详情加载，可点重试重新拉取集数。';
        }
      });
    }
    AppLogger.instance.info('用户取消详情探测 gen=${session.generation}',
        screen: '详情', operation: 'detail-load');
  }

  Future<void> _load() async {
    final target = widget.target;
    _invalidateSession();
    final session = _DetailSession(
      generation: ++_generation,
      client: NodeCatClient(manager: AppRuntime.instance.manager),
    );
    _session = session;

    void apply(void Function() body) {
      if (!mounted || session.cancelled || session.generation != _generation)
        return;
      setState(body);
    }

    bool alive() => !session.cancelled && session.generation == _generation;

    apply(() {
      _loading = true;
      _sourceError = false;
      _detailErrorMessage = null;
      _info = null;
      _groups.clear();
      _lineEpisodes.clear();
      _lineFlags.clear();
      _cards.clear();
      // R34：切片时复位纯 UI 状态，避免残留上一片的线路/范围/展开。
      _descExpanded = false;
      _selectedLine = 0;
      _rangePage = 0;
    });

    final logger = AppLogger.instance;
    final startedAt = DateTime.now();
    final client = session.client;
    var detailAttempts = 0;
    var cacheHit = false;
    var directLines = 0;

    // 用户确认「只显示点击的源」：只用被点击的那一个源，绝不混入其他源。
    // target 即搜索结果中该源的条目，自带正确 siteKey + 该源 id，协议原样传。
    final sources = <VideoItem>[target];
    final allSites = widget.store.sites;
    Site? siteOf(VideoItem item) {
      for (final s in allSites) {
        if (s.key == item.siteKey) return s;
      }
      return null;
    }

    String cacheKeyOf(Site site, VideoItem item) =>
        '${widget.store.activeSourceId}|${site.key}|${site.api}|${item.id}';

    // R42：detail 一回来（或命中缓存）立刻展示线路/集数/资源卡，
    // 预解析直链转后台。旧版把 apply 放在逐线路预解析之后，网盘线路
    // play 慢/失败时集数被整段扣住，再叠加 8s 整页软截止，先闪
    // 「暂无可用资源」假空态、数秒后集数才出现（视频 40s→42s 实证）。
    void applyDetail(VideoDetailInfo detailInfo, Site site) {
      apply(() {
        _info = detailInfo;
        _loading = false;
        _sourceError = false;
        _detailErrorMessage = null;
        _lineEpisodes.clear();
        _lineFlags.clear();
        for (final line in detailInfo.lines) {
          final key = _episodeKey(site.key, line.line);
          _lineEpisodes[key] = line.episodes;
          _lineFlags[key] = line.flag;
        }
        if (_selectedLine >= detailInfo.lines.length) {
          _selectedLine = 0;
          _rangePage = 0;
        }
        // R18：detail 资源卡片是展示的一等数据源；即使 play 预解析
        // 为空也展示。刷新时整表替换，避免缓存+新鲜两份卡片叠加。
        _cards
          ..clear()
          ..addAll(detailInfo.resources);
        final group = MatchGroup(
          siteKey: site.key,
          siteName: site.displayName,
          results: <PlayResult>[],
        );
        if (_groups.isEmpty) {
          _groups.add(group);
        } else {
          _groups[0] = group;
        }
        session.collectedLines = detailInfo.resources.isNotEmpty
            ? detailInfo.resources.length
            : detailInfo.lines.length;
      });
    }

    bool retryable(Object e) {
      if (e is TimeoutException) return true;
      final msg = e.toString();
      return msg.contains('HTTP 500') ||
          msg.contains('HTTP 502') ||
          msg.contains('HTTP 503') ||
          msg.contains('HTTP 504') ||
          msg.contains('SocketException') ||
          msg.contains('ClientException') ||
          msg.contains('Connection closed') ||
          msg.contains('HandshakeException');
    }

    String failureMessage(Object? error, int attempts) {
      if (error is TimeoutException) {
        return '详情请求超时（已尝试 $attempts 次），该源响应太慢，可稍后重试。';
      }
      final msg = error?.toString() ?? '';
      if (msg.contains('HTTP 500') ||
          msg.contains('HTTP 502') ||
          msg.contains('HTTP 503') ||
          msg.contains('HTTP 504')) {
        return '该源详情接口返回 $msg（已尝试 $attempts 次），属蜘蛛侧故障，可稍后重试或换源。';
      }
      if (error == null) {
        return '该源详情返回为空（已尝试 $attempts 次），暂无线路/集数，可稍后重试。';
      }
      return '详情加载失败[stage=detail]：$error（已尝试 $attempts 次），可稍后重试。';
    }

    logger.info(
      '详情探测开始 gen=${session.generation} title=${target.title} '
      '单源探测 site=${target.siteKey}（仅此源 detail→play，不混入其他源）',
      screen: '详情',
      operation: 'detail-load',
    );

    var cursor = 0;
    Future<void> worker() async {
      while (alive() && cursor < sources.length) {
        if (!mounted || session.generation != _generation) return;
        final item = sources[cursor++];
        final site = siteOf(item);
        if (site == null || item.id.isEmpty) {
          if (alive()) {
            logger.warn(
                'gen=${session.generation} 跳过无效同源条目 '
                'site=${item.siteKey} id=${item.id.isEmpty ? "空" : "有"}',
                screen: '详情',
                operation: 'detail-load');
            apply(() {
              _loading = false;
              _sourceError = true;
              _detailErrorMessage = '该条目缺少站点或 id，无法加载详情，请重新搜索后进入。';
            });
          }
          continue;
        }

        // R42：先秒显缓存集数，再后台刷新。缓存只存 detail 解析结果，
        // 不存签名直链；刷新成功整表替换，刷新失败保留缓存。
        final cacheKey = cacheKeyOf(site, item);
        final cached = _detailCache[cacheKey];
        var cacheApplied = false;
        if (cached != null &&
            DateTime.now().difference(cached.savedAt) < _detailCacheTtl &&
            (cached.info.hasLines || cached.info.hasResources)) {
          cacheHit = true;
          cacheApplied = true;
          applyDetail(cached.info, site);
          logger.info(
              'gen=${session.generation} [stage=detail-cache-hit] '
              'site=${site.key} lines=${cached.info.lines.length} '
              'cards=${cached.info.resources.length}，后台刷新中',
              screen: '详情',
              operation: 'detail-load');
        } else if (cached != null) {
          _detailCache.remove(cacheKey);
        }

        VideoDetailInfo? info;
        Object? lastError;
        var emptyResult = false;
        for (var attempt = 1; attempt <= 2; attempt++) {
          if (!alive()) return;
          detailAttempts = attempt;
          final budget = attempt == 1
              ? AppConfig.detailSiteTimeout
              : AppConfig.detailRetryTimeout;
          final attemptStartedAt = DateTime.now();
          try {
            logger.info(
                'gen=${session.generation} [stage=detail] attempt=$attempt '
                'site=${site.key} timeout=${budget.inSeconds}s',
                screen: '详情',
                operation: 'detail-load');
            info = await client.fetchDetailInfo(site, item.id, timeout: budget);
            if (!alive()) return;
            // R18：detail 是否产出线路/资源卡决定「该源是否有内容」，
            // 而非 play() 预解析是否成功。网盘线路 play 需登录时返回
            // 500，也不能把 detail 已给出的集数整源丢弃。
            if (info != null && (info.hasLines || info.hasResources)) {
              emptyResult = false;
              lastError = null;
              break;
            }
            emptyResult = true;
            lastError = null;
            logger.warn(
                'gen=${session.generation} [stage=detail-empty] '
                'attempt=$attempt site=${site.key} '
                'elapsed=${DateTime.now().difference(attemptStartedAt).inMilliseconds}ms',
                screen: '详情',
                operation: 'detail-load');
          } catch (e) {
            if (!alive()) return;
            lastError = e;
            emptyResult = false;
            logger.warn(
                'gen=${session.generation} [stage=detail] attempt=$attempt '
                'site=${site.key} 失败: $e '
                'elapsed=${DateTime.now().difference(attemptStartedAt).inMilliseconds}ms',
                screen: '详情',
                operation: 'detail-load');
            if (!retryable(e)) break;
          }
          if (attempt == 1 && alive()) {
            await Future<void>.delayed(const Duration(milliseconds: 600));
          }
        }
        if (!alive()) return;

        if (info == null || !(info.hasLines || info.hasResources)) {
          if (cacheApplied) {
            // 刷新失败但缓存集数还在：保留展示，只记日志，不打回空页。
            logger.warn(
                'gen=${session.generation} [stage=detail-refresh-failed] '
                'site=${site.key} attempts=$detailAttempts '
                'error=${emptyResult ? "empty" : lastError}，保留缓存集数',
                screen: '详情',
                operation: 'detail-load');
          } else if (alive()) {
            apply(() {
              _loading = false;
              _sourceError = true;
              _detailErrorMessage =
                  failureMessage(emptyResult ? null : lastError, detailAttempts);
            });
          }
          continue;
        }

        final detailInfo = info;
        // 成功详情入缓存（上限 20 条，淘汰最旧）。
        _detailCache.remove(cacheKey);
        _detailCache[cacheKey] = _CachedDetail(detailInfo, DateTime.now());
        while (_detailCache.length > 20) {
          _detailCache.remove(_detailCache.keys.first);
        }
        applyDetail(detailInfo, site);
        final episodeCount = detailInfo.lines.fold<int>(
            0, (sum, line) => sum + line.episodes.length);
        logger.info(
            'gen=${session.generation} [stage=detail-ok] site=${site.key} '
            'attempts=$detailAttempts lines=${detailInfo.lines.length} '
            'episodes=$episodeCount cards=${detailInfo.resources.length} '
            'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms，'
            '集数已展示，预解析直链转后台',
            screen: '详情',
            operation: 'detail-load');

        // 后台逐线路尽力预解析真实播放 URL（首集），成功则作为一键
        // 播放直链。失败（网盘需登录/401/500）只记 stage 日志，不影响
        // 已展示的集数；用户点播时走现场 play(flag, token)。
        final played = <PlayResult>[];
        for (final line in detailInfo.lines.take(2)) {
          if (!alive()) return;
          try {
            final urls = await client
                .play(site, line.flag, line.token)
                .timeout(AppConfig.detailPreparseTimeout);
            for (final r in urls) {
              if (r.url.isEmpty) continue;
              // flag 必须是 DetailLine 原始协议 flag，绝不拼展示后缀。
              played.add(PlayResult(
                url: r.url,
                headers: r.headers,
                flag: line.flag,
                line: line.line,
                needsWebParse: r.needsWebParse,
              ));
            }
          } catch (e) {
            if (alive()) {
              logger.warn(
                  'gen=${session.generation} [stage=detail-preparse] '
                  'site=${site.key} flag=${line.flag} 预解析失败: $e',
                  screen: '详情',
                  operation: 'detail-load');
            }
          }
        }
        if (!alive()) return;
        directLines = played.length;
        if (played.isNotEmpty) {
          apply(() {
            if (_groups.isEmpty) {
              _groups.add(MatchGroup(
                siteKey: site.key,
                siteName: site.displayName,
                results: played,
              ));
            } else {
              _groups[0] = MatchGroup(
                siteKey: site.key,
                siteName: site.displayName,
                results: played,
              );
            }
          });
        }
        logger.info(
            'gen=${session.generation} [stage=detail-preparse-done] '
            'site=${site.key} direct=$directLines',
            screen: '详情',
            operation: 'detail-load');
      }
    }

    await Future.wait<void>(
      List<Future<void>>.generate(AppConfig.detailConcurrency, (_) => worker()),
    );

    client.dispose();
    if (identical(_session, session)) _session = null;

    if (!mounted || !alive()) return;
    setState(() => _loading = false);

    final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
    if (_cards.isEmpty && _groups.isEmpty) {
      logger.warn(
          'gen=${session.generation} 详情结束无资源: ${target.title} '
          '源不可用=$_sourceError attempts=$detailAttempts '
          'cacheHit=$cacheHit elapsed=${elapsed}ms',
          screen: '详情',
          operation: 'detail-load');
    } else {
      logger.info(
          'gen=${session.generation} 详情完成 groups=${_groups.length} '
          'cards=${_cards.length} direct=$directLines '
          'attempts=$detailAttempts cacheHit=$cacheHit elapsed=${elapsed}ms',
          screen: '详情',
          operation: 'detail-load');
    }
  }

  @override
  Widget build(BuildContext context) {
    // 封面/标题：优先用 target（秒显），detail 回来后仅在更优时替换。
    final info = _info;
    final displayPic = widget.target.pic.isNotEmpty
        ? widget.target.pic
        : (info != null ? info.pic : '');
    final displayTitle = widget.target.title.isNotEmpty
        ? widget.target.title
        : (info != null ? info.title : '影片');
    final infoPending = _loading && info == null; // 详情骨架期
    final lines = info?.lines ?? const <DetailLine>[];
    final desc = (info != null && info.content.isNotEmpty)
        ? info.content
        : widget.target.remarks;
    // R43：小窗停靠宿主。停靠窗固定在页顶（16:9），下方详情
    // 内容照常滚动；收起时顶部只剩细条。spacer sliver 把滚动
    // 内容顶到窗下，初始位置不被窗遮住。
    final session = PlayerSession.instance;
    final docked = _sessionMine && session.dockState == DockState.docked;
    final hidden = _sessionMine && session.dockState == DockState.hidden;
    final topInset = MediaQuery.paddingOf(context).top;
    final dockHeight = MediaQuery.sizeOf(context).width * 9 / 16;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // R34：整页通底模糊海报（biecuile 详情页背景就是模糊海报），
          // 海报失败时退回纯黑，不破图。
          Positioned.fill(child: _blurredBackground(displayPic)),
          Listener(
            onPointerDown: (_) => _pullArmed = true,
            onPointerUp: (_) => _onPullPointerUp(),
            onPointerCancel: (_) => _onPullPointerUp(),
            child: NotificationListener<ScrollNotification>(
              onNotification: _onScrollNotification,
              child: CustomScrollView(
                // R43：弹性滚动让顶部下拉有真实负偏移，下拉进
                // 小窗的手势与提示才成立（内容不足一屏也可拉）。
                physics: const BouncingScrollPhysics(
                    parent: AlwaysScrollableScrollPhysics()),
                slivers: [
                  if (docked || hidden)
                    SliverToBoxAdapter(
                      child: SizedBox(
                          height: topInset + (docked ? dockHeight : 48)),
                    ),
                  SliverAppBar(
                // biecuile：海报约占屏高 55%，标题压在海报底部。
                expandedHeight: (MediaQuery.of(context).size.height * 0.55)
                    .clamp(360.0, 440.0)
                    .toDouble(),
                pinned: true,
                backgroundColor: Colors.transparent,
                automaticallyImplyLeading: false,
                leading: Padding(
                  padding: const EdgeInsets.only(left: 12),
                  child: _frostedCircleButton(
                    icon: Icons.arrow_back_ios_new,
                    iconColor: AppTheme.pink,
                    tooltip: '返回',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ),
                leadingWidth: 56,
                actions: [
                  // TMDB 胶囊：biecuile 右上标识，本页只做静态徽标（无点击动作，
                  // 不是按钮）；TMDB 数据本身在首页，与详情源无关。
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 7),
                        decoration: BoxDecoration(
                          color: Colors.black.withOpacity(0.45),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                              color: Colors.white.withOpacity(0.35)),
                        ),
                        child: const Text('TMDB',
                            style: TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.bold)),
                      ),
                    ),
                  ),
                  if (_loading)
                    IconButton(
                      icon: const Icon(Icons.close),
                      tooltip: '取消',
                      onPressed: _cancelLoad,
                    ),
                ],
                flexibleSpace: FlexibleSpaceBar(
                  titlePadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                  title: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                          shadows: <Shadow>[
                            Shadow(
                                offset: Offset(0, 1),
                                blurRadius: 4,
                                color: Colors.black54),
                          ],
                        ),
                      ),
                      if (_doubanScore != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: _scoreChips(),
                        ),
                    ],
                  ),
                  background: Stack(
                    fit: StackFit.expand,
                    children: [
                      displayPic.isNotEmpty
                          ? Image.network(displayPic,
                              fit: BoxFit.cover,
                              // R40 P3：此前裸加载（Dart 默认 UA + 无 Referer，
                              // doubanio 图必 418）；与 1598 行小海报同走
                              // picHeadersFor（只留 Referer；默认 UA 已由
                              // main() 的 HttpOverrides 换成 iPhone UA）。
                              headers: picHeadersFor(displayPic),
                              errorBuilder: (_, __, ___) =>
                                  _coverPlaceholder())
                          : _coverPlaceholder(),
                      // 海报底部向黑渐隐，接住标题与下方内容。
                      Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.transparent,
                              Colors.black.withOpacity(0.35),
                              Colors.black.withOpacity(0.85),
                            ],
                            stops: const [0.45, 0.75, 1.0],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 元信息行：共N个盘 · 年份 · 地区 · 分类（有才拼，无则跳过）。
                      if (infoPending)
                        const Center(
                            child: _SkeletonBar(width: 220, height: 11))
                      else if (_metaParts().isNotEmpty)
                        Text(
                          _metaParts().join(' · '),
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white70),
                        ),
                      const SizedBox(height: 10),
                      // 简介 2 行，点击展开/收起（录像里是 2 行）。
                      _buildDescription(desc, infoPending),
                      const SizedBox(height: 14),
                      // 加载中（骨架期）显示转圈，对齐录像 m001 标题下的 spinner。
                      if (infoPending) ...[
                        const Center(child: CircularProgressIndicator()),
                        const SizedBox(height: 14),
                      ],
                      // 深色胶囊播放按钮（录像：▶ 播放 凡人修仙传 S01E177 [1.5GB]）。
                      _buildPlayButton(lines),
                      const SizedBox(height: 16),
                      // R34：搜索 / 收藏 / 日历 / … 四圆钮（录像有 5 个，
                      // 下载无对应功能故省略，见 R34 说明；绝不画死按钮）。
                      _buildActionRow(),
                      if (lines.isNotEmpty) ...[
                        const SizedBox(height: 20),
                        _buildEpisodeSection(lines),
                      ],
                      if (info != null && _castNames(info).isNotEmpty) ...[
                        const SizedBox(height: 22),
                        _buildCast(info),
                      ],
                      if (info != null && info.genres.isNotEmpty) ...[
                        const SizedBox(height: 22),
                        _buildGenres(info),
                      ],
                    ],
                  ),
                ),
              ),
              // 无内容且加载完成才显示空态（加载中显示骨架，不闪空态）。
              if (_cards.isEmpty && _groups.isEmpty && !_loading)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: EmptyState(
                      icon: Icons.play_arrow,
                      title: _sourceError ? '该源暂时不可用' : '该源暂无可用资源',
                      message: _detailErrorMessage ??
                          (_sourceError
                              ? '仅显示你选择的这个源，本次请求失败或被限流，可稍后重试。'
                              : '仅显示你选择的这个源，该片在此源暂无可用资源。'),
                      actionLabel: '重试',
                      onAction: _load,
                    ),
                  ),
                ),
                ],
              ),
            ),
          ),
          // R43：停靠窗本体。全屏视图卸载后才挂载（pop 动画期间
          // 先占位黑框），同一 GlobalKey 表面不双挂。
          if (docked)
            Positioned(
              top: topInset,
              left: 0,
              right: 0,
              child: session.fullscreenMounted
                  ? SizedBox(height: dockHeight)
                  : DockedPlayerView(
                      session: session,
                      onExpand: () => unawaited(_expandSession()),
                    ),
            ),
          if (hidden)
            Positioned(
              top: topInset,
              left: 0,
              right: 0,
              child: _hiddenSessionBar(session),
            ),
          // R43：下拉进小窗提示（参考同款文案）。
          if (hidden && _pullDownDistance > 12)
            Positioned(
              top: topInset + 56,
              left: 0,
              right: 0,
              child: Center(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.75),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    _pullDownDistance > 70
                        ? '松手进入小窗播放'
                        : '继续下拉进入小窗播放',
                    style:
                        const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 整页通底模糊海报 + 黑色罩（biecuile 详情页背景）。
  Widget _blurredBackground(String pic) {
    if (pic.isEmpty) return Container(color: Colors.black);
    return Stack(
      fit: StackFit.expand,
      children: [
        ImageFiltered(
          imageFilter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: Image.network(
            pic,
            fit: BoxFit.cover,
            // R40 P3：同 496 行——此前裸加载，doubanio 图必 418；
            // picHeadersFor 只留 Referer，UA 由 HttpOverrides 兜底。
            headers: picHeadersFor(pic),
            errorBuilder: (_, __, ___) => Container(color: Colors.black),
          ),
        ),
        Container(color: Colors.black.withOpacity(0.55)),
      ],
    );
  }

  /// 毛玻璃小圆按钮（返回箭头用）：深色半透明圆底 + 细白边。
  Widget _frostedCircleButton({
    required IconData icon,
    required Color iconColor,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Center(
      child: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black.withOpacity(0.45),
          border: Border.all(color: Colors.white.withOpacity(0.35)),
        ),
        child: IconButton(
          icon: Icon(icon, size: 18, color: iconColor),
          tooltip: tooltip,
          padding: EdgeInsets.zero,
          onPressed: onPressed,
        ),
      ),
    );
  }

  /// 封面失败兜底（真机 CERTIFICATE_VERIFY_FAILED 时不破图）。
  Widget _coverPlaceholder() => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade700, Colors.grey.shade900],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: const Center(
          child: Icon(Icons.movie_rounded, color: Colors.white54, size: 56),
        ),
      );

  /// 豆瓣评分：target.remarks 或 detail remarks 能解析为数字时才有
  ///（与 R33 首页同款规则）；TMDB 评分只在 target 自带时显示。
  double? get _doubanScore {
    final fromTarget = double.tryParse(widget.target.remarks.trim());
    if (fromTarget != null) return fromTarget;
    final info = _info;
    if (info != null) return double.tryParse(info.remarks.trim());
    return null;
  }

  /// 标题下评分芯片行：绿色「豆」+ 分数；target 自带 TMDB 分数时
  /// 再补一个深色 TMDB 芯片。粉色 ✓ 第二评分全工程不存在，不渲染。
  Widget _scoreChips() {
    final douban = _doubanScore;
    final tmdb = widget.target.tmdbScore;
    return Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (douban != null) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFF07C160),
              borderRadius: BorderRadius.circular(4),
            ),
            child: const Text('豆',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.bold)),
          ),
          const SizedBox(width: 6),
          Text(douban.toStringAsFixed(1),
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold)),
        ],
        if (tmdb != null) ...[
          if (douban != null) const SizedBox(width: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFF2A2A33),
              borderRadius: BorderRadius.circular(4),
            ),
            child: const Text('TMDB',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.bold)),
          ),
          const SizedBox(width: 6),
          Text(tmdb.toStringAsFixed(1),
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold)),
        ],
      ],
    );
  }

  /// 元信息行：共N个盘 · 年份 · 地区 · 分类…（有数据的段才拼）。
  /// 「盘」= detail 线路数（录像「共3个盘」即 3 条线路）。
  List<String> _metaParts() {
    final info = _info;
    if (info == null) return const <String>[];
    final parts = <String>[];
    if (info.lines.isNotEmpty) parts.add('共${info.lines.length}个盘');
    if (info.year.isNotEmpty) parts.add(info.year);
    if (info.area.isNotEmpty) parts.add(info.area);
    parts.addAll(info.genres);
    return parts;
  }

  /// R34：深色胶囊播放按钮（录像款）。文案 = 播放/继续播放 + 片名 +
  /// 当前线路首集名（+大小，如 S01E177 [1.5GB]）+ 有断点时追加 mm:ss。
  /// R42：点击行为与文案统一到当前选中线路首集；无分集时才回退
  /// 预解析直链/资源卡。旧版文案是选中线路、动作却播首条预解析
  /// 线路或第 0 线首卡，切到「瓜子网页」点大按钮仍可能播瓜子APP。
  Widget _buildPlayButton(List<DetailLine> lines) {
    final first = _firstPlayable;
    final firstCard = _firstCard;
    // R41（视频实证 + 代码）：有线路、有分集，但无预解析直链、无资源卡
    // 时旧版 canPlay=false，按钮灰掉「暂无资源」，点按零反应。现加第
    // 三路：当前线路首集可走现场 play(flag, token)（与分集行同一条
    // _playResultForLine → _playEpisode 链路），按钮不再死掉；失败
    // 时 _playEpisode 弹 SnackBar 报错，不再无声。
    final hasEpisodes = lines.isNotEmpty &&
        _episodesOfLine(lines[_selectedLineClamped(lines)].line).isNotEmpty;
    final canPlay = first != null || firstCard != null || hasEpisodes;
    // 首播集名：优先当前线路首集，否则首张卡片名。
    String epLabel = '';
    if (lines.isNotEmpty) {
      final eps = _episodesOfLine(lines[_selectedLineClamped(lines)].line);
      if (eps.isNotEmpty) epLabel = _episodeLabel(lines[_selectedLineClamped(lines)].line, eps.first);
    }
    if (epLabel.isEmpty && firstCard != null) epLabel = _cardLabel(firstCard);
    final resume = _primaryResumeSeconds(lines);
    final title = widget.target.title.isNotEmpty
        ? widget.target.title
        : (_info?.title ?? '影片');
    // R40 F6：解析进行中（_isPlayingEpisode）时按钮转圈 + 文案
    // “正在打开播放器…”、不可再点；解析结束/失败时 _playEpisode 的
    // finally 撤掉。视频实证：R39 点“▶ 播放”后 1 秒内无任何反应，
    // 用户只能看到“点了没反应”；MiraPlay 是立刻进播放器黑屏转圈。
    final busy = _isPlayingEpisode;
    final label = busy
        ? '正在打开播放器…'
        : !canPlay
            ? (_loading ? '资源加载中…' : '暂无资源')
            : (resume > 0 ? '继续播放' : '播放') +
                ' $title${epLabel.isEmpty ? '' : ' $epLabel'}' +
                (resume > 0 ? ' · ${_formatClock(resume)}' : '');
    return SizedBox(
      width: double.infinity,
      height: 50,
      child: ElevatedButton.icon(
        onPressed: busy || !canPlay
            ? null
            : hasEpisodes
                ? () {
                    // R42：大按钮与选中线路一致，现场 play 首集；
                    // 预解析直链只在 _playEpisode 解析失败且首集时
                    // 作回退，不再抢在选中线路前面。
                    final lineIndex =
                        lines[_selectedLineClamped(lines)].line;
                    final eps = _episodesOfLine(lineIndex);
                    _playEpisode(
                      _playResultForLine(lineIndex),
                      widget.target.siteKey,
                      eps.first,
                      totalEpisodes: eps.length,
                    );
                  }
                : first != null
                    ? () => _playFirst(first.siteKey, first.line)
                    : () => _playCard(firstCard!),
        icon: busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: Colors.white))
            : const Icon(Icons.play_arrow, size: 22),
        label: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        style: ButtonStyle(
          backgroundColor: MaterialStateProperty.all<Color>(
              const Color(0xFF26262E)),
          foregroundColor: MaterialStateProperty.resolveWith<Color>((states) {
            if (states.contains(MaterialState.disabled)) return Colors.white38;
            return Colors.white;
          }),
          shape: MaterialStateProperty.all<OutlinedBorder>(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(25),
            ),
          ),
          minimumSize:
              MaterialStateProperty.all<Size>(const Size(double.infinity, 50)),
          padding: MaterialStateProperty.all<EdgeInsetsGeometry>(
            const EdgeInsets.symmetric(horizontal: 16),
          ),
          elevation: MaterialStateProperty.all<double>(0),
        ),
      ),
    );
  }

  /// R34：搜索 / 下载 / 收藏 / 日历 / … 五个圆形操作按钮（录像款，56 圆）。
  /// R43 下载已接通（直链文件真下载，HLS 明确提示不支持）；每个按钮都有真实动作。
  Widget _buildActionRow() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _circleAction(
          icon: Icons.search,
          tooltip: '搜索',
          onPressed: _openSearch,
        ),
        const SizedBox(width: 24),
        _circleAction(
          icon: Icons.download_outlined,
          tooltip: '下载',
          onPressed: _showDownloadSheet,
        ),
        const SizedBox(width: 24),
        _circleAction(
          icon: _favorite ? Icons.favorite : Icons.favorite_border,
          iconColor: _favorite ? AppTheme.pink : Colors.white,
          tooltip: _favorite ? '已收藏' : '收藏',
          onPressed: _toggleFavorite,
        ),
        const SizedBox(width: 24),
        _circleAction(
          icon: Icons.calendar_month_outlined,
          tooltip: '追更日历',
          onPressed: _showFollowSheet,
        ),
        const SizedBox(width: 24),
        _circleAction(
          key: _moreButtonKey,
          icon: Icons.more_horiz,
          tooltip: '更多',
          onPressed: _showMoreMenu,
        ),
      ],
    );
  }

  Widget _circleAction({
    Key? key,
    required IconData icon,
    Color iconColor = Colors.white,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Container(
      key: key,
      width: 56,
      height: 56,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: const Color(0xFF26262E).withOpacity(0.85),
        border: Border.all(color: Colors.white.withOpacity(0.14)),
      ),
      child: IconButton(
        icon: Icon(icon, size: 24, color: iconColor),
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        onPressed: onPressed,
      ),
    );
  }

  /// R34：简介 2 行居中（录像款），超出可点展开/收起。
  Widget _buildDescription(String desc, bool pending) {
    if (pending) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SkeletonBar(height: 11),
          SizedBox(height: 6),
          _SkeletonBar(height: 11),
        ],
      );
    }
    if (desc.isEmpty) return const SizedBox.shrink();
    final collapsible = desc.length > 60;
    return GestureDetector(
      onTap: collapsible
          ? () {
              if (!mounted) return;
              setState(() => _descExpanded = !_descExpanded);
            }
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            desc,
            textAlign: TextAlign.center,
            maxLines: _descExpanded ? null : 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13,
              color: Colors.white70,
              height: 1.5,
            ),
          ),
          if (collapsible)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                _descExpanded ? '收起' : '展开全文',
                textAlign: TextAlign.center,
                style: const TextStyle(
                    fontSize: 12, color: Colors.lightBlueAccent),
              ),
            ),
        ],
      ),
    );
  }

  // ================= 选集 =================

  /// 当前线路下标（越界时回退 0，避免 detail 切片后残留旧下标）。
  int _selectedLineClamped(List<DetailLine> lines) {
    if (lines.isEmpty) return 0;
    if (_selectedLine < 0) return 0;
    if (_selectedLine >= lines.length) return lines.length - 1;
    return _selectedLine;
  }

  /// 某线路序号对应的剧集列表（_lineEpisodes 的键是站点#线路序号）。
  List<DetailEpisode> _episodesOfLine(int lineIndex) {
    return _lineEpisodes[_episodeKey(widget.target.siteKey, lineIndex)] ??
        const <DetailEpisode>[];
  }

  /// 当前线路剧集（倒序时反转；范围胶囊按此顺序分页）。
  List<DetailEpisode> get _sortedEpisodes {
    final info = _info;
    if (info == null || info.lines.isEmpty) return const <DetailEpisode>[];
    final eps = _episodesOfLine(
        info.lines[_selectedLineClamped(info.lines)].line);
    if (!_descending) return eps;
    return eps.reversed.toList(growable: false);
  }

  /// 范围页数（20 集一页）与标签（1-20 / 21-40 / 41-44）。
  List<String> _rangeLabels(int total) {
    final labels = <String>[];
    for (var start = 0; start < total; start += 20) {
      final end = (start + 20 < total) ? start + 20 : total;
      labels.add('${start + 1}-$end');
    }
    return labels;
  }

  int _rangePageClamped(int total) {
    final pages = (total + 19) ~/ 20;
    if (pages <= 0) return 0;
    if (_rangePage < 0) return 0;
    if (_rangePage >= pages) return pages - 1;
    return _rangePage;
  }

  /// 当前范围页内的剧集（排序后分页）。
  List<DetailEpisode> get _pageEpisodes {
    final sorted = _sortedEpisodes;
    final page = _rangePageClamped(sorted.length);
    final start = page * 20;
    final end = (start + 20 < sorted.length) ? start + 20 : sorted.length;
    if (start >= sorted.length) return const <DetailEpisode>[];
    return sorted.sublist(start, end);
  }

  /// 剧集行文案：原始集名 + 大小（网盘文件名自带 [size] 前缀时不重复拼）。
  String _episodeLabel(int lineIndex, DetailEpisode ep) {
    final size = _sizeForEpisode(lineIndex, ep.index);
    if (size.isEmpty || ep.name.contains(size)) return ep.name;
    return '${ep.name} [$size]';
  }

  /// 某集对应的资源卡片大小标签（无卡片/无大小时为空）。
  String _sizeForEpisode(int lineIndex, int episodeIndex) {
    for (final c in _cards) {
      if (c.line == lineIndex && c.index == episodeIndex) return c.size;
    }
    return '';
  }

  /// 资源卡片文案：原始名（已含 [size] 前缀，如 [71.2MB]片头.mp4）。
  String _cardLabel(ResourceCard card) {
    if (card.name.isNotEmpty) return card.name;
    if (card.size.isNotEmpty) return '[${card.size}]${card.fileName}';
    return card.fileName;
  }

  /// 选集区：标题行（线路胶囊 + 列表/方块切换 + 正序 pill）+
  /// 范围胶囊 + 剧集列表行 / 4 列方块。
  Widget _buildEpisodeSection(List<DetailLine> lines) {
    final selected = _selectedLineClamped(lines);
    final sorted = _sortedEpisodes;
    final ranges = _rangeLabels(sorted.length);
    final page = _rangePageClamped(sorted.length);
    final pageEps = _pageEpisodes;
    final lineIndex = lines[selected].line;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 标题行：选集 + 横滑区（线路胶囊 → 视图切换 → 正序 pill）。
        Row(
          children: [
            const Text('选集',
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Colors.white)),
            const SizedBox(width: 12),
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var i = 0; i < lines.length; i++) ...[
                      _lineCapsule(lines[i], i == selected, () {
                        if (i == selected) {
                          _showLinesSheet(lines);
                        } else {
                          setState(() {
                            _selectedLine = i;
                            _rangePage = 0;
                          });
                        }
                      }),
                      const SizedBox(width: 8),
                    ],
                    _viewPill(
                      icon: Icons.list_rounded,
                      selected: !_gridView,
                      tooltip: '列表视图',
                      onTap: () {
                        if (_gridView) setState(() => _gridView = false);
                      },
                    ),
                    const SizedBox(width: 8),
                    _viewPill(
                      icon: Icons.grid_view_rounded,
                      selected: _gridView,
                      tooltip: '方块视图',
                      onTap: () {
                        if (!_gridView) setState(() => _gridView = true);
                      },
                    ),
                    const SizedBox(width: 8),
                    _sortPill(),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // 范围胶囊：20 集一页，按真实集数算出（1-20 / 21-40 / 41-44）。
        if (ranges.length > 1)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < ranges.length; i++) ...[
                  _rangeCapsule(ranges[i], i == page, () {
                    if (i != page) setState(() => _rangePage = i);
                  }),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
        if (ranges.length > 1) const SizedBox(height: 10),
        // 剧集：列表行（真实集名 + 大小/断点）或 4 列方块（第N集）。
        if (_gridView)
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 4,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
              childAspectRatio: 2.1,
            ),
            itemCount: pageEps.length,
            itemBuilder: (_, i) {
              final ep = pageEps[i];
              // 方块文案是位置编号（第N集，N = 排序后全局序号），与录像一致；
              // 真实集名在列表视图里，点方块照样播对应集。
              final number = page * 20 + i + 1;
              return _gridEpisodeButton(
                label: '第$number集',
                onTap: () => _playEpisode(
                  _playResultForLine(lineIndex),
                  widget.target.siteKey,
                  ep,
                  totalEpisodes: sorted.length,
                ),
              );
            },
          )
        else
          Column(
            children: [
              for (final ep in pageEps)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _episodeRow(lineIndex, ep, sorted.length),
                ),
            ],
          ),
      ],
    );
  }

  /// 线路胶囊：当前线路粉底（点开播放线路弹层），其余深底（点按直切）。
  Widget _lineCapsule(DetailLine line, bool selected, VoidCallback onTap) {
    final label = line.flag.isEmpty ? '线路 ${line.line + 1}' : line.flag;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? AppTheme.pink : const Color(0xFF26262E),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label,
                style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white)),
            if (!selected) ...[
              const SizedBox(width: 2),
              const Icon(Icons.keyboard_arrow_down,
                  size: 15, color: Colors.white70),
            ],
          ],
        ),
      ),
    );
  }

  /// 视图切换小胶囊（列表/方块）：选中态粉色图标。
  Widget _viewPill({
    required IconData icon,
    required bool selected,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: const Color(0xFF26262E),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Icon(icon,
            size: 16,
            color: selected ? AppTheme.pink : Colors.white70),
      ),
    );
  }

  /// 正序/倒序 pill：点按切换排序并回到第一页。
  Widget _sortPill() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() {
          _descending = !_descending;
          _rangePage = 0;
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: const Color(0xFF26262E),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_descending ? '倒序' : '正序',
                style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white)),
            const SizedBox(width: 2),
            const Icon(Icons.swap_vert, size: 15, color: Colors.white70),
          ],
        ),
      ),
    );
  }

  /// 范围胶囊（1-20 / 21-40 / 41-44）：选中粉底。
  Widget _rangeCapsule(String label, bool selected, VoidCallback onTap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? AppTheme.pink : const Color(0xFF26262E),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: Colors.white)),
      ),
    );
  }

  /// 剧集列表行：深底圆角行，左真实集名，右断点（已看到 mm:ss）或大小。
  Widget _episodeRow(int lineIndex, DetailEpisode ep, int totalEpisodes) {
    final resume = _resumeSecondsFor(lineIndex, ep);
    final size = _sizeForEpisode(lineIndex, ep.index);
    final trailing = resume > 0
        ? '已看到 ${_formatClock(resume)}'
        : (size.isNotEmpty && !ep.name.contains(size) ? size : '');
    // R43 媒体徽章：从真实集名+大小解析（4K/1080P/HDR/杜比/WEB-DL/大小等），
    // 解析不到不显示；受「启用 + 在资源卡片中显示」开关控制。
    // 注：资源页订阅卡（源名无规格信息）不挂徽章，挂在详情页资源行。
    final badgeLabels = nameBadgeLabels(
        size.isEmpty ? ep.name : '${ep.name} $size');
    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      decoration: BoxDecoration(
        color: const Color(0xFF26262E).withOpacity(0.85),
        borderRadius: BorderRadius.circular(10),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _playEpisode(
          _playResultForLine(lineIndex),
          widget.target.siteKey,
          ep,
          totalEpisodes: totalEpisodes,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      _episodeLabel(lineIndex, ep),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          const TextStyle(fontSize: 14, color: Colors.white),
                    ),
                    ListenableBuilder(
                      listenable: MediaBadgeSettings.instance,
                      builder: (_, __) {
                        final s = MediaBadgeSettings.instance;
                        if (!s.enabled ||
                            !s.showOnCards ||
                            badgeLabels.isEmpty) {
                          return const SizedBox.shrink();
                        }
                        return Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: MediaBadgeRow(
                              labels: badgeLabels, compact: true),
                        );
                      },
                    ),
                  ],
                ),
              ),
              if (trailing.isNotEmpty) ...[
                const SizedBox(width: 8),
                Text(trailing,
                    style:
                        const TextStyle(fontSize: 12, color: Colors.white54)),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 方块视图按钮（第N集）。
  Widget _gridEpisodeButton(
      {required String label, required VoidCallback onTap}) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF26262E).withOpacity(0.85),
        borderRadius: BorderRadius.circular(10),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Center(
          child: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, color: Colors.white)),
        ),
      ),
    );
  }

  /// 某集的续播秒数（Store 内存进度，sessionKey 与 _openPlayer 同格式）。
  double _resumeSecondsFor(int lineIndex, DetailEpisode ep) {
    final key =
        '${widget.target.siteKey}::${widget.target.id}::$lineIndex::${ep.index}';
    return widget.store.resumePosition(key);
  }

  /// 某线路对应的 PlayResult（预解析直链）；无预解析结果时合成一个
  /// 空地址 PlayResult，_playEpisode 会现场 play(flag, token) 再播，
  /// 失败给明确提示（网盘未登录等），不误报无线路。
  PlayResult _playResultForLine(int lineIndex) {
    for (final g in _groups) {
      for (final r in g.results) {
        if (r.line == lineIndex) return r;
      }
    }
    final info = _info;
    // R42：按 DetailLine.line 查找，不能把 lineIndex 当数组下标；
    // 空 flag/空块跳线后两者不一致，旧写法会拿错线路 flag。
    String? infoFlag;
    if (info != null) {
      for (final line in info.lines) {
        if (line.line == lineIndex) {
          infoFlag = line.flag;
          break;
        }
      }
    }
    final flag = infoFlag ??
        (_lineFlags[_episodeKey(widget.target.siteKey, lineIndex)] ?? '');
    return PlayResult(url: '', flag: flag, line: lineIndex);
  }

  // ================= 演员 / 分类 =================

  /// 演员名：detail 的 actor 字段（逗号/顿号分隔的真实人名），取前 8 个。
  /// 无头像数据，用人物轮廓图标圆圈代替，绝不编造头像或人名。
  List<String> _castNames(VideoDetailInfo info) {
    final names = info.actor
        .split(RegExp(r'[,，、/；;]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    return names.length > 8 ? names.sublist(0, 8) : names;
  }

  Widget _buildCast(VideoDetailInfo info) {
    final names = _castNames(info);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('演员阵容',
            style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Colors.white)),
        const SizedBox(height: 10),
        SizedBox(
          height: 92,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            itemCount: names.length,
            itemBuilder: (_, i) => Padding(
              padding: EdgeInsets.only(right: i == names.length - 1 ? 0 : 16),
              child: SizedBox(
                width: 64,
                child: Column(
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Color(0xFF26262E),
                      ),
                      child: const Icon(Icons.person_outline,
                          size: 28, color: Colors.white54),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      names[i],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style:
                          const TextStyle(fontSize: 12, color: Colors.white),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 分类 chips：只用 detail 的 vod_class 真实分类，无数据时整个区不渲染。
  Widget _buildGenres(VideoDetailInfo info) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('分类',
            style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Colors.white)),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final g in info.genres)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFF26262E).withOpacity(0.85),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(g,
                    style:
                        const TextStyle(fontSize: 13, color: Colors.white)),
              ),
          ],
        ),
      ],
    );
  }

  // ================= 弹层 =================

  /// 播放线路弹层（录像 32 秒帧）：标题「播放线路 · 当前线路名」+ X，
  /// 每行：线路名（N 个视频）+ 当前行粉色对勾。点行切线路并回到第一页。
  Future<void> _showLinesSheet(List<DetailLine> lines) async {
    final selected = _selectedLineClamped(lines);
    final result = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: const Color(0xFF1C1C22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).dividerColor,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '播放线路 · ${_lineDisplayName(lines[selected])}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: Colors.white),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white70),
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                for (var i = 0; i < lines.length; i++)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      '${_lineDisplayName(lines[i])}（${_episodesOfLine(lines[i].line).length} 个视频）',
                      style:
                          const TextStyle(fontSize: 15, color: Colors.white),
                    ),
                    trailing: i == selected
                        ? const Icon(Icons.check,
                            color: AppTheme.pink, size: 22)
                        : null,
                    onTap: () => Navigator.of(ctx).pop(i),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (result == null || result == selected || !mounted) return;
    setState(() {
      _selectedLine = result;
      _rangePage = 0;
    });
  }

  String _lineDisplayName(DetailLine line) =>
      line.flag.isEmpty ? '线路 ${line.line + 1}' : line.flag;

  /// 追更日历弹层（录像 m003/m004）：海报 + 标题 + 共 N 集 + 简介 +
  /// 月历（今天红点，可左右切月）+ 绿色「+ 加入追更」/「✓ 追更中」+ X。
  /// R36 更新日绿圈：已登录 Trakt 时按真实 Trakt 日历圈出本片当月
  /// 的播出日（绿圈）；未登录时不画圈（绝不编造播出日），月历下方
  /// 给一行「登录 Trakt 后显示真实追更日期」，点它进 Trakt 登录页。
  /// 拉取失败时静默回退为无圈，不在弹层内报错。月历与追更开关本身是真实的。
  Future<void> _showFollowSheet() async {
    final info = _info;
    final lines = info?.lines ?? const <DetailLine>[];
    final totalEpisodes = lines.isEmpty
        ? null
        : _episodesOfLine(lines[_selectedLineClamped(lines)].line).length;
    final displayPic = widget.target.pic.isNotEmpty
        ? widget.target.pic
        : (info != null ? info.pic : '');
    final desc = (info != null && info.content.isNotEmpty)
        ? info.content
        : widget.target.remarks;
    final now = DateTime.now();
    var shownMonth = DateTime(now.year, now.month);
    var following = _following;

    // ---- R36：Trakt 追更日历（弹层会话内缓存，按月拉取一次） ----
    // airDaysByMonth：'年-月' -> 当月本片播出日（day 的集合），只放
    // Trakt 真实返回的日期，未登录/拉取失败时该月无条目、无圈。
    // airRequested：已发起过拉取的月份（避免重复请求与重复排队）。
    final airDaysByMonth = <String, Set<int>>{};
    final airRequested = <String>{};

    /// 拉取某月 Trakt 日历并筛出本片的播出日。匹配：优先 entry.traktId
    ///（详情页关注后 stamp 写回的 id），否则标题归一化相等（best-effort）。
    /// 注意：详情页不用 TMDB 反查海报/标题（无详情元数据刮削功能，
    /// 见 R41 说明 §6），这里只用 Trakt 自身的标题与 id 做匹配。
    Future<void> loadAirDays(
        DateTime month, void Function(void Function()) setSheetState) async {
      final key = '${month.year}-${month.month}';
      if (airDaysByMonth.containsKey(key) || airRequested.contains(key)) {
        return;
      }
      airRequested.add(key);
      Set<int> days = <int>{};
      try {
        final daysInMonth = DateTime(month.year, month.month + 1, 0).day;
        final airings = await TraktService.instance.fetchCalendar(
          DateTime(month.year, month.month, 1),
          daysInMonth,
        );
        final entry =
            UserLibrary.instance.findByKey(UserLibrary.keyFor(widget.target));
        final titleNorm = widget.target.title.trim().toLowerCase();
        for (final airing in airings) {
          if (airing.firstAired.year != month.year ||
              airing.firstAired.month != month.month) {
            continue;
          }
          final byId =
              entry?.traktId != null && airing.traktId == entry!.traktId;
          final byTitle = titleNorm.isNotEmpty &&
              airing.title.trim().toLowerCase() == titleNorm;
          if (byId || byTitle) days.add(airing.firstAired.day);
        }
      } catch (_) {
        // 静默回退：无圈，不在弹层内报错；下次切月/重开再试。
        days = <int>{};
      }
      try {
        setSheetState(() => airDaysByMonth[key] = days);
      } catch (_) {
        // 弹层已关闭，丢弃结果。
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1C1C22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (sheetCtx, setSheetState) {
            // R36：已登录 Trakt 时按需拉取当前月的真实播出日（每会话每月一次）；
            // 未登录时不拉取、不画圈。post-frame 触发，避免 build 中 setState。
            final traktLoggedIn = TraktService.instance.isLoggedIn;
            final monthKey = '${shownMonth.year}-${shownMonth.month}';
            final airDays = airDaysByMonth[monthKey] ?? const <int>{};
            final airLoading = traktLoggedIn &&
                !airDaysByMonth.containsKey(monthKey) &&
                airRequested.contains(monthKey);
            if (traktLoggedIn && !airDaysByMonth.containsKey(monthKey)) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                unawaited(loadAirDays(shownMonth, setSheetState));
              });
            }
            return SafeArea(
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 40,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Theme.of(sheetCtx).dividerColor,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      // 头：海报 + 标题 + 共 N 集 + 简介。
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: Container(
                              width: 64,
                              height: 96,
                              color: const Color(0xFF26262E),
                              child: displayPic.isNotEmpty
                                  ? Image.network(displayPic,
                                      fit: BoxFit.cover,
                                      headers: picHeadersFor(displayPic),
                                      errorBuilder: (_, __, ___) =>
                                          const Center(
                                              child: Icon(
                                                  Icons.movie_rounded,
                                                  color: Colors.white24)))
                                  : const Center(
                                      child: Icon(Icons.movie_rounded,
                                          color: Colors.white24)),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  widget.target.title.isNotEmpty
                                      ? widget.target.title
                                      : (info?.title ?? '影片'),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.white),
                                ),
                                if (totalEpisodes != null) ...[
                                  const SizedBox(height: 4),
                                  Text('共 $totalEpisodes 集',
                                      style: const TextStyle(
                                          fontSize: 13,
                                          color: Colors.white70)),
                                ],
                                if (desc.isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(desc,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                          fontSize: 12,
                                          color: Colors.white54,
                                          height: 1.4)),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      // 月份切换。
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.chevron_left,
                                color: Colors.white70),
                            tooltip: '上个月',
                            onPressed: () => setSheetState(() {
                              shownMonth = DateTime(
                                  shownMonth.year, shownMonth.month - 1);
                            }),
                          ),
                          Text(
                            '${shownMonth.year}年${shownMonth.month}月',
                            style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                                color: Colors.white),
                          ),
                          // R36：本月 Trakt 日历拉取中的小转圈。
                          if (airLoading) ...[
                            const SizedBox(width: 8),
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                          IconButton(
                            icon: const Icon(Icons.chevron_right,
                                color: Colors.white70),
                            tooltip: '下个月',
                            onPressed: () => setSheetState(() {
                              shownMonth = DateTime(
                                  shownMonth.year, shownMonth.month + 1);
                            }),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      _monthGrid(shownMonth, now, airDays: airDays),
                      // R36：未登录 Trakt 时不画更新日圈（绝不编造播出日），
                      // 只给一行入口；点它关掉本弹层、打开 Trakt 登录页。
                      if (!traktLoggedIn) ...[
                        const SizedBox(height: 10),
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () async {
                            Navigator.of(sheetCtx).pop();
                            await showTraktSheet(context);
                          },
                          child: const Text(
                            '登录 Trakt 后显示真实追更日期',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: 13, color: Colors.lightBlueAccent),
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      // 加入追更 / 追更中 + X。
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 48,
                              child: ElevatedButton(
                                onPressed: () async {
                                  // R36：先记下切换前的条目（取消追剧时要凭它
                                  // 的 traktId/tmdbId 把该片移出 Trakt  watchlist）。
                                  final libKey =
                                      UserLibrary.keyFor(widget.target);
                                  final preEntry = UserLibrary.instance
                                      .findByKey(libKey);
                                  final nowFollowing = await UserLibrary
                                      .instance
                                      .toggleFollowing(widget.target,
                                          totalEpisodes: totalEpisodes);
                                  if (!mounted) return;
                                  setSheetState(
                                      () => following = nowFollowing);
                                  setState(
                                      () => _following = nowFollowing);
                                  _cardHint(nowFollowing
                                      ? '已加入追更，可在「我的·追剧」查看'
                                      : '已取消追更');
                                  // R36：Trakt 双向推送（后台 fire-and-forget，
                                  // 仅在日历弹层的追更开关处做；爱心是收藏，不碰）。
                                  // 本地追剧态已正确，推送失败不弹错、不回滚，
                                  // 下次进我的页同步时再对账。
                                  if (TraktService.instance.isLoggedIn) {
                                    if (nowFollowing) {
                                      if (preEntry?.traktId != null) {
                                        // 切换前已有 Trakt id（如历史/收藏里
                                        // 带过）：不再重复推送，只把 id 写回
                                        // 新建的追剧条目。
                                        unawaited(UserLibrary.instance
                                            .stampTraktIds(
                                                libKey,
                                                preEntry!.traktId!,
                                                preEntry.tmdbId));
                                      } else {
                                        unawaited(_pushFollowToTrakt());
                                      }
                                    } else if (preEntry?.traktId != null ||
                                        preEntry?.tmdbId != null) {
                                      unawaited(_pushUnfollowToTrakt(
                                          preEntry?.traktId,
                                          preEntry?.tmdbId));
                                    }
                                  }
                                },
                                style: ButtonStyle(
                                  backgroundColor:
                                      MaterialStateProperty.all<Color>(
                                          const Color(0xFF07C160)),
                                  foregroundColor:
                                      MaterialStateProperty.all<Color>(
                                          Colors.white),
                                  shape: MaterialStateProperty.all<
                                      OutlinedBorder>(
                                    RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(24),
                                    ),
                                  ),
                                  elevation:
                                      MaterialStateProperty.all<double>(0),
                                ),
                                child: Text(
                                  following ? '✓ 追更中' : '+ 加入追更',
                                  style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Container(
                            width: 48,
                            height: 48,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              color: Color(0xFF26262E),
                            ),
                            child: IconButton(
                              icon: const Icon(Icons.close,
                                  color: Colors.white70),
                              tooltip: '关闭',
                              onPressed: () => Navigator.of(sheetCtx).pop(),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// 月历网格：周日开头；今天下方红点；其余日期白字。
  /// R36：[airDays] 是 Trakt 真实返回的本片当月播出日（day 的集合），
  /// 有绿圈；未登录或拉取失败时为空集、不画圈（绝不编造播出日）。
  Widget _monthGrid(DateTime month, DateTime today,
      {Set<int> airDays = const <int>{}}) {
    const weekdays = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];
    final first = DateTime(month.year, month.month, 1);
    final daysInMonth = DateTime(month.year, month.month + 1, 0).day;
    // DateTime.weekday：周一=1 … 周日=7；周日开头故偏移 = weekday % 7。
    final leading = first.weekday % 7;
    final cells = <Widget>[];
    for (var i = 0; i < leading; i++) cells.add(const SizedBox());
    for (var d = 1; d <= daysInMonth; d++) {
      final isToday = d == today.day &&
          month.year == today.year &&
          month.month == today.month;
      final isAirDay = airDays.contains(d);
      cells.add(
        SizedBox(
          height: 44,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                decoration: isAirDay
                    ? BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                            color: const Color(0xFF07C160), width: 1.5),
                      )
                    : null,
                child: Text('$d',
                    style: TextStyle(
                        fontSize: 15,
                        color: Colors.white,
                        fontWeight:
                            isToday ? FontWeight.bold : FontWeight.normal)),
              ),
              const SizedBox(height: 3),
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isToday ? Colors.redAccent : Colors.transparent,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        Row(
          children: [
            for (final w in weekdays)
              Expanded(
                child: Center(
                  child: Text(w,
                      style: TextStyle(
                          fontSize: 11,
                          color: Colors.white.withOpacity(0.4))),
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        GridView.count(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          crossAxisCount: 7,
          children: cells,
        ),
      ],
    );
  }

  /// R34：「…」菜单——只有「排序」是真实动作（投屏/评论无对应功能，
  /// 不画死按钮）。点按切换正序/倒序并回到第一页。
  Future<void> _showMoreMenu() async {
    final box = _moreButtonKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final offset = box.localToGlobal(Offset.zero);
    final screen = MediaQuery.of(context).size;
    final result = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(
            offset.dx - 120, offset.dy + box.size.height + 8, 160, 96),
        Offset.zero & screen,
      ),
      color: const Color(0xFF1E1E24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      items: <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          value: 'sort',
          child: Row(
            children: [
              Text(
                _descending ? '排序：倒序' : '排序：正序',
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
              const Spacer(),
              const Icon(Icons.check_rounded,
                  size: 18, color: AppTheme.pink),
            ],
          ),
        ),
      ],
    );
    if (result == 'sort' && mounted) {
      setState(() {
        _descending = !_descending;
        _rangePage = 0;
      });
    }
  }

  /// R19 #3：搜索图标 —— push App 现有 SearchPage（不改搜索页源码），
  /// 并接上 onTapItem 让搜索结果可继续进入详情页，不留死按钮。
  void _openSearch() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (searchCtx) => SearchPage(
        store: widget.store,
        onTapItem: (VideoItem item) {
          Navigator.of(searchCtx).push(MaterialPageRoute<void>(
            builder: (_) => VideoDetailPage(store: widget.store, target: item),
          ));
        },
      ),
    ));
  }

  /// R36：追剧 Trakt 推送（详情页关注后，后台 fire-and-forget）：
  /// 本地追剧态是真相源，推送失败不弹错、不改本地，下次进我的页
  /// 同步（_maybeSyncTrakt）时再对账；失败只记一笔日志。
  /// 查不到 Trakt 匹配（searchShow 返回 null）时静默跳过，不建假条目。
  Future<void> _pushFollowToTrakt() async {
    try {
      final key = UserLibrary.keyFor(widget.target);
      final found =
          await TraktService.instance.searchShow(widget.target.title);
      if (found == null) return;
      await TraktService.instance
          .addToWatchlist(traktId: found.traktId, tmdbId: found.tmdbId);
      await UserLibrary.instance
          .stampTraktIds(key, found.traktId, found.tmdbId);
    } catch (e) {
      AppLogger.instance.warn('Trakt 追剧推送失败：$e',
          screen: '详情', operation: 'trakt-push-follow');
    }
  }

  /// R36：取消追剧的 Trakt 推送（后台 fire-and-forget，失败处理同上）。
  Future<void> _pushUnfollowToTrakt(int? traktId, int? tmdbId) async {
    try {
      await TraktService.instance
          .removeFromWatchlist(traktId: traktId, tmdbId: tmdbId);
    } catch (e) {
      AppLogger.instance.warn('Trakt 取消追剧推送失败：$e',
          screen: '详情', operation: 'trakt-push-unfollow');
    }
  }

  /// R34：收藏 —— UserLibrary 持久化（替代 R19 的本地 State），
  /// 我的·收藏即时可见。
  Future<void> _toggleFavorite() async {
    if (!mounted) return;
    final total = _totalEpisodesForSelectedLine();
    final nowFav = await UserLibrary.instance
        .toggleFavorite(widget.target, totalEpisodes: total);
    if (!mounted) return;
    setState(() => _favorite = nowFav);
    _cardHint(nowFav ? '已加入收藏' : '已取消收藏');
  }

  /// R43 对照修正：参考视频里详情页下载按钮打开选集弹层，可逐集
  /// 多选/全选后批量加入下载。当前线路有集数时列全部集；只有资源
  /// 卡片时列卡片；都没有时退回已预解析的单条资源。确认后逐集现场
  /// 解析并入队（直链真下载，HLS/DASH 由 DownloadManager 明确拒绝），
  /// 解析失败/不支持的集数计数汇总提示，绝不假装全部成功。
  Future<void> _showDownloadSheet() async {
    final info = _info;
    var choices = <_DownloadChoice>[];
    var lineIndex = 0;
    var protocolFlag = '';
    var unit = '集';
    if (info != null && info.lines.isNotEmpty) {
      lineIndex = info.lines[_selectedLineClamped(info.lines)].line;
      protocolFlag =
          _lineFlags[_episodeKey(widget.target.siteKey, lineIndex)] ??
              info.lines[_selectedLineClamped(info.lines)].flag;
      final eps = List<DetailEpisode>.of(_episodesOfLine(lineIndex))
        ..sort((a, b) => a.index.compareTo(b.index));
      choices = <_DownloadChoice>[
        for (final ep in eps) _DownloadChoice(name: ep.name, episode: ep),
      ];
    }
    if (choices.isEmpty && _cards.isNotEmpty) {
      final cards = List<ResourceCard>.of(_cards)
        ..sort((a, b) {
          final byLine = a.line.compareTo(b.line);
          return byLine != 0 ? byLine : a.index.compareTo(b.index);
        });
      choices = <_DownloadChoice>[
        for (final card in cards)
          _DownloadChoice(name: _cardLabel(card), card: card),
      ];
      unit = '项';
    }
    if (choices.isEmpty && _firstPlayable != null) {
      choices = <_DownloadChoice>[
        _DownloadChoice(name: '当前资源', directResult: _firstPlayable!.line),
      ];
      unit = '项';
    }
    if (choices.isEmpty) {
      _cardHint('暂无可下载的资源，请等资源加载完成后再试。');
      return;
    }

    final selected = await showModalBottomSheet<Set<int>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) {
        final picked = <int>{};
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final allPicked = picked.length == choices.length;
            return Container(
              height: MediaQuery.of(context).size.height * 0.88,
              decoration: const BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
              ),
              child: SafeArea(
                top: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const SizedBox(height: 10),
                    Center(
                      child: Container(
                        width: 44,
                        height: 5,
                        decoration: BoxDecoration(
                          color: Colors.grey.shade700,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 18, 12, 0),
                      child: Row(
                        children: [
                          const Text('下载',
                              style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 28,
                                  fontWeight: FontWeight.bold)),
                          const Spacer(),
                          IconButton(
                            icon: const Icon(Icons.close, color: Colors.grey),
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 2, 20, 12),
                      child: Row(
                        children: [
                          Text('共 ${choices.length} $unit，已选 ${picked.length} $unit',
                              style: const TextStyle(
                                  color: Colors.grey, fontSize: 15)),
                          const Spacer(),
                          GestureDetector(
                            onTap: () => setSheetState(() {
                              if (allPicked) {
                                picked.clear();
                              } else {
                                picked.addAll(
                                    List<int>.generate(choices.length, (i) => i));
                              }
                            }),
                            child: Text(allPicked ? '取消全选' : '全选',
                                style: const TextStyle(
                                    color: AppTheme.pink, fontSize: 16)),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                        itemCount: choices.length,
                        itemBuilder: (context, i) {
                          final isPicked = picked.contains(i);
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(18),
                              onTap: () => setSheetState(() {
                                if (isPicked) {
                                  picked.remove(i);
                                } else {
                                  picked.add(i);
                                }
                              }),
                              child: Container(
                                height: 58,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 18),
                                decoration: BoxDecoration(
                                  color: isPicked
                                      ? const Color(0xFF3A0E1E)
                                      : AppTheme.darkSurface,
                                  borderRadius: BorderRadius.circular(18),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(choices[i].name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 17)),
                                    ),
                                    Icon(
                                      isPicked
                                          ? Icons.check_circle
                                          : Icons.radio_button_unchecked,
                                      color: isPicked
                                          ? AppTheme.pink
                                          : Colors.grey,
                                      size: 26,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                      child: SizedBox(
                        height: 56,
                        child: FilledButton(
                          onPressed: picked.isEmpty
                              ? null
                              : () => Navigator.of(context)
                                  .pop(Set<int>.of(picked)),
                          style: FilledButton.styleFrom(
                            backgroundColor: AppTheme.pink,
                            disabledBackgroundColor: const Color(0xFF7A1038),
                            disabledForegroundColor: Colors.white54,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(18)),
                            textStyle: const TextStyle(
                                fontSize: 17, fontWeight: FontWeight.bold),
                          ),
                          child: Text(picked.isEmpty
                              ? '选择要下载的${unit == '集' ? '集数' : '资源'}'
                              : '下载 ${picked.length} $unit'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (selected == null || selected.isEmpty || !mounted) return;
    final ordered = selected.toList()..sort();
    await _enqueueDownloadChoices(
      <_DownloadChoice>[for (final i in ordered) choices[i]],
      lineIndex: lineIndex,
      protocolFlag: protocolFlag,
      unit: unit,
    );
  }

  /// 逐集解析并入队。解析走独立 client，不占用播放防重入状态，
  /// 失败不逐集弹 toast，最后汇总一次。
  Future<void> _enqueueDownloadChoices(
    List<_DownloadChoice> choices, {
    required int lineIndex,
    required String protocolFlag,
    required String unit,
  }) async {
    final title = widget.target.title.isNotEmpty
        ? widget.target.title
        : (_info?.title ?? '影片');
    final poster = widget.target.pic.isNotEmpty
        ? widget.target.pic
        : (_info?.pic ?? '');
    final site = _siteOf(widget.target.siteKey);
    var added = 0;
    var failed = 0;
    String? firstReason;
    for (final choice in choices) {
      PlayResult? result = choice.directResult;
      if (result == null && site != null) {
        final flag = choice.card?.flag ?? protocolFlag;
        final token = choice.card?.token ?? choice.episode?.token ?? '';
        if (flag.isNotEmpty && token.isNotEmpty) {
          final client = NodeCatClient(manager: AppRuntime.instance.manager);
          try {
            final urls = await client
                .play(site, flag, token)
                .timeout(AppConfig.playTimeout);
            final real = urls.firstWhere((r) => r.url.isNotEmpty,
                orElse: () => const PlayResult(url: ''));
            if (real.url.isNotEmpty) {
              result = PlayResult(
                url: real.url,
                headers: real.headers,
                flag: flag,
                line: choice.card?.line ?? lineIndex,
                needsWebParse: real.needsWebParse,
              );
            }
          } catch (e) {
            AppLogger.instance.warn(
                '下载解析失败 ${choice.name} type=${e.runtimeType}',
                screen: '详情',
                operation: 'download-resolve');
          } finally {
            client.dispose();
          }
        }
      }
      // 首集预解析直链兜底（与播放链一致，只对首集成立）。
      if ((result == null || result.url.isEmpty) &&
          choice.episode != null &&
          choice.episode!.index == 0) {
        final fallback = _playResultForLine(lineIndex);
        if (fallback.url.isNotEmpty) result = fallback;
      }
      final webPageOnly = result != null &&
          result.needsWebParse &&
          !RegExp(r'\.(mp4|mkv|mov|m4v|webm|ts|flv|avi)(\?|#|$)')
              .hasMatch(result.url.toLowerCase());
      if (result == null || result.url.isEmpty || webPageOnly) {
        failed++;
        firstReason ??= webPageOnly
            ? '该资源需要网页嗅探解析，暂不支持下载。'
            : '部分集数解析失败，请检查网盘登录状态后重试。';
        continue;
      }
      final reason = await DownloadManager.instance.enqueue(
        title: title,
        episodeName: choice.name,
        url: result.url,
        headers: result.headers,
        posterUrl: poster,
      );
      if (reason == null) {
        added++;
      } else {
        failed++;
        firstReason ??= reason;
      }
    }
    if (!mounted) return;
    if (added > 0) {
      final suffix = failed > 0 ? '，$failed $unit未能加入' : '';
      showAppToast(
          context,
          '已加入下载：$added $unit$suffix，可在 设置 › 数据与存储 › 下载管理 查看');
    } else {
      _cardHint(firstReason ?? '未能加入下载，请稍后重试。');
    }
  }

  /// 当前线路总集数（收藏/追更记录用；无线路时为 null，不写假数）。
  int? _totalEpisodesForSelectedLine() {
    final info = _info;
    if (info == null || info.lines.isEmpty) return null;
    return _episodesOfLine(
            info.lines[_selectedLineClamped(info.lines)].line)
        .length;
  }

  /// 第一条已预解析出直链的线路（含其站点），供一键播放优先使用。
  _FirstLine? get _firstPlayable {
    for (final g in _groups) {
      if (g.results.isNotEmpty) return _FirstLine(g.siteKey, g.results.first);
    }
    return null;
  }

  /// 首张资源卡片（网盘线路也可能没有预解析直链，一键播放兜底走它）。
  ResourceCard? get _firstCard => _cards.isEmpty ? null : _cards.first;

  /// 读取首个可播放资源对应的续播秒数（复用 Store 已写入的进度，不新造机制）。
  /// sessionKey 格式与 _openPlayer 完全一致：$siteKey::id::line::index。
  double _primaryResumeSeconds(List<DetailLine> lines) {
    final target = widget.target;
    // R42：续播秒数与大按钮实际播放的选中线路首集对齐。
    if (lines.isNotEmpty) {
      final lineIndex = lines[_selectedLineClamped(lines)].line;
      final eps = _episodesOfLine(lineIndex);
      if (eps.isNotEmpty) {
        final seconds = _resumeSecondsFor(lineIndex, eps.first);
        if (seconds > 0) return seconds;
      }
    }
    final card = _firstCard;
    if (card != null) {
      final key =
          '${target.siteKey}::${target.id}::${card.line}::${card.index}';
      final seconds = widget.store.resumePosition(key);
      if (seconds > 0) return seconds;
    }
    final first = _firstPlayable;
    if (first != null) {
      final key = '${first.siteKey}::${target.id}::${first.line.line}::0';
      return widget.store.resumePosition(key);
    }
    return 0;
  }

  /// 秒 -> mm:ss（Dart 2.17 兼容，不用 num.clamp 以免类型提升问题）。
  String _formatClock(double seconds) {
    int total = seconds.round();
    if (total < 0) total = 0;
    final minutes = total ~/ 60;
    final secs = total % 60;
    return '${minutes.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }

  /// 一键播放：优先直链；多集走选集首集（复用 flag 原始值隔离）。
  void _playFirst(String siteKey, PlayResult line) {
    final episodes = _lineEpisodes[_episodeKey(siteKey, line.line)] ??
        const <DetailEpisode>[];
    if (episodes.length > 1) {
      _playEpisode(line, siteKey, episodes.first,
          totalEpisodes: episodes.length);
    } else {
      _openPlayer(line, siteKey,
          episodeIndex: 0,
          episodeName: episodes.isEmpty ? null : episodes.first.name,
          totalEpisodes: episodes.isEmpty ? null : episodes.length);
    }
    AppLogger.instance.info('一键播放 site=$siteKey flag=${line.flag}',
        screen: '详情', operation: 'instant-play');
  }

  /// R43：解析一张资源卡片的播放地址（原 _playCard 主体抽出，
  /// 供卡片点播与小窗/全屏的上一集/下一集/选集共用同一解析链）。
  /// 失败返回 null 且已 toast；成功返回可直接喂会话的 PlayResult，
  /// 历史记录由调用方记（点播走 _openPlayer，切集走上下文 resolve）。
  /// R44：[silent] 为刷新/自动恢复的当前集重新解析——失败静默
  /// 返回 null 不 toast，由会话退回旧 URL 或继续恢复梯子。
  Future<PlayResult?> _resolveCard(ResourceCard card,
      {String? siteKey, bool silent = false}) async {
    // R42：与 _playEpisode 共用防重入/忙碌态；旧卡片路连点会并发
    // 多次 play、可能推多个 PlayerPage，按钮也不转圈。
    if (_isPlayingEpisode) {
      AppLogger.instance.info('卡片 play 进行中，忽略重复点按 ${card.name}',
          screen: '详情', operation: 'card-play');
      return null;
    }
    final key = siteKey ?? widget.target.siteKey;
    final site = _siteOf(key);
    if (site == null) {
      // R41：与 _playEpisode 同理，静默 return 改为日志 + 可操作提示。
      AppLogger.instance.warn('卡片播放失败：站点已不在当前源 $key',
          screen: '详情', operation: 'episode');
      if (!silent) {
        showAppToast(context, '该源已切换，请重新搜索后播放', isError: true);
      }
      return null;
    }
    AppLogger.instance.info(
        '卡片播放 site=$key flag=${card.flag} name=${card.name}',
        screen: '详情',
        operation: 'card-play');
    final client = NodeCatClient(manager: AppRuntime.instance.manager);
    if (mounted) setState(() => _isPlayingEpisode = true);
    try {
      final urls = await client
          .play(site, card.flag, card.token)
          .timeout(AppConfig.playTimeout);
      if (!mounted) return null;
      final real = urls.firstWhere((r) => r.url.isNotEmpty,
          orElse: () => const PlayResult(url: ''));
      if (real.url.isEmpty) {
        if (!silent) {
          _cardHint('该资源暂无可用播放地址，请检查网盘登录状态后重试。');
        }
        return null;
      }
      return PlayResult(
        url: real.url,
        headers: real.headers,
        flag: card.flag,
        line: card.line,
        needsWebParse: real.needsWebParse,
      );
    } catch (e) {
      if (!mounted) return null;
      final msg = e.toString();
      final needLogin = msg.contains('登录') || msg.contains('500');
      if (!silent) {
        _cardHint(needLogin
            ? '该线路需要先在配置中心登录对应网盘（如迅雷）后再播放。'
            : '该资源解析失败：${card.fileName}');
      }
      AppLogger.instance.warn('卡片 play 失败 ${card.name}: $e',
          screen: '详情', operation: 'card-play');
      return null;
    } finally {
      client.dispose();
      if (mounted) setState(() => _isPlayingEpisode = false);
    }
  }

  /// R18：点击资源卡片——用原始 flag/token 现场 play 拿到真实地址再播。
  /// 网盘线路未登录时 play 会失败，给出明确引导，而不是误报「无线路」。
  /// R43：同线路卡片组成集数上下文，播放页上一集/下一集/选集
  /// 在同线路卡片间切换（文件名即集名，徽章解析也用它）。
  Future<void> _playCard(ResourceCard card, {String? siteKey}) async {
    final key = siteKey ?? widget.target.siteKey;
    final result = await _resolveCard(card, siteKey: key);
    if (result == null || !mounted) return;
    final siblings = _cards.where((c) => c.flag == card.flag).toList()
      ..sort((a, b) => a.index.compareTo(b.index));
    // 同线路卡片总数 = 该线路总集数（历史/追剧记录用）。
    final total = siblings.length;
    _openPlayer(
      result,
      key,
      episodeIndex: card.index,
      episodeName: card.fileName,
      totalEpisodes: total > 0 ? total : null,
      episodeContext: siblings.length > 1
          ? _cardContextFor(key, siblings, card)
          : null,
    );
  }

  /// R43：同线路资源卡片的集数上下文。
  EpisodeContext _cardContextFor(
      String siteKey, List<ResourceCard> siblings, ResourceCard current) {
    var pos = siblings.indexWhere((c) => c.index == current.index);
    if (pos < 0) pos = 0;
    String sessionKeyFor(int p) =>
        '$siteKey::${widget.target.id}::${siblings[p].line}::${siblings[p].index}';
    return EpisodeContext(
      episodes: <EpisodeEntry>[
        for (final c in siblings)
          EpisodeEntry(name: c.fileName, index: c.index),
      ],
      currentPos: pos,
      sessionKeyFor: sessionKeyFor,
      resolve: (p, {silent = false}) async {
        final result =
            await _resolveCard(siblings[p], siteKey: siteKey, silent: silent);
        if (result != null && !silent) {
          unawaited(UserLibrary.instance.recordWatch(
            widget.target,
            episodeIndex: siblings[p].index,
            episodeName: siblings[p].fileName,
            totalEpisodes: siblings.length,
            positionSeconds: widget.store.resumePosition(sessionKeyFor(p)),
          ));
        }
        return result;
      },
    );
  }

  void _cardHint(String message) {
    if (!mounted) return;
    showAppToast(context, message, isError: true);
  }

  String _episodeKey(String siteKey, int line) => '$siteKey#$line';

  Site? _siteOf(String siteKey) {
    for (final s in widget.store.sites) {
      if (s.key == siteKey) return s;
    }
    return null;
  }

  /// R43：解析一集的播放地址（原 _playEpisode 主体抽出，供选集
  /// 点播与播放页上一集/下一集/选集面板/片尾自动下一集共用）。
  /// 失败返回 null 且已 toast；首集回退预解析直链的 R40/R42
  /// 语义原样保留。历史记录由调用方记。
  ///
  /// R40（诚实标注）：2026-12-08 日志的 `Stack Overflow` 未定罪到单行——
  /// 两个候选递归点都真实可达：(a) NodeCatClient.post 里的 jsonDecode
  ///（深嵌套响应时溢出；F1 已包 try/catch 并带 body 上下文抛错）；
  /// (b) 日志脱敏 _redactKeyValue 的逐次递归（F2 已改成迭代，且补了
  /// “已是 ***”守卫——旧版 app_logger 副本连该守卫都没有，值已是 ***
  /// 后还会再替换再递归）。此处 F0 把 catch 改为 catch (e, s)，日志追加
  /// runtimeType 与栈顶前 5 行，下次真机复现看栈帧定罪，不要再靠猜。
  /// R44：[silent] 为刷新/自动恢复的当前集重新解析——失败静默
  /// 返回 null 不 toast，且不回退预解析首集 URL（那比会话当前
  /// URL 更旧），由会话退回当前 URL 或继续恢复梯子。
  Future<PlayResult?> _resolveEpisode(
    PlayResult line,
    String siteKey,
    DetailEpisode ep, {
    int? totalEpisodes,
    bool silent = false,
  }) async {
    // R40 F5：防重入——进行中再次点按直接 return（快速连点曾并发跑
    // 多个 play、各自记日志、各自推 PlayerPage）。
    if (_isPlayingEpisode) {
      // R41：旧版静默丢弃重复点按（8 秒解析期内无任何反馈）。记日志，
      // 用户在日志中心能看到「进行中，忽略重复点按」。
      AppLogger.instance.info('选集 play 进行中，忽略重复点按 ${ep.name}',
          screen: '详情', operation: 'episode');
      return null;
    }
    final site = _siteOf(siteKey);
    if (site == null) {
      // R41：旧版静默 return。触发条件是切源后旧结果的 siteKey 已不
      // 在当前源站点表里；给用户可操作的提示，不再无声。
      AppLogger.instance.warn('选集 play 失败：站点已不在当前源 $siteKey',
          screen: '详情', operation: 'episode');
      if (!silent) {
        showAppToast(context, '该源已切换，请重新搜索后播放', isError: true);
      }
      return null;
    }
    // R14-QA-01：回传 play 的 flag 必须是 DetailLine 原始协议 flag，
    // 不含"（N集）"展示后缀；展示串只在 UI/播放器标题用。
    final protocolFlag =
        _lineFlags[_episodeKey(siteKey, line.line)] ?? line.flag;
    final client = NodeCatClient(manager: AppRuntime.instance.manager);
    // R40 F6：解析期间给可见反馈（置 true 时播放按钮转圈 + 文案
    // “正在打开播放器…”；finally 里撤掉）。
    if (mounted) setState(() => _isPlayingEpisode = true);
    try {
      final urls = await client
          .play(site, protocolFlag, ep.token)
          .timeout(AppConfig.playTimeout);
      if (!mounted) return null;
      // R42：play 返回 200 但无可用 URL（网盘未登录/签名失效常见）
      // 时旧版 orElse 回退到 line——第三路 line.url 为空会打开一个
      // 空地址播放器黑屏，非首集还会误播首集直链。现明确报错；
      // 只有首集且已有预解析直链时才回退。
      final real = urls.firstWhere((r) => r.url.isNotEmpty,
          orElse: () => const PlayResult(url: ''));
      if (real.url.isEmpty) {
        if (!silent && ep.index == 0 && line.url.isNotEmpty) {
          return line;
        }
        AppLogger.instance.warn(
            '[stage=episode-empty-url] 选集 play 无可用地址 ${ep.name} '
            'flag=$protocolFlag urls=${urls.length}',
            screen: '详情',
            operation: 'episode');
        if (!silent) {
          showAppToast(context, '该集暂无可用播放地址，请检查网盘登录状态后重试',
              isError: true);
        }
        return null;
      }
      return PlayResult(
        url: real.url,
        headers: real.headers,
        flag: protocolFlag,
        line: line.line,
        needsWebParse: real.needsWebParse,
      );
    } catch (e, stack) {
      if (!mounted) return null;
      // R40 F0：定罪信息——runtimeType + 栈顶前 5 行（截断）。
      // 下次真机复现时，日志里出现 jsonDecode 内帧定罪候选 (a)，
      // 出现 _redactKeyValue 内帧定罪候选 (b)。
      final frames = stack.toString().split('\n').take(5).join(' | ');
      // R40 F3：StackOverflowError 不回退——栈溢出说明本次解析链本身
      // 不可信，回退到首集 URL 既播不对集，又把 Dart 侧崩溃伪装成
      // “播放失败”掩盖根因。直接报错。
      if (e is StackOverflowError) {
        AppLogger.instance.warn(
            '选集 play 栈溢出，不回退 ${ep.name}：type=${e.runtimeType} stack=$frames',
            screen: '详情',
            operation: 'episode');
        if (!silent) {
          showAppToast(context, '该集打开失败（解析栈溢出）：${ep.name}，请把日志发回定位',
              isError: true);
        }
        return null;
      }
      // R40 F4：回退不得偷换集数——line.url 是探测期预解析的首集直链，
      // 只有当用户点的正是首集（ep.index == 0）时它才是当前集的 URL；
      // 点了 E219 之类非首集时直接报错，绝不静默播第 1 集、
      // 绝不把历史记成第 0 集。
      if (!silent && line.url.isNotEmpty && ep.index == 0) {
        AppLogger.instance.warn(
            '选集 play 异常，回退首集 URL ${ep.name}：type=${e.runtimeType} error=$e stack=$frames',
            screen: '详情',
            operation: 'episode');
        return line;
      }
      AppLogger.instance.warn(
          '选集解析失败 ${ep.name}：type=${e.runtimeType} error=$e stack=$frames',
          screen: '详情',
          operation: 'episode');
      if (!silent) {
        // R44：错误文案不带原始异常串（可能含签名 URL），细节看日志。
        showAppToast(context, '该集解析失败：${ep.name}', isError: true);
      }
      return null;
    } finally {
      client.dispose();
      if (mounted) setState(() => _isPlayingEpisode = false);
    }
  }

  /// 选集点播：解析成功后带集数上下文打开会话（R43）。
  Future<void> _playEpisode(
    PlayResult line,
    String siteKey,
    DetailEpisode ep, {
    int? totalEpisodes,
  }) async {
    final result =
        await _resolveEpisode(line, siteKey, ep, totalEpisodes: totalEpisodes);
    if (result == null || !mounted) return;
    final episodes =
        _lineEpisodes[_episodeKey(siteKey, line.line)] ?? <DetailEpisode>[ep];
    _openPlayer(
      result,
      siteKey,
      episodeIndex: ep.index,
      episodeName: ep.name,
      totalEpisodes: totalEpisodes,
      episodeContext: episodes.length > 1
          ? _episodeContextFor(line, siteKey, episodes, ep,
              totalEpisodes: totalEpisodes)
          : null,
    );
  }

  /// R43：当前线路的集数上下文。resolve 内部走 _resolveEpisode
  /// 的 play 解析并记观看历史，失败返回 null 且已 toast；
  /// sessionKey 构造与 _openPlayer 同格式（站点::id::线路::集序号）。
  EpisodeContext _episodeContextFor(
    PlayResult line,
    String siteKey,
    List<DetailEpisode> episodes,
    DetailEpisode current, {
    int? totalEpisodes,
  }) {
    var pos = episodes.indexWhere((e) => e.index == current.index);
    if (pos < 0) pos = 0;
    String sessionKeyFor(int p) =>
        '$siteKey::${widget.target.id}::${line.line}::${episodes[p].index}';
    return EpisodeContext(
      episodes: <EpisodeEntry>[
        for (final e in episodes) EpisodeEntry(name: e.name, index: e.index),
      ],
      currentPos: pos,
      sessionKeyFor: sessionKeyFor,
      resolve: (p, {silent = false}) async {
        final result = await _resolveEpisode(line, siteKey, episodes[p],
            totalEpisodes: totalEpisodes ?? episodes.length, silent: silent);
        if (result != null && !silent) {
          unawaited(UserLibrary.instance.recordWatch(
            widget.target,
            episodeIndex: episodes[p].index,
            episodeName: episodes[p].name,
            totalEpisodes: totalEpisodes ?? episodes.length,
            positionSeconds: widget.store.resumePosition(sessionKeyFor(p)),
          ));
        }
        return result;
      },
    );
  }

  void _openPlayer(
    PlayResult line,
    String siteKey, {
    int episodeIndex = 0,
    String? episodeName,
    int? totalEpisodes,
    EpisodeContext? episodeContext,
  }) {
    // R42：空地址绝不进播放器（黑屏转圈且无错误原因）。
    if (line.url.isEmpty) {
      AppLogger.instance.warn(
          '[stage=open-player-empty-url] site=$siteKey flag=${line.flag}',
          screen: '详情',
          operation: 'open-player');
      if (mounted) {
        showAppToast(context, '暂无可用播放地址，请检查网盘登录状态后重试',
            isError: true);
      }
      return;
    }
    if (line.isWebParseOnly) {
      AppLogger.instance.warn(
          '[stage=open-player-web-parse] site=$siteKey flag=${line.flag} '
          'host=${Uri.tryParse(line.url)?.host ?? '?'} parse=1，'
          '该线路需网页嗅探，当前内核不能直接播放',
          screen: '详情',
          operation: 'open-player');
      if (mounted) {
        showAppToast(context, '该线路需要网页嗅探解析，暂不支持直接播放，请换一条线路',
            isError: true);
      }
      return;
    }
    final sessionKey =
        '$siteKey::${widget.target.id}::${line.line}::$episodeIndex';
    // R34：播放开始即记一条观看历史（我的·历史），断点由 PlayerPage
    // 进度流节流回写；positionSeconds 取当前续播位置（0 表示从头看）。
    unawaited(UserLibrary.instance.recordWatch(
      widget.target,
      episodeIndex: episodeIndex,
      episodeName: episodeName,
      totalEpisodes: totalEpisodes,
      positionSeconds: widget.store.resumePosition(sessionKey),
    ));
    // R42：签名直链只记 host/形态/header 键名，不记完整 URL。
    final playUri = Uri.tryParse(line.url);
    AppLogger.instance.info(
        '[stage=open-player] site=$siteKey flag=${line.flag} '
        'host=${playUri?.host ?? '?'} '
        'hls=${line.url.toLowerCase().contains('.m3u8')} '
        'decrypt=${line.url.toLowerCase().contains('/decrypt/')} '
        'headerKeys=${line.headers.keys.join(',')}',
        screen: '详情',
        operation: 'open-player');
    // R43：会话制播放。同集已在播（停靠/收起中）时直接展开，
    // 不重开、不打断；否则 start 新会话（旧会话先停）再 push
    // 全屏视图。播放失败在会话停止时回传（见 PlayerSession.stop），
    // 详情页按「自动换线路」偏好试下一条同源线路（_tryNextLine）；
    // 集号取失败当刻的当前集（用户可能已切集），不是打开时的集。
    final session = PlayerSession.instance;
    if (session.active &&
        session.sessionKey == sessionKey &&
        session.phase != PlayerPhase.error) {
      unawaited(_expandSession());
      return;
    }
    session.start(
      line: line,
      sessionKey: sessionKey,
      store: widget.store,
      title: widget.target.title,
      episodeName: episodeName,
      episodeContext: episodeContext,
      canDock: true,
      onPlaybackFailed: (_) {
        final ctx = episodeContext;
        final pos = session.currentEpisodePos;
        final failedIndex = (ctx != null &&
                pos >= 0 &&
                pos < ctx.episodes.length)
            ? ctx.episodes[pos].index
            : episodeIndex;
        _tryNextLine(line, siteKey, episodeIndex: failedIndex);
      },
    );
    session.beginFullscreen();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage.session(session),
    ));
  }

  /// R41：播放中失败后自动换线路（设置 → 播放 → 播放失败自动换线路，
  /// 默认关）。只换同一站点的下一条线路（_info.lines 是本站点的线路
  /// 表，DetailLine 无 siteKey，跨站换源不在本轮）；按当前线路的下一
  /// 条顺序试，一条失败后不再自动连试（避免连环弹播放器），失败时
  /// SnackBar 报「已是最后一条线路」，用户可手动再点。
  void _tryNextLine(PlayResult line, String siteKey,
      {int episodeIndex = 0}) {
    if (!PlaySettings.instance.autoSwitchLine) return;
    final info = _info;
    if (info == null || info.lines.length < 2) return;
    final current = info.lines.indexWhere((l) => l.line == line.line);
    final nextIndex = current < 0 ? 0 : current + 1;
    if (nextIndex >= info.lines.length) {
      AppLogger.instance.info('播放失败已是最后一条线路，不再自动换线路',
          screen: '详情', operation: 'line-switch');
      if (mounted) {
        showAppToast(context, '播放失败，已是最后一条线路', isError: true);
      }
      return;
    }
    final nextLine = info.lines[nextIndex];
    final eps = _episodesOfLine(nextLine.line);
    if (eps.isEmpty) {
      AppLogger.instance.warn(
          '[stage=line-switch] 下一条线路 ${nextLine.flag} 无集数，不自动换线路',
          screen: '详情',
          operation: 'line-switch');
      return;
    }
    // R42：保留当前集号（按 DetailEpisode.index 对齐，找不到时钳到
    // 末集），不再无条件从下一条线路第 1 集重播。
    var targetEp = eps.last;
    for (final ep in eps) {
      if (ep.index >= episodeIndex) {
        targetEp = ep;
        break;
      }
    }
    AppLogger.instance.info(
        '播放失败自动换线路：第 ${nextIndex + 1}/${info.lines.length} 条 ${nextLine.flag}',
        screen: '详情', operation: 'line-switch');
    if (mounted) {
      showAppToast(context, '播放失败，已自动换到第 ${nextIndex + 1} 条线路');
    }
    _playEpisode(
      _playResultForLine(nextLine.line),
      siteKey,
      targetEp,
      totalEpisodes: eps.length,
    );
  }
}
