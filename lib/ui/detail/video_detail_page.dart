import 'dart:async';

import 'package:flutter/material.dart';

import '../../api/node_cat_client.dart';
import '../../core/config/app_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../widgets/empty_state.dart';
import '../player/player_page.dart';
import '../match/match_group.dart';
import '../search/search_page.dart';

/// 一键播放首线路载体（普通类，兼容 Dart 2.17 分析环境与 Dart 3 真机）。
class _FirstLine {
  const _FirstLine(this.siteKey, this.line);
  final String siteKey;
  final PlayResult line;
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

/// 影片详情页（R14/R19）：一步进入，封面 + 元信息 + 简介 + 线路/剧集选择。
///
/// R19（UI 对齐）：仅调整观感与信息架构，照抄 MiraPlay 详情页七项布局，
/// 不触碰 generation/session 竞态隔离、flag/展示串隔离与 R18 播放逻辑。
/// 探测策略（用户确认「只显示点击的源」+ 真机并发风暴实测驱动）：
///   - 只对被点击的 target 这一个源 detail→play：target 自带该源正确 siteKey + id，
///     绝不混入其他源、不再对全源重复 search（那是 R13 真机全 500 的根因）。
///   - 并发/软截止参数保留（单源下自然只有 1 个），无空转。
///   - detail 一次同时产出元信息与线路，元信息用首个成功源回填。
///   - 明确区分「源不可用（500/403/超时）」与「该片无线路（detail 200 但无线路）」。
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

  /// 当前卡片网格选中的线路名（"全部"用空串表示）。
  String _selectedCardLine = '';
  VideoDetailInfo? _info;
  bool _loading = false;
  bool _sourceError = false; // 探测到源不可用（区别于片子本身无线路）

  // ---- R19：纯 UI 观感状态，均不参与 generation/session 探测与播放逻辑 ----
  bool _descExpanded = false; // 简介展开/收起
  bool _favorite = false; // 本地收藏态（Store 暂无收藏机制，不做持久化）
  int _activeCardIndex = 0; // 线路区「上一集/下一集」的轻量游标
  // R20：横滑卡片列表的控制器，仅供「上一集/下一集」滚动联动，不参与任何播放逻辑。
  final ScrollController _cardScrollController = ScrollController();

  int _generation = 0;
  _DetailSession? _session;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    final session = _session;
    if (session != null) {
      session.cancelled = true;
      session.stop = true;
      session.timer?.cancel();
      session.timer = null;
      session.client.dispose();
      _session = null;
    }
    _cardScrollController.dispose();
    super.dispose();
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
    if (mounted) setState(() => _loading = false);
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
      _info = null;
      _groups.clear();
      _lineEpisodes.clear();
      _lineFlags.clear();
      _cards.clear();
      _selectedCardLine = '';
      // R19：切片时复位纯 UI 状态，避免残留上一片的展开/游标。
      _descExpanded = false;
      _activeCardIndex = 0;
    });

    final logger = AppLogger.instance;
    final startedAt = DateTime.now();
    final client = session.client;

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

    logger.info(
      '详情探测开始 gen=${session.generation} title=${target.title} '
      '单源探测 site=${target.siteKey}（仅此源 detail→play，不混入其他源）',
      screen: '详情',
      operation: 'detail-load',
    );

    var cursor = 0;
    Future<void> worker() async {
      while (alive() && !session.stop && cursor < sources.length) {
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
          }
          continue;
        }
        List<PlayResult> lines = const <PlayResult>[];
        VideoDetailInfo? info;
        try {
          // 一次 detail 同时拿元信息 + 线路 + 资源卡片（真机实测该请求单独调用 200）。
          info = await client
              .fetchDetailInfo(site, item.id)
              .timeout(AppConfig.detailSiteTimeout);
          if (!alive()) return;

          // R18 根因修复：detail 是否产出资源卡片决定「该源是否有内容」，
          // 而非 play() 预解析是否成功。网盘线路（如 duoduo「迅雷原画」）的
          // token 是 base64 凭证，play 需登录网盘，未登录时返回 500；若仍以
          // play 成功为前置条件，会把 detail 已给出的资源整源丢弃 → 误显示无线路。
          final hasDetailContent =
              info != null && (info.hasLines || info.hasResources);
          if (!hasDetailContent) continue;

          // 逐线路尽力预解析真实播放 URL（首集），成功则作为一键播放的直链。
          // 失败（网盘需登录等）不再影响线路展示，点击卡片时再按需 play。
          final played = <PlayResult>[];
          for (final line in info.lines.take(AppConfig.matchLinesPerSite)) {
            if (!alive()) return;
            try {
              final urls = await client
                  .play(site, line.flag, line.token)
                  .timeout(AppConfig.playTimeout);
              for (final r in urls) {
                if (r.url.isEmpty) continue;
                // 关键：flag 必须是 DetailLine 原始协议 flag，绝不拼展示后缀。
                // 集数展示后缀只在 UI 渲染时拼（见 _displayFlag），绝不回传 play/detail。
                played.add(PlayResult(
                  url: r.url,
                  headers: r.headers,
                  flag: line.flag,
                  line: line.line,
                ));
              }
            } catch (_) {
              // 单线路预解析失败（含网盘未登录）不影响该源其它线路展示。
            }
          }
          if (!alive()) return;
          lines = played;
        } on TimeoutException {
          if (alive()) {
            logger.warn('gen=${session.generation} 源 ${site.key} 详情超时',
                screen: '详情', operation: 'detail-load');
            apply(() => _sourceError = true);
          }
          continue;
        } catch (e) {
          if (alive()) {
            // 明确区分源不可用（500/403/网络）与片子无线路。
            logger.warn('gen=${session.generation} 源 ${site.key} 不可用: $e',
                screen: '详情', operation: 'detail-load');
            apply(() => _sourceError = true);
          }
          continue;
        }

        apply(() {
          // 闭包内不做类型提升：固化非空 detail（走到此处 hasDetailContent 已保证）。
          final detailInfo = info!;
          // 元信息取首个成功源的 detail。
          if (_info == null) _info = detailInfo;
          // 记录每条线路的剧集 + 原始协议 flag，供点线路选集时回传 play。
          for (final line in detailInfo.lines) {
            final key = _episodeKey(site.key, line.line);
            _lineEpisodes[key] = line.episodes;
            _lineFlags[key] = line.flag;
          }
          // R18：detail 资源卡片是展示的一等数据源；即使 play 预解析为空也加入。
          _cards.addAll(detailInfo.resources);
          if (_groups.isEmpty) {
            // 保留 _groups 供一键播放/选集；无预解析直链时也要建组，
            // results 允许为空（此时一键播放走卡片点播路径）。
            _groups.add(MatchGroup(
              siteKey: site.key,
              siteName: site.displayName,
              results: lines,
            ));
          }
          session.collectedLines += detailInfo.resources.isNotEmpty
              ? detailInfo.resources.length
              : lines.length;
          if (session.collectedLines >= AppConfig.detailTargetLines) {
            session.stop = true;
          }
        });
        if (alive()) {
          logger.info(
              'gen=${session.generation} 源 ${site.key} 得到 '
              '${info?.resources.length ?? 0} 张资源卡片 / ${lines.length} 条直链',
              screen: '详情',
              operation: 'detail-load');
        }
      }
    }

    final myTimer = Timer(AppConfig.detailTotalTimeout, () {
      if (!mounted || !alive()) return;
      session.stop = true;
      setState(() => _loading = false);
    });
    session.timer = myTimer;

    await Future.wait<void>(
      List<Future<void>>.generate(AppConfig.detailConcurrency, (_) => worker()),
    );

    if (identical(session.timer, myTimer)) {
      myTimer.cancel();
      session.timer = null;
    }
    client.dispose();
    if (identical(_session, session)) _session = null;

    if (!mounted || !alive()) return;
    setState(() => _loading = false);

    final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
    if (_cards.isEmpty && _groups.isEmpty) {
      logger.warn(
          'gen=${session.generation} 详情结束无资源: ${target.title} '
          '源不可用=$_sourceError elapsed=${elapsed}ms',
          screen: '详情',
          operation: 'detail-load');
    } else {
      logger.info(
          'gen=${session.generation} 详情完成 groups=${_groups.length} '
          'cards=${_cards.length} resources=${session.collectedLines} elapsed=${elapsed}ms',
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

    // R19 #4：MiraPlay 元信息行 = 日期 · 类型/地区 · 时长（数据缺失优雅降级）。
    // 现有 detail 协议无独立「类型/时长」字段，用 year / area / remarks 拼接近格式。
    final meta = <String>[
      if (info != null && info.year.isNotEmpty) info.year,
      if (info != null && info.area.isNotEmpty) info.area,
      if (widget.target.remarks.isNotEmpty) widget.target.remarks,
    ];
    final desc = (info != null && info.content.isNotEmpty)
        ? info.content
        : widget.target.remarks;

    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            // MiraPlay 帧40：半屏通栏封面（约屏高 55%，clamp 到合理区间）。
            expandedHeight: (MediaQuery.of(context).size.height * 0.55)
                .clamp(360.0, 440.0)
                .toDouble(),
            pinned: true,
            actions: [
              if (_loading)
                IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: '取消',
                  onPressed: _cancelLoad,
                ),
            ],
            flexibleSpace: FlexibleSpaceBar(
              // R19 #4：标题保留叠加在封面底部；元信息移到封面下方单独一行。
              titlePadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              title: Text(
                displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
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
              background: displayPic.isNotEmpty
                  ? Image.network(displayPic,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => _coverPlaceholder())
                  : _coverPlaceholder(),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // R19 #4：封面下方单独一行、居中的白色小字元信息。
                  if (infoPending)
                    const Center(child: _SkeletonBar(width: 220, height: 11))
                  else if (meta.isNotEmpty)
                    Text(
                      meta.join(' · '),
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          const TextStyle(fontSize: 12, color: Colors.white70),
                    ),
                  const SizedBox(height: 12),
                  // R19 #1：白底黑字、圆角、全宽醒目主播放按钮。
                  _buildInstantPlayButton(),
                  const SizedBox(height: 6),
                  // R19 #2：按钮正下方一行小字（首资源信息 + 续播位置）。
                  _buildResumeInfoLine(),
                  const SizedBox(height: 12),
                  // R19 #3：搜索 / 收藏 / 更多 三图标行。
                  _buildActionIconsRow(),
                  const SizedBox(height: 12),
                  // R19 #5：简介 3 行折叠，点击展开/收起。
                  _buildDescription(desc, infoPending),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ),
          // B. 资源/线路区渐进（R18）：detail 有资源卡片即显示卡片网格（不依赖
          // play 预解析成功），无内容且加载中显示骨架，加载完成仍无内容才显示空态。
          if (_cards.isNotEmpty || _groups.isNotEmpty)
            ..._lineSlivers()
          else if (_loading)
            SliverToBoxAdapter(child: _lineSkeleton())
          else
            SliverToBoxAdapter(
              child: EmptyState(
                icon: Icons.play_arrow,
                title: _sourceError ? '该源暂时不可用' : '该源暂无可用资源',
                message: _sourceError
                    ? '仅显示你选择的这个源，本次请求失败或被限流，可稍后重试。'
                    : '仅显示你选择的这个源，该片在此源暂无可用资源。',
                actionLabel: '重试',
                onAction: _load,
              ),
            ),
        ],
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

  /// 线路区骨架（加载中但尚无线路）。
  Widget _lineSkeleton() => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: const [
            _SkeletonBar(width: double.infinity, height: 52, radius: 10),
            SizedBox(height: 8),
            _SkeletonBar(width: double.infinity, height: 52, radius: 10),
            SizedBox(height: 8),
            _SkeletonBar(width: 200, height: 52, radius: 10),
          ],
        ),
      );

  /// 第一条已预解析出直链的线路（含其站点），供一键播放优先使用。
  _FirstLine? get _firstPlayable {
    for (final g in _groups) {
      if (g.results.isNotEmpty) return _FirstLine(g.siteKey, g.results.first);
    }
    return null;
  }

  /// 首张资源卡片（网盘线路也可能没有预解析直链，一键播放兜底走它）。
  ResourceCard? get _firstCard => _cards.isEmpty ? null : _cards.first;

  /// 当前线路筛选下可见的卡片（与 _lineSlivers 共用，供上一集/下一集复用）。
  List<ResourceCard> get _visibleCards {
    if (_selectedCardLine.isEmpty) return _cards;
    return _cards
        .where((c) => c.flag == _selectedCardLine)
        .toList(growable: false);
  }

  /// R19 #1：MiraPlay 式白底黑字圆角大按钮。点击行为完全沿用原有
  /// _firstPlayable / _firstCard 分支，仅换外观与文案。
  Widget _buildInstantPlayButton() {
    final first = _firstPlayable;
    final firstCard = _firstCard;
    final canPlay = first != null || firstCard != null;
    final hasResume = _primaryResumeSeconds() > 0;
    final label = hasResume
        ? '继续播放'
        : (canPlay ? '立即播放' : (_loading ? '资源加载中…' : '暂无资源'));
    return SizedBox(
      width: double.infinity,
      height: 50,
      child: ElevatedButton.icon(
        onPressed: !canPlay
            ? null
            : first != null
                ? () => _playFirst(first.siteKey, first.line)
                : () => _playCard(firstCard!),
        icon: const Icon(Icons.play_arrow, size: 22),
        label: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        // 显式 ButtonStyle（不用 Flutter 3.7+ 才有的 styleFrom.backgroundColor
        // 等参数），兼容 Dart 2.17 / Flutter 3.0 分析环境与 Dart 3 真机。
        style: ButtonStyle(
          backgroundColor: MaterialStateProperty.resolveWith<Color>((states) {
            if (states.contains(MaterialState.disabled)) return Colors.white24;
            return Colors.white;
          }),
          foregroundColor: MaterialStateProperty.resolveWith<Color>((states) {
            if (states.contains(MaterialState.disabled)) return Colors.white54;
            return Colors.black87;
          }),
          shape: MaterialStateProperty.all<OutlinedBorder>(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          minimumSize:
              MaterialStateProperty.all<Size>(const Size(double.infinity, 50)),
          padding: MaterialStateProperty.all<EdgeInsetsGeometry>(
            const EdgeInsets.symmetric(horizontal: 16),
          ),
          elevation: MaterialStateProperty.all<double>(2),
        ),
      ),
    );
  }

  /// R19 #2：按钮正下方一行小字 = 首资源原始名（含 [size] 前缀，如 MiraPlay
  /// `[743.2MB]180x.mp4…`）+ 若有进度则追加 ` · mm:ss`。
  Widget _buildResumeInfoLine() {
    final card = _firstCard;
    if (card == null) {
      if (_loading && _info == null) {
        return const _SkeletonBar(width: 180, height: 10);
      }
      return const SizedBox.shrink();
    }
    final name = card.name.isNotEmpty
        ? card.name
        : (card.size.isNotEmpty
            ? '[${card.size}]${card.fileName}'
            : card.fileName);
    final seconds = _primaryResumeSeconds();
    return Row(
      children: [
        Expanded(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, color: Colors.white54),
          ),
        ),
        if (seconds > 0)
          Text(
            ' · ${_formatClock(seconds)}',
            style: const TextStyle(fontSize: 12, color: Colors.white54),
          ),
      ],
    );
  }

  /// 读取首个可播放资源对应的续播秒数（复用 Store 已写入的进度，不新造机制）。
  /// sessionKey 格式与 _openPlayer 完全一致：$siteKey::id::line::index。
  double _primaryResumeSeconds() {
    final target = widget.target;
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

  /// R19 #3：搜索 / 收藏 / 更多 三图标行，水平居中。
  Widget _buildActionIconsRow() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton(
          icon: const Icon(Icons.search),
          color: Colors.white70,
          iconSize: 28,
          tooltip: '搜索',
          onPressed: _openSearch,
        ),
        const SizedBox(width: 36),
        IconButton(
          icon: Icon(
            _favorite ? Icons.favorite : Icons.favorite_border,
          ),
          color: _favorite ? Colors.redAccent : Colors.white70,
          iconSize: 28,
          tooltip: '收藏',
          onPressed: _toggleFavorite,
        ),
        const SizedBox(width: 36),
        IconButton(
          icon: const Icon(Icons.more_horiz),
          color: Colors.white70,
          iconSize: 28,
          tooltip: '更多',
          onPressed: _showMoreOptions,
        ),
      ],
    );
  }

  /// R19 #5：简介最多 3 行，超出省略号，点击展开/收起。
  Widget _buildDescription(String desc, bool pending) {
    if (pending) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SkeletonBar(height: 11),
          SizedBox(height: 6),
          _SkeletonBar(height: 11),
          SizedBox(height: 6),
          _SkeletonBar(width: 160, height: 11),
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
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            desc,
            maxLines: _descExpanded ? null : 3,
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
                style: const TextStyle(
                    fontSize: 12, color: Colors.lightBlueAccent),
              ),
            ),
        ],
      ),
    );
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

  /// R19 #3：收藏 —— Store 无收藏机制，用本地 State 切换 + SnackBar 反馈。
  void _toggleFavorite() {
    if (!mounted) return;
    setState(() => _favorite = !_favorite);
    _cardHint(_favorite ? '已加入收藏' : '已取消收藏');
  }

  /// R21：更多 —— 「剧集列表」底部面板（对齐 MiraPlay）。
  /// 把所有线路/剧集入口集中在此展示；原页面底部的普通线路选集入口已移入这里。
  void _showMoreOptions() {
    // 扁平化条目：分组标题 / 线路入口 / 资源卡片。用 Map 描述避免引入新类型，
    // 保持 Dart 2.17 兼容；groups 有线路时优先列线路，否则列 cards 兜底。
    final entries = <Map<String, dynamic>>[];
    var itemIndex = 0;
    for (final g in _groups) {
      if (g.results.isEmpty) continue;
      entries.add(<String, dynamic>{'kind': 'header', 'text': g.siteName});
      for (final r in g.results) {
        entries.add(<String, dynamic>{
          'kind': 'line',
          'line': r,
          'siteKey': g.siteKey,
          'index': itemIndex++,
        });
      }
    }
    final hasLine = entries.any((e) => e['kind'] == 'line');
    if (!hasLine) {
      for (final card in _cards) {
        entries.add(<String, dynamic>{
          'kind': 'card',
          'card': card,
          'index': itemIndex++,
        });
      }
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.75,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 顶部灰色拖拽条。
              Container(
                margin: const EdgeInsets.only(top: 8, bottom: 4),
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.shade600,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              // 标题 + 右上角两个图标（全屏/排序，SnackBar 反馈，不死按钮）。
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    const Text(
                      '剧集列表',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.fullscreen),
                      tooltip: '全屏',
                      onPressed: () => _cardHint('全屏播放即将上线'),
                    ),
                    IconButton(
                      icon: const Icon(Icons.swap_vert),
                      tooltip: '排序',
                      onPressed: () => _cardHint('排序功能即将上线'),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              // 剧集/资源列表：可上下滚动，当前项(index==0)白底黑字高亮。
              Flexible(
                child: entries.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 48),
                        child: Center(child: Text('暂无剧集')),
                      )
                    : ListView.builder(
                        itemCount: entries.length,
                        itemBuilder: (_, i) {
                          final e = entries[i];
                          final kind = e['kind'] as String;
                          if (kind == 'header') {
                            return Padding(
                              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                              child: Text(
                                e['text'] as String,
                                style: const TextStyle(
                                    fontSize: 15, fontWeight: FontWeight.bold),
                              ),
                            );
                          }
                          final selected = e['index'] == 0;
                          final title = kind == 'line'
                              ? _displayFlag(e['siteKey'] as String,
                                  e['line'] as PlayResult)
                              : (e['card'] as ResourceCard).name;
                          return Container(
                            color: selected ? Colors.white : null,
                            child: ListTile(
                              dense: true,
                              leading: Icon(
                                kind == 'line'
                                    ? Icons.play_circle_outline
                                    : Icons.movie_outlined,
                                color: selected ? Colors.black87 : null,
                              ),
                              title: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: selected
                                    ? const TextStyle(color: Colors.black87)
                                    : null,
                              ),
                              onTap: () {
                                Navigator.of(ctx).pop();
                                if (kind == 'line') {
                                  _onLineTap(e['line'] as PlayResult,
                                      e['siteKey'] as String);
                                } else {
                                  _playCard(e['card'] as ResourceCard);
                                }
                              },
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// R19 #6：上一集/下一集 —— 在当前线路筛选内移动轻量游标并给出反馈，
  /// 不触碰任何播放/解析逻辑。
  void _stepCard(int delta) {
    final cards = _visibleCards;
    if (cards.isEmpty) {
      _cardHint('暂无可选资源');
      return;
    }
    var current = _activeCardIndex;
    if (current < 0) current = 0;
    if (current >= cards.length) current = cards.length - 1;
    var next = current + delta;
    if (next < 0) next = 0;
    if (next >= cards.length) next = cards.length - 1;
    if (!mounted) return;
    setState(() => _activeCardIndex = next);
    if (next == current) {
      _cardHint(delta < 0 ? '已经是第一集' : '已经是最后一集');
      return;
    }
    // R20：横滑列表跟随游标滚到目标卡片；控制器未挂载时跳过，原反馈不变。
    if (_cardScrollController.hasClients) {
      final itemWidth = (MediaQuery.of(context).size.width - 28) * 0.45 + 10;
      _cardScrollController.animateTo(
        itemWidth * next,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }
    _cardHint('已选中：${cards[next].fileName}（${next + 1}/${cards.length}）');
  }

  /// 一键播放：优先直链；多集走选集首集（复用 flag 原始值隔离）。
  void _playFirst(String siteKey, PlayResult line) {
    final episodes = _lineEpisodes[_episodeKey(siteKey, line.line)] ??
        const <DetailEpisode>[];
    if (episodes.length > 1) {
      _playEpisode(line, siteKey, episodes.first);
    } else {
      _openPlayer(line, siteKey, episodeIndex: 0);
    }
    AppLogger.instance.info('一键播放 site=$siteKey flag=${line.flag}',
        screen: '详情', operation: 'instant-play');
  }

  /// R18：点击资源卡片——用原始 flag/token 现场 play 拿到真实地址再播。
  /// 网盘线路未登录时 play 会失败，给出明确引导，而不是误报「无线路」。
  Future<void> _playCard(ResourceCard card, {String? siteKey}) async {
    final key = siteKey ?? widget.target.siteKey;
    final site = _siteOf(key);
    if (site == null) return;
    AppLogger.instance.info(
        '卡片播放 site=$key flag=${card.flag} name=${card.name}',
        screen: '详情',
        operation: 'card-play');
    final client = NodeCatClient(manager: AppRuntime.instance.manager);
    try {
      final urls = await client
          .play(site, card.flag, card.token)
          .timeout(AppConfig.playTimeout);
      if (!mounted) return;
      final real = urls.firstWhere((r) => r.url.isNotEmpty,
          orElse: () => const PlayResult(url: ''));
      if (real.url.isEmpty) {
        _cardHint('该资源暂无可用播放地址，请检查网盘登录状态后重试。');
        return;
      }
      _openPlayer(
        PlayResult(
          url: real.url,
          headers: real.headers,
          flag: card.flag,
          line: card.line,
        ),
        key,
        episodeIndex: card.index,
      );
    } catch (e) {
      if (!mounted) return;
      final msg = e.toString();
      final needLogin = msg.contains('登录') || msg.contains('500');
      _cardHint(needLogin
          ? '该线路需要先在配置中心登录对应网盘（如迅雷）后再播放。'
          : '该资源解析失败：${card.fileName}');
      AppLogger.instance.warn('卡片 play 失败 ${card.name}: $e',
          screen: '详情', operation: 'card-play');
    } finally {
      client.dispose();
    }
  }

  void _cardHint(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// R19 #6/#7：MiraPlay 式常驻线路区（去掉默认折叠 ExpansionTile）。
  /// 一行：左侧线路下拉（当前线路名）+ 右侧 搜索/上一集/下一集/更多；
  /// 下方直接显示横向滑动卡片列表（默认展开）；普通线路选集入口（原页面
  /// 底部那段）已于 R21 移入「更多」剧集列表面板。
  /// 展开态/线路筛选均为纯 UI 状态，不参与 generation/session 探测逻辑。
  /// 旗标展示串隔离：卡片 flag 直接来自 detail 原始 flag，不经任何展示加工。
  List<Widget> _lineSlivers() {
    // 线路名（保持 detail 原始顺序，如「迅雷原画」）。
    final lineNames = <String>[];
    for (final c in _cards) {
      if (!lineNames.contains(c.flag)) lineNames.add(c.flag);
    }
    // 选中项失效时回退到「全部」。
    if (_selectedCardLine.isNotEmpty &&
        !lineNames.contains(_selectedCardLine)) {
      _selectedCardLine = '';
    }
    final visible = _visibleCards;
    // R20：卡片宽约可用宽度（屏宽减左右各 14 内边距）的 45%，
    // 一屏可见 2 张 + 第 3 张露边角（MiraPlay 横滑形态）。
    final cardWidth = (MediaQuery.of(context).size.width - 28) * 0.45;
    final cardHeight = cardWidth * 1.15;

    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // R19 #6：线路下拉 + 右侧工具图标（常驻，非折叠条）。
              Row(
                children: [
                  if (lineNames.isNotEmpty)
                    SizedBox(
                      height: 40,
                      child: DropdownButton<String>(
                        value: _selectedCardLine.isEmpty
                            ? null
                            : _selectedCardLine,
                        isDense: true,
                        hint: Text(
                          lineNames.length == 1 ? lineNames.first : '全部线路',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        style:
                            const TextStyle(color: Colors.white, fontSize: 15),
                        dropdownColor: const Color(0xFF242424),
                        items: [
                          const DropdownMenuItem<String>(
                              value: '', child: Text('全部线路')),
                          for (final name in lineNames)
                            DropdownMenuItem<String>(
                                value: name, child: Text(name)),
                        ],
                        onChanged: (v) {
                          if (!mounted) return;
                          setState(() => _selectedCardLine = v ?? '');
                        },
                      ),
                    )
                  else
                    const Text(
                      '播放资源',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.search, size: 20),
                    color: Colors.white70,
                    tooltip: '搜索',
                    onPressed: _openSearch,
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_previous, size: 20),
                    color: Colors.white70,
                    tooltip: '上一集',
                    onPressed: () => _stepCard(-1),
                  ),
                  IconButton(
                    icon: const Icon(Icons.skip_next, size: 20),
                    color: Colors.white70,
                    tooltip: '下一集',
                    onPressed: () => _stepCard(1),
                  ),
                  TextButton(
                    onPressed: _showMoreOptions,
                    child: const Text('更多',
                        style: TextStyle(color: Colors.white70)),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // R20：MiraPlay 式横向滑动卡片列表（往左滑看后面，非两列网格）。
              if (visible.isNotEmpty)
                SizedBox(
                  height: cardHeight,
                  child: ListView.builder(
                    controller: _cardScrollController,
                    scrollDirection: Axis.horizontal,
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.only(right: 14),
                    itemCount: visible.length,
                    itemBuilder: (context, i) => Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: cardWidth,
                          height: cardHeight,
                          child: _resourceCardTile(visible[i]),
                        ),
                        const SizedBox(width: 10),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ];
  }

  /// R20：MiraPlay 式资源卡片 = 圆角封面缩略图（BoxFit.cover，无播放图标遮挡）
  /// + 下方最多两行文件名（含 [size] 前缀，如 `[743.2MB]180x.mp4…`）。
  Widget _resourceCardTile(ResourceCard card) {
    final label = card.name.isNotEmpty
        ? card.name
        : (card.size.isNotEmpty
            ? '[${card.size}]${card.fileName}'
            : card.fileName);
    return Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      elevation: 1,
      child: InkWell(
        onTap: () => _playCard(card),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: card.cover.isNotEmpty
                  ? Image.network(
                      card.cover,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => _cardArtPlaceholder(card),
                    )
                  : _cardArtPlaceholder(card),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: Colors.white70),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 卡片封面失败兜底：用线路首字做渐变占位（真机证书校验失败不破图）。
  Widget _cardArtPlaceholder(ResourceCard card) => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade700, Colors.grey.shade900],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: Center(
          child: Text(
            card.flag.isNotEmpty ? card.flag.substring(0, 1) : '▶',
            style: const TextStyle(fontSize: 30, color: Colors.white54),
          ),
        ),
      );

  String _episodeKey(String siteKey, int line) => '$siteKey#$line';

  /// 仅用于 UI 展示：线路名 + 集数后缀。绝不作为 play/detail 的 flag 回传。
  String _displayFlag(String siteKey, PlayResult line) {
    final base = line.flag.isEmpty ? '' : line.flag;
    final eps = _lineEpisodes[_episodeKey(siteKey, line.line)];
    final label =
        (eps != null && eps.length > 1) ? '$base（${eps.length}集）' : base;
    return label.isEmpty
        ? '线路 ${line.line + 1}'
        : '线路 ${line.line + 1} · $label';
  }

  Site? _siteOf(String siteKey) {
    for (final s in widget.store.sites) {
      if (s.key == siteKey) return s;
    }
    return null;
  }

  /// 点线路：有多集先弹选集，单集直接进播放页。
  void _onLineTap(PlayResult line, String siteKey) {
    final episodes = _lineEpisodes[_episodeKey(siteKey, line.line)] ??
        const <DetailEpisode>[];
    if (episodes.length <= 1) {
      _openPlayer(line, siteKey, episodeIndex: 0);
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text('${line.flag} · 选集（${episodes.length}集）',
                  style: Theme.of(ctx).textTheme.titleMedium),
            ),
            Flexible(
              child: GridView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.all(10),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 5,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 1.6,
                ),
                itemCount: episodes.length,
                itemBuilder: (_, i) => OutlinedButton(
                  onPressed: () {
                    Navigator.of(ctx).pop();
                    _playEpisode(line, siteKey, episodes[i]);
                  },
                  child: Text(episodes[i].name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 选集：用该集 token 走 play(flag, token) 解析真实地址后播放。
  Future<void> _playEpisode(
      PlayResult line, String siteKey, DetailEpisode ep) async {
    final site = _siteOf(siteKey);
    if (site == null) return;
    // R14-QA-01：回传 play 的 flag 必须是 DetailLine 原始协议 flag，
    // 不含"（N集）"展示后缀；展示串只在 UI/播放器标题用。
    final protocolFlag =
        _lineFlags[_episodeKey(siteKey, line.line)] ?? line.flag;
    final client = NodeCatClient(manager: AppRuntime.instance.manager);
    try {
      final urls = await client
          .play(site, protocolFlag, ep.token)
          .timeout(AppConfig.playTimeout);
      if (!mounted) return;
      final real = urls.firstWhere((r) => r.url.isNotEmpty, orElse: () => line);
      _openPlayer(
        PlayResult(
          url: real.url,
          headers: real.headers,
          flag: protocolFlag,
          line: line.line,
        ),
        siteKey,
        episodeIndex: ep.index,
      );
    } catch (e) {
      if (!mounted) return;
      if (line.url.isNotEmpty) {
        AppLogger.instance.warn('选集 play 异常，回退已就绪首集 URL: $e',
            screen: '详情', operation: 'episode');
        _openPlayer(line, siteKey);
        return;
      }
      AppLogger.instance
          .warn('选集解析失败 ${ep.name}: $e', screen: '详情', operation: 'episode');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('该集解析失败：${ep.name}')),
      );
    } finally {
      client.dispose();
    }
  }

  void _openPlayer(PlayResult line, String siteKey, {int episodeIndex = 0}) {
    final sessionKey =
        '$siteKey::${widget.target.id}::${line.line}::$episodeIndex';
    AppLogger.instance.info(
        '打开播放页 site=$siteKey flag=${line.flag} url=${line.url}',
        screen: '详情',
        operation: 'open-player');
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage(
        line: line,
        sessionKey: sessionKey,
        store: widget.store,
        title: widget.target.title,
      ),
    ));
  }
}
