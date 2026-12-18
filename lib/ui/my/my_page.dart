import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../core/models/video_item.dart';
import '../../data/store.dart';
import '../../data/user_library.dart';
import '../../services/trakt/trakt_models.dart';
import '../../services/trakt/trakt_service.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../detail/video_detail_page.dart';
import '../home/home_page.dart' show picHeadersFor;
import '../search/search_page.dart';
import '../trakt/trakt_settings_page.dart';

/// R48：「我的」页照 biecuile 录像逐帧重排（帧 295×640 录屏按
/// 414pt 屏宽换算，比例 1.403）：
/// - 海报网格 3 列：左右边距 16pt、列距 8pt，卡宽
///   (414-32-16)/3 = 122pt，海报 2:3（122×183），圆角约 10pt；
///   标题 13pt 单行、副行 11.5pt 灰字（「2分钟前」式）。
/// - 历史 tab 无筛选胶囊，右上深色 pill = 列表/网格切换 + 清空
///   （真功能：UserLibrary.clearHistory，带确认框）。
/// - 收藏 tab 胶囊「全部 N / 追剧 M」：全部 = 收藏表，追剧 =
///   收藏 ∩ 追剧（按 key 判重）；右上 pill = 搜索 / 列表切换 / 排序。
/// - 追剧 tab = 周历卡（可展开整月）+ 选中日更新列表 + 我的追剧
///   网格；更新数据来自 Trakt fetchCalendar，未登录/无数据时诚实
///   空态，绝不编剧集。biecuile 的「短剧云预约账号」无后端对应，
///   不画假行；未登录 Trakt 时改为真实的 Trakt 登录入口卡。
///
/// R48 修 R47 实报 bug：旧版 _scopeAll 默认 true 且切 tab 不重置，
/// _visibleEntries 永远是三表并集——收藏 0 / 追剧 0 时仍显示历史
/// 海报。现三 tab 各读各表，空表显示各自空态，绝不拿别表充数。
class MyPage extends StatefulWidget {
  const MyPage({super.key, required this.store, this.initialTab = 'history'});

  final Store store;

  /// 初始子 Tab：'history' | 'favorite' | 'follow'，默认历史。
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

/// 网格条目：VideoItem（详情导航）+ 展示字段，全部来自
/// UserLibrary 真实记录，不补造。
class _MyEntry {
  _MyEntry({
    required this.key,
    required this.item,
    this.totalEpisodes,
    this.episodeIndex,
    this.episodeName,
    this.positionSeconds = 0,
    DateTime? addedAt,
    this.fromTrakt = false,
    this.traktId,
  }) : addedAt = addedAt ?? DateTime.fromMillisecondsSinceEpoch(0);

  /// UserLibrary 唯一键 '$siteKey::$id'（收藏∩追剧判重用）。
  final String key;
  final VideoItem item;
  final int? totalEpisodes;

  /// 最近播到的集序号/集名（仅历史）。
  final int? episodeIndex;
  final String? episodeName;

  /// 断点续播秒数（仅历史）。
  final double positionSeconds;
  final DateTime addedAt;
  final bool fromTrakt;
  final int? traktId;
}

enum _MySort { recent, name }

class _MyPageState extends State<MyPage> {
  static const List<_SubTabDef> _tabs = <_SubTabDef>[
    _SubTabDef(
      key: 'history',
      label: '历史',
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
      icon: Icons.live_tv_rounded,
      emptyTitle: '还没有追剧',
      emptySubtitle: '正在追的剧集会出现在这里，方便接着看',
    ),
  ];

  late String _tab;
  late List<_MyEntry> _history;
  late List<_MyEntry> _favorites;
  late List<_MyEntry> _following;

  /// 收藏胶囊：false = 全部收藏，true = 仅同时在追剧表里的收藏。
  bool _favOnlyFollowing = false;

  /// 网格 / 列表视图（历史、收藏共用，biecuile 右上列表图标）。
  bool _listView = false;

  _MySort _sort = _MySort.recent;
  bool _searching = false;
  String _query = '';
  final TextEditingController _searchController = TextEditingController();
  final GlobalKey _sortButtonKey = GlobalKey();

  // ---- Trakt 同步（R36 保留：10 分钟节流 + 防重叠） ----
  DateTime? _lastTraktSync;
  bool _traktSyncing = false;
  bool _wasTraktLoggedIn = false;

  // ---- R48 追剧日历 ----
  DateTime _selectedDay = _dateOnly(DateTime.now());
  bool _calendarExpanded = false;
  List<TraktAiring> _airings = const <TraktAiring>[];
  bool _calendarLoading = false;
  String? _calendarError;

  /// 已拉取的区间键（起始日+天数），避免切 tab 反复拉。
  String? _calendarRangeKey;

  static DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  @override
  void initState() {
    super.initState();
    _tab = _tabs.any((t) => t.key == widget.initialTab)
        ? widget.initialTab
        : 'history';
    final lists = _loadLists();
    _history = lists.history;
    _favorites = lists.favorites;
    _following = lists.following;
    UserLibrary.instance.addListener(_onLibraryChanged);
    _wasTraktLoggedIn = TraktService.instance.isLoggedIn;
    TraktService.instance.addListener(_onTraktChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybeSyncTrakt(silent: true);
      if (_tab == 'follow') _loadCalendar();
    });
  }

  @override
  void dispose() {
    TraktService.instance.removeListener(_onTraktChanged);
    UserLibrary.instance.removeListener(_onLibraryChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onTraktChanged() {
    final loggedIn = TraktService.instance.isLoggedIn;
    final becameLoggedIn = loggedIn && !_wasTraktLoggedIn;
    _wasTraktLoggedIn = loggedIn;
    if (!mounted) return;
    if (becameLoggedIn) {
      _maybeSyncTrakt(silent: true);
      _calendarRangeKey = null;
      if (_tab == 'follow') _loadCalendar();
    }
    setState(() {});
  }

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
      // 本地追剧是真相源，同步失败不影响页面。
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

  ({List<_MyEntry> history, List<_MyEntry> favorites, List<_MyEntry> following})
      _loadLists() {
    final lib = UserLibrary.instance;
    _MyEntry mapEntry(LibraryEntry e) => _MyEntry(
          key: e.key,
          item: e.toVideoItem(),
          totalEpisodes: e.totalEpisodes,
          episodeIndex: e.episodeIndex,
          episodeName: e.episodeName,
          positionSeconds: e.positionSeconds,
          addedAt: e.updatedAt,
          fromTrakt: e.siteKey == 'trakt' || e.traktId != null,
          traktId: e.traktId,
        );
    return (
      history: lib.history.map(mapEntry).toList(),
      favorites: lib.favorites.map(mapEntry).toList(),
      following: lib.following.map(mapEntry).toList(),
    );
  }

  _SubTabDef get _current =>
      _tabs.firstWhere((t) => t.key == _tab, orElse: () => _tabs.first);

  /// 收藏 ∩ 追剧（按 key 判重；Trakt 同步条目 key 不同但 traktId
  /// 相同也算命中）。
  List<_MyEntry> get _favoriteFollowing {
    final followKeys = _following.map((e) => e.key).toSet();
    final followTraktIds =
        _following.map((e) => e.traktId).whereType<int>().toSet();
    return _favorites
        .where((e) =>
            followKeys.contains(e.key) ||
            (e.traktId != null && followTraktIds.contains(e.traktId)))
        .toList();
  }

  /// 当前 tab 的可见条目：只读本 tab 的表（R48 修并集 bug）。
  List<_MyEntry> _visibleEntries() {
    final List<_MyEntry> base;
    switch (_tab) {
      case 'favorite':
        base = _favOnlyFollowing ? _favoriteFollowing : _favorites;
      case 'follow':
        base = _following;
      case 'history':
      default:
        base = _history;
    }
    final String q = _tab == 'favorite' ? _query.toLowerCase() : '';
    final List<_MyEntry> filtered = q.isEmpty
        ? List<_MyEntry>.of(base)
        : base.where((e) => e.item.title.toLowerCase().contains(q)).toList();
    if (_tab == 'favorite') {
      switch (_sort) {
        case _MySort.recent:
          filtered.sort((a, b) => b.addedAt.compareTo(a.addedAt));
        case _MySort.name:
          filtered.sort((a, b) => a.item.title.compareTo(b.item.title));
      }
    }
    return filtered;
  }

  // ---------------------------------------------------------------- 日历

  /// 当前日历区间：周历 = 本周一到周日；展开 = 整月。
  ({DateTime start, int days}) get _calendarRange {
    final now = DateTime.now();
    if (_calendarExpanded) {
      final first = DateTime(now.year, now.month, 1);
      final days = DateTime(now.year, now.month + 1, 0).day;
      return (start: first, days: days);
    }
    final today = _dateOnly(now);
    final monday = today.subtract(Duration(days: today.weekday - 1));
    return (start: monday, days: 7);
  }

  Future<void> _loadCalendar({bool force = false}) async {
    final trakt = TraktService.instance;
    if (!trakt.isLoggedIn) return;
    final range = _calendarRange;
    final rangeKey =
        '${range.start.year}-${range.start.month}-${range.start.day}/${range.days}';
    if (!force && (_calendarLoading || _calendarRangeKey == rangeKey)) return;
    _calendarLoading = true;
    if (mounted) {
      setState(() => _calendarError = null);
    }
    try {
      final airings = await trakt.fetchCalendar(range.start, range.days);
      if (!mounted) return;
      setState(() {
        _airings = airings;
        _calendarRangeKey = rangeKey;
      });
    } on TraktException catch (e) {
      if (!mounted) return;
      setState(() => _calendarError = e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _calendarError = '读取追更日历失败');
    } finally {
      _calendarLoading = false;
      if (mounted) setState(() {});
    }
  }

  List<TraktAiring> _airingsOn(DateTime day) {
    return _airings.where((a) {
      final local = a.firstAired.toLocal();
      return local.year == day.year &&
          local.month == day.month &&
          local.day == day.day;
    }).toList()
      ..sort((a, b) => a.firstAired.compareTo(b.firstAired));
  }

  bool _hasAiringOn(DateTime day) => _airingsOn(day).isNotEmpty;

  /// 追剧 tab 右上刷新：强制同步 Trakt 追剧 + 重拉日历。
  Future<void> _refreshFollow() async {
    if (!TraktService.instance.isLoggedIn) {
      showAppToast(context, '未登录 Trakt，本地追剧照常显示');
      return;
    }
    _lastTraktSync = null;
    await _maybeSyncTrakt();
    await _loadCalendar(force: true);
    if (mounted && _calendarError == null) {
      showAppToast(context, '追剧已刷新');
    }
  }

  // ---------------------------------------------------------------- 构建

  @override
  Widget build(BuildContext context) {
    return Container(
      color: context.pageBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var i = 0; i < _tabs.length; i++) ...[
                    if (i > 0) const SizedBox(width: 16),
                    _subTabLabel(_tabs[i]),
                  ],
                  const Spacer(),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: _toolbar(),
                  ),
                ],
              ),
            ),
          ),
          if (_tab == 'favorite') _favoriteCapsules(),
          if (_tab == 'favorite' && _searching) _searchField(),
          Expanded(child: _tabBody()),
        ],
      ),
    );
  }

  Widget _tabBody() {
    if (_tab == 'follow') return _followBody();
    final List<_MyEntry> visible = _visibleEntries();
    if (visible.isEmpty) return _emptyState();
    return _listView ? _list(visible) : _grid(visible);
  }

  Widget _subTabLabel(_SubTabDef tab) {
    final selected = tab.key == _tab;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (_tab == tab.key) return;
        setState(() {
          _tab = tab.key;
          if (tab.key != 'favorite') {
            _searching = false;
            _query = '';
            _searchController.clear();
          }
        });
        if (tab.key == 'follow') {
          _maybeSyncTrakt();
          _loadCalendar();
        }
      },
      child: Text(
        tab.label,
        style: TextStyle(
          fontSize: selected ? 30 : 17,
          fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
          color: selected ? context.text1 : context.text3,
          height: 1.15,
        ),
      ),
    );
  }

  /// 右上工具条，按 tab 照 biecuile：历史 = 列表切换 + 清空；
  /// 收藏 = 搜索 + 列表切换 + 排序；追剧 = 圆形刷新钮。
  Widget _toolbar() {
    if (_tab == 'follow') {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _refreshFollow,
        child: Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
                color: context.text3, width: 0.8),
          ),
          child: _calendarLoading || _traktSyncing
              ? Padding(
                  padding: const EdgeInsets.all(10),
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: context.text2),
                )
              : Icon(Icons.refresh_rounded,
                  size: 19, color: context.text1),
        ),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: context.chip,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_tab == 'favorite')
            _toolIcon(
              _searching ? Icons.search_off_rounded : Icons.search_rounded,
              active: _searching,
              onTap: () {
                setState(() {
                  _searching = !_searching;
                  if (!_searching) {
                    _searchController.clear();
                    _query = '';
                  }
                });
              },
            ),
          _toolIcon(
            _listView ? Icons.grid_view_rounded : Icons.view_list_rounded,
            onTap: () => setState(() => _listView = !_listView),
          ),
          if (_tab == 'history')
            _toolIcon(Icons.delete_outline_rounded, onTap: _confirmClearHistory)
          else
            _toolIcon(Icons.tune_rounded,
                key: _sortButtonKey, onTap: _openSortMenu),
        ],
      ),
    );
  }

  Widget _toolIcon(IconData icon,
      {required VoidCallback onTap, bool active = false, Key? key}) {
    return IconButton(
      key: key,
      icon: Icon(
        icon,
        size: 20,
        color: active ? context.text1 : context.text2,
      ),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 42, height: 38),
      onPressed: onTap,
    );
  }

  /// R129：历史删除/清空确认卡改毛玻璃（原 AlertDialog
  /// 实心底，dong 反馈弹窗毛玻璃要更透明）：透明 Dialog +
  /// GlassSurface（罩 0.42 经 R129 统一系数实际约 0.27），
  /// barrier 压暗降到 0.25 让透明感透出来。
  Future<bool?> _showGlassConfirm({
    required String title,
    required String content,
    required String confirmLabel,
  }) {
    return showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withOpacity(0.25),
      builder: (dialogContext) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.symmetric(horizontal: 36),
        child: GlassSurface(
          borderRadius: const BorderRadius.all(Radius.circular(20)),
          tintOpacity: 0.42,
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title,
                  style: TextStyle(
                      color: dialogContext.text1,
                      fontSize: 17,
                      fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              Text(content,
                  style: TextStyle(
                      color: dialogContext.text2, fontSize: 14)),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () =>
                        Navigator.of(dialogContext).pop(false),
                    child: const Text('取消'),
                  ),
                  TextButton(
                    onPressed: () =>
                        Navigator.of(dialogContext).pop(true),
                    child: Text(confirmLabel,
                        style:
                            const TextStyle(color: Color(0xFFF43F5E))),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmClearHistory() async {
    if (_history.isEmpty) {
      showAppToast(context, '没有可清空的观看历史');
      return;
    }
    final bool? ok = await _showGlassConfirm(
      title: '清空观看历史',
      content: '将删除全部 ${_history.length} 条观看记录，收藏和追剧不受影响。',
      confirmLabel: '清空',
    );
    if (ok != true || !mounted) return;
    await UserLibrary.instance.clearHistory();
    if (mounted) showAppToast(context, '观看历史已清空');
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
      color: context.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: context.hairline, width: 0.8),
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
              color: active ? context.text1 : context.text2,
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

  /// 收藏胶囊行（biecuile 实测：高约 30pt，选中粉底）。
  Widget _favoriteCapsules() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
      child: Row(
        children: [
          _capsule('全部 ${_favorites.length}', !_favOnlyFollowing, () {
            if (_favOnlyFollowing) setState(() => _favOnlyFollowing = false);
          }),
          const SizedBox(width: 8),
          _capsule('追剧 ${_favoriteFollowing.length}', _favOnlyFollowing, () {
            if (!_favOnlyFollowing) setState(() => _favOnlyFollowing = true);
          }),
        ],
      ),
    );
  }

  Widget _capsule(String label, bool selected, VoidCallback onTap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFFF43F5E) : context.chip,
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color:
                selected ? Colors.white : context.text2,
          ),
        ),
      ),
    );
  }

  Widget _searchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: TextField(
        controller: _searchController,
        autofocus: true,
        style: TextStyle(color: context.text1, fontSize: 14),
        decoration: InputDecoration(
          hintText: '搜索收藏标题',
          hintStyle: TextStyle(color: context.text3),
          prefixIcon:
              Icon(Icons.search_rounded, color: context.text2, size: 20),
          suffixIcon: IconButton(
            icon: Icon(Icons.close_rounded,
                size: 18, color: context.text2),
            onPressed: () {
              _searchController.clear();
              setState(() => _query = '');
            },
          ),
          filled: true,
          fillColor: context.chip,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide.none,
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
        onChanged: (v) => setState(() => _query = v.trim()),
      ),
    );
  }

  // ---------------------------------------------------------------- 网格

  /// 3 列海报网格：边距 16、列距 8、行距 16；卡宽 122（414 屏），
  /// 海报 122×183 + 标题/副行约 40，宽高比 122/224 ≈ 0.545。
  Widget _grid(List<_MyEntry> visible) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 8,
        mainAxisSpacing: 16,
        childAspectRatio: 0.545,
      ),
      itemCount: visible.length,
      itemBuilder: (_, i) => _posterCard(visible[i]),
    );
  }

  Widget _list(List<_MyEntry> visible) {
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
      itemCount: visible.length,
      separatorBuilder: (_, __) => const SizedBox(height: 12),
      itemBuilder: (_, i) => _listRow(visible[i]),
    );
  }

  /// R127：历史单条删除（长按卡片/列表行，或列表行右侧删除钮）。
  /// 带确认，只删这一条；全部清空仍走右上垃圾桶+确认框。
  Future<void> _confirmDeleteHistory(_MyEntry entry) async {
    final bool? ok = await _showGlassConfirm(
      title: '删除这条记录？',
      content: '「${entry.item.title}」将从观看历史移除，收藏和追剧不受影响。',
      confirmLabel: '删除',
    );
    if (ok != true || !mounted) return;
    await UserLibrary.instance.removeHistoryByKey(entry.key);
    if (mounted) showAppToast(context, '已删除这条记录');
  }

  void _openDetail(_MyEntry entry) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) =>
          VideoDetailPage(store: widget.store, target: entry.item),
    ));
  }

  Widget _posterCard(_MyEntry entry) {
    final String? subtitle = _subtitleFor(entry);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _openDetail(entry),
      onLongPress: _tab == 'history'
          ? () => _confirmDeleteHistory(entry)
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 2 / 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: _posterImage(entry),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            entry.item.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                color: context.text1, fontSize: 13, fontWeight: FontWeight.w500),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 2),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: context.text3, fontSize: 11.5),
            ),
          ],
        ],
      ),
    );
  }

  Widget _listRow(_MyEntry entry) {
    final String? subtitle = _subtitleFor(entry);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _openDetail(entry),
      onLongPress: _tab == 'history'
          ? () => _confirmDeleteHistory(entry)
          : null,
      child: Row(
        children: [
          SizedBox(
            width: 54,
            height: 81,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: _posterImage(entry),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: context.text1,
                      fontSize: 15,
                      fontWeight: FontWeight.w500),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: context.text3,
                        fontSize: 12.5),
                  ),
                ],
              ],
            ),
          ),
          if (_tab == 'history')
            IconButton(
              icon: Icon(Icons.delete_outline_rounded,
                  size: 20, color: context.text3),
              padding: EdgeInsets.zero,
              constraints:
                  const BoxConstraints.tightFor(width: 38, height: 38),
              onPressed: () => _confirmDeleteHistory(entry),
            )
          else
            Icon(Icons.chevron_right_rounded,
                size: 20, color: context.text3),
        ],
      ),
    );
  }

  /// 海报：复用首页 picHeadersFor（豆瓣防盗链 Referer）。空图/加载
  /// 失败用克制深色占位（图标 + 标题），不再有大色块。
  /// 注：源站返回的占位海报本身（如蓝房子图）是源数据，客户端
  /// 无从判别，照常显示。
  Widget _posterImage(_MyEntry entry) {
    if (entry.item.pic.isEmpty) return _posterPlaceholder(entry.item.title);
    return Image.network(
      entry.item.pic,
      fit: BoxFit.cover,
      headers: picHeadersFor(entry.item.pic),
      loadingBuilder: (_, child, progress) =>
          progress == null ? child : _posterPlaceholder(entry.item.title),
      errorBuilder: (_, __, ___) => _posterPlaceholder(entry.item.title),
    );
  }

  Widget _posterPlaceholder(String title) {
    return Container(
      color: context.surface,
      padding: const EdgeInsets.all(8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.movie_rounded,
              color: context.text3, size: 26),
          const SizedBox(height: 6),
          Text(
            title,
            maxLines: 2,
            textAlign: TextAlign.center,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                color: context.text3, fontSize: 11),
          ),
        ],
      ),
    );
  }

  /// 副行（照 biecuile 形态，数据全真）：
  /// 历史 = 集名/第 N 集 + 相对时间（无集信息时相对时间或断点）；
  /// 收藏 = 共 N 集（未知则收藏相对时间）；
  /// 追剧 = 共 N 集 / Trakt 同步。
  String? _subtitleFor(_MyEntry entry) {
    String? base;
    switch (_tab) {
      case 'history':
        final String? ep = entry.episodeName?.trim();
        final String when = _relativeTime(entry.addedAt);
        if (ep != null && ep.isNotEmpty) {
          base = '$ep · $when';
        } else if (entry.episodeIndex != null) {
          base = '第 ${entry.episodeIndex! + 1} 集 · $when';
        } else if (entry.positionSeconds > 0) {
          final int s = entry.positionSeconds.round();
          base =
              '已看到 ${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')} · $when';
        } else {
          base = when;
        }
      case 'favorite':
        base = entry.totalEpisodes != null
            ? '共 ${entry.totalEpisodes} 集'
            : '收藏于 ${_relativeTime(entry.addedAt)}';
      case 'follow':
      default:
        base = entry.totalEpisodes != null
            ? '共 ${entry.totalEpisodes} 集'
            : null;
    }
    if (entry.fromTrakt) return base == null ? 'Trakt 同步' : '$base · Trakt';
    return base;
  }

  String _relativeTime(DateTime time) {
    if (time.millisecondsSinceEpoch <= 0) return '较早';
    final diff = DateTime.now().difference(time);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (diff.inHours < 24) return '${diff.inHours}小时前';
    if (diff.inDays < 30) return '${diff.inDays}天前';
    return '${time.month}月${time.day}日';
  }

  Widget _emptyState() {
    final bool favFilteredEmpty =
        _tab == 'favorite' && _favOnlyFollowing && _favorites.isNotEmpty;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _current.icon,
              size: 72,
              color: context.text3,
            ),
            const SizedBox(height: 20),
            Text(
              favFilteredEmpty ? '收藏里还没有追剧' : _current.emptyTitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: context.text1,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              favFilteredEmpty
                  ? '在详情页点追更后，收藏的剧集会出现在这里'
                  : _current.emptySubtitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: context.text3,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 追剧

  Widget _followBody() {
    final bool loggedIn = TraktService.instance.isLoggedIn;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Text(
          '追更日历',
          style: TextStyle(
              color: context.text3, fontSize: 12),
        ),
        const SizedBox(height: 8),
        if (!loggedIn) ...[
          _traktLoginCard(),
          const SizedBox(height: 14),
        ],
        _calendarCard(),
        const SizedBox(height: 16),
        _selectedDaySection(loggedIn),
        const SizedBox(height: 24),
        Row(
          children: [
            Text('我的追剧',
                style: TextStyle(
                    color: context.text1,
                    fontSize: 16,
                    fontWeight: FontWeight.w700)),
            const SizedBox(width: 8),
            Text('${_following.length}',
                style: TextStyle(
                    color: context.text3, fontSize: 13)),
          ],
        ),
        const SizedBox(height: 12),
        if (_following.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Column(
              children: [
                Icon(Icons.live_tv_rounded,
                    size: 56, color: context.text3),
                const SizedBox(height: 14),
                Text('还没有追剧',
                    style: TextStyle(
                        color: context.text1,
                        fontSize: 16,
                        fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                Text('在详情页点追更后，剧集会出现在这里',
                    style: TextStyle(
                        color: context.text3,
                        fontSize: 13)),
              ],
            ),
          )
        else
          ..._followingGridRows(),
      ],
    );
  }

  /// 未登录 Trakt 时的真实入口（替代 biecuile 无后端的短剧预约行）。
  Widget _traktLoginCard() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => const TraktSettingsPage(),
        ));
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: context.surface,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: const BoxDecoration(
                color: Color(0xFFF43F5E),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.person_rounded,
                  size: 18, color: Colors.white),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Trakt 账号',
                      style: TextStyle(
                          color: context.text1,
                          fontSize: 14,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text('登录后同步追剧并显示更新日历',
                      style: TextStyle(color: context.text2, fontSize: 12)),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded,
                size: 20, color: context.text3),
          ],
        ),
      ),
    );
  }

  static const List<String> _monthNames = <String>[
    '一月', '二月', '三月', '四月', '五月', '六月',
    '七月', '八月', '九月', '十月', '十一月', '十二月',
  ];
  static const List<String> _weekdayNames = <String>[
    '周一', '周二', '周三', '周四', '周五', '周六', '周日',
  ];

  /// 周历卡（biecuile 实测：宽 382 = 屏宽-32、高约 167、圆角约
  /// 20、暗色渐变底；展开后为整月）。日期点选真实切换选中日，
  /// 有 Trakt 更新的日期下方有绿点，今天粉圈、选中日灰绿圈。
  Widget _calendarCard() {
    final now = DateTime.now();
    final today = _dateOnly(now);
    final range = _calendarRange;
    final List<DateTime> days = List<DateTime>.generate(
      range.days,
      (i) => range.start.add(Duration(days: i)),
    );
    // 整月展开时首行补空位对齐周一。
    final int leadingBlanks = _calendarExpanded ? range.start.weekday - 1 : 0;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        // R87：日历卡渐变随主题（深色原暗色渐变不变，浅色同色系浅渐变）。
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: context.isDark
              ? const <Color>[
                  Color(0xFF2A1620),
                  Color(0xFF10151F),
                  Color(0xFF12241A)
                ]
              : const <Color>[
                  Color(0xFFFDE8EF),
                  Color(0xFFE8EEF7),
                  Color(0xFFE6F4EA)
                ],
        ),
        border: Border.all(color: context.hairline, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '${_monthNames[now.month - 1]} ${now.year}',
                style: TextStyle(
                    color: context.text1,
                    fontSize: 17,
                    fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              if (_selectedDay != today)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _selectedDay = today),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF43F5E).withValues(alpha: 0.25),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Text('今天',
                        style: TextStyle(
                            color: Color(0xFFF43F5E), fontSize: 12)),
                  ),
                ),
              const SizedBox(width: 6),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _calendarExpanded = !_calendarExpanded);
                  _loadCalendar();
                },
                child: Icon(
                  _calendarExpanded
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  size: 22,
                  color: context.text2,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              for (final name in _weekdayNames)
                Expanded(
                  child: Text(
                    name,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: context.text3,
                        fontSize: 11),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          for (var rowStart = 0;
              rowStart < leadingBlanks + days.length;
              rowStart += 7) ...[
            Row(
              children: [
                for (var col = 0; col < 7; col++)
                  Expanded(
                    child: _dayCell(
                      rowStart + col - leadingBlanks >= 0 &&
                              rowStart + col - leadingBlanks < days.length
                          ? days[rowStart + col - leadingBlanks]
                          : null,
                      today,
                    ),
                  ),
              ],
            ),
            if (rowStart + 7 < leadingBlanks + days.length)
              const SizedBox(height: 4),
          ],
        ],
      ),
    );
  }

  Widget _dayCell(DateTime? day, DateTime today) {
    if (day == null) return const SizedBox(height: 44);
    final bool isToday = day == today;
    final bool isSelected = day == _selectedDay;
    final bool hasAiring = _hasAiringOn(day);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _selectedDay = day),
      child: SizedBox(
        height: 44,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: isSelected
                    ? (isToday
                        ? const Color(0xFFF43F5E)
                        : context.chip)
                    : Colors.transparent,
              ),
              alignment: Alignment.center,
              child: Text(
                '${day.day}',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight:
                      isSelected || isToday ? FontWeight.w700 : FontWeight.w400,
                  color: isSelected
                      ? Colors.white
                      : (isToday
                          ? const Color(0xFFF43F5E)
                          : context.text1),
                ),
              ),
            ),
            const SizedBox(height: 3),
            Container(
              width: 4,
              height: 4,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: hasAiring
                    ? const Color(0xFF30D158)
                    : Colors.transparent,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 选中日更新列表：Trakt 真数据；无数据/未登录/出错分别诚实说明。
  Widget _selectedDaySection(bool loggedIn) {
    final day = _selectedDay;
    if (!loggedIn) {
      return _dayEmptyText('登录 Trakt 后，这里显示追更的剧集更新');
    }
    if (_calendarLoading && _airings.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
                strokeWidth: 2, color: context.text2),
          ),
        ),
      );
    }
    if (_calendarError != null) {
      return _dayEmptyText('追更日历读取失败：$_calendarError，点右上刷新重试');
    }
    final List<TraktAiring> airings = _airingsOn(day);
    if (airings.isEmpty) {
      return _dayEmptyText('${day.month}月${day.day}日 没有追更的剧集更新');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < airings.length; i++) ...[
          if (i > 0) const SizedBox(height: 14),
          _airingCard(airings[i]),
        ],
      ],
    );
  }

  Widget _dayEmptyText(String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(
            color: context.text3, fontSize: 13),
      ),
    );
  }

  Widget _airingCard(TraktAiring airing) {
    final local = airing.firstAired.toLocal();
    final String time =
        '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
    // 按 traktId / 标题匹配本地追剧条目拿海报与详情入口；匹配不到
    // 就只展示 Trakt 信息、不编海报；R53 起点按带片名进搜索页
    // 自动搜（原为 toast 死胡同），无片名时才给诚实提示。
    _MyEntry? matched;
    for (final e in _following) {
      if (e.traktId != null && e.traktId == airing.traktId) {
        matched = e;
        break;
      }
    }
    if (matched == null) {
      final String title = airing.title.trim().toLowerCase();
      for (final e in _following) {
        if (e.item.title.trim().toLowerCase() == title) {
          matched = e;
          break;
        }
      }
    }
    final _MyEntry? entry = matched;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: context.text1,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${_weekdayNames[local.weekday - 1]} ${local.month}/${local.day} $time',
              style: TextStyle(
                  color: context.text1,
                  fontSize: 13,
                  fontWeight: FontWeight.w600),
            ),
          ],
        ),
        const SizedBox(height: 8),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (entry != null) {
              _openDetail(entry);
            } else if (airing.title.trim().isNotEmpty) {
              // R53：本地追剧无此条目（无猫源 id 不能直达详情），
              // 但 Trakt 给了真片名——带片名进搜索页自动搜，
              // 结果点按进详情，与首页封面点击同一写法。
              Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (searchCtx) => SearchPage(
                  store: widget.store,
                  initialKeyword: airing.title.trim(),
                  onTapItem: (VideoItem result) {
                    Navigator.of(searchCtx).push(MaterialPageRoute<void>(
                      builder: (_) => VideoDetailPage(
                          store: widget.store, target: result),
                    ));
                  },
                ),
              ));
            } else {
              showAppToast(context, '未在本地追剧中匹配到该剧集');
            }
          },
          child: Container(
            margin: const EdgeInsets.only(left: 13),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 62,
                  height: 93,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: entry != null
                        ? _posterImage(entry)
                        : _posterPlaceholder(airing.title),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        airing.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: context.text1,
                            fontSize: 15,
                            fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '第 ${airing.season} 季 · 第 ${airing.episode} 集更新',
                        style: TextStyle(
                            color: context.text3,
                            fontSize: 12.5),
                      ),
                      if (entry?.totalEpisodes != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          '共 ${entry!.totalEpisodes} 集',
                          style: TextStyle(
                              color: context.text3,
                              fontSize: 12.5),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(Icons.chevron_right_rounded,
                    size: 20, color: context.text3),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 我的追剧 3 列网格（在 ListView 内手工分行，避免嵌套滚动）。
  List<Widget> _followingGridRows() {
    final rows = <Widget>[];
    for (var start = 0; start < _following.length; start += 3) {
      if (start > 0) rows.add(const SizedBox(height: 16));
      rows.add(Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var col = 0; col < 3; col++) ...[
            if (col > 0) const SizedBox(width: 8),
            Expanded(
              child: start + col < _following.length
                  ? _posterCard(_following[start + col])
                  : const SizedBox(),
            ),
          ],
        ],
      ));
    }
    return rows;
  }
}
