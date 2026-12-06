import 'package:flutter/material.dart';

import '../../data/store.dart';
import '../../widgets/theme.dart';
import '../detail/video_detail_page.dart';
import '../home/home_page.dart';
import '../search/search_page.dart';
import '../../core/models/video_item.dart';
import '../subscribe/sources_page.dart';
import 'settings_tab_page.dart';

/// 6 Tab 平铺悬浮胶囊（N01-N04，照 v63 ContentView）。
///
/// N01: 6 个 Tab 平铺无折叠；N02: 深色毛玻璃悬浮胶囊；
/// N03: 实心图标 + 粉橙渐变选中方块；N04: switch 只加载当前页。
class MainShell extends StatefulWidget {
  const MainShell({super.key, required this.store});

  final Store store;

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
  // 顺序与 key 与 v63 selectedTabV3 一致，升级用户保留选中位置。
  static const List<_TabDef> _tabs = <_TabDef>[
    _TabDef(key: 'video', label: '视频', icon: Icons.play_arrow_rounded),
    _TabDef(key: 'favorite', label: '收藏', icon: Icons.favorite_rounded),
    _TabDef(key: 'history', label: '历史', icon: Icons.history_rounded),
    _TabDef(key: 'search', label: '搜索', icon: Icons.search_rounded),
    _TabDef(key: 'resource', label: '资源', icon: Icons.inventory_2_rounded),
    _TabDef(key: 'settings', label: '设置', icon: Icons.settings_rounded),
  ];

  @override
  void initState() {
    super.initState();
    // 默认落在视频页（index 0），与 H05 首屏零 Node 一致。
  }

  int get _currentIndex {
    final idx = _tabs.indexWhere((t) => t.key == widget.store.selectedTab);
    return idx < 0 ? 0 : idx;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.store,
      builder: (context, _) {
        return Scaffold(
          body: SafeArea(
            bottom: false,
            child: Stack(
              children: [
                Positioned.fill(
                  bottom: 84,
                  child: _pageFor(_currentIndex),
                ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: _bottomBar(context),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// N04：switch 只构建当前页，切 tab 重建，避免 6 页同时触发副作用。
  Widget _pageFor(int index) {
    switch (index) {
      case 0:
        return HomePage(store: widget.store);
      case 1:
        return _PlaceholderPage(title: '收藏', icon: Icons.favorite_rounded, store: widget.store);
      case 2:
        return _PlaceholderPage(title: '历史', icon: Icons.history_rounded, store: widget.store);
      case 3:
        return SearchPage(
          store: widget.store,
          onTapItem: (VideoItem item) {
            // R14：搜索结果一步进入影片详情页（封面/简介/线路），不再跳纯线路页。
            Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => VideoDetailPage(store: widget.store, target: item),
            ));
          },
        );
      case 4:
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
      case 5:
        // R30：设置 Tab 改挂真正的设置页（配置中心/日志中心/缓存/
        // 关于 + 跳回资源页），不再与资源页重复挂同一页。
        return SettingsTabPage(store: widget.store);
      default:
        return HomePage(store: widget.store);
    }
  }

  Widget _bottomBar(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 0, 14, 8),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.55),
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: Colors.white.withOpacity(0.16), width: 0.8),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.3), blurRadius: 18, offset: const Offset(0, 6)),
        ],
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          for (var i = 0; i < _tabs.length; i++) _tabButton(_tabs[i], i),
        ],
      ),
    );
  }

  Widget _tabButton(_TabDef tab, int index) {
    final selected = index == _currentIndex;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.store.setSelectedTab(tab.key),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 38,
              height: 36,
              decoration: selected
                  ? const BoxDecoration(
                      gradient: AppTheme.accentGradient,
                      borderRadius: BorderRadius.all(Radius.circular(11)),
                    )
                  : null,
              child: Icon(
                tab.icon,
                size: 22,
                color: selected ? Colors.white : Colors.white.withOpacity(0.9),
              ),
            ),
            const SizedBox(height: 3),
            Text(
              tab.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? AppTheme.pink : Colors.white.withOpacity(0.9),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 收藏/历史占位页：保留行为入口（Library 逻辑阶段 C 精修，首版不丢 Tab）。
class _PlaceholderPage extends StatelessWidget {
  const _PlaceholderPage({required this.title, required this.icon, required this.store});

  final String title;
  final IconData icon;
  final Store store;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: Theme.of(context).colorScheme.primary),
            const SizedBox(height: 12),
            Text('$title功能（本地记录）', style: Theme.of(context).textTheme.bodyMedium),
          ],
        ),
      ),
    );
  }
}
