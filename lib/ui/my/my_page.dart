import 'package:flutter/material.dart';

import '../../core/models/video_item.dart';
import '../../data/store.dart';
import '../detail/video_detail_page.dart';
import '../home/home_page.dart' show picHeadersFor;

/// R33：新的「我的」页，照 biecuile 我的页（子 Tab 头 + 右侧深色 pill
/// 工具条 + 「全部 n / 当前 Tab n」筛选胶囊 + 两列海报网格；空态沿用
/// biecuile 式居中空态）。
///
/// 诚实映射：Store 里只有内存 Map<String, double> _progress（key 是
/// sessionID=片名+站点+id，只有已播秒数，无标题、无海报、不持久化；
/// cache_store.dart 也无历史/收藏记录；video_detail_page.dart:123
/// 「本地收藏态（Store 暂无收藏机制，不做持久化）」），所以三个子 Tab
/// 的列表在 R33 都是空的，只能显示 biecuile 式空态，绝不造假数据。
/// 网格、筛选、搜索、排序的全部状态逻辑都已真实实现（见 _visibleEntries），
/// 等 R34 给 Store 加上带标题/海报的持久化历史与收藏记录后，只需在
/// _loadLists() 一处接线，网格即刻有内容。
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
  }) : addedAt = addedAt ?? DateTime.fromMillisecondsSinceEpoch(0);

  final VideoItem item;

  /// 总集数；未知时为 null，网格不渲染「共 n 集」行（绝不印「共 0 集」）。
  final int? totalEpisodes;

  /// 断点续播秒数（历史条目用）；无集数信息时网格改显示续播行。
  final double? resumeSeconds;

  /// 加入/观看时间，「最近」排序的键；无时间时为 epoch，排在最后。
  final DateTime addedAt;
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

  // ---- R33：三列表状态（全部为空，见 _loadLists 的 TODO） ----
  late final List<_MyEntry> _history;
  late final List<_MyEntry> _favorites;
  late final List<_MyEntry> _following;

  /// 筛选范围：true = 「全部」（三表并集），false = 仅当前子 Tab。
  bool _scopeAll = true;

  _MySort _sort = _MySort.recent;

  bool _searching = false;
  String _query = '';
  final TextEditingController _searchController = TextEditingController();
  final GlobalKey _sortButtonKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _tab = _tabs.any((t) => t.key == widget.initialTab) ? widget.initialTab : 'history';
    final lists = _loadLists();
    _history = lists.history;
    _favorites = lists.favorites;
    _following = lists.following;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// TODO(R34): plug persisted history/favorites/following store here.
  /// R33 唯一接线点：Store 目前无持久化历史/收藏/追剧记录（只有内存
  /// _progress 秒数，video_detail_page.dart:123），所以三表返回空列表，
  /// 页面显示真实空态。R34 在此把持久化记录映射成 _MyEntry
  ///（item: VideoItem，totalEpisodes: 总集数，resumeSeconds: 断点秒数，
  /// addedAt: 加入/观看时间），其余代码（胶囊计数/筛选/搜索/排序/网格）
  /// 不用改动。
  ({List<_MyEntry> history, List<_MyEntry> favorites, List<_MyEntry> following})
      _loadLists() {
    return (
      history: <_MyEntry>[],
      favorites: <_MyEntry>[],
      following: <_MyEntry>[],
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
  /// 逻辑是真实的：R33 三表为空所以结果为空态，R34 填入数据后即生效。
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
          // 计数由三表真实派生（R33 均为 0，不造假）。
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
      color: const Color(0xFF1E1E24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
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
  String? _subtitleFor(_MyEntry entry) {
    if (entry.totalEpisodes != null) return '共 ${entry.totalEpisodes} 集';
    final double? resume = entry.resumeSeconds;
    if (resume != null && resume > 0) {
      final int s = resume.round();
      return '已看到 ${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
    }
    return null;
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
        if (_tab != tab.key) setState(() => _tab = tab.key);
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
