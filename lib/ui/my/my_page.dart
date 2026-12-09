import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../core/models/video_item.dart';
import '../../data/store.dart';
import '../../data/user_library.dart';
import '../../services/trakt/trakt_models.dart';
import '../../services/trakt/trakt_service.dart';
import '../detail/video_detail_page.dart';
import '../home/home_page.dart' show picHeadersFor;

/// R33：新的「我的」页，照 biecuile 我的页（子 Tab 头 + 右侧深色 pill
/// 工具条 + 「全部 n / 当前 Tab n」筛选胶囊 + 两列海报网格；空态沿用
/// biecuile 式居中空态）。
///
/// R34：三表已接 UserLibrary 持久化存储（SharedPreferences）——
/// 历史由播放开始/进度回写，收藏由详情页爱心切换，追剧由详情页
/// 追更日历切换；本页监听 UserLibrary 变化即时刷新。列表仍为空时
/// 显示真实空态，绝不造假数据。
/// 网格、筛选、搜索、排序的全部状态逻辑都是真实的（见 _visibleEntries）。
/// 本页不放任何「即将推出」按钮：工具条每个图标都有真实功能，漏斗
/// 图标因与筛选胶囊功能重复而省略（见 _toolbar 注释）。
class MyPage extends StatefulWidget {
  const MyPage({super.key, required this.store, this.initialTab = 'history'});

  final Store store;

  /// 初始子 Tab：'history' | 'favorite' | 'follow'，默认历史。
  /// MainShell 做旧 Tab key 迁移时用它把 'favorite'/'history'
  /// 落到对应的子 Tab 上。
  final String initialTab;

  @override
  State<MyPage> createState() => _MyPageState();
}

class _SubTabDef {
  const _SubTabDef({
    required this.key,
    required this.label,
    required this.icon,
    required this.emptyTitle,
    required this.emptySubtitle,
  });
  final String key;
  final String label;
  final IconData icon;
  final String emptyTitle;
  final String emptySubtitle;
}

/// 网格条目：复用 VideoItem（详情页导航直接用它，见 _posterCard），
/// 再补网格展示需要的两个可选字段——总集数与断点续播秒数——以及
/// 「最近」排序用的加入时间。R34 的持久化记录落到这里即可。
class _MyEntry {
  _MyEntry({
    required this.item,
    this.totalEpisodes,
    this.resumeSeconds,
    DateTime? addedAt,
    this.fromTrakt = false,
  }) : addedAt = addedAt ?? DateTime.fromMillisecondsSinceEpoch(0);

  final VideoItem item;

  /// 总集数；未知时为 null，网格不渲染「共 n 集」行（绝不印「共 0 集」）。
  final int? totalEpisodes;

  /// 断点续播秒数（历史条目用）；无集数信息时网格改显示续播行。
  final double? resumeSeconds;

  /// 加入/观看时间，「最近」排序的键；无时间时为 epoch，排在最后。
  final DateTime addedAt;

  /// R36：是否来自 Trakt 同步（siteKey == 'trakt' 或带 traktId），
  /// 副标题后缀「· Trakt」用（见 _subtitleFor）。
  final bool fromTrakt;
}

enum _MySort { recent, name }

class _MyPageState extends State<MyPage> {
  static const List<_SubTabDef> _tabs = <_SubTabDef>[
    _SubTabDef(
      key: 'history',
      label: '历史',
      // biecuile 空态是素时钟轮廓（无箭头），用 access_time_rounded。
      icon: Icons.access_time_rounded,
      emptyTitle: '还没有观看记录',
      emptySubtitle: '看过的影视会出现在这里，方便接着看。',
    ),
    _SubTabDef(
      key: 'favorite',
      label: '收藏',
      icon: Icons.favorite_border_rounded,
      emptyTitle: '还没有收藏',
      emptySubtitle: '喜欢的影视加入收藏后会出现在这里',
    ),
    _SubTabDef(
      key: 'follow',
      label: '追剧',
      // 追剧用电视机图标。
      icon: Icons.live_tv_rounded,
      emptyTitle: '还没有追剧',
      emptySubtitle: '正在追的剧集会出现在这里，方便接着看',
    ),
  ];

  late String _tab;

  // ---- R34：三列表状态（来自 UserLibrary 持久化存储，见 _loadLists） ----
  late List<_MyEntry> _history;
  late List<_MyEntry> _favorites;
  late List<_MyEntry> _following;

  /// 筛选范围：true = 「全部」（三表并集），false = 仅当前子 Tab。
  bool _scopeAll = true;

  _MySort _sort = _MySort.recent;

  bool _searching = false;
  String _query = '';
  final TextEditingController _searchController = TextEditingController();
  final GlobalKey _sortButtonKey = GlobalKey();

  // ---- R36：Trakt 追剧同步（10 分钟节流 + 防重叠；失败不丢本地数据） ----
  DateTime? _lastTraktSync;
  bool _traktSyncing = false;
  bool _wasTraktLoggedIn = false;

  @override
  void initState() {
    super.initState();
    _tab = _tabs.any((t) => t.key == widget.initialTab) ? widget.initialTab : 'history';
    final lists = _loadLists();
    _history = lists.history;
    _favorites = lists.favorites;
    _following = lists.following;
    // R34：详情页收藏/追更、播放页进度回写都会改 UserLibrary，
    // 本页监听后即时刷新（从详情页返回时不用等切 Tab 重建）。
    UserLibrary.instance.addListener(_onLibraryChanged);
    // R36：Trakt 登录态变化时（刚登录成功）后台静默同步一次追剧；
    // 失败不弹错、不改本地（见 _maybeSyncTrakt）。
    _wasTraktLoggedIn = TraktService.instance.isLoggedIn;
    TraktService.instance.addListener(_onTraktChanged);
    // R36：进页后后台静默同步一次（失败不提示，本地追剧未变）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybeSyncTrakt(silent: true);
    });
  }

  @override
  void dispose() {
    TraktService.instance.removeListener(_onTraktChanged);
    UserLibrary.instance.removeListener(_onLibraryChanged);
    _searchController.dispose();
    super.dispose();
  }

  /// R36：Trakt 登录态变化——只在「未登录 → 已登录」的跃迁时触发一次
  /// 后台静默同步；登出不触发（本地追剧保留，不清空）。
  void _onTraktChanged() {
    final loggedIn = TraktService.instance.isLoggedIn;
    final becameLoggedIn = loggedIn && !_wasTraktLoggedIn;
    _wasTraktLoggedIn = loggedIn;
    if (becameLoggedIn && mounted) _maybeSyncTrakt(silent: true);
  }

  /// R36：按需同步 Trakt 追剧（pull + push 在 TraktService.syncFollowing
  /// 内完成；拉取失败时它先抛错，本地数据绝不会被清空或覆盖）。
  /// 节流：距上次成功不足 10 分钟、或正在同步中，直接返回。
  /// 成功后无需 setState——UserLibrary 监听已刷新网格。
  /// [silent] 为 true 时失败不提示（进页后台同步 / 登录事件触发）；
  /// 为 false 时（用户切进追剧页）失败提示一次。
  Future<void> _maybeSyncTrakt({bool silent = false}) async {
    final trakt = TraktService.instance;
    if (!trakt.isLoggedIn || _traktSyncing) return;
    final last = _lastTraktSync;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(minutes: 10)) {
      return;
    }
    _traktSyncing = true;
    try {
      await trakt.syncFollowing();
      _lastTraktSync = DateTime.now();
    } on TraktException catch (e) {
      if (!silent && mounted) {
        showAppToast(context, 'Trakt 同步失败：${e.message}，本地追剧未变',
            isError: true);
      }
    } catch (_) {
      // 非 TraktException 的异常同样静默：本地追剧是真相源，不受影响。
    } finally {
      _traktSyncing = false;
    }
  }

  void _onLibraryChanged() {
    if (!mounted) return;
    final lists = _loadLists();
    setState(() {
      _history = lists.history;
      _favorites = lists.favorites;
      _following = lists.following;
    });
  }

  /// R34：唯一接线点——UserLibrary 的持久化记录映射成 _MyEntry
  ///（item: 由记录恢复的 VideoItem，带原始 siteKey/id，点卡可直接进详情；
  /// totalEpisodes: 总集数，resumeSeconds: 历史断点秒数，
  /// addedAt: 加入/观看时间）。其余代码（胶囊计数/筛选/搜索/排序/网格）
  /// 不用改动；三表为空时页面显示真实空态。
  ({List<_MyEntry> history, List<_MyEntry> favorites, List<_MyEntry> following})
      _loadLists() {
    final lib = UserLibrary.instance;
    return (
      history: lib.history
          .map((e) => _MyEntry(
                item: e.toVideoItem(),
                totalEpisodes: e.totalEpisodes,
                resumeSeconds:
                    e.positionSeconds > 0 ? e.positionSeconds : null,
                addedAt: e.updatedAt,
                fromTrakt: e.siteKey == 'trakt' || e.traktId != null,
              ))
          .toList(),
      favorites: lib.favorites
          .map((e) => _MyEntry(
                item: e.toVideoItem(),
                totalEpisodes: e.totalEpisodes,
                addedAt: e.updatedAt,
                fromTrakt: e.siteKey == 'trakt' || e.traktId != null,
              ))
          .toList(),
      following: lib.following
          .map((e) => _MyEntry(
                item: e.toVideoItem(),
                totalEpisodes: e.totalEpisodes,
                addedAt: e.updatedAt,
                fromTrakt: e.siteKey == 'trakt' || e.traktId != null,
              ))
          .toList(),
    );
  }

  _SubTabDef get _current => _tabs.firstWhere((t) => t.key == _tab, orElse: () => _tabs.first);

  List<_MyEntry> get _currentList {
    switch (_tab) {
      case 'favorite':
        return _favorites;
      case 'follow':
        return _following;
      case 'history':
      default:
        return _history;
    }
  }

  int get _totalCount => _history.length + _favorites.length + _following.length;

  /// 当前可见条目：范围筛选（全部/当前 Tab）→ 标题子串搜索 → 排序。
  /// 逻辑是真实的：R34 起三表为持久化记录，填入数据后即生效。
  List<_MyEntry> _visibleEntries() {
    final List<_MyEntry> base =
        _scopeAll ? <_MyEntry>[..._history, ..._favorites, ..._following] : _currentList;
    final String q = _query.toLowerCase();
    final List<_MyEntry> filtered = q.isEmpty
        ? base
        : base.where((e) => e.item.title.toLowerCase().contains(q)).toList();
    switch (_sort) {
      case _MySort.recent:
        filtered.sort((a, b) => b.addedAt.compareTo(a.addedAt));
      case _MySort.name:
        filtered.sort((a, b) => a.item.title.compareTo(b.item.title));
    }
    return filtered;
  }

  @override
  Widget build(BuildContext context) {
    final List<_MyEntry> visible = _visibleEntries();
    return Container(
      color: Colors.black,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // (a) 子 Tab 头：选中 = 大号白色粗体，未选中 = 小号灰色（照截图比例），
          // 右侧是深色 pill 工具条（搜索 / 排序）。
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 18, 24, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var i = 0; i < _tabs.length; i++) ...[
                    if (i > 0) const SizedBox(width: 18),
                    _subTabLabel(_tabs[i]),
                  ],
                  const Spacer(),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: _toolbar(),
                  ),
                ],
              ),
            ),
          ),
          // (b) 筛选胶囊行：「全部 {总数}」+「{当前子 Tab} {本表数}」，
          // 计数由三表真实派生（R34 起为持久化记录数；为空时为 0，不造假）。
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
            child: Row(
              children: [
                _capsule('全部 $_totalCount', _scopeAll, () {
                  if (!_scopeAll) setState(() => _scopeAll = true);
                }),
                const SizedBox(width: 10),
                _capsule('${_current.label} ${_currentList.length}', !_scopeAll, () {
                  if (_scopeAll) setState(() => _scopeAll = false);
                }),
              ],
            ),
          ),
          // 搜索框：点工具条搜索图标才展开，标题子串实时过滤网格。
          if (_searching)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
              child: TextField(
                controller: _searchController,
                autofocus: true,
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: InputDecoration(
                  hintText: '搜索标题',
                  hintStyle: TextStyle(color: Colors.white.withOpacity(0.35)),
                  prefixIcon: const Icon(Icons.search_rounded, color: Colors.white54, size: 20),
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18, color: Colors.white54),
                    onPressed: () {
                      _searchController.clear();
                      setState(() => _query = '');
                    },
                  ),
                  filled: true,
                  fillColor: const Color(0xFF1E1E24),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                ),
                onChanged: (v) => setState(() => _query = v.trim()),
              ),
            ),
          // (c) 内容区：有数据时两列海报网格，否则 biecuile 式空态。
          Expanded(
            child: visible.isEmpty ? _emptyState() : _grid(visible),
          ),
        ],
      ),
    );
  }

  /// 深色 pill 工具条：搜索（展开/收起标题搜索框）+ 排序（弹出排序菜单）。
  /// 漏斗/过滤图标有意省略：筛选功能已由下方的「全部/当前 Tab」胶囊承担，
  /// 再加一个过滤入口只会与胶囊重复，没有可区分的真实功能。
  Widget _toolbar() {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E24),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            icon: Icon(
              _searching ? Icons.search_off_rounded : Icons.search_rounded,
              size: 20,
              color: _searching ? Colors.white : Colors.white.withOpacity(0.7),
            ),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 40, height: 36),
            onPressed: () {
              setState(() {
                _searching = !_searching;
                if (!_searching) {
                  _searchController.clear();
                  _query = '';
                }
              });
            },
          ),
          IconButton(
            key: _sortButtonKey,
            icon: Icon(
              Icons.tune_rounded,
              size: 20,
              color: Colors.white.withOpacity(0.7),
            ),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 40, height: 36),
            onPressed: _openSortMenu,
          ),
        ],
      ),
    );
  }

  Future<void> _openSortMenu() async {
    final box = _sortButtonKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final Offset offset = box.localToGlobal(Offset.zero);
    final Size screen = MediaQuery.of(context).size;
    final String? result = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(offset.dx - 120, offset.dy + box.size.height + 8, 160, 96),
        Offset.zero & screen,
      ),
      // R46：原实心 0xFF1E1E24 菜单改半透明黑 + 细亮边近似玻璃；
      // showMenu 无 BackdropFilter 入口，无模糊（见回报）。本页强制
      // 黑底白字，故不分明暗。
      color: Colors.black.withValues(alpha: 0.85),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
            color: Colors.white.withValues(alpha: 0.18), width: 0.8),
      ),
      items: <PopupMenuEntry<String>>[
        _sortMenuItem('recent', '最近', _sort == _MySort.recent),
        _sortMenuItem('name', '名称', _sort == _MySort.name),
      ],
    );
    if (result == null || !mounted) return;
    setState(() {
      _sort = result == 'name' ? _MySort.name : _MySort.recent;
    });
  }

  PopupMenuItem<String> _sortMenuItem(String value, String label, bool active) {
    return PopupMenuItem<String>(
      value: value,
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white.withOpacity(0.7),
              fontSize: 14,
              fontWeight: active ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
          const Spacer(),
          if (active)
            const Icon(Icons.check_rounded, size: 18, color: Color(0xFFF43F5E)),
        ],
      ),
    );
  }

  Widget _capsule(String label, bool selected, VoidCallback onTap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFFF43F5E) : const Color(0xFF1E1E24),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? Colors.white : Colors.white.withOpacity(0.6),
          ),
        ),
      ),
    );
  }

  /// 两列海报网格：海报 2:3 + 标题单行省略 + 副标题行。
  Widget _grid(List<_MyEntry> visible) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        crossAxisSpacing: 14,
        mainAxisSpacing: 18,
        childAspectRatio: 0.62,
      ),
      itemCount: visible.length,
      itemBuilder: (_, i) => _posterCard(visible[i]),
    );
  }

  /// 海报卡片：海报加载复用首页的 picHeadersFor（R27 豆瓣防盗链 Referer）
  /// + 同款占位/失败图标；点卡片进详情页，走 main_shell 搜索页同款 wiring。
  Widget _posterCard(_MyEntry entry) {
    final String? subtitle = _subtitleFor(entry);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => VideoDetailPage(store: widget.store, target: entry.item),
        ));
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 2 / 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Container(
                color: const Color(0xFF1C1C22),
                child: entry.item.pic.isNotEmpty
                    ? Image.network(
                        entry.item.pic,
                        fit: BoxFit.cover,
                        headers: picHeadersFor(entry.item.pic),
                        loadingBuilder: (_, child, progress) => progress == null
                            ? child
                            : const Center(
                                child: Icon(Icons.movie_rounded,
                                    color: Colors.white24, size: 28),
                              ),
                        errorBuilder: (_, __, ___) => const Center(
                          child: Icon(Icons.movie_rounded,
                              color: Colors.white24, size: 28),
                        ),
                      )
                    : const Center(
                        child: Icon(Icons.movie_rounded,
                            color: Colors.white24, size: 28),
                      ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            entry.item.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white, fontSize: 14),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 2),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.white.withOpacity(0.45), fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }

  /// 副标题：有总集数 →「共 n 集」；无集数但有断点 →「已看到 m:ss」；
  /// 两者皆无 → 不渲染该行（绝不印「共 0 集」）。
  /// R36：Trakt 同步条目后缀「· Trakt」（有副标题时）；两者皆无时
  /// 只显示「Trakt 同步」。只在副标题行加，不另画徽章。
  String? _subtitleFor(_MyEntry entry) {
    String? base;
    if (entry.totalEpisodes != null) {
      base = '共 ${entry.totalEpisodes} 集';
    } else {
      final double? resume = entry.resumeSeconds;
      if (resume != null && resume > 0) {
        final int s = resume.round();
        base = '已看到 ${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
      }
    }
    if (entry.fromTrakt) return base == null ? 'Trakt 同步' : '$base · Trakt';
    return base;
  }

  /// 居中空态：大灰图标 + 粗体标题 + 灰色副标题（R33 初版文案，未改动）。
  Widget _emptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _current.icon,
              size: 110,
              color: Colors.white.withOpacity(0.22),
            ),
            const SizedBox(height: 28),
            Text(
              _current.emptyTitle,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              _current.emptySubtitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                color: Colors.white.withOpacity(0.45),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _subTabLabel(_SubTabDef tab) {
    final selected = tab.key == _tab;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (_tab != tab.key) {
          setState(() => _tab = tab.key);
          // R36：切进追剧页时按需同步一次 Trakt（10 分钟节流；失败提示一次）。
          if (tab.key == 'follow') _maybeSyncTrakt();
        }
      },
      child: Text(
        tab.label,
        style: TextStyle(
          fontSize: selected ? 34 : 20,
          fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
          color: selected ? Colors.white : Colors.white.withOpacity(0.45),
        ),
      ),
    );
  }
}
