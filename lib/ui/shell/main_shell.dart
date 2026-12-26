import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/cache_store.dart';
import '../../data/store.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../detail/video_detail_page.dart';
import '../home/home_page.dart';
import '../music/music_keepalive.dart';
import '../music/music_player_page.dart';
import '../music/music_resources.dart';
import '../my/my_page.dart';
import '../search/search_page.dart';
import '../../core/models/video_item.dart';
import '../subscribe/sources_page.dart';
import 'settings_tab_page.dart';

/// R33：4 Tab 悬浮胶囊（照 biecuile 截图）+ 右下角独立圆形搜索按钮。
///
/// Tab：媒体 / 我的 / 资源 / 设置。选中 = 粉色图标 + 粉色文字（无渐变
/// 方块，选中是 58pt 深色圆底包住整列图标 + 文字，与 biecuile 实测
/// 一致）；未选中白色。胶囊 62pt 高、真毛玻璃（BackdropFilter）。
/// 搜索不再是 Tab，改为胶囊外右下角的独立圆形按钮，点按 push SearchPage。
/// 旧 6 Tab（video/favorite/history/search/resource/settings）已移除，
/// 收藏/历史改为「我的」页内的子 Tab（见 my_page.dart）。
/// N04 保留：switch 只构建当前页，切 tab 重建，避免多页同时触发副作用。
class MainShell extends StatefulWidget {
  const MainShell({super.key, required this.store, required this.cacheStore});

  final Store store;

  /// R41：首页磁盘快照缓存（App 注入，直传 HomePage）。
  final CacheStore cacheStore;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _TabDef {
  const _TabDef({required this.key, required this.label, required this.icon});
  final String key;
  final String label;
  final IconData icon;
}

class _MainShellState extends State<MainShell> {
  // biecuile 底部栏顺序：媒体 / 我的 / 资源 / 设置。
  // 媒体图标：biecuile 是圆角方框里的播放三角，Material 里最接近的是
  // smart_display_rounded（圆角矩形 + 播放三角）；我的用爱心，
  // 资源用收件箱（biecuile 是收纳盒/收件箱造型），设置用齿轮。
  static const List<_TabDef> _tabs = <_TabDef>[
    _TabDef(key: 'media', label: '媒体', icon: Icons.smart_display_rounded),
    _TabDef(key: 'my', label: '我的', icon: Icons.favorite_rounded),
    _TabDef(key: 'resource', label: '资源', icon: Icons.inbox_rounded),
    _TabDef(key: 'settings', label: '设置', icon: Icons.settings_rounded),
  ];

  /// 旧版持久化 selectedTab 可能仍是 6 Tab 时代的 key（store.dart 未改，
  /// 此处只在读取时归一化，不写回）：
  /// 'video'→media, 'favorite'→my（子 Tab 收藏）, 'history'→my（子 Tab 历史）,
  /// 'search'→media, 'resource'→resource, 'settings'→settings, 未知→media。
  String get _normalizedTabKey {
    switch (widget.store.selectedTab) {
      case 'media':
      case 'video':
      case 'search':
        return 'media';
      case 'my':
      case 'favorite':
      case 'history':
        return 'my';
      case 'resource':
        return 'resource';
      case 'settings':
        return 'settings';
      default:
        return 'media';
    }
  }

  /// 旧 key 落在「我的」时，初始子 Tab 跟着旧 key 走；
  /// 新 key 'my' 或其他情况默认历史（与 biecuile 默认子 Tab 一致）。
  /// 只在 MyPage 首次创建时生效，页内切换后由 MyPage 自己的 state 保持。
  String get _myInitialTab {
    switch (widget.store.selectedTab) {
      case 'favorite':
        return 'favorite';
      case 'history':
      case 'my':
      default:
        return 'history';
    }
  }

  int get _currentIndex {
    final idx = _tabs.indexWhere((t) => t.key == _normalizedTabKey);
    return idx < 0 ? 0 : idx;
  }

  /// R85：换猫源不再停音乐（删 R81 切源销毁）——网页音乐
  /// 已独立成资源，保活页与当前猫源解耦。Store 变化时顺带
  /// 把当前源 type=7 外部 https 网页站自动登记为独立音乐
  /// 资源（URL 去重，见 MusicResources.registerFromSites）：
  /// 换源/冷启动恢复后站点清单一到就登记，资源页与平台表
  /// 监听 revision 刷新。登记是异步只读扫描+判重，无候选
  /// 直接返回，不阻塞换源。
  void _onStoreChangedForKeepAlive() {
    final sites = widget.store.sites;
    if (sites.isEmpty) return;
    unawaited(MusicResources.registerFromSites(sites));
  }

  bool _unifiedPlayerOpen = false;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_onStoreChangedForKeepAlive);
    // R141：迷你条/网页顶栏音符钮统一打开 R137 大封面
    // 播放页，与音乐区入口同一页；防连点重复叠页。
    MusicKeepAlive.instance.onOpenUnifiedPlayer = () {
      if (!mounted || _unifiedPlayerOpen) return;
      _unifiedPlayerOpen = true;
      Navigator.of(context)
          .push(MaterialPageRoute<void>(
            builder: (_) => const MusicPlayerPage(),
          ))
          .whenComplete(() => _unifiedPlayerOpen = false);
    };
  }

  @override
  void didUpdateWidget(MainShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChangedForKeepAlive);
      widget.store.addListener(_onStoreChangedForKeepAlive);
      _onStoreChangedForKeepAlive();
    }
  }

  @override
  void dispose() {
    MusicKeepAlive.instance.onOpenUnifiedPlayer = null;
    widget.store.removeListener(_onStoreChangedForKeepAlive);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.store,
      builder: (context, _) {
        // R48 顶部黑边：Scaffold 背景显式取主题 scaffoldBackgroundColor
        // （深色已统一纯黑，见 theme.dart），SafeArea 上方状态栏条带与
        // 各页本体同色；AnnotatedRegion 按明暗定状态栏图标色，避免
        // 深色页白字/浅色页黑字错位。子页（媒体 hero/详情）自带
        // AnnotatedRegion 时以更近者为准，不受影响。
        final bool dark = Theme.of(context).brightness == Brightness.dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
          child: Scaffold(
            backgroundColor: Theme.of(context).scaffoldBackgroundColor,
            // R86：保活覆盖层移到 SafeArea 外真全屏（顶到
            // 状态栏区域，截图顶部不再露出媒体海报条）；
            // 页面与底栏仍在 SafeArea 内布局不变。
            body: Stack(
              children: [
                SafeArea(
                  bottom: false,
                  child: Stack(
                    children: [
                  // R57：当前源为 HTML 网页时媒体页保活——
                  // Offstage 保持 HomePage（含 WebView）挂载，
                  // 切 tab 回来不重载网页、不丢页面状态；
                  // TickerMode 关停离屏动画。非 HTML 态保持
                  // N04 旧行为（只构建当前页、切 tab 重建），
                  // 媒体页在离屏时以 SizedBox 占位即销毁。
                  // R149：首页内容区延伸到悬浮底栏下方（bottom 8），
                  // hero 海报才能真正拉到底栏顶部（屏高-70），
                  // 不再露出 52pt 实色带（浅色白带/深色黑带）；
                  // HTML 网页源保持 78 预留，网页底部不被底栏盖。
                  Positioned.fill(
                    bottom: (widget.store.activeHtmlEntry != null &&
                            widget.store.activeHtmlEntry!.id ==
                                widget.store.activeSourceId)
                        ? 78
                        : 8,
                    child: Offstage(
                      offstage: _currentIndex != 0,
                      child: TickerMode(
                        enabled: _currentIndex == 0,
                        child: (_currentIndex == 0 ||
                                widget.store.activeHtmlEntry != null)
                            ? HomePage(
                                store: widget.store,
                                cacheStore: widget.cacheStore)
                            : const SizedBox.shrink(),
                      ),
                    ),
                  ),
                  if (_currentIndex != 0)
                    Positioned.fill(
                      bottom: 78,
                      child: _pageFor(_currentIndex),
                    ),
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: _bottomBar(context),
                      ),
                    ],
                  ),
                ),
                // R81/R86：网页保活层常驻外层 Stack 顶层且在
                // SafeArea 外——全屏态真全屏盖住状态栏区域与
                // 底栏（悬浮钮/把手按安全区下移，见
                // music_keepalive），隐藏态只剩底栏上方的
                // 迷你条（不挡胶囊/搜索钮），无会话时整层不
                // 挡触摸。WebView 在此永不离树，返回媒体页/
                // 切 Tab 不停播。
                const Positioned.fill(child: MusicKeepAliveOverlay()),
              ],
            ),
          ),
        );
      },
    );
  }

  /// N04：switch 只构建当前页，切 tab 重建，避免 4 页同时触发副作用。
  /// R57：媒体页（index 0）改由 build 的保活层单独挂载
  ///（HTML 态 Offstage 保活），此处只服务其余 tab；
  /// case 0 保留作兜底。
  Widget _pageFor(int index) {
    switch (index) {
      case 0:
        return HomePage(store: widget.store, cacheStore: widget.cacheStore);
      case 1:
        return MyPage(store: widget.store, initialTab: _myInitialTab);
      case 2:
        // R30 修复（用户实报「资源菜单没有变化，里面还是空的」）：
        // 旧版这里挂的是 MatchResourcesPage 且不传 target——该页是
        // 「单个影片的匹配线路页」，target 为空时 initState/_load
        // 双双早退，build 只剩一个假空态，作为 Tab 永远是空的；
        // 而真正的源管理（订阅与源）却藏在 case 5「设置」下。
        // 现资源 Tab 直接挂 SourcesPage（添加/切换猫源与 PY 源、
        // 当前使用标记、当前源站点总览），与 biecuile 资源页同位。
        // MatchResourcesPage 类保留在 lib/ui/match/，其设计入口是
        // 带 target 的流程内页（全工程此前仅有此处一处无 target
        // 的误挂实例化，搜索/详情流程并不经过它，不受影响）。
        return SourcesPage(store: widget.store);
      case 3:
        // R30：设置 Tab 改挂真正的设置页（配置中心/日志中心/缓存/
        // 关于 + 跳回资源页），不再与资源页重复挂同一页。
        return SettingsTabPage(store: widget.store);
      default:
        return HomePage(store: widget.store, cacheStore: widget.cacheStore);
    }
  }

  /// R14 的搜索入口：搜索结果一步进入影片详情页（封面/简介/线路），
  /// 不再跳纯线路页。旧版是第 3 个 Tab 的页面，现由右下角独立圆形
  /// 搜索按钮调用，行为与旧 Tab 完全一致。
  void _openSearch() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SearchPage(
        store: widget.store,
        onTapItem: (VideoItem item) {
          Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => VideoDetailPage(store: widget.store, target: item),
          ));
        },
      ),
    ));
  }

  Widget _bottomBar(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(child: _capsule()),
          const SizedBox(width: 10),
          _searchButton(),
        ],
      ),
    );
  }

  /// R35：实测 biecuile 底栏 62.3pt 高、334.7pt 宽，选中是 ~58pt 圆
  /// （整列图标 + 文字包在圆内，圆基本顶满栏高），真毛玻璃
  /// （ClipRRect + BackdropFilter，sigma 14；不是 iOS 26 液态玻璃，
  /// biecuile 是 Flutter、最低 iOS 15，用不了系统液态玻璃材质）。
  /// 深色毛玻璃悬浮胶囊（N02 保留，4 项）。
  Widget _capsule() {
    // R87：浅色改浅色玻璃（白半透明底 + 深边），深色保持
    // 原黑玻璃值不变。
    final dark = context.isDark;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(31),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withOpacity(dark ? 0.3 : 0.12),
              blurRadius: 18,
              offset: const Offset(0, 6)),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(31),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              // R129：底栏毛玻璃更透明（原黑 0.55/白 0.65
              // 太实，dong 真机反馈），模糊 sigma 不变。
              color: dark
                  ? Colors.black.withOpacity(0.34)
                  : Colors.white.withOpacity(0.44),
              borderRadius: BorderRadius.circular(31),
              border: Border.all(
                  color: dark
                      ? Colors.white.withOpacity(0.16)
                      : Colors.black.withOpacity(0.08),
                  width: 0.8),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                for (var i = 0; i < _tabs.length; i++) _tabButton(_tabs[i], i),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// R35：选中态 = 58pt 圆底包住整列（图标 24 + 间距 2 + 文字 10），
  /// 圆底实测色 (34,34,36)；未选中无圆底。点按涟漪：InkWell 白色
  /// 10% splash / 6% highlight，圆形裁剪；选中圆底是静止态。
  ///
  /// R39：这里的 Center 必须带 heightFactor: 1.0。Center（Align）
  /// 不带 factor 时按传入约束的最大值撑满：SafeArea 下的 Stack →
  /// Align(bottomCenter) → Padding → 外层 Row → Expanded(胶囊) →
  /// ClipRRect → BackdropFilter → 内层 Row → Expanded → Center，
  /// 高度约束一路都是松的（0..约 760pt），Center 会撑到约 760pt
  /// 高，带着整个胶囊一起撑满屏，毛玻璃 + 黑 0.55 + 31 圆角就画
  /// 成一块巨型黑板（R38 用户实报：资源 Tab 一点进去就是黑板，
  /// 底栏浮在屏中央，只有搜索按钮位置正常——因为它是同一 Row 里
  /// crossAxisAlignment.end 的兄弟，钉在 Row 底部）。heightFactor
  /// 1.0 让 Center 的高度收成子项高度（58pt），宽度仍撑满格子。
  Widget _tabButton(_TabDef tab, int index) {
    final selected = index == _currentIndex;
    return Expanded(
      child: Center(
        heightFactor: 1.0,
        child: Material(
          color: Colors.transparent,
          child: Ink(
            width: 58,
            height: 58,
            decoration: selected
                ? BoxDecoration(
                    shape: BoxShape.circle,
                    // R87：选中圆底深色保持实测 (34,34,36)，
                    // 浅色用 chip 面；选中粉字不变。
                    // R129：选中圆改半透明（原实心深灰），
                    // 与更透明的底栏胶囊同口径。
                    color: context.isDark
                        ? Colors.white.withOpacity(0.18)
                        : Colors.black.withOpacity(0.08),
                  )
                : null,
            child: InkWell(
              customBorder: const CircleBorder(),
              // text1 深色即白，涟漪深色值与原白色一致。
              splashColor: context.text1.withOpacity(0.10),
              highlightColor: context.text1.withOpacity(0.06),
              onTap: () => widget.store.setSelectedTab(tab.key),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    tab.icon,
                    size: 24,
                    color: selected ? AppTheme.pink : context.text1.withOpacity(0.9),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    tab.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: selected ? AppTheme.pink : context.text1.withOpacity(0.9),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// biecuile 式独立圆形搜索按钮：胶囊外右下角，深色圆底 + 白色放大镜。
  /// R35：实测 61pt 圆、图标 18pt → 取 60pt 圆、20pt 图标。
  /// R46：与左侧胶囊统一真毛玻璃（原为黑 0.55 实心半透明、无模糊）；
  /// sigma 与胶囊同为 14。尺寸由 SizedBox 写死 60×60，内层 Center
  /// 被紧约束钉住，不重蹈 R39 裸 Center 撑满。
  Widget _searchButton() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _openSearch,
      child: Container(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
                color: Colors.black
                    .withOpacity(context.isDark ? 0.3 : 0.12),
                blurRadius: 18,
                offset: const Offset(0, 6)),
          ],
        ),
        child: SizedBox(
          width: 60,
          height: 60,
          child: GlassSurface(
            borderRadius: const BorderRadius.all(Radius.circular(30)),
            tintOpacity: 0.40,
            // R87：浅色白玻璃 + 深边 + 深图标，深色保持默认。
            tintColor: context.isDark ? Colors.black : Colors.white,
            sigma: 14,
            borderOpacity: 0.16,
            borderColor: context.isDark ? Colors.white : Colors.black,
            child: Center(
              child: Icon(
                Icons.search_rounded,
                size: 20,
                color: context.text1,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
