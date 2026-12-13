import 'dart:async';

import 'package:flutter/material.dart';

import '../../api/node_cat_client.dart';
import '../../core/config/app_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/store.dart';
import '../../data/user_library.dart';
import '../../engine/runtime.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/theme.dart';
import '../player/player_page.dart';
import 'match_group.dart';

/// 单次线路探测的私有状态袋。
///
/// R13-QA-01：_deadlineTimer/_cancelled/_stop/_collectedLines 曾为 State 单一字段，
/// 「空态重新探测」时旧 worker 的收尾会取消新 Timer、重置新探测的 _stop、
/// 并无条件 setState(_loading=false)，造成软截止失效。改为每次 _load() 新建一袋，
/// 配合 [_MatchResourcesPageState._generation] 令牌彻底隔离新旧探测。
class _LoadSession {
  _LoadSession({required this.generation, required this.client});

  final int generation;
  final NodeCatClient client;
  bool cancelled = false;
  bool stop = false;
  int collectedLines = 0;
  Timer? timer;
}

/// 匹配资源列表页（P05）：列出全部匹配源并按来源分组，用户点哪个播哪个。
///
/// R13 播放链路修复要点（本地 Node18 + 真实源实测驱动）：
/// 1. 真实猫源的线路在 detail.list[0].vod_play_from/vod_play_url，
///    play 需要 flag + 该 detail 里的集 token；修前只对全源发
///    play(site, '', 搜索结果的 vod_id)，实测 8/10 源失败或无线路。
/// 2. 修前 93 源串行 × 8s 超时 = 最坏 744s 干转圈；改为并发 + 硬超时 +
///    凑够线路提前收工，且每拿到一个源就即时刷新列表。
/// 3. 全程 AppLogger 埋点，解决“点影片后日志页无新记录”。
/// 4. R13-QA-01：重复探测用 generation + 独立 session 隔离，旧探测不得污染新探测。
class MatchResourcesPage extends StatefulWidget {
  const MatchResourcesPage({super.key, required this.store, this.target});

  final Store store;
  /// 从搜索/详情点进来的目标条目；为空时展示最近匹配的占位说明。
  final VideoItem? target;

  @override
  State<MatchResourcesPage> createState() => _MatchResourcesPageState();
}

class _MatchResourcesPageState extends State<MatchResourcesPage> {
  final List<MatchGroup> _groups = <MatchGroup>[];
  bool _loading = false;
  String _activeFilter = 'all';

  /// 每次 _load() 自增；只有等于当前值的探测才允许写 UI/读全局状态。
  int _generation = 0;
  _LoadSession? _session;

  @override
  void initState() {
    super.initState();
    if (widget.target != null) _load();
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

  /// 让上一代探测立即失效（快速连点 / 空态重新探测入口）。
  /// 旧 client 由该代 _load 收尾时自行关闭，避免此处 close 打断仍在 await 的请求。
  void _invalidateSession() {
    final session = _session;
    if (session == null) return;
    session.cancelled = true;
    session.stop = true;
    session.timer?.cancel();
    session.timer = null;
  }

  /// AppBar 取消按钮：只作用于当前代。
  void _cancelLoad() {
    final session = _session;
    if (session == null) return;
    session.cancelled = true;
    session.stop = true;
    session.timer?.cancel();
    session.timer = null;
    if (mounted) setState(() => _loading = false);
    AppLogger.instance.info('用户取消线路探测',
        screen: '播放', operation: 'match-load');
  }

  /// 并发探测全部源，尽快凑出可点播的线路列表。
  Future<void> _load() async {
    final target = widget.target;
    if (target == null) return;

    _invalidateSession();
    final session = _LoadSession(
      generation: ++_generation,
      client: NodeCatClient(manager: AppRuntime.instance.manager),
    );
    _session = session;

    /// 过期/取消/unmounted 的探测一律不写 UI。
    void apply(void Function() body) {
      if (!mounted || session.cancelled || session.generation != _generation) return;
      setState(body);
    }

    bool alive() => !session.cancelled && session.generation == _generation;

    apply(() {
      _loading = true;
      _groups.clear();
    });

    final logger = AppLogger.instance;
    final startedAt = DateTime.now();
    final client = session.client;
    final allSites = widget.store.sites;

    // 搜索命中的源排最前：它的 vod_id 才与 target.id 对应，且省一次 search，
    // 实测 1~2s 即可出线路；其余源的 vod_id 互不通用，需按片名重新搜索。
    final sites = <Site>[
      for (final s in allSites)
        if (s.key == target.siteKey) s,
      for (final s in allSites)
        if (s.key != target.siteKey) s,
    ];
    if (alive()) {
      logger.info(
        '线路探测开始 gen=${session.generation} title=${target.title} '
        'id=${target.id} site=${target.siteKey} sites=${sites.length}',
        screen: '播放',
        operation: 'match-load',
      );
    }

    var cursor = 0;
    Future<void> worker() async {
      while (alive() && !session.stop && cursor < sites.length) {
        if (!mounted || session.generation != _generation) return;
        final site = sites[cursor++];
        List<PlayResult> lines;
        try {
          lines = await _collectSite(client, site, target, alive: alive)
              .timeout(AppConfig.matchSiteTimeout);
        } on TimeoutException {
          if (alive()) {
            logger.warn('gen=${session.generation} 源 ${site.key} 探测超时('
                '${AppConfig.matchSiteTimeout.inSeconds}s)',
                screen: '播放', operation: 'match-load');
          }
          continue;
        } catch (e) {
          if (alive()) {
            logger.warn('gen=${session.generation} 源 ${site.key} 探测失败: $e',
                screen: '播放', operation: 'match-load');
          }
          continue;
        }
        if (!alive() || !mounted) return;
        if (lines.isEmpty) {
          if (alive()) {
            logger.debug('gen=${session.generation} 源 ${site.key} 无可用线路',
                screen: '播放', operation: 'match-load');
          }
          continue;
        }
        apply(() {
          _groups.add(MatchGroup(
            siteKey: site.key,
            siteName: site.fullName,
            results: lines,
          ));
          session.collectedLines += lines.length;
          if (session.collectedLines >= AppConfig.matchTargetLines) {
            session.stop = true;
          }
        });
        if (alive()) {
          logger.info('gen=${session.generation} 源 ${site.key} 得到 ${lines.length} 条线路',
              screen: '播放', operation: 'match-load');
        }
      }
    }

    // 软截止：到点先展示已收线路（或明确的空态），不让用户继续干转圈。
    // 用局部 myTimer + identical 校验，保证旧探测收尾绝不取消新一代的 Timer。
    final myTimer = Timer(AppConfig.matchTotalTimeout, () {
      if (!mounted || !alive()) return;
      session.stop = true;
      setState(() => _loading = false);
    });
    session.timer = myTimer;

    await Future.wait<void>(
      List<Future<void>>.generate(AppConfig.matchConcurrency, (_) => worker()),
    );

    // 只清理属于自己的 Timer；新一代的 Timer 由它自己的 _load 管理。
    if (identical(session.timer, myTimer)) {
      myTimer.cancel();
      session.timer = null;
    }
    client.dispose();
    if (identical(_session, session)) _session = null;

    // 过期探测的收尾不得关闭新一代的 loading。
    if (!mounted || !alive()) return;
    setState(() => _loading = false);

    final elapsed = DateTime.now().difference(startedAt).inMilliseconds;
    if (_groups.isEmpty) {
      logger.warn('gen=${session.generation} 线路探测结束但无线路: '
          '${target.title} elapsed=${elapsed}ms',
          screen: '播放', operation: 'match-load');
    } else {
      logger.info(
        'gen=${session.generation} 线路探测完成 groups=${_groups.length} '
        'lines=${session.collectedLines} elapsed=${elapsed}ms',
        screen: '播放',
        operation: 'match-load',
      );
    }
  }

  /// 单源探测：优先真实 detail→token→play 协议，失败再兜底旧 play(id)。
  Future<List<PlayResult>> _collectSite(
    NodeCatClient client,
    Site site,
    VideoItem target, {
    required bool Function() alive,
  }) async {
    if (!alive()) return const <PlayResult>[];
    String id = target.id;
    if (id.isEmpty || site.key != target.siteKey) {
      // 各源 vod_id 互不通用：非命中源必须按片名重新搜索拿本源 id。
      final hits = await client.search(site, target.title);
      if (!alive()) return const <PlayResult>[];
      if (hits.isEmpty) return const <PlayResult>[];
      final exact = hits.where((h) => h.title == target.title).toList();
      id = (exact.isNotEmpty ? exact.first : hits.first).id;
      if (id.isEmpty) return const <PlayResult>[];
    }

    final detailLines = await client.detailLines(site, id);
    if (!alive()) return const <PlayResult>[];
    final results = <PlayResult>[];
    for (final line in detailLines) {
      if (!alive() || results.length >= AppConfig.matchLinesPerSite) break;
      try {
        final played = await client.play(site, line.flag, line.token);
        if (!alive()) return const <PlayResult>[];
        for (final r in played) {
          if (r.url.isEmpty) continue;
          final label = line.flag.isEmpty
              ? line.name
              : (line.name.isEmpty ? line.flag : '${line.flag} · ${line.name}');
          results.add(PlayResult(
            url: r.url,
            headers: r.headers,
            flag: label,
            line: line.line,
          ));
        }
      } catch (_) {
        // 单条线路失败不影响该源其余线路。
      }
    }
    if (results.isNotEmpty) return results;

    // 兜底：少数源（实测 bilibili）play 直接接受搜索 id 并返回线路。
    return client.play(site, '', id);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.pageBg,
      appBar: AppBar(
        title: Text(widget.target?.title ?? '匹配资源'),
        actions: [
          if (_loading)
            IconButton(
              icon: const Icon(Icons.close),
              tooltip: '取消',
              onPressed: _cancelLoad,
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _groups.isEmpty
              ? EmptyState(
                  icon: Icons.play_arrow,
                  title: '没有匹配到可播放线路',
                  message: '已探测 ${widget.store.sites.length} 个源，'
                      '该片暂无可用线路，可换一部或稍后重试。',
                  actionLabel: '重新探测',
                  onAction: widget.target != null ? _load : null,
                )
              : Column(
                  children: [
                    MatchFilterChips(
                      groups: _groups,
                      activeKey: _activeFilter,
                      onSelect: (key) => setState(() => _activeFilter = key),
                    ),
                    Expanded(child: _list(context)),
                  ],
                ),
    );
  }

  Widget _list(BuildContext context) {
    final groups = _activeFilter == 'all'
        ? _groups
        : _groups.where((g) => g.siteKey == _activeFilter).toList();
    return ListView.builder(
      padding: const EdgeInsets.all(10),
      itemCount: groups.length,
      itemBuilder: (context, i) {
        final g = groups[i];
        return Card(
          color: context.surface,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(g.siteName,
                    style: TextStyle(
                        fontWeight: FontWeight.bold, color: context.text1)),
                const SizedBox(height: 6),
                for (final r in g.results)
                  ListTile(
                    dense: true,
                    leading: Icon(Icons.play_circle_outline,
                        color: context.text1),
                    title: Text(
                        r.flag.isEmpty
                            ? '线路 ${r.line + 1}'
                            : '线路 ${r.line + 1} · ${r.flag}',
                        style: TextStyle(color: context.text1)),
                    onTap: () => _openPlayer(r, g.siteKey),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _openPlayer(PlayResult line, String siteKey) {
    final target = widget.target;
    final sessionKey = '$siteKey::${target?.id ?? line.url}';
    // R34：匹配页播放也记一条观看历史（集/进度由 PlayerPage 回写补全）。
    if (target != null) unawaited(UserLibrary.instance.recordWatch(target));
    AppLogger.instance.info(
      '打开播放页 site=$siteKey flag=${line.flag} url=${line.url}',
      screen: '播放',
      operation: 'open-player',
    );
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage(
        line: line,
        sessionKey: sessionKey,
        store: widget.store,
        title: target?.title ?? '播放',
      ),
    ));
  }
}
