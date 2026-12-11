import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/douban_service.dart';
import '../../api/tmdb_config.dart';
import '../../api/tmdb_service.dart';
import '../../core/app_settings.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../core/models/video_item.dart';
import '../../data/cache_store.dart' show CacheStore;
import '../../data/live_registry.dart';
import '../../data/store.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../detail/video_detail_page.dart';
import '../live/live_page.dart';
import '../search/search_page.dart';
import 'carousel.dart';
import 'html_home_page.dart';
import 'home_model.dart';
import 'source_switch_sheet.dart';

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
/// R38：合并 R34/R35/R36 到用户 R37 树 + 四项修复（搜索安全区、Trakt 行、
/// 换源提速、首页海报 UA）；换源链见 source_swapper.dart（O1/O2/O6）。
/// R33：首页无 AppBar，kDiagVersion 不再显示于首页，仍由设置页引用；协调方统一 bump。
/// R55：子集/JSON/live 冷启动恢复（联网重建构成）+ 构成缓存
/// 胶囊保底 + sheet 未激活行可重试 + hero 空时 pill 行保底。
/// R57：HTML 网页源（整页 WebView + window.fm 桥 + 嗅探）。
const String kDiagVersion = 'v64-R64';

/// R27：豆瓣图床（img*.doubanio.com）有防盗链，无 Referer 会 403，
/// 首页海报/轮播此前不带 header 导致整片黑/灰占位（录屏实证）。
/// R38 F1：只带 Referer 不够——Dart HttpClient 默认发
/// `User-Agent: Dart/<ver>`，图床疑似因此拒/挂图片请求（搜索页
/// 不带任何 header 反而能出图）。R38 在这里补了 iPhone Safari UA，
/// 但 R40 海报审计 + curl 实测证实修错了手段：Flutter NetworkImage
/// 用 headers.add() 追加 UA，dart:io 已预置的 Dart UA 还在，线上是
/// 折叠双值 `Dart/3.12 (dart:io),Mozilla/5.0 (iPhone; …)`，豆瓣 WAF
/// 见 Dart 即拒（img9→418，img3/img2→403，`denied by UA ACL = blacklist`）。
/// R40 P1：默认 UA 已在 main() 经 HttpOverrides.global 换成同一串
/// iPhone UA（core/http_client.dart），此处只留 Referer（必要条件：
/// 无 Referer 时任何 UA 都 418）；'User-Agent' 项已删除，勿加回。
Map<String, String>? picHeadersFor(String pic) {
  if (pic.contains('doubanio.com')) {
    return const {
      'Referer': 'https://movie.douban.com/',
    };
  }
  return null;
}

/// 首页（视频 Tab，H01-H06）。首屏只走 TMDB/豆瓣，零 Node（H05）。
/// R33：对标 biecuile 媒体页——整页黑底、无 AppBar，海报全幅顶到上缘，
/// pills 悬于海报左上。
/// R35：标题/年份/评分/dots 叠于海报底部（对标 biecuile 媒体页 hero
/// 底部居中一列：年份 + 评分 chips + dots）；海报未加载/失败时标题行
/// 仍在，hero 不留空白；第一栏目标题随之顶到 hero 下方。
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.store, required this.cacheStore});

  final Store store;

  /// R41：首页快照缓存（磁盘版，由 App 在 main() 构造后注入；
  /// 见 lib/data/cache_store.dart 的 SharedPreferencesPrefs）。
  final CacheStore cacheStore;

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

  /// 当前 hero 页（驱动评分行与 dots）。
  int _heroIndex = 0;

  @override
  void initState() {
    super.initState();
    _tmdb = TmdbService.fromConfig(TmdbConfig.instance);
    _douban = DoubanService();
    _model = HomeModel(widget.cacheStore, source: _defaultHomeSource());
    _model.restoreFromCache(_sections);
    _loadAll();
  }

  /// R41：默认首页源——TMDB 开关开着且已填 Key 时走 TMDB，否则走豆瓣。
  /// Key 为空时开关无效（TmdbService 没 Key 必返回空列表，首页会变
  /// 空白骨架），见 TMDB 设置页的同一约束。
  String _defaultHomeSource() {
    final config = TmdbConfig.instance;
    return config.homeEnabled && config.apiKey.isNotEmpty ? 'tmdb' : 'douban';
  }

  /// R41（2026-12-08 日志）：加载循环加 mounted 守卫——_loadAll 按顺序
  /// 拉 4 个栏目，加载中途页面被销毁（切 tab 时 shell 只构建当前页）
  /// 会关掉 DoubanService/TmdbService 共用的 client，剩余栏目全死
  ///（「Client is already closed」×2 + 1 个进行中请求被掐断）。
  /// 守卫后销毁只影响当次正在跑的那一栏（被 refreshSection 兜住、
  /// 保留旧数据），不再级联杀死后面几栏。
  Future<void> _loadAll() async {
    for (final section in _sections) {
      if (!mounted) return;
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
    // R57：右上角「全部」分类下拉已移除，TMDB 固定全部。
    return _tmdb.fetch(section, category: 'all');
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


  /// R53：封面点击（hero 大图 + 各栏目海报卡共用）——带片名 push
  /// 搜索页并自动搜（SearchPage.initialKeyword），搜索结果点按进
  /// 详情，与底栏搜索按钮 / 详情页搜索图标同一写法。首页条目来自
  /// 豆瓣/TMDB，只有片名/海报、没有猫源 siteKey+id，不能直达详情，
  /// 故按片名全源搜索是真目标。无片名（数据缺失）诚实不跳：
  /// 不崩、不拿空词假搜。
  void _onCoverTap(VideoItem item) {
    final title = item.title.trim();
    if (title.isEmpty) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (searchCtx) => SearchPage(
        store: widget.store,
        initialKeyword: title,
        onTapItem: (VideoItem result) {
          Navigator.of(searchCtx).push(MaterialPageRoute<void>(
            builder: (_) =>
                VideoDetailPage(store: widget.store, target: result),
          ));
        },
      ),
    ));
  }

  @override
  void dispose() {
    _tmdb.dispose();
    _douban.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // R41：同时监听 Store——首页药丸读 store.activeSourceName，旧版
    // 只监听 _model，药丸全靠 MainShell 重建父级兜底；父级一旦不重建
    // 药丸就读不到新值。直接监听 Store 后切源成功即刷新，不依赖兜底。
    // R46：再并入 AppSettings——设置页改首页轮播/自动滚动后回首页
    // 即时生效（AnimatedBuilder 随任一 listenable 通知重建）。
    return AnimatedBuilder(
      animation: Listenable.merge(
          [_model, widget.store, AppSettings.instance, LiveRegistry.instance]),
      builder: (context, _) {
        // R57：当前源是 HTML 网页时媒体页整页显示网页
        //（工具条/桥/嗅探见 html_home_page.dart），豆瓣/TMDB
        // 首页不渲染；切回普通源后 Store 清空 HTML 态，
        // 本页自动恢复普通首页。key 带条目 id+address，
        // HTML 源之间切换时重建 WebView 加载新网页。
        final htmlEntry = widget.store.activeHtmlEntry;
        if (htmlEntry != null &&
            htmlEntry.id == widget.store.activeSourceId) {
          return HtmlHomePage(
            key: ValueKey<String>(
                'html-${htmlEntry.id}-${htmlEntry.address}'),
            entry: htmlEntry,
            store: widget.store,
          );
        }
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
    final appSettings = AppSettings.instance;
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        // R46：设置 → 首页与导航 → 首页轮播海报关时不渲染海报区
        // （hero 底部 overlay 随之不渲染），但源 pill / TMDB pill /
        // 分类 pill 行保留为单独一行，顶部留状态栏高度（本页已被
        // build 的 Transform 上移 shift，故与轮播开时 pill 的
        // statusBarHeight + 12 同口径）。
        // R55：轮播开但 hero 数据为空时同样保底渲染 pill 行——
        // 旧版整行消失，源胶囊/直播胶囊无从点按（冷启动恢复
        // 失败时连重试入口都没有）。
        if (!appSettings.homeCarousel || heroItems.isEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(16, statusBarHeight + 12, 16, 0),
            child: _pillRow(isTmdb),
          )
        else
          Stack(
            children: [
              HeroCarousel(
                items: heroItems,
                // R57 hero 审计：biecuile 参考图（ce8a147f…）hero 高
                // 约 1.08×屏宽（414pt 屏约 447pt），旧默认 400pt 偏矮、
                // 竖版海报被横向裁得更狠；按屏宽比例给高并钳制，
                // 窄屏不至于过高、宽屏不无限拉长。
                height: (MediaQuery.of(context).size.width * 1.10)
                    .clamp(430.0, 470.0)
                    .toDouble(),
                resetKey: '${_model.source}.all',
                autoScroll: appSettings.carouselAutoScroll,
                // R53：hero 封面点击 → 带片名进搜索页自动搜。此前
                // HeroCarousel 有 onTap 参数、卡片也接了 GestureDetector，
                // 但这里从未传 onTap，回调恒 null，点封面毫无反应。
                onTap: _onCoverTap,
                onPageChanged: (i) {
                  if (mounted && i != _heroIndex) setState(() => _heroIndex = i);
                },
              ),
              // R57：顶部/底部压暗渐变（纯展示、穿透点按）。轮播自带
              // 底部渐隐（carousel.dart stops 0.55→1.0）对亮色海报
              // 不够：R54 截图《泥面人》白底海报上白字标题/年份与
              // 顶部 pill 几乎读不出。顶部一层保证状态栏/pill 可读，
              // 底部多段渐变把信息区压入黑底、与下方栏目自然衔接
              // （对标 biecuile 参考图下缘全黑的收尾）。
              const Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: [0.0, 0.22, 0.58, 0.82, 1.0],
                        colors: [
                          Color(0x59000000),
                          Colors.transparent,
                          Colors.transparent,
                          Color(0x99000000),
                          Colors.black,
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: statusBarHeight + 12,
                left: 16,
                right: 16,
                child: _pillRow(isTmdb),
              ),
              // R35：hero 底部叠加层（对标 biecuile：标题/年份 + 评分
              // chips + dots 居中于海报底部渐隐区）；标题行是海报未加载/
              // 失败时的兜底，海报加载成功时与海报自带标题并存于底部。
              if (current != null)
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 18,
                  // R53：底部标题/评分/dots 纯展示、无交互，包
                  // IgnorePointer 让点按穿透到 hero 封面（否则标题
                  // 文字与 chips/dots 的色块会吞掉底部中央的点击）。
                  // 左上 pill 行有真按钮，不包，照常可点；pill 之间
                  // 的空白不命中 Row 子项，同样穿透到封面。
                  child: IgnorePointer(
                    child: _heroBottomOverlay(
                        current, heroItems.length, heroIndex),
                  ),
                ),
            ],
          ),
        // R57：诚实空态——已加载完但所有栏目皆空（无 TMDB Key、
        // 网络失败或接口无数据）时明说原因并给重试入口，不再只剩
        // pill 行 + 整页黑底让人猜。豆瓣态不提 TMDB Key。
        if (_sections.every((s) => _model.section(s).isEmpty))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 48, 16, 0),
            child: Column(
              children: [
                const Icon(Icons.movie_rounded,
                    color: Colors.white24, size: 40),
                const SizedBox(height: 12),
                const Text('暂无首页数据',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.bold)),
                const SizedBox(height: 6),
                Text(
                  isTmdb
                      ? '请检查网络，或确认已在设置中填写 TMDB API Key'
                      : '请检查网络后重试',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: Colors.white.withOpacity(0.55), fontSize: 14),
                ),
                const SizedBox(height: 14),
                TextButton(
                  onPressed: () => _loadAll(),
                  child: const Text('重新加载'),
                ),
              ],
            ),
          ),
        for (final section in _sections) _section(section),
      ],
    );
  }

  /// hero 左上 pill 行：源 pill + TMDB pill +（有直播时）直播 pill。R57 移除右上角「全部」分类下拉，行内左对齐收紧。
  /// R46 抽出共用：轮播开时叠在海报左上，轮播关时单独成行保留。
  Widget _pillRow(bool isTmdb) {
    return Row(
      children: [
        // 源名过长时收缩省略，给直播/TMDB pill 留位（414pt 宽）。
        Flexible(child: _sourcePill()),
        // R35：TMDB pill 常驻（豆瓣态也显示，否则切不回 TMDB），
        // 点按切换豆瓣/TMDB 数据源（见 _tmdbPill）。
        const SizedBox(width: 8),
        _tmdbPill(isTmdb),
        // R54：当前源含直播时才出现直播入口（无直播不画假入口）；
        // 构成随换源/冷启动恢复由 LiveRegistry 同步。
        // R55：showLivePill 含构成缓存保底——sources 暂时为空
        // 但上次构成已知含直播时也显示，点进直播页重新拉取。
        if (LiveRegistry.instance.showLivePill) ...[
          const SizedBox(width: 8),
          _livePill(),
        ],
      ],
    );
  }

  /// 毛玻璃圆角 pill（对标截图左上两 pill）：白字，细白边。
  /// R35：borderColor 供 TMDB pill 的未激活态用淡边。
  /// R46：原黑 0.45 实心半透明无模糊，悬于 hero 海报之上改
  /// GlassSurface 真毛玻璃；同屏最多 3 枚，模糊面积小。
  Widget _pill(
      {required Widget child,
      void Function(BuildContext ctx)? onTap,
      Color? borderColor}) {
    final content = GlassSurface(
      borderRadius: const BorderRadius.all(Radius.circular(20)),
      tintOpacity: 0.32,
      borderOpacity: borderColor?.opacity ?? 0.35,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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

  /// 源 pill：R34 §九.1——有当前猫源订阅时显示订阅名（如「唐三」，
  /// 由 main() 经 Store.activeSourceName 同步）；无订阅时回退显示
  /// 首页数据源名（豆瓣首页 / TMDB 首页）。
  /// R35修正：点按打开首页「切换资源」弹层（见 source_switch_sheet.dart），
  /// 在首页上直接选源换源，hero 仍露在弹层上方——对标用户 2026-12-07
  /// 21:57 发来的 biecuile 截图（bb3e51cf…png）。R35 初版点按跳
  /// 「资源」Tab 是错的，已改掉；「资源」Tab 本身仍在，负责完整
  /// 管理（添加/重命名/删除/测速/站点总览）。数据源切换仍由 TMDB
  /// pill 承担（见 _tmdbPill），与源 pill 不再混用。
  /// R64：入口改为「切换平台」弹层（见文件末 _PlatformSheet）——
  /// biecuile 帧 b002–b005：点左上源胶囊（唐三）开的就是切换平台，
  /// 列 TMDB/豆瓣首页 + 当前订阅内全部站点，当前平台打粉色 ✓；
  /// 弹层内列表图标再进「切换资源」（订阅级换源，沿用既有
  /// showSourceSwitchSheet）。TMDB pill 的直接切换行为不变。
  Widget _sourcePill() {
    final label = widget.store.activeSourceName.isNotEmpty
        ? widget.store.activeSourceName
        : (_sourceLabels[_model.source] ?? _model.source);
    return _pill(
      onTap: (ctx) => _showPlatformSheet(ctx),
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
            child: const Icon(Icons.movie, color: Colors.white, size: 16),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  /// R64：打开「切换平台」底弹（见文件末 [_PlatformSheet]，对标
  /// biecuile 帧 b002–b005）。弹层壳与既有「切换资源」同款
  /// （0.72 屏高毛玻璃、顶部圆角 20），hero 仍露在弹层上方。
  /// 首页源行点按走既有 [_switchSource]；站点行点按进搜索页
  /// （站内选站，见 _PlatformSheet 注释——搜索页无初始站点
  /// 入参，单站直达需另行改 search_page.dart，不在本轮文件内）。
  void _showPlatformSheet(BuildContext context) {
    final homeSource = _model.source;
    unawaited(showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => SizedBox(
        height: MediaQuery.of(sheetCtx).size.height * 0.72,
        child: GlassSurface(
          borderRadius:
              const BorderRadius.vertical(top: Radius.circular(20)),
          tintOpacity: 0.42,
          child: _PlatformSheet(
            store: widget.store,
            homeSource: homeSource,
            onSelectHomeSource: (value) {
              Navigator.pop(sheetCtx);
              if (value != homeSource) _switchSource(value);
            },
            onOpenSourceSwitch: () {
              Navigator.pop(sheetCtx);
              unawaited(showSourceSwitchSheet(context, widget.store));
            },
            onSelectSite: (_) {
              Navigator.pop(sheetCtx);
              // 与底栏搜索按钮同一写法：结果点按进详情。
              Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => SearchPage(
                  store: widget.store,
                  onTapItem: (VideoItem item) {
                    Navigator.of(context).push(MaterialPageRoute<void>(
                      builder: (_) => VideoDetailPage(
                          store: widget.store, target: item),
                    ));
                  },
                ),
              ));
            },
          ),
        ),
      ),
    ));
  }

  /// R54 直播 pill：点按进直播频道列表页（源胶囊/分组/搜索）。
  Widget _livePill() {
    return _pill(
      onTap: (ctx) => Navigator.of(ctx).push(MaterialPageRoute<void>(
        builder: (_) => LivePage(store: widget.store),
      )),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.live_tv, color: Colors.white, size: 18),
          SizedBox(width: 6),
          Text('直播',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  /// TMDB pill：R35 起常驻（豆瓣态也显示，否则切不回 TMDB），点按在
  /// 豆瓣/TMDB 首页数据源之间切换——接管了 R33/R34 源 pill 下拉菜单的
  /// 全部功能（两项切换等价于 toggle，菜单随之移除）。
  /// TMDB 态为激活态（白字/白边）；豆瓣态为未激活态（灰字/淡边）。
  /// hero 数据来自 TMDB 当且仅当 _model.source == 'tmdb'（见 _content）。
  Widget _tmdbPill(bool active) {
    final color = active ? Colors.white : Colors.white54;
    return _pill(
      onTap: (_) => _switchSource(active ? 'douban' : 'tmdb'),
      borderColor: active
          ? Colors.white.withOpacity(0.35)
          : Colors.white.withOpacity(0.18),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.layers, color: color, size: 18),
          const SizedBox(width: 6),
          Text('TMDB',
              style: TextStyle(
                  color: color,
                  fontSize: 15,
                  fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  /// Hero 底部叠加层（R57 逐帧校准 biecuile TMDB 展示视频；R64 改
  /// 用横幅 backdrop 后复核）：
  /// hero 图为 TMDB backdrop w780 横幅（无 backdrop 回落 poster，
  /// 见 tmdb_service.dart），美术字即标题，不再叠文字标题。底部居中：
  /// TMDB 态「年份 · TMDB 评分」一行（对标帧 b001「2026 • 0.0」）；
  /// 豆瓣态评分芯片行；双评分俱在时第二行粉色 ✓+豆瓣分
  /// （对标帧图第二行，无数据不渲染、不编造）→ dots。
  /// R64 核查：TMDB 项 remarks 为 'movie'/'tv'（非数字），故
  /// doubanRate 恒 null，第二评分行在 TMDB 态恒不画——TMDB 只给
  /// 一个 vote_average，无第二评分来源，不编造；帧 b001 的「✓ 7.2」
  /// 是 biecuile 自有第二评分源，CatFlix 无此数据，诚实只画一行。
  Widget _heroBottomOverlay(VideoItem item, int dotCount, int dotIndex) {
    final doubanRate = double.tryParse(item.remarks.trim());
    final tmdbScore = item.tmdbScore;
    final metaLine = [
      if (item.year.isNotEmpty) item.year,
      if (tmdbScore != null && doubanRate == null)
        tmdbScore.toStringAsFixed(1),
    ].join(' · ');
    const textShadow = <Shadow>[
      Shadow(color: Color(0x99000000), blurRadius: 10, offset: Offset(0, 1)),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 250),
          child: Column(
            key: ValueKey<String>('hero-${item.id}-${item.title}'),
            mainAxisSize: MainAxisSize.min,
            children: [
              if (metaLine.isNotEmpty)
                Text(metaLine,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.5,
                        shadows: textShadow)),
              if (doubanRate != null) ...[
                if (metaLine.isNotEmpty) const SizedBox(height: 7),
                if (tmdbScore != null)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 20,
                        height: 20,
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(colors: [
                            Color(0xFFD6336C),
                            Color(0xFF9B5DE5),
                          ]),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.check,
                            color: Colors.white, size: 13),
                      ),
                      const SizedBox(width: 6),
                      Text(doubanRate.toStringAsFixed(1),
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              shadows: textShadow)),
                    ],
                  )
                else
                  _ratingChips(item),
              ],
            ],
          ),
        ),
        if (dotCount > 1) ...[
          const SizedBox(height: 12),
          _dots(dotCount, dotIndex),
        ],
      ],
    );
  }

  /// 评分行：只渲染真实存在的分数。R34 §九.2：TMDB 态显示 TMDB 评分芯片
  ///（vote_average，TmdbService 现保留该字段）；豆瓣态 remarks 为数字
  /// 时渲染绿色「豆」芯片。粉色 ✓ 第二评分全工程不存在，不渲染。
  /// R35：改为裸 Row（无外层 Padding），只供 _heroBottomOverlay 叠于
  /// 海报底部；无任何分数时返回 SizedBox，上层不留间距。
  Widget _ratingChips(VideoItem item) {
    final doubanRate = double.tryParse(item.remarks.trim());
    final tmdbScore = item.tmdbScore;
    if (doubanRate == null && tmdbScore == null) return const SizedBox();
    return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (tmdbScore != null) ...[
            // R57：对标 biecuile 参考图——TMDB 芯片为青绿渐变
            // （旧版深灰底与海报黑底糊在一起）；分数加大到 17pt。
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF01B4E4), Color(0xFF90CEA1)],
                ),
                borderRadius: BorderRadius.circular(5),
              ),
              child: const Text('TMDB',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.bold)),
            ),
            const SizedBox(width: 7),
            Text(tmdbScore.toStringAsFixed(1),
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.bold)),
          ],
          if (doubanRate != null) ...[
            if (tmdbScore != null) const SizedBox(width: 18),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                color: const Color(0xFF07C160),
                borderRadius: BorderRadius.circular(5),
              ),
              child: const Text('豆',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.bold)),
            ),
            const SizedBox(width: 7),
            Text(doubanRate.toStringAsFixed(1),
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.bold)),
          ],
        ],
      );
  }

  /// 轮播 dots：当前页为白色拉长胶囊，其余灰圆点（对标截图）。
  /// R35：改为裸 Row（无外层 Padding），只供 _heroBottomOverlay 叠于海报底部。
  Widget _dots(int count, int current) {
    return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < count && i < 8; i++)
            // R57：对标 biecuile 参考图——当前页胶囊更长（约 20pt）、
            // 点距更疏，未选中为淡白而非中灰。
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 4),
              width: i == current ? 20 : 6,
              height: 6,
              decoration: BoxDecoration(
                color: i == current
                    ? Colors.white
                    : Colors.white.withOpacity(0.35),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
        ],
      );
  }

  Widget _section(String name) {
    final items = _model.section(name);
    if (items.isEmpty) return const SizedBox();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          // R57：对标 biecuile 参考图栏目标题（约 24-28pt 粗体，
          // 旧版 20pt 偏小）；「查看更多」无目标页仍不渲染。
          padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
          child: Text(
            _sectionTitle(name),
            style: const TextStyle(
                color: Colors.white, fontSize: 25, fontWeight: FontWeight.bold),
          ),
        ),
        SizedBox(
          // R57：旧高 212 装不下海报 186+间距 6+标题+年份行
          // （约 225），年份行被裁掉（R54 截图卡片下无年份）；
          // 给足 232，年份真实显示。
          height: 232,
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
    // R53：栏目海报卡（每周趋势/今日热门/热门剧集/电影榜等全部
    // 栏目共用本卡）此前无任何手势层，点封面/标题毫无反应。
    // 现整卡可点 → 带片名进搜索页自动搜（见 _onCoverTap）；
    // 横滑列表的拖动手势与点按由手势竞技场区分，不冲突。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _onCoverTap(item),
      child: Padding(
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
                            // R38 F4：失败只记 host + 错误对象（不记完整 URL，
                            // 避免把带参地址写进日志）；可见兜底不变，仍是灰图标。
                            // R40 P4：显式记 statusCode（NetworkImageLoadException
                            // 自带），下次失败一行即分得出是 UA/Referer 问题
                            //（403/418）还是别的码。
                            errorBuilder: (_, Object e, __) {
                              final statusCode = e is NetworkImageLoadException
                                  ? e.statusCode
                                  : null;
                              AppLogger.instance.error(
                                '[douban-poster] 首页栏目卡片加载失败 host=${Uri.tryParse(item.pic)?.host ?? '?'} statusCode=${statusCode ?? '?'} error=$e',
                                screen: '首页',
                                operation: 'poster',
                              );
                              return const Center(
                                  child: Icon(Icons.movie_rounded,
                                      color: Colors.white24, size: 28));
                            })
                        : const Center(
                            child: Icon(Icons.movie_rounded,
                                color: Colors.white24, size: 28)),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 14)),
              // R34 §九.2：年份行——TMDB 条目有真实年份（release_date /
              // first_air_date），显示在标题下方；豆瓣/缓存无年份时不渲染。
              if (item.year.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(item.year,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: Colors.white.withOpacity(0.5), fontSize: 13)),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _skeleton() {
    return const Center(child: CircularProgressIndicator());
  }
}

/// R64：「切换平台」底弹（点源胶囊开，对标 biecuile 帧 b002–b005、
/// b007–b008、b012、b021）。
///
/// 帧核对：
/// - 入口是左上源胶囊（唐三/豆儿），不是 TMDB pill、不是 hero；
///   点开后 hero 仍露在弹层上方，弹层黑底、上圆角、顶部拖拽把手。
/// - 标题「切换平台」+ 右侧一排圆形图标钮 + X；行 = 平台名，
///   当前平台右侧粉色 ✓；TMDB 行带副文案「趋势、电影与剧集推荐」；
///   列表可滚动（b003/b004 下滑露出更多平台）。
/// - 点行即切换并关弹层（b005→b006：点「豆瓣|首页」后弹层关闭，
///   第二 pill 变「豆瓣|首页」，hero 换成豆瓣首页内容）。
///
/// 诚实映射（CatFlix 无对应物的不造假）：
/// - 「自定义组件」卡片省略：CatFlix 没有组件首页功能，放上来
///   就是死卡片。标题旁的 ⇄ / ◎ 图标省略：帧里功能未知，见
///   source_switch_sheet.dart 头注释同一口径（不放死按钮）。
/// - 平台行 = 首页数据源（TMDB / 豆瓣|首页）+ 当前订阅内站点
///   （Store.sites，真清单）。站点名按 biecuile b021 样式带
///   「X」分类角标（如「盘」玩偶）+ 右侧 PY/JS 类型角标。
/// - ✓ 只打在当前首页数据源行：CatFlix 没有「当前激活站点」
///   这一状态（站点只是搜索池，见 Store.sites），不在站点行
///   伪造激活态。点 TMDB/豆瓣行走既有 _switchSource 全链。
/// - 站点行点按进搜索页（站内左栏即本站点清单，点站名可筛
///   该站结果）：SearchPage 无初始站点入参（_selectedKey 内部
///   态默认 'all'），点站后不能一步直达单站筛选——这是缺口，
///   不是本弹层能修的：需给 SearchPage 加 initialSiteKey，
///   改 search_page.dart，不在本轮文件范围内，需另行授权。
///   不拿「已切到该站」假装直达。
/// - 无站点时行内明示原因（HTML 源：无站点清单；其余：未部署），
///   不留白、不编造站点。
class _PlatformSheet extends StatefulWidget {
  const _PlatformSheet({
    required this.store,
    required this.homeSource,
    required this.onSelectHomeSource,
    required this.onOpenSourceSwitch,
    required this.onSelectSite,
  });

  final Store store;

  /// 当前首页数据源（'tmdb' / 'douban'），✓ 的唯一依据。
  final String homeSource;
  final void Function(String value) onSelectHomeSource;

  /// 标题栏列表图标：进订阅级「切换资源」弹层（既有实现）。
  final VoidCallback onOpenSourceSwitch;

  /// 站点行点按：进搜索页（站内选站，缺口见本文件头注释）。
  final void Function(Site site) onSelectSite;

  @override
  State<_PlatformSheet> createState() => _PlatformSheetState();
}

class _PlatformSheetState extends State<_PlatformSheet> {
  String _nameQuery = '';
  bool _searchOpen = false;
  final TextEditingController _searchController = TextEditingController();

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<Site> get _visibleSites {
    final sites = widget.store.sites;
    if (_nameQuery.isEmpty) return sites;
    final q = _nameQuery.toLowerCase();
    return sites
        .where((s) =>
            s.name.toLowerCase().contains(q) ||
            s.displayName.toLowerCase().contains(q))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 拖拽把手（对标帧弹层顶部）。
        Center(
          child: Container(
            margin: const EdgeInsets.only(top: 10, bottom: 6),
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.3),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        _buildHeader(),
        if (_searchOpen) _buildSearchField(),
        Expanded(child: _buildList()),
      ],
    );
  }

  /// 标题行：大标题「切换平台」+ 列表圆钮（进切换资源）+
  /// 搜索圆钮（按名称筛站点）+ X 圆钮（对标帧；⇄ / ◎ 省略，
  /// 原因见本文件头注释）。
  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 16, 4),
      child: Row(
        children: [
          const Text('切换平台',
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
          const Spacer(),
          _headerCircleButton(
            icon: Icons.format_list_bulleted,
            iconColor: AppTheme.pink,
            tooltip: '切换资源',
            onTap: widget.onOpenSourceSwitch,
          ),
          const SizedBox(width: 10),
          _headerCircleButton(
            icon: Icons.search,
            iconColor: AppTheme.pink,
            tooltip: '按名称筛选站点',
            onTap: () {
              setState(() {
                _searchOpen = !_searchOpen;
                if (!_searchOpen) {
                  _nameQuery = '';
                  _searchController.clear();
                }
              });
            },
          ),
          const SizedBox(width: 10),
          _headerCircleButton(
            icon: Icons.close,
            iconColor: Colors.white,
            tooltip: '关闭',
            onTap: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  Widget _headerCircleButton({
    required IconData icon,
    required Color iconColor,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.1),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, size: 20, color: iconColor),
      ),
    );
  }

  Widget _buildSearchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      child: TextField(
        controller: _searchController,
        autofocus: true,
        decoration: InputDecoration(
          hintText: '按名称筛选站点',
          prefixIcon: const Icon(Icons.search, size: 20),
          isDense: true,
          filled: true,
          fillColor: AppTheme.darkChip,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(20),
            borderSide: BorderSide.none,
          ),
        ),
        onChanged: (v) => setState(() => _nameQuery = v.trim()),
      ),
    );
  }

  /// 内层列表卡（对标帧：标题下一块圆角深色面板装全部行，可滚动）。
  Widget _buildList() {
    final sites = _visibleSites;
    final allSites = widget.store.sites;
    // 行 = TMDB + 豆瓣|首页 + 站点行（无站点/筛后无结果时各 1 行说明）。
    final siteRows =
        allSites.isEmpty ? 1 : (sites.isEmpty ? 1 : sites.length);
    final rowCount = 2 + siteRows;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      decoration: BoxDecoration(
        color: AppTheme.darkSurface,
        borderRadius: BorderRadius.circular(20),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: ListView.separated(
          padding: const EdgeInsets.symmetric(vertical: 4),
          itemCount: rowCount,
          separatorBuilder: (_, __) => Divider(
            height: 1,
            thickness: 1,
            color: Colors.white.withOpacity(0.06),
            indent: 16,
            endIndent: 16,
          ),
          itemBuilder: (_, i) {
            if (i == 0) return _buildHomeSourceRow('tmdb');
            if (i == 1) return _buildHomeSourceRow('douban');
            if (allSites.isEmpty) return _buildNoSitesRow();
            if (sites.isEmpty) {
              return const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                child: Text('没有符合条件的站点',
                    style: TextStyle(color: Colors.grey, fontSize: 14)),
              );
            }
            return _buildSiteRow(sites[i - 2]);
          },
        ),
      ),
    );
  }

  /// 首页数据源行（对标帧）：TMDB 带副文案，豆瓣|首页无副文案；
  /// 当前数据源右侧粉色 ✓；点按走 _switchSource（已是当前源
  /// 时只关弹层，不重载）。
  Widget _buildHomeSourceRow(String source) {
    final isTmdb = source == 'tmdb';
    final active = widget.homeSource == source;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => widget.onSelectHomeSource(source),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(isTmdb ? 'TMDB' : '豆瓣|首页',
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    if (isTmdb) ...[
                      const SizedBox(height: 3),
                      const Text('趋势、电影与剧集推荐',
                          style: TextStyle(fontSize: 13, color: Colors.grey),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                    ],
                  ],
                ),
              ),
              if (active)
                const Icon(Icons.check, size: 24, color: AppTheme.pink),
            ],
          ),
        ),
      ),
    );
  }

  /// 无站点说明行（诚实空态）：HTML 源无站点清单；其余源未部署。
  Widget _buildNoSitesRow() {
    final isHtml = widget.store.activeHtmlEntry != null &&
        widget.store.activeHtmlEntry!.id == widget.store.activeSourceId;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Text(
        isHtml
            ? '当前源为 HTML 网页，无站点清单'
            : '暂无站点清单：先添加源并点卡片换源，部署成功后这里会显示站点。',
        style: const TextStyle(color: Colors.grey, fontSize: 14),
      ),
    );
  }

  /// 站点行（对标帧 b021）：名含「X」分类角标（如「盘」玩偶），
  /// 右侧 PY/JS 类型角标；无激活态，不画 ✓（见本文件头注释）。
  Widget _buildSiteRow(Site site) {
    final prefix = site.categoryPrefix;
    final name =
        prefix.isEmpty ? site.displayName : '「$prefix」${site.displayName}';
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => widget.onSelectSite(site),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Text(name,
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.bold),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: AppTheme.darkChip,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(site.kindLabel,
                    style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.white70)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
