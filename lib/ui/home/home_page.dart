import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/douban_service.dart';
import '../../api/tmdb_service.dart';
import '../../data/cache_store.dart' show CacheStore, MemoryPrefs;
import '../../data/store.dart';
import '../../core/models/video_item.dart';
import 'carousel.dart';
import 'home_model.dart';

/// 诊断版标识：让真机用户从首页标题一眼读出所装包名（v64-R2 = 回退到 416378d 可用基线）。
/// R35：修复 cat_host.js 升级不覆盖——R34 的多端口探测引擎真机从未生效，
/// 原因是 engine_bootstrap 用 if(!exists) 落盘，旧版升级时 tmpDir 残留旧引擎不覆盖。
/// R37：修复 DEV_HTTP_PORT=控制口19790 导致的换源失败——smdl 类源 listen 端口
/// 永远取 DEV_HTTP_PORT 且 EADDRINUSE 递归用 x+1 无效，反复 listen 被占用的控制口
/// 到「源启动超时」(/load 500)。Swift 移除 DEV_HTTP_PORT 设置，源走自身默认端口
/// 正常递增；唐三/豆儿行为不变。另加 verify 失败诊断(newPort + /config 观测)。
/// R36：UZN 源伴生 index.config.js 修复——md5/js 订阅换源时尽力下载 index.config.js
/// 并作为 start(config) 入参传导（下载/缓存/冷启动全链路），修 smdl 类源缺 config 崩溃。
/// R34：换源验活修复——引擎收集全部上报端口并探测业务口。
/// R33：首页无 AppBar，kDiagVersion 不再显示于首页，仍由设置页引用；协调方统一 bump。
const String kDiagVersion = 'v64-R37';

/// R27：豆瓣图床（img*.doubanio.com）有防盗链，无 Referer 会 403，
/// 首页海报/轮播此前不带 header 导致整片黑/灰占位（录屏实证）。
/// 仅对 doubanio 域名补 Referer，其余图源不带多余 header。
Map<String, String>? picHeadersFor(String pic) {
  if (pic.contains('doubanio.com')) {
    return const {'Referer': 'https://movie.douban.com/'};
  }
  return null;
}

/// 首页（视频 Tab，H01-H06）。首屏只走 TMDB/豆瓣，零 Node（H05）。
/// R33：对标 biecuile 媒体页——整页黑底、无 AppBar，海报全幅顶到上缘，
/// pills 悬于海报左上，年/评分/dots 居中于海报下方。
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.store});

  final Store store;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final HomeModel _model;
  late final TmdbService _tmdb;
  late final DoubanService _douban;

  static const List<String> _sections = <String>[
    TmdbService.sectionWeekly,
    TmdbService.sectionToday,
    TmdbService.sectionHotTv,
    TmdbService.sectionTopMovie,
  ];

  /// 首页数据源下拉同款名称（源 pill 文案即取自这里）。
  static const Map<String, String> _sourceLabels = <String, String>{
    'douban': '豆瓣首页',
    'tmdb': 'TMDB 首页',
  };
  static const Map<String, String> _categoryLabels = <String, String>{
    'all': '全部',
    'movie': '电影',
    'tv': '剧集',
  };

  /// 当前 hero 页（驱动评分行与 dots）。
  int _heroIndex = 0;

  @override
  void initState() {
    super.initState();
    _tmdb = TmdbService();
    _douban = DoubanService();
    _model = HomeModel(_emptyCachePlaceholder());
    _model.restoreFromCache(_sections);
    _loadAll();
  }

  /// 首版无 SharedPreferences 实例时用一个空壳 CacheStore 占位；真实实例由 App 注入。
  CacheStore _emptyCachePlaceholder() => CacheStore(MemoryPrefs());

  Future<void> _loadAll() async {
    for (final section in _sections) {
      await _model.refreshSection(section, () => _fetch(section));
    }
  }

  Future<List<VideoItem>> _fetch(String section) {
    if (_model.source == 'douban') {
      return _douban.fetch(
        section == TmdbService.sectionTopMovie
            ? DoubanService.sectionTop
            : section == TmdbService.sectionHotTv
                ? DoubanService.sectionTv
                : DoubanService.sectionHot,
      );
    }
    return _tmdb.fetch(section, category: _model.category);
  }

  void _switchSource(String? value) {
    if (value == null) return;
    setState(() {
      _heroIndex = 0;
      _model.switchContext(newSource: value);
      _model.restoreFromCache(_sections);
    });
    _loadAll();
  }

  void _switchCategory(String? value) {
    if (value == null) return;
    setState(() {
      _heroIndex = 0;
      _model.switchContext(newCategory: value);
      _model.restoreFromCache(_sections);
    });
    _loadAll();
  }

  @override
  void dispose() {
    _tmdb.dispose();
    _douban.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _model,
      builder: (context, _) {
        // R33：main_shell 在外层包了 SafeArea(top)，会把页面顶出状态栏高度；
        // 全幅 hero 要求海报顶到屏幕上缘，故把 body 上移被 SafeArea 吃掉的那部分。
        // 用 view padding − 环境 padding 自适应：若外层去掉 SafeArea，位移自动归零。
        final viewPad = MediaQueryData.fromView(View.of(context)).padding.top;
        final ambientPad = MediaQuery.of(context).padding.top;
        final double shift = (viewPad - ambientPad).clamp(0.0, viewPad).toDouble();
        return Scaffold(
          // 对标截图：整页黑底；标题/卡片文字改显式白色，不再依赖主题色。
          backgroundColor: Colors.black,
          body: AnnotatedRegion<SystemUiOverlayStyle>(
            // 深色页：状态栏图标改白色，压在海报上仍可读（对标截图白字状态栏）。
            value: SystemUiOverlayStyle.light,
            child: Transform.translate(
              offset: Offset(0, -shift),
              child: RefreshIndicator(
                onRefresh: () async => _loadAll(),
                child: _model.hasLoaded ? _content(viewPad) : _skeleton(),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _content(double statusBarHeight) {
    final hero = _model.section(_sections[0]);
    final heroItems = hero.take(6).toList();
    final heroIndex =
        heroItems.isEmpty ? 0 : _heroIndex.clamp(0, heroItems.length - 1);
    final current = heroItems.isEmpty ? null : heroItems[heroIndex];
    // TMDB pill 规则：hero 数据来自 TmdbService 当且仅当 _model.source == 'tmdb'
    //（siteKey 不可靠：缓存只存 id/title/pic/remarks，恢复后 siteKey 为空）。
    final isTmdb = _model.source == 'tmdb';
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        if (heroItems.isNotEmpty)
          Stack(
            children: [
              HeroCarousel(
                items: heroItems,
                resetKey: '${_model.source}.${_model.category}',
                onPageChanged: (i) {
                  if (mounted && i != _heroIndex) setState(() => _heroIndex = i);
                },
              ),
              Positioned(
                top: statusBarHeight + 12,
                left: 16,
                right: 16,
                child: Row(
                  children: [
                    _sourcePill(),
                    if (isTmdb) ...[
                      const SizedBox(width: 10),
                      _tmdbPill(),
                    ],
                    const Spacer(),
                    // 分类只在 TMDB 态起作用（豆瓣 fetch 忽略 category），
                    // 豆瓣态不渲染，避免点按无反应的死按钮。
                    if (isTmdb) _categoryPill(),
                  ],
                ),
              ),
            ],
          ),
        // 年份行：VideoItem 无年份字段，TMDB/豆瓣 service 均丢弃日期，
        // 无数据不渲染，绝不编造。
        if (current != null) _ratingChips(current),
        if (heroItems.length > 1) _dots(heroItems.length, heroIndex),
        for (final section in _sections) _section(section),
      ],
    );
  }

  /// 深色半透明圆角 pill（对标截图左上两 pill）：白字，细白边。
  Widget _pill({required Widget child, void Function(BuildContext ctx)? onTap}) {
    final content = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.45),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withOpacity(0.35)),
      ),
      child: child,
    );
    if (onTap == null) return content;
    return Builder(
      builder: (ctx) => GestureDetector(
        onTap: () => onTap(ctx),
        child: content,
      ),
    );
  }

  /// 源 pill：当前首页数据源名（下拉框同款），点按弹出切换菜单，保留 R32 切换行为。
  /// 截图中此处为当前 cat 源名「唐三」——HomePage 拿不到 SubscriptionManager
  ///（构造由 main_shell 传入 store，改构造超出本次范围），故用首页数据源名，见 notes。
  Widget _sourcePill() {
    final label = _sourceLabels[_model.source] ?? _model.source;
    return _pill(
      onTap: (ctx) =>
          _showOptionMenu(ctx, _sourceLabels, _model.source, _switchSource),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.65),
              borderRadius: BorderRadius.circular(7),
            ),
            child: const Icon(Icons.movie, color: Colors.white, size: 15),
          ),
          const SizedBox(width: 8),
          Text(label,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  /// TMDB pill：仅 hero 数据来自 TMDB 时出现（见 _content 规则），纯标识，不可点。
  Widget _tmdbPill() {
    return _pill(
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.layers, color: Colors.white, size: 18),
          SizedBox(width: 6),
          Text('TMDB',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  /// 分类 pill（仅 TMDB 态）：当前分类名 + 下箭头，点按弹出切换菜单。
  Widget _categoryPill() {
    final label = _categoryLabels[_model.category] ?? _model.category;
    return _pill(
      onTap: (ctx) => _showOptionMenu(
          ctx, _categoryLabels, _model.category, _switchCategory),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label,
              style: const TextStyle(color: Colors.white, fontSize: 13)),
          const SizedBox(width: 2),
          const Icon(Icons.keyboard_arrow_down,
              color: Colors.white70, size: 16),
        ],
      ),
    );
  }

  /// 以下拉菜单形式保留 R32 的源/分类切换（点 pill 弹出，当前项打勾）。
  Future<void> _showOptionMenu(
    BuildContext ctx,
    Map<String, String> items,
    String current,
    void Function(String?) onSelected,
  ) async {
    final box = ctx.findRenderObject() as RenderBox?;
    if (box == null) return;
    final offset = box.localToGlobal(Offset.zero);
    final size = box.size;
    final screen = MediaQuery.of(ctx).size;
    final value = await showMenu<String>(
      context: ctx,
      position: RelativeRect.fromLTRB(
        offset.dx,
        offset.dy,
        screen.width - offset.dx - size.width,
        screen.height - offset.dy - size.height,
      ),
      items: items.entries
          .map((e) => PopupMenuItem<String>(
                value: e.key,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(e.value),
                    if (e.key == current) ...[
                      const SizedBox(width: 8),
                      const Icon(Icons.check, size: 16),
                    ],
                  ],
                ),
              ))
          .toList(),
    );
    if (value != null && mounted) onSelected(value);
  }

  /// 评分行：只渲染真实存在的分数。VideoItem 无评分字段；TMDB service 丢弃
  /// vote_average、豆瓣 remarks 即 rate——故 TMDB 芯片与第二评分（粉圈 ✓）
  /// 均无数据来源，不渲染；豆瓣态 remarks 为数字时渲染绿色「豆」芯片。
  /// 无任何分数时整行不渲染（不留空占位）。
  Widget _ratingChips(VideoItem item) {
    final doubanRate = double.tryParse(item.remarks.trim());
    if (doubanRate == null) return const SizedBox();
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFF07C160),
              borderRadius: BorderRadius.circular(4),
            ),
            child: const Text('豆',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.bold)),
          ),
          const SizedBox(width: 6),
          Text(doubanRate.toStringAsFixed(1),
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  /// 轮播 dots：当前页为白色拉长胶囊，其余灰圆点（对标截图）。
  Widget _dots(int count, int current) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < count && i < 8; i++)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 3),
              width: i == current ? 16 : 6,
              height: 6,
              decoration: BoxDecoration(
                color: i == current
                    ? Colors.white
                    : Colors.grey.withOpacity(0.5),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
        ],
      ),
    );
  }

  Widget _section(String name) {
    final items = _model.section(name);
    if (items.isEmpty) return const SizedBox();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 10),
          child: Text(
            _sectionTitle(name),
            style: const TextStyle(
                color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold),
          ),
        ),
        SizedBox(
          height: 212,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: items.length > 12 ? 12 : items.length,
            itemBuilder: (context, i) => _poster(items[i]),
          ),
        ),
      ],
    );
  }

  /// 栏目标题：TMDB 态加「TMDB 」前缀（对标截图「TMDB 每周趋势」）；
  /// 豆瓣态显示实际抓取的豆瓣栏目名（R32 在豆瓣态仍显示 TMDB 栏目名是错的）。
  /// 本页无栏目更多页，故不渲染「查看更多 >」，不留死按钮。
  String _sectionTitle(String name) {
    if (_model.source == 'tmdb') return 'TMDB $name';
    if (name == TmdbService.sectionTopMovie) return DoubanService.sectionTop;
    if (name == TmdbService.sectionHotTv) return DoubanService.sectionTv;
    return DoubanService.sectionHot;
  }

  Widget _poster(VideoItem item) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: SizedBox(
        width: 124,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 124,
              height: 186,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  color: const Color(0xFF1C1C22),
                  child: item.pic.isNotEmpty
                      ? Image.network(item.pic, fit: BoxFit.cover,
                          headers: picHeadersFor(item.pic),
                          loadingBuilder: (_, child, progress) => progress == null
                              ? child
                              : const Center(
                                  child: Icon(Icons.movie_rounded,
                                      color: Colors.white24, size: 28)),
                          errorBuilder: (_, __, ___) => const Center(
                              child: Icon(Icons.movie_rounded,
                                  color: Colors.white24, size: 28)))
                      : const Center(
                          child: Icon(Icons.movie_rounded,
                              color: Colors.white24, size: 28)),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 13)),
            // 年份行：VideoItem 无年份字段，TMDB/豆瓣 service 均丢弃日期，
            // 无数据不渲染（见 _content 注释）。
          ],
        ),
      ),
    );
  }

  Widget _skeleton() {
    return const Center(child: CircularProgressIndicator());
  }
}
