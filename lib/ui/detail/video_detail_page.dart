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

/// 影片详情页（R14）：一步进入，封面 + 元信息 + 简介 + 线路/剧集选择。
///
/// 交互对齐 MiraPlay：点搜索结果 → 直接进本页（不再跳纯线路页）。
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
  bool _linesExpanded = false; // MiraPlay 式折叠区展开态（单源，默认收起）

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
    final meta = <String>[
      if (info != null && info.year.isNotEmpty) info.year,
      if (info != null && info.area.isNotEmpty) info.area,
      if (widget.target.remarks.isNotEmpty) widget.target.remarks,
    ];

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
              // MiraPlay 帧40：标题 + 元信息叠加在封面底部（非封面下方单独一行）。
              titlePadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              title: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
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
                  if (meta.isNotEmpty)
                    Text(
                      meta.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white70,
                        shadows: <Shadow>[
                          Shadow(
                              offset: Offset(0, 1),
                              blurRadius: 3,
                              color: Colors.black54),
                        ],
                      ),
                    ),
                ],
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
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // MiraPlay 帧40：标题与元信息已叠加在封面上，正文不再重复标题行。
                  // 正文仅保留演职人员（骨架期占位），随后是简介与播放入口。
                  if (infoPending) ...[
                    const _SkeletonBar(width: 180),
                    const SizedBox(height: 4),
                    const _SkeletonBar(width: 120, height: 10),
                  ] else ...[
                    if (info != null && info.actor.isNotEmpty)
                      Text('主演：${info.actor}',
                          style: Theme.of(context).textTheme.bodySmall),
                    if (info != null && info.director.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text('导演：${info.director}',
                          style: Theme.of(context).textTheme.bodySmall),
                    ],
                  ],
                  const SizedBox(height: 10),
                  if (infoPending)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: const [
                        _SkeletonBar(height: 11),
                        SizedBox(height: 6),
                        _SkeletonBar(height: 11),
                        SizedBox(height: 6),
                        _SkeletonBar(width: 160, height: 11),
                      ],
                    )
                  else if (info != null && info.content.isNotEmpty)
                    Text(info.content,
                        style: Theme.of(context).textTheme.bodyMedium)
                  else if (widget.target.remarks.isNotEmpty)
                    Text(widget.target.remarks,
                        style: Theme.of(context).textTheme.bodyMedium),
                  const SizedBox(height: 14),
                  // C. 一键播放：第一条线路就绪即可播，否则禁用显示「线路加载中…」。
                  _buildInstantPlayButton(),
                  const SizedBox(height: 16),
                  Text('更多线路 / 选集',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 6),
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

  Widget _buildInstantPlayButton() {
    final first = _firstPlayable;
    final firstCard = _firstCard;
    final canPlay = first != null || firstCard != null;
    final label = first != null
        ? '立即播放'
        : (firstCard != null
            ? '播放 · ${firstCard.fileName}'
            : (_loading ? '资源加载中…' : '暂无资源'));
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: ElevatedButton.icon(
        onPressed: !canPlay
            ? null
            : first != null
                ? () => _playFirst(first.siteKey, first.line)
                : () => _playCard(firstCard!),
        icon: const Icon(Icons.play_arrow_rounded),
        label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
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

  /// MiraPlay 帧41/33：资源卡片收进默认折叠区，线路下拉 + 两列卡片网格。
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
    final visible = _selectedCardLine.isEmpty
        ? _cards
        : _cards
            .where((c) => c.flag == _selectedCardLine)
            .toList(growable: false);

    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            initiallyExpanded: _linesExpanded,
            onExpansionChanged: (expanded) {
              if (!mounted) return;
              setState(() => _linesExpanded = expanded);
            },
            title: Text('播放资源 / 选集（${_cards.length}）',
                style: Theme.of(context).textTheme.titleMedium),
            children: [
              if (lineNames.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: SizedBox(
                    width: double.infinity,
                    child: DropdownButton<String>(
                      value:
                          _selectedCardLine.isEmpty ? null : _selectedCardLine,
                      isExpanded: true,
                      hint: const Text('全部线路'),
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
                  ),
                ),
              if (visible.isNotEmpty)
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  padding: EdgeInsets.zero,
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    childAspectRatio: 1.35,
                  ),
                  itemCount: visible.length,
                  itemBuilder: (context, i) => _resourceCardTile(visible[i]),
                ),
              // 无预解析直链的普通线路仍保留原选集入口（多集剧集）。
              for (final g in _groups)
                if (g.results.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 12, bottom: 2),
                    child: Text(g.siteName,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                  ),
                  for (final r in g.results)
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.play_circle_outline),
                      title: Text(_displayFlag(g.siteKey, r)),
                      onTap: () => _onLineTap(r, g.siteKey),
                    ),
                ],
            ],
          ),
        ),
      ),
    ];
  }

  /// MiraPlay 式资源卡片：封面缩略图 + 大小角标 + 文件名/线路名。
  Widget _resourceCardTile(ResourceCard card) {
    return Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: InkWell(
        onTap: () => _playCard(card),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  card.cover.isNotEmpty
                      ? Image.network(
                          card.cover,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) =>
                              _cardArtPlaceholder(card),
                        )
                      : _cardArtPlaceholder(card),
                  const Center(
                    child: Icon(Icons.play_circle_fill,
                        color: Colors.white70, size: 38),
                  ),
                  if (card.size.isNotEmpty)
                    Positioned(
                      right: 6,
                      bottom: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.black.withOpacity(0.65),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          card.size,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 11),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    card.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 12, fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    card.flag,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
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
