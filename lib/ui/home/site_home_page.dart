import 'dart:async';

import 'package:flutter/material.dart';

import '../../api/node_cat_client.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/theme.dart';
import '../detail/video_detail_page.dart';
import '../search/search_page.dart';

/// R122：站点首页（平台表点普通/音乐站进来）。
///
/// 背景（2026-12-16 用户截图对比）：CatFlix 点开豆儿「盘」TG搜
/// 只有站内搜索框+搜索历史，什么内容也没有；miraplay 点开同站
/// 顶部有一排分类标签（豆儿123/豆儿盘/综合/百度/uc，选中白粗、
/// 其余灰，可横滑），下面是该分类海报网格。根源：R76 起普通站
/// 打开被写死进作用域搜索页（SearchPage.initialSiteKey），从不调
/// 蜘蛛 home/category——home/category 客户端 R76 就有，但只有
/// 直播页在用。所有带分类的站打开都是空白搜索页，不止 TG搜。
///
/// 本页：打开先拉 home——分类标签横滑（只读源 class[]，不造
/// 假标签）+ 首分类列表海报网格；点标签切分类重拉 category；
/// 滚到底按 pagecount 翻页续拉；点海报进详情。源没给分类时
/// 显示 home 推荐列表；分类与列表都为空/拉取失败时诚实空状态
/// + 站内搜索入口，不留空白页。站内搜索保留在右上搜索图标，
/// 进既有作用域搜索页（左栏预选该站），行为不变。
class SiteHomePage extends StatefulWidget {
  const SiteHomePage({
    super.key,
    required this.store,
    required this.site,
    this.returnToPlatformSheet = false,
  });

  final Store store;
  final Site site;

  /// R123：从平台表（点 TMDB 胶囊下拉选站点）进来时为 true：
  /// 左上返回/右滑返回回到平台表选站点状态（pop 带结果，
  /// 首页收到后重开平台表），不落回媒体页首页。其他入口
  /// 进来保持普通返回，不造假状态。
  final bool returnToPlatformSheet;

  @override
  State<SiteHomePage> createState() => _SiteHomePageState();
}

class _SiteHomePageState extends State<SiteHomePage> {
  late final NodeCatClient _client;
  final ScrollController _gridController = ScrollController();

  bool _loadingHome = true;
  String _homeError = '';
  List<SiteClass> _classes = const <SiteClass>[];
  List<VideoItem> _homeList = const <VideoItem>[];

  /// 当前选中分类下标；-1 = 无分类（显示 home 推荐列表）。
  int _selected = -1;

  /// 各分类已拉列表缓存（typeId -> 条目），切回不重拉。
  final Map<String, List<VideoItem>> _itemsByClass =
      <String, List<VideoItem>>{};
  final Map<String, int> _pageByClass = <String, int>{};
  final Map<String, int> _pageCountByClass = <String, int>{};
  final Set<String> _failedClasses = <String>{};

  bool _loadingCategory = false;
  bool _loadingMore = false;

  /// 代次保护：切分类/重试后旧请求迟到回调作废。
  int _serial = 0;

  Site get _site => widget.site;

  List<VideoItem> get _items {
    if (_selected < 0 || _selected >= _classes.length) return _homeList;
    return _itemsByClass[_classes[_selected].typeId] ??
        const <VideoItem>[];
  }

  bool get _selectedFailed =>
      _selected >= 0 &&
      _selected < _classes.length &&
      _failedClasses.contains(_classes[_selected].typeId);

  @override
  void initState() {
    super.initState();
    _client = NodeCatClient(manager: AppRuntime.instance.manager);
    _gridController.addListener(_onGridScroll);
    unawaited(_loadHome());
  }

  @override
  void dispose() {
    _gridController.removeListener(_onGridScroll);
    _gridController.dispose();
    super.dispose();
  }

  void _onGridScroll() {
    if (!_gridController.hasClients) return;
    final pos = _gridController.position;
    if (pos.pixels >= pos.maxScrollExtent - 320) {
      unawaited(_loadMore());
    }
  }

  Future<void> _loadHome() async {
    final serial = ++_serial;
    setState(() {
      _loadingHome = true;
      _homeError = '';
    });
    try {
      final home = await _client.home(_site);
      if (!mounted || serial != _serial) return;
      // R122：分类数/列表数/空原因定性日志（stage 进上报白名单，
      // 见 log_reporter _kKeyStagePrefixes 的 site-home 前缀）。
      AppLogger.instance.info(
        '[stage=site-home] siteKey=${_site.key} kind=${_site.kind.name} '
        'classes=${home.classes.length} homeList=${home.list.length} '
        'emptyReason=${home.classes.isEmpty && home.list.isEmpty ? 'home-empty' : home.classes.isEmpty ? 'no-class' : 'none'}',
        screen: '站点首页',
        operation: 'home',
      );
      setState(() {
        _loadingHome = false;
        _classes = home.classes;
        _homeList = home.list;
        _selected = home.classes.isEmpty ? -1 : 0;
      });
      if (home.classes.isNotEmpty) {
        await _loadCategory(0, serial: serial);
      }
    } catch (e) {
      if (!mounted || serial != _serial) return;
      AppLogger.instance.warn(
        '[stage=site-home] siteKey=${_site.key} kind=${_site.kind.name} '
        'classes=0 homeList=0 emptyReason=home-error error=$e',
        screen: '站点首页',
        operation: 'home',
      );
      setState(() {
        _loadingHome = false;
        _homeError = '$e';
        _classes = const <SiteClass>[];
        _homeList = const <VideoItem>[];
        _selected = -1;
      });
    }
  }

  Future<void> _loadCategory(int index, {int? serial}) async {
    if (index < 0 || index >= _classes.length) return;
    final cls = _classes[index];
    if (_itemsByClass.containsKey(cls.typeId)) return;
    final token = serial ?? ++_serial;
    setState(() => _loadingCategory = true);
    try {
      final result = await _client.category(_site, cls.typeId, page: 1);
      if (!mounted) return;
      AppLogger.instance.info(
        '[stage=site-home-category] siteKey=${_site.key} '
        'classIndex=$index items=${result.list.length} '
        'page=${result.page}/${result.pageCount} '
        'emptyReason=${result.list.isEmpty ? 'category-empty' : 'none'}',
        screen: '站点首页',
        operation: 'category',
      );
      setState(() {
        _itemsByClass[cls.typeId] = result.list;
        _pageByClass[cls.typeId] = result.page;
        _pageCountByClass[cls.typeId] = result.pageCount;
        _failedClasses.remove(cls.typeId);
        if (token == _serial) _loadingCategory = false;
      });
    } catch (e) {
      if (!mounted) return;
      AppLogger.instance.warn(
        '[stage=site-home-category] siteKey=${_site.key} '
        'classIndex=$index items=0 emptyReason=category-error error=$e',
        screen: '站点首页',
        operation: 'category',
      );
      setState(() {
        _failedClasses.add(cls.typeId);
        if (token == _serial) _loadingCategory = false;
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _loadingCategory || _loadingHome) return;
    if (_selected < 0 || _selected >= _classes.length) return;
    final cls = _classes[_selected];
    final page = _pageByClass[cls.typeId] ?? 1;
    final pageCount = _pageCountByClass[cls.typeId] ?? 1;
    if (page >= pageCount) return;
    final serial = _serial;
    setState(() => _loadingMore = true);
    try {
      final result =
          await _client.category(_site, cls.typeId, page: page + 1);
      if (!mounted) return;
      setState(() {
        final existing = _itemsByClass[cls.typeId] ?? const <VideoItem>[];
        // 去重续拉：源翻页偶有重叠条目，按 id 去重保序。
        final seen = existing.map((it) => it.id).toSet();
        _itemsByClass[cls.typeId] = <VideoItem>[
          ...existing,
          ...result.list.where((it) => it.id.isEmpty || seen.add(it.id)),
        ];
        _pageByClass[cls.typeId] = result.page;
        _pageCountByClass[cls.typeId] = result.pageCount;
        _loadingMore = false;
      });
      AppLogger.instance.info(
        '[stage=site-home-category] siteKey=${_site.key} '
        'classIndex=$_selected items=${result.list.length} '
        'page=${result.page}/${result.pageCount} loadMore=true '
        'serialCurrent=${serial == _serial}',
        screen: '站点首页',
        operation: 'category-more',
      );
    } catch (e) {
      if (!mounted) return;
      // 翻页失败不清空已显示列表，只停续拉并记日志。
      _pageCountByClass[cls.typeId] = page;
      setState(() => _loadingMore = false);
      AppLogger.instance.warn(
        '[stage=site-home-category] siteKey=${_site.key} '
        'classIndex=$_selected emptyReason=category-more-error error=$e',
        screen: '站点首页',
        operation: 'category-more',
      );
    }
  }

  void _selectClass(int index) {
    if (index == _selected) return;
    ++_serial;
    setState(() {
      _selected = index;
      _loadingCategory = false;
    });
    if (_gridController.hasClients) _gridController.jumpTo(0);
    unawaited(_loadCategory(index));
  }

  void _retrySelected() {
    if (_selected < 0 || _selected >= _classes.length) {
      unawaited(_loadHome());
      return;
    }
    final cls = _classes[_selected];
    _itemsByClass.remove(cls.typeId);
    _failedClasses.remove(cls.typeId);
    ++_serial;
    unawaited(_loadCategory(_selected));
  }

  void _openSearch() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SearchPage(
        store: widget.store,
        initialSiteKey: _site.key,
        onTapItem: (VideoItem item) {
          Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) =>
                VideoDetailPage(store: widget.store, target: item),
          ));
        },
      ),
    ));
  }

  void _openDetail(VideoItem item) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => VideoDetailPage(store: widget.store, target: item),
    ));
  }

  /// R123：统一返回动作——左上按钮与右滑手势（PopScope
  /// 拦截系统返回）都走这里，保证两条路径行为一致。
  void _handleBack() {
    Navigator.of(context)
        .pop(widget.returnToPlatformSheet ? true : null);
  }

  @override
  Widget build(BuildContext context) {
    // R123：returnToPlatformSheet 时 PopScope 拦截右滑/系统
    // 返回，改走 _handleBack 带结果 pop；普通入口不拦截。
    return PopScope<bool>(
      canPop: !widget.returnToPlatformSheet,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(context),
            if (_classes.isNotEmpty) _classTabs(context),
            Expanded(child: _body(context)),
          ],
        ),
      ),
      ),
    );
  }

  /// 顶栏对齐 miraplay 站点页：左侧站点名（蓝字）、右上搜索图标；
  /// 左加返回箭头（CatFlix 是 push 路由，需要返回入口）。
  Widget _header(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 8, 2),
      child: Row(
        children: [
          IconButton(
            icon: Icon(Icons.arrow_back_ios_new,
                size: 20, color: context.text1),
            tooltip: '返回',
            onPressed: _handleBack,
          ),
          Expanded(
            child: Text(
              _site.fullName.isEmpty ? _site.key : _site.fullName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: Color(0xFF3B82F6),
              ),
            ),
          ),
          IconButton(
            icon: Icon(Icons.search, size: 24, color: context.text1),
            tooltip: '在本站搜索',
            onPressed: _openSearch,
          ),
        ],
      ),
    );
  }

  /// 分类横滑标签：选中 text1 加粗略大、未选 text2 灰（深浅两
  /// 模式都走语义色）；只渲染源给的分类，不造假标签。
  Widget _classTabs(BuildContext context) {
    return SizedBox(
      height: 40,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        itemCount: _classes.length,
        itemBuilder: (context, index) {
          final selected = index == _selected;
          return InkWell(
            onTap: () => _selectClass(index),
            child: Padding(
              padding: const EdgeInsets.only(right: 22),
              child: Center(
                child: Text(
                  _classes[index].typeName,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: selected ? 17 : 15,
                    fontWeight:
                        selected ? FontWeight.bold : FontWeight.normal,
                    color: selected ? context.text1 : context.text2,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_loadingHome) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_homeError.isNotEmpty) {
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: '站点首页加载失败',
        message: '该站 home 没有返回内容，可以重试或用右上搜索在本站查找',
        actionLabel: '重试',
        onAction: () => unawaited(_loadHome()),
      );
    }
    if (_classes.isEmpty && _homeList.isEmpty) {
      return EmptyState(
        icon: Icons.inbox_rounded,
        title: '该站没有首页分类',
        message: '源没有返回分类和推荐列表，点右上搜索在本站查找',
        actionLabel: '在本站搜索',
        onAction: _openSearch,
      );
    }
    if (_loadingCategory && _items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_selectedFailed && _items.isEmpty) {
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: '该分类加载失败',
        message: '源 category 没有返回内容，可以重试或换一个分类',
        actionLabel: '重试',
        onAction: _retrySelected,
      );
    }
    if (_items.isEmpty) {
      return EmptyState(
        icon: Icons.inbox_rounded,
        title: '该分类暂无内容',
        message: '源返回了空列表，换一个分类或用右上搜索在本站查找',
        actionLabel: '在本站搜索',
        onAction: _openSearch,
      );
    }
    return GridView.builder(
      controller: _gridController,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        // miraplay 站点页三列海报（414pt 宽约 122pt/列）。
        crossAxisCount: 3,
        childAspectRatio: 0.62,
        crossAxisSpacing: 10,
        mainAxisSpacing: 14,
      ),
      itemCount: _items.length + (_loadingMore ? 1 : 0),
      itemBuilder: (context, index) {
        if (index >= _items.length) {
          return const Center(
            child: SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        return _card(context, _items[index]);
      },
    );
  }

  Widget _card(BuildContext context, VideoItem item) {
    // miraplay 海报右上橙色小角标（如 123）：源附注 remarks
    // 是短标记时才画，长附注改到标题下小字，不硬塞角标。
    final badge =
        item.remarks.trim().length <= 6 ? item.remarks.trim() : '';
    return GestureDetector(
      onTap: () => _openDetail(item),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (item.pic.isNotEmpty)
                    Image.network(
                      item.pic,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) =>
                          _coverPlaceholder(context),
                    )
                  else
                    _coverPlaceholder(context),
                  if (badge.isNotEmpty)
                    Positioned(
                      top: 0,
                      right: 0,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 2),
                        decoration: const BoxDecoration(
                          color: Color(0xFFF59E0B),
                          borderRadius: BorderRadius.only(
                            bottomLeft: Radius.circular(6),
                          ),
                        ),
                        child: Text(
                          badge,
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 5),
          Text(
            item.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 13, color: context.text1),
          ),
          if (badge.isEmpty && item.remarks.isNotEmpty)
            Text(
              item.remarks,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: context.text2),
            ),
        ],
      ),
    );
  }

  Widget _coverPlaceholder(BuildContext context) => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [context.chip, context.surface],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: Center(
          child: Icon(Icons.movie_rounded, color: context.text3, size: 36),
        ),
      );
}
