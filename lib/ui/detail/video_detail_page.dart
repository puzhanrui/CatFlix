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

/// 影片详情页（R14）：一步进入，封面 + 元信息 + 简介 + 线路/剧集选择。
///
/// 交互对齐 MiraPlay：点搜索结果 → 直接进本页（不再跳纯线路页）。
/// 探测策略（真机并发风暴实测驱动）：
///   - 只对 target.allSources（搜索阶段已命中的同源条目）逐个 detail→play，
///     每条已自带该源正确 id，绝不再对全源重复 search（那是 R13 真机全 500 的根因）。
///   - 低并发 4 + 8s 软截止 + 命中源优先 + 够 6 条提前收工。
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
  final Map<String, List<DetailEpisode>> _lineEpisodes = <String, List<DetailEpisode>>{};
  /// 线路标识 -> DetailLine 原始协议 flag（R14-QA-01：回传 play 必须用原始值，
  /// 绝不能用带"（N集）"的展示串）。
  final Map<String, String> _lineFlags = <String, String>{};
  VideoDetailInfo? _info;
  bool _loading = false;
  bool _sourceError = false; // 探测到源不可用（区别于片子本身无线路）
  String _activeFilter = 'all';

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
      if (!mounted || session.cancelled || session.generation != _generation) return;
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
    });

    final logger = AppLogger.instance;
    final startedAt = DateTime.now();
    final client = session.client;

    // 命中源优先；每条都是搜索阶段拿到的「源+id」，无需再 search。
    // 兜底：无 allSources（如非搜索入口）时用自身单源探测。
    final baseSources = target.allSources.isNotEmpty
        ? target.allSources
        : <VideoItem>[target];
    final sources = <VideoItem>[
      for (final it in baseSources) if (it.siteKey == target.siteKey) it,
      for (final it in baseSources) if (it.siteKey != target.siteKey) it,
    ];
    final allSites = widget.store.sites;
    Site? siteOf(VideoItem item) {
      for (final s in allSites) {
        if (s.key == item.siteKey) return s;
      }
      return null;
    }

    logger.info(
      '详情探测开始 gen=${session.generation} title=${target.title} '
      '同源条目=${sources.length}（仅对这些源 detail→play，不重复 search）',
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
            logger.warn('gen=${session.generation} 跳过无效同源条目 '
                'site=${item.siteKey} id=${item.id.isEmpty ? "空" : "有"}',
                screen: '详情', operation: 'detail-load');
          }
          continue;
        }
        List<PlayResult> lines;
        VideoDetailInfo? info;
        try {
          // 一次 detail 同时拿元信息 + 线路（真机实测该请求单独调用 200 且有线路）。
          info = await client
              .fetchDetailInfo(site, item.id)
              .timeout(AppConfig.detailSiteTimeout);
          if (!alive()) return;
          if (info == null || !info.hasLines) continue;

          // 逐线路取真实播放 URL（首集），命中即作为该源线路。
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
              // 单线路失败不影响该源其它线路。
            }
          }
          if (!alive()) return;
          if (played.isEmpty) continue;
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
          // 元信息取首个成功源的 detail。
          if (_info == null && info != null) _info = info;
          // 记录每条线路的剧集 + 原始协议 flag，供点线路选集时回传 play。
          for (final line in info!.lines) {
            final key = _episodeKey(site.key, line.line);
            _lineEpisodes[key] = line.episodes;
            _lineFlags[key] = line.flag;
          }
          _groups.add(MatchGroup(
            siteKey: site.key,
            siteName: site.displayName,
            results: lines,
          ));
          session.collectedLines += lines.length;
          if (session.collectedLines >= AppConfig.detailTargetLines) {
            session.stop = true;
          }
        });
        if (alive()) {
          logger.info('gen=${session.generation} 源 ${site.key} 得到 ${lines.length} 条线路',
              screen: '详情', operation: 'detail-load');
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
    if (_groups.isEmpty) {
      logger.warn(
        'gen=${session.generation} 详情结束无线路: ${target.title} '
        '源不可用=$_sourceError elapsed=${elapsed}ms',
        screen: '详情', operation: 'detail-load');
    } else {
      logger.info(
        'gen=${session.generation} 详情完成 groups=${_groups.length} '
        'lines=${session.collectedLines} elapsed=${elapsed}ms',
        screen: '详情', operation: 'detail-load');
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final displayPic = (info != null && info.pic.isNotEmpty) ? info.pic : widget.target.pic;
    final displayTitle = (info != null && info.title.isNotEmpty) ? info.title : widget.target.title;
    final meta = <String>[
      if (info != null && info.year.isNotEmpty) info.year,
      if (info != null && info.area.isNotEmpty) info.area,
      if (widget.target.remarks.isNotEmpty) widget.target.remarks,
    ];

    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            expandedHeight: 240,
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
              title: Text(displayTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
              background: displayPic.isNotEmpty
                  ? Image.network(displayPic, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => const ColoredBox(color: Colors.grey))
                  : const ColoredBox(color: Colors.grey),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(displayTitle,
                      style: Theme.of(context).textTheme.headlineSmall),
                  if (meta.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(meta.join(' · '),
                        style: Theme.of(context).textTheme.bodyMedium),
                  ],
                  if (info != null && info.actor.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text('主演：${info.actor}',
                        style: Theme.of(context).textTheme.bodySmall),
                  ],
                  if (info != null && info.director.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text('导演：${info.director}',
                        style: Theme.of(context).textTheme.bodySmall),
                  ],
                  if (info != null && info.content.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(info.content,
                        style: Theme.of(context).textTheme.bodyMedium),
                  ],
                  const SizedBox(height: 14),
                  Text('播放线路', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 6),
                ],
              ),
            ),
          ),
          if (_loading)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_groups.isEmpty)
            SliverToBoxAdapter(
              child: EmptyState(
                icon: Icons.play_arrow,
                title: _sourceError ? '播放源暂时不可用' : '没有匹配到可播放线路',
                message: _sourceError
                    ? '部分源请求失败或被限流，可稍后重试；已尝试的源见日志。'
                    : '这些源中该片暂无可用线路。',
                actionLabel: '重试',
                onAction: _load,
              ),
            )
          else ...[
            SliverToBoxAdapter(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(
                  children: [
                    ChoiceChip(
                      label: const Text('全部'),
                      selected: _activeFilter == 'all',
                      onSelected: (_) => setState(() => _activeFilter = 'all'),
                    ),
                    const SizedBox(width: 8),
                    for (final g in _groups)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          label: Text('${g.siteName} (${g.results.length})'),
                          selected: _activeFilter == g.siteKey,
                          onSelected: (_) =>
                              setState(() => _activeFilter = g.siteKey),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, i) {
                  final groups = _activeFilter == 'all'
                      ? _groups
                      : _groups.where((g) => g.siteKey == _activeFilter).toList();
                  final g = groups[i];
                  return Card(
                    margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(g.siteName,
                              style: const TextStyle(fontWeight: FontWeight.bold)),
                          const SizedBox(height: 6),
                          for (final r in g.results)
                            ListTile(
                              dense: true,
                              leading: const Icon(Icons.play_circle_outline),
                              title: Text(_displayFlag(g.siteKey, r)),
                              onTap: () => _onLineTap(r, g.siteKey),
                            ),
                        ],
                      ),
                    ),
                  );
                },
                childCount: (_activeFilter == 'all'
                        ? _groups.length
                        : _groups.where((g) => g.siteKey == _activeFilter).length),
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _episodeKey(String siteKey, int line) => '$siteKey#$line';

  /// 仅用于 UI 展示：线路名 + 集数后缀。绝不作为 play/detail 的 flag 回传。
  String _displayFlag(String siteKey, PlayResult line) {
    final base = line.flag.isEmpty ? '' : line.flag;
    final eps = _lineEpisodes[_episodeKey(siteKey, line.line)];
    final label = (eps != null && eps.length > 1) ? '$base（${eps.length}集）' : base;
    return label.isEmpty ? '线路 ${line.line + 1}' : '线路 ${line.line + 1} · $label';
  }

  Site? _siteOf(String siteKey) {
    for (final s in widget.store.sites) {
      if (s.key == siteKey) return s;
    }
    return null;
  }

  /// 点线路：有多集先弹选集，单集直接进播放页。
  void _onLineTap(PlayResult line, String siteKey) {
    final episodes = _lineEpisodes[_episodeKey(siteKey, line.line)] ?? const <DetailEpisode>[];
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
                  crossAxisCount: 5, mainAxisSpacing: 8, crossAxisSpacing: 8,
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
  Future<void> _playEpisode(PlayResult line, String siteKey, DetailEpisode ep) async {
    final site = _siteOf(siteKey);
    if (site == null) return;
    // R14-QA-01：回传 play 的 flag 必须是 DetailLine 原始协议 flag，
    // 不含"（N集）"展示后缀；展示串只在 UI/播放器标题用。
    final protocolFlag = _lineFlags[_episodeKey(siteKey, line.line)] ?? line.flag;
    final client = NodeCatClient(manager: AppRuntime.instance.manager);
    try {
      final urls = await client
          .play(site, protocolFlag, ep.token)
          .timeout(AppConfig.playTimeout);
      if (!mounted) return;
      final real = urls.firstWhere((r) => r.url.isNotEmpty,
          orElse: () => line);
      _openPlayer(
        PlayResult(
          url: real.url, headers: real.headers,
          flag: protocolFlag, line: line.line,
        ),
        siteKey,
        episodeIndex: ep.index,
      );
    } catch (e) {
      if (!mounted) return;
      AppLogger.instance.warn('选集解析失败 ${ep.name}: $e',
          screen: '详情', operation: 'episode');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('该集解析失败：${ep.name}')),
      );
    } finally {
      client.dispose();
    }
  }

  void _openPlayer(PlayResult line, String siteKey, {int episodeIndex = 0}) {
    final sessionKey = '$siteKey::${widget.target.id}::${line.line}::$episodeIndex';
    AppLogger.instance.info(
      '打开播放页 site=$siteKey flag=${line.flag} url=${line.url}',
      screen: '详情', operation: 'open-player');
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
