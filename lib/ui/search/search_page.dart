import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../api/node_cat_client.dart';
import '../../core/app_settings.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/search_entry.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/match_collector.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../engine/source_manager.dart';
import 'search_board.dart';
import 'source_category_rail.dart';

/// 搜索页（猫源 fan-out，S01-S08）。代次保护 searchSerial 挡旧词迟到回调（S08）。
class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    required this.store,
    this.onTapItem,
    this.initialKeyword,
    this.initialSiteKey,
  });

  final Store store;
  final void Function(VideoItem item)? onTapItem;

  /// R53：初始关键词（首页封面点击带片名进来）。非空时进页即填入
  /// 搜索框并自动执行一次搜索；为空/不传时行为与旧版完全一致
  ///（落地页 = 搜索历史，不自动搜）。
  final String? initialKeyword;

  /// R76：初始作用域站点（平台表点站进来）。非空时左栏预选该站、
  /// 该站强制进搜索池（searchable=0 的浏览型站如音乐站也搜）、
  /// 搜索后保持该站筛选（点左栏「全部」可看全源结果）。
  /// 此前平台表点站不带站点进来，用户看到的是通用搜索页，
  /// 与点的站毫无关系（R75 真机视频实证）。为空时行为与旧版
  /// 完全一致（全源搜索、左栏默认「全部」）。
  final String? initialSiteKey;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final TextEditingController _controller = TextEditingController();
  final MatchCollector _collector = MatchCollector();
  late final NodeCatClient _client;

  int _searchSerial = 0;
  SearchProgress _progress = const SearchProgress(searched: 0, total: 0, found: 0, finished: true);
  String _selectedKey = 'all';
  bool _searched = false;
  DateTime? _lastProgressUiUpdate;

  /// R27：搜索历史（对齐 MiraPlay 搜索页的「搜索历史」词云区，旧版完全没有）。
  /// 只存关键词字符串列表，SharedPreferences 持久化，最多 20 条、最近在前。
  static const String _historyKey = 'search_history_v1';
  static const int _historyMax = 20;
  List<String> _history = <String>[];

  /// 站点清单直接读全局 Store（换源后 sourceChanged → Store.setSites 自动刷新）。
  List<Site> get _sites => widget.store.sites;

  /// R27：左栏与进度必须用同一个「搜索池」口径。旧版左栏直接用全量
  /// _sites（含 searchable=0 的配置站/豆瓣首页等），总数 96；而收集器内部
  /// buildSearchPool 过滤后是 95——录屏里「全部（50/96）」与「已匹配 86/95」
  /// 两套数字互相打架，且点左栏的配置站永远筛不出结果。此处统一走池。
  /// R76：作用域站点强制入池（见 MatchCollector.buildSearchPool），
  /// 左栏与 fan-out 同传 forceIncludeKey，口径仍一致。
  List<Site> get _pool => _collector.buildSearchPool(_sites,
      forceIncludeKey: widget.initialSiteKey);

  /// R76：作用域站点对象（initialSiteKey 在当前站点清单里找到
  /// 才算数；换源后站点消失则为 null，页面退回通用搜索口径，
  /// 不拿旧站名冒充）。
  Site? get _scopedSite {
    final key = widget.initialSiteKey;
    if (key == null || key.isEmpty) return null;
    for (final s in _sites) {
      if (s.key == key) return s;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _client = NodeCatClient(manager: _managerForSearch());
    widget.store.addListener(_onStoreChanged);
    // R76：平台表点站的作用域落地——左栏预选该站。站点不在
    // 当前清单（换源竞态/清单未就绪）时退回「全部」并记日志，
    // 不预选一个左栏里不存在的 key（结果区会筛成空白）。
    final scopeKey = widget.initialSiteKey;
    if (scopeKey != null && scopeKey.isNotEmpty) {
      final scoped = _scopedSite;
      if (scoped != null) _selectedKey = scopeKey;
      AppLogger.instance.info(
        '[stage=search-scope] siteKey=$scopeKey found=${scoped != null} '
        'kind=${scoped?.kind.name ?? 'unknown'} '
        'searchable=${scoped?.searchable} '
        'inPool=${_pool.any((s) => s.key == scopeKey)} '
        'pool=${_pool.length}',
        screen: '搜索',
        operation: 'scope',
      );
    }
    _loadHistory();
    // R53：带片名进来（首页封面点击）——填入搜索框，首帧后自动搜。
    // 推迟到 post-frame：_submit 内部 setState + 记历史，不在
    // initState 里同步触发；页面已被销毁（极端时序）则不搜。
    // 不 autofocus：自动搜索时不弹键盘遮住结果（与旧入口一致）。
    final initial = widget.initialKeyword?.trim() ?? '';
    if (initial.isNotEmpty) {
      _controller.text = initial;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _submit(initial);
      });
    }
  }

  Future<void> _loadHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_historyKey) ?? <String>[];
      if (!mounted) return;
      setState(() => _history = saved);
    } catch (_) {
      // 历史读不到不影响搜索主链路，静默降级为无历史。
    }
  }

  Future<void> _rememberKeyword(String kw) async {
    // R46：设置 → 搜索与输入 → 记录搜索历史关时不记录、不写盘
    // （已有历史保留，仍可点选/清除）。
    if (!AppSettings.instance.recordSearchHistory) return;
    final next = <String>[kw, ..._history.where((h) => h != kw)];
    if (next.length > _historyMax) next.removeRange(_historyMax, next.length);
    setState(() => _history = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_historyKey, next);
    } catch (_) {
      // 写失败只影响历史持久化，不影响本次搜索。
    }
  }

  Future<void> _clearHistory() async {
    setState(() => _history = <String>[]);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_historyKey);
    } catch (_) {}
  }

  void _submitHistory(String kw) {
    _controller.text = kw;
    _submit(kw);
  }

  void _onStoreChanged() {
    if (!mounted) return;
    setState(() {}); // 换源导致站点变化时重建分类栏。
  }

  /// 共享 App 注入的同一 SourceManager（动态端口单一真相源）。
  SourceManager _managerForSearch() => AppRuntime.instance.manager;

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    _controller.dispose();
    super.dispose();
  }

  void _submit(String keyword) {
    final kw = keyword.trim();
    if (kw.isEmpty) return;
    _rememberKeyword(kw);
    AppLogger.instance.info(
        '搜索开始 kw=$kw 源池=${_sites.length} '
        'scope=${widget.initialSiteKey ?? 'all'} selected=$_selectedKey',
        screen: '搜索',
        operation: 'submit');
    final serial = ++_searchSerial; // 代次 +1，迟到回调作废。
    setState(() {
      _searched = true;
      // R76：作用域搜索保持左栏选中站（旧版每次提交重置「全部」，
      // 平台表点站进来搜完又变全源，正是用户看到的错误结果）；
      // 无作用域时保持旧版重置行为。选中站在池中已消失（换源）
      // 时退回「全部」，不筛出空白。
      if (widget.initialSiteKey == null ||
          (_selectedKey != 'all' &&
              !_pool.any((s) => s.key == _selectedKey))) {
        _selectedKey = 'all';
      }
      _progress = const SearchProgress(searched: 0, total: 0, found: 0);
    });
    _consume(kw, serial);
  }

  Future<void> _consume(String kw, int serial) async {
    var emptyLogged = false; // 零结果告警每轮只记一次，避免重复远程上报。
    await for (final progress in _collector.fanOut(
      _sites,
      kw,
      fetcher: (site) => _client.search(site, kw),
      serial: serial,
      currentSerial: () => _searchSerial,
      // R76：作用域站强制入池（与左栏 _pool 同口径）。
      forceIncludeKey: widget.initialSiteKey,
    )) {
      if (serial != _searchSerial) continue; // 旧词结果丢弃（S08），旧词也不记日志。
      if (!mounted) return;
      // 猫源逐个返回时可能连续发进度；页面刷新限制到约 10fps，最终快照立即更新。
      final now = DateTime.now();
      final lastUiUpdate = _lastProgressUiUpdate;
      if (progress.finished ||
          lastUiUpdate == null ||
          now.difference(lastUiUpdate).inMilliseconds >= 100) {
        _lastProgressUiUpdate = now;
        setState(() => _progress = progress);
      }
      // finished 快照且源池非空却零命中 → 告警（触发远程上报），每轮只记一次。
      if (progress.finished && progress.found == 0 && progress.total > 0 && !emptyLogged) {
        AppLogger.instance.warn(
          '搜索零结果 kw=$kw 源池=${progress.total}',
          screen: '搜索',
          operation: 'empty',
        );
        emptyLogged = true;
      }
    }
    // 流关闭即搜索完成：仅当前代次（未被新词取代）才记汇总，避免给旧词记日志。
    if (serial == _searchSerial) {
      AppLogger.instance.info(
        '搜索完成 kw=$kw 已搜${_progress.searched}/${_progress.total} 命中${_progress.found}',
        screen: '搜索',
        operation: 'done',
      );
      // R76：作用域站本轮命中数单独记一条——音乐站等浏览型站
      // search 是否真返回内容，靠这条定性（0 命中且全源有命中
      // 说明该站 search 不可用，下一轮改走 home/category 浏览）。
      final scopeKey = widget.initialSiteKey;
      if (scopeKey != null && scopeKey.isNotEmpty) {
        final scopedHits =
            _progress.entries.where((e) => e.siteKey == scopeKey).length;
        AppLogger.instance.info(
          '[stage=search-scope-result] siteKey=$scopeKey '
          'kind=${_scopedSite?.kind.name ?? 'unknown'} '
          'scopedEntries=$scopedHits totalFound=${_progress.found} '
          'searched=${_progress.searched}/${_progress.total}',
          screen: '搜索',
          operation: 'scope-result',
        );
      }
    }
  }

  Map<String, String> get _siteNames {
    final map = <String, String>{};
    for (final s in _sites) {
      // R77：结果卡源名浮层保留源自带前缀。
      map[s.key] = s.fullName.isEmpty ? s.key : s.fullName;
    }
    return map;
  }

  /// R76：作用域横幅——明示当前在哪个站里搜、结果按该站筛选，
  /// 搜完点左栏「全部」可看全源。无作用域不渲染，通用搜索
  /// 落地页与旧版一致。
  Widget _scopeBanner(Site scoped) {
    final kindText = switch (scoped.kind) {
      SiteKind.music => '音乐站',
      SiteKind.live => '直播站',
      SiteKind.vod => '站点',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
      child: Row(
        children: [
          Icon(
            scoped.kind == SiteKind.music
                ? Icons.music_note
                : Icons.storefront_outlined,
            size: 16,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '当前$kindText：${scoped.fullName}'
              '${_searched ? '（左栏点「全部」看全源结果）' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scoped = _scopedSite;
    return Scaffold(
      // R27：对齐 MiraPlay——去掉单独占一整行的大标题 AppBar「搜索」，
      // 搜索框直接顶到页首（胶囊形、深色填充），结果区多出一行高度。
      // R38 问题 1：本页此前无 SafeArea——搜索胶囊顶到状态栏下（白字
      // 状态栏叠在深色胶囊上）、两列滚动区底部直抵屏幕下缘，最大滚动
      // 时末行与 Home Indicator 重叠。现包一层 SafeArea（默认上下都
      // 留），不加 bottomNavigationBar，也不用像 MainShell 那样预留
      // 92pt（本页是 push 进来的路由，下方没有悬浮胶囊栏）。
      body: SafeArea(
        child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: TextField(
              controller: _controller,
              // R76：点站进来即聚焦输入（用户意图明确是在该站搜）；
              // 带片名自动搜/通用入口不聚焦，与旧版一致不遮结果。
              autofocus: scoped != null &&
                  (widget.initialKeyword?.trim().isEmpty ?? true),
              decoration: InputDecoration(
                hintText: scoped?.kind == SiteKind.music
                    ? '请输入歌曲 / 专辑名称'
                    : scoped != null
                        ? '在 ${scoped.fullName} 中搜索'
                        : '请输入影片名称',
                prefixIcon: const Icon(Icons.search),
                filled: true,
                fillColor: Theme.of(context).cardColor,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none,
                ),
                // R140：聚焦边柔和毛玻璃边，不再粉红一圈。
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide(
                      color: Theme.of(context).brightness == Brightness.dark
                          ? Colors.white.withValues(alpha: 0.55)
                          : Colors.black.withValues(alpha: 0.35),
                      width: 1),
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
              ),
              textInputAction: TextInputAction.search,
              onSubmitted: _submit,
            ),
          ),
          if (scoped != null) _scopeBanner(scoped),
          if (_searched)
            // MiraPlay 帧30/37：左侧源菜单 + 右侧视频海报网格。
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SourceCategoryRail(
                    sites: _pool,
                    countsByKey: _countsBySite(),
                    selectedKey: _selectedKey,
                    onSelect: (key) => setState(() => _selectedKey = key),
                  ),
                  Expanded(
                    child: SearchBoard(
                      progress: _progress,
                      selectedKey: _selectedKey,
                      siteNames: _siteNames,
                      onTapItem: widget.onTapItem,
                      onRetry: () => _submit(_controller.text),
                    ),
                  ),
                ],
              ),
            )
          else
            Expanded(child: _historyView(context)),
        ],
        ),
      ),
    );
  }

  /// R27：未搜索时的落地页——对齐 MiraPlay 的「搜索历史」词云：
  /// 标题行 + 右侧清空垃圾桶，下方历史词以圆角胶囊 Wrap 排列，点词直接搜。
  /// 无历史时回退到旧版一行提示文案，不留大片空白误导。
  Widget _historyView(BuildContext context) {
    if (_history.isEmpty) {
      final scoped = _scopedSite;
      return Center(
        child: Text(
          scoped != null
              ? '输入关键词，搜索 ${scoped.fullName}'
              : '输入片名，全源并发搜索',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('搜索历史',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 20),
                tooltip: '清空搜索历史',
                onPressed: _clearHistory,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 10,
            children: [
              for (final kw in _history)
                ActionChip(
                  label: Text(kw, style: const TextStyle(fontSize: 13)),
                  backgroundColor: Theme.of(context).cardColor,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  onPressed: () => _submitHistory(kw),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Map<String, int> _countsBySite() {
    final counts = <String, int>{};
    for (final item in _progress.entries) {
      counts[item.siteKey] = (counts[item.siteKey] ?? 0) + 1;
    }
    return counts;
  }
}
