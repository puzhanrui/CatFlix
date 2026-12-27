import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
import '../../data/subscription_manager.dart';
import '../../engine/runtime.dart';
import '../../widgets/cached_cover_image.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/music_waveform.dart';
import '../../widgets/theme.dart';
import '../config/config_page.dart';
import '../config/config_qr_page.dart';
import '../detail/video_detail_page.dart';
import '../live/live_page.dart';
import '../music/lx_playback_controller.dart';
import '../music/music_home_page.dart';
import '../music/music_keepalive.dart';
import '../music/music_resources.dart';
import '../search/search_page.dart';
import '../tmdb/tmdb_settings_page.dart';
import 'carousel.dart';
import 'html_home_page.dart';
import 'site_home_page.dart';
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
/// R67：纠错——R66 把 R64「切换平台」底弹删了、改成胶囊点按直接
/// 切换，是错的。biecuile 原视频逐帧实证：点顶部胶囊开「切换平台」
/// 底弹，弹内点行才切换数据源（见包内 R67-修改说明.md）。本轮
/// 从 R64 取回 _PlatformSheet 实现恢复到底弹形态；双 pill 外观
/// 与选中态沿用 R66，点按改为开弹层，不再直接切换。选中态持久化
/// 见 AppSettings.homeSource；stage 日志见 _switchSource。
/// R69：再纠错——R68 两枚胶囊都接同一个「切换平台」底弹，是错的。
/// biecuile 原视频逐帧实证：左胶囊是当前源名（唐三/小白/豆儿），
/// 点开「切换资源」底弹；右胶囊是当前首页平台（TMDB/豆瓣|首页/
/// 我的|网盘），点开「切换平台」底弹。两个功能、两个入口、两个
/// 底弹。本轮拆开：左胶囊显示 Store.activeSourceName（无源时沿用
/// 既有默认「豆儿」），点按开既有 showSourceSwitchSheet；右胶囊
/// 显示首页数据源标签（TMDB/豆瓣|首页），点按开 _showPlatformSheet。
/// 另：视频里两枚胶囊都是半透明黑底白字，无一枚是实心浅灰，
/// R66 的 0xFF9A9AA0 实底选中态与帧不符，本轮去掉（见 _pillRow）。
/// R70：hero 底部改视频1 f001 形态——年份独占一行，下方评分行
/// [TMDB pill] vote_average +（有豆瓣分时）[粉 ✓] 豆瓣分并排；
/// 豆瓣分只在豆瓣态/豆瓣 feed 给出（remarks 数字）时画，无数据
/// 不编造。切换平台底弹加列表/九宫格切换（见 _PlatformSheet，
/// 排布偏好持久化）。
/// R133：大海报预告片（RexClone 设计搬入）——TMDB 模式当前
/// 轮播页停留约 1.5 秒后静音预告淡入覆盖海报，右下角小胶囊
/// 点按开/关声音；其他首页布局不动，豆瓣模式只显示海报。
/// R154：主页全屏海报（dong 选设计图 A、不要白色播放按钮）——
/// 海报铺满整个屏幕，片名/年份/评分左下，TMDB 每周趋势
/// 横版卡叠在海报下半部（渐暗衬字），上滑露出今日趋势等栏目。
const String kDiagVersion = 'v64-R161';

/// R113：平台表 Apple Music 入口判定（源自带站名/
/// 资源名含 Apple Music）。只有该行改开原生音乐页，
/// 其他音乐/网页行保持原打开网页行为，不破坏源
/// 自带内容规则。
bool _isAppleMusicEntryName(String name) =>
    name.toLowerCase().contains('apple music');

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
  // R66：去 final——设置页填 key 后返回首页，_loadAll 开头按
  // 当前 TmdbConfig 重建一次（旧实例仍持建页时的空 key）。
  late TmdbService _tmdb;
  late final DoubanService _douban;

  static const List<String> _sections = <String>[
    TmdbService.sectionWeekly,
    TmdbService.sectionToday,
    TmdbService.sectionHotTv,
    TmdbService.sectionTopMovie,
  ];

  /// 当前 hero 页（驱动评分行与 dots）。
  int _heroIndex = 0;

  /// R133：hero 是否还在屏幕内（ListView 滚动位置判定），
  /// 滚出后轮播预告停播释放，见 _content 的 NotificationListener。
  bool _heroVisible = true;

  /// R157：RexClone 机制——大海报/预告片是固定全屏垫底层，
  /// 上滑时不跟着滚，栏目上滑盖过它。hero 在 ListView 里
  /// 按滚动量反向平移实现固定；用 ValueNotifier 只重建
  /// Transform，不整页 setState。
  final ValueNotifier<double> _heroPinOffset = ValueNotifier<double>(0);

  /// R133：点封面 push 搜索页期间首页被盖住，预告停播
  /// （尤其已开声音时不能在搜索页继续响）；返回后恢复。
  bool _heroCoveredByRoute = false;

  /// R137：当前页预告播放中（轮播回调）。唱片入口据此
  /// 变淡到约四成不挡画面，停播/切页恢复。
  bool _trailerPlaying = false;

  /// R139：轮播片名诊断日志去重签名（源|条数|空题数|当前空题），
  /// 只记条数与布尔，不记片名内容。
  String _heroLogSig = '';

  @override
  void initState() {
    super.initState();
    _tmdb = TmdbService.fromConfig(TmdbConfig.instance);
    _douban = DoubanService();
    _model = HomeModel(widget.cacheStore, source: _defaultHomeSource());
    _model.restoreFromCache(_sections);
    _loadAll();
  }

  /// R66：默认首页源——上次 pill 选择优先（AppSettings.homeSource，
  /// main() 启动期已预读）；从未选过时沿用 R41 规则（TMDB 开关
  /// 开 + 已填 Key → TMDB，否则豆瓣）。TMDB Key 之后被清除也不
  /// 回退——TMDB 态给诚实空态 + 去设置入口，不悄悄跳源。
  String _defaultHomeSource() {
    final saved = AppSettings.instance.homeSource;
    if (saved == 'tmdb' || saved == 'douban') return saved;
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
    // R66：设置页填 key 后返回首页，旧 _tmdb 仍持建页时的 key——
    // 每次加载前按当前 TmdbConfig 对齐一次（key 未变不重建，
    // 进行中的旧请求不受影响；重建后本次即用新 key 拉取）。
    if (_model.source == 'tmdb' &&
        _tmdb.apiKey != TmdbConfig.instance.apiKey) {
      final fresh = TmdbService.fromConfig(TmdbConfig.instance);
      _tmdb.dispose();
      _tmdb = fresh;
    }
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

  /// R66：双 pill 直接切换（对标视频 f001–f020）：点按即走既有
  /// 全链——状态（switchContext）→ 缓存秒显（restoreFromCache，
  /// 键已按源分开）→ 网络刷新（_loadAll）→ hero/栏目重渲染，
  /// 不弹菜单、不重启。已是当前源时不做任何事（不重载、不写盘、
  /// 不记日志）。日志只记源名与条数，不记 key/URL/敏感值。
  void _switchSource(String? value) {
    if (value == null || value == _model.source) return;
    final from = _model.source;
    AppLogger.instance.info(
      '[stage=home-source-switch] tap from=$from to=$value',
      screen: '首页',
      operation: 'home-source-switch',
    );
    // R66：选中态持久化（AppSettings.homeSource；main() 启动期
    // 已预读，冷启动恢复上次选择）。
    unawaited(AppSettings.instance.setHomeSource(value));
    setState(() {
      _heroIndex = 0;
      _model.switchContext(newSource: value);
      _model.restoreFromCache(_sections);
    });
    AppLogger.instance.info(
      '[stage=home-source-switch] cache-restored source=$value '
      'hero=${_model.section(_sections[0]).length} '
      'sections=${_sections.map((s) => _model.section(s).length).join('/')}',
      screen: '首页',
      operation: 'home-source-switch',
    );
    unawaited(_loadAll().then((_) {
      if (!mounted) return;
      AppLogger.instance.info(
        '[stage=home-source-switch] loaded source=$value '
        'sections=${_sections.map((s) => _model.section(s).length).join('/')} '
        'hasError=${_model.error != null}',
        screen: '首页',
        operation: 'home-source-switch',
      );
    }));
  }

  /// R53：封面点击（hero 大图 + 各栏目海报卡共用）——带片名 push
  /// 搜索页并自动搜（SearchPage.initialKeyword），搜索结果点按进
  /// 详情，与底栏搜索按钮 / 详情页搜索图标同一写法。首页条目来自
  /// 豆瓣/TMDB，只有片名/海报、没有猫源 siteKey+id，不能直达详情，
  /// 故按片名全源搜索是真目标。无片名（数据缺失）诚实不跳：
  /// 不崩、不拿空词假搜。
  Future<void> _onCoverTap(VideoItem item) async {
    final title = item.title.trim();
    if (title.isEmpty) return;
    if (mounted) setState(() => _heroCoveredByRoute = true);
    await Navigator.of(context).push(MaterialPageRoute<void>(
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
    if (mounted) setState(() => _heroCoveredByRoute = false);
  }

  @override
  void dispose() {
    _heroPinOffset.dispose();
    _tmdb.dispose();
    _douban.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // R41：同时监听 Store——旧版只监听 _model，首页状态全靠
    // MainShell 重建父级兜底；父级一旦不重建就读不到新值。直接
    // 监听 Store 后切源成功即刷新，不依赖兜底。
    // R66：双 pill 选中态经 AppSettings 持久化，setHomeSource
    // 的 notifyListeners 同样经此 AnimatedBuilder 触发重建。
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
        // R87：状态栏图标——压在 hero 海报上（或深色模式）用白色，
        // 浅色且无 hero（轮播关/无数据）时改深色图标才可读。
        final overHero = AppSettings.instance.homeCarousel &&
            _model.hasLoaded &&
            _model.section(_sections[0]).isNotEmpty;
        return Scaffold(
          // R87：整页底随主题（深色纯黑与旧版一致，浅色 F7F7FA）。
          backgroundColor: context.pageBg,
          body: AnnotatedRegion<SystemUiOverlayStyle>(
            value: (context.isDark || overHero)
                ? SystemUiOverlayStyle.light
                : SystemUiOverlayStyle.dark,
            child: Transform.translate(
              offset: Offset(0, -shift),
              child: RefreshIndicator(
                // R142：全屏海报——下拉指示器压在海报上显示
                // （白玻璃圆底+粉色转圈），不再悬在顶部白边上；
                // displacement 让它落在状态栏下方、胶囊行附近。
                displacement: viewPad + 24,
                color: AppTheme.pink,
                backgroundColor: Colors.white.withValues(alpha: 0.92),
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
    // R139：片名链路诊断——数据变了才记一条，远程可判断
    // title 是字段为空还是渲染问题（stage=home- 已在上报白名单）。
    if (heroItems.isNotEmpty) {
      final emptyTitles =
          heroItems.where((i) => i.title.trim().isEmpty).length;
      final sig = '${_model.source}|${heroItems.length}|$emptyTitles|'
          '${current!.title.trim().isEmpty}';
      if (sig != _heroLogSig) {
        _heroLogSig = sig;
        AppLogger.instance.info(
          '[stage=home-hero] source=${_model.source} '
          'count=${heroItems.length} emptyTitles=$emptyTitles '
          'currentTitleEmpty=${current.title.trim().isEmpty}',
          screen: '首页',
          operation: 'home-hero',
        );
      }
    }
    // TMDB pill 规则：hero 数据来自 TmdbService 当且仅当 _model.source == 'tmdb'
    //（siteKey 不可靠：缓存只存 id/title/pic/remarks，恢复后 siteKey 为空）。
    final isTmdb = _model.source == 'tmdb';
    final appSettings = AppSettings.instance;
    // R57 hero 高（见下方 HeroCarousel 注释）：提前算出，
    // R133 滚动可见性判定与轮播共用同一数值。
    // R142：全屏海报（dong 选效果图）——海报从屏幕最
    // 顶端铺满贴边（build 已上移 SafeArea 位移），高度
    // 占大半屏量级（414pt 屏约 517pt），下方趋势标题
    // 仍能露头；浅色不再有顶部/两侧白边。
    // R151：按设计图 A 渐隐——海报占上部、底部长渐隐，
    // 标题在渐隐区，紧接着每周趋势标题+横滑卡首屏可见，
    // 中间不留空白。趋势区约 292pt + 悬浮底栏约 90pt，
    // 海报高 = 屏高 - 382（896pt 屏约 514pt），卡片底
    // 刚好在底栏上方不被压。
    // R154 A 全屏沉浸：海报铺满整个屏幕（顶到底），每周趋势
    // 叠在下半部。R155 照 RexClone 录屏纠正：每周趋势下移到
    // 卡片底部压进悬浮底栏后方（像它的「继续观看」），今日
    // 趋势上提紧贴每周趋势下方，栏目一排接一排，中间不再
    // 空着底栏避让那一段（R154 每周趋势底距屏底 100、今日
    // 趋势排在整屏海报后面，中间空约 112pt）。
    // 可见区底边距屏底 8（main_shell Positioned.fill bottom:8），
    // 海报高扣掉这 8 正好顶到底。
    final heroHeight = MediaQuery.of(context).size.height - 8;
    final heroShown = appSettings.homeCarousel && heroItems.isNotEmpty;
    return NotificationListener<ScrollNotification>(
      // R133：hero 滚出大半屏后停播预告；只认本 ListView 的
      // 纵向滚动（depth 0），轮播横向 PageView 通知不算。
      onNotification: (notification) {
        if (notification.depth == 0 &&
            notification.metrics.axis == Axis.vertical) {
          _heroPinOffset.value =
              notification.metrics.pixels.clamp(0.0, double.infinity); // R161 海报全程垫底
          final visible =
              notification.metrics.pixels < heroHeight * 0.6;
          if (visible != _heroVisible) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _heroVisible != visible) {
                setState(() => _heroVisible = visible);
              }
            });
          }
        }
        return false;
      },
      child: ListView(
        // R158：每周/今日趋势靠 Transform 上提叠进全屏海报，
        // 布局矩形在首屏下方——默认裁剪会把上提后本应露在
        // 首屏的每周趋势裁掉（dong 截图：片名下整块黑、每周
        // 趋势不露头，上滑才出现）。关裁剪 + 放大 cacheExtent
        // 保证上提的栏目首屏就画出来。
        clipBehavior: Clip.none,
        cacheExtent: 1200,
        padding: const EdgeInsets.only(bottom: 132), // R146：悬浮底栏约90pt，底部留白给足，趋势卡能完整滚出不被压住
        children: [
        // R46：设置 → 首页与导航 → 首页轮播海报关时不渲染海报区
        // （hero 底部 overlay 随之不渲染），但源/平台双 pill 行
        // 保留为单独一行，顶部留状态栏高度（本页已被
        // build 的 Transform 上移 shift，故与轮播开时 pill 的
        // statusBarHeight + 12 同口径）。
        // R55：轮播开但 hero 数据为空时同样保底渲染 pill 行——
        // 旧版整行消失，源胶囊/直播胶囊无从点按（冷启动恢复
        // 失败时连重试入口都没有）。
        if (!heroShown)
          Padding(
            padding: EdgeInsets.fromLTRB(16, statusBarHeight + 12, 16, 0),
            child: _pillRow(isTmdb),
          )
        else
          ValueListenableBuilder<double>(
            valueListenable: _heroPinOffset,
            builder: (context, pinOffset, child) => Transform.translate(
              offset: Offset(0, pinOffset),
              child: child,
            ),
            child: Stack(
            children: [
              HeroCarousel(
                items: heroItems,
                // R57 hero 审计：biecuile 参考图（ce8a147f…）hero 高
                // 约 1.08×屏宽（414pt 屏约 447pt），旧默认 400pt 偏矮、
                // 竖版海报被横向裁得更狠；按屏宽比例给高并钳制，
                // 窄屏不至于过高、宽屏不无限拉长。
                height: heroHeight,
                resetKey: '${_model.source}.all',
                autoScroll: appSettings.carouselAutoScroll,
                // R133：预告片仅 TMDB 模式（豆瓣无 TMDB id，只海报）；
                // hero 滚出屏幕时停播。
                trailerEnabled: isTmdb,
                heroVisible: _heroVisible && !_heroCoveredByRoute,
                // R53：hero 封面点击 → 带片名进搜索页自动搜。此前
                // HeroCarousel 有 onTap 参数、卡片也接了 GestureDetector，
                // 但这里从未传 onTap，回调恒 null，点封面毫无反应。
                onTap: _onCoverTap,
                onPageChanged: (i) {
                  if (mounted && i != _heroIndex) setState(() => _heroIndex = i);
                },
                // R137：预告播放中唱片入口变淡（dong 问挡不挡
                // 电影，已答应约四成不透明度）。
                onTrailerPlayingChanged: (playing) {
                  if (mounted && playing != _trailerPlaying) {
                    setState(() => _trailerPlaying = playing);
                  }
                },
              ),
              // R57：顶部/底部压暗渐变（纯展示、穿透点按）。轮播自带
              // 底部渐隐（carousel.dart stops 0.55→1.0）对亮色海报
              // 不够：R54 截图《泥面人》白底海报上白字标题/年份与
              // 顶部 pill 几乎读不出。顶部一层保证状态栏/pill 可读，
              // 底部多段渐变把信息区压入黑底、与下方栏目自然衔接
              // （对标 biecuile 参考图下缘全黑的收尾）。
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        // R88：浅色尾端淡出到 pageBg，不再拖
                        // 纯黑尾巴进白色区（真机截图）。
                        // R143 3A 渐隐（dong 定版）：海报底部
                        // 长渐隐融进页面——压暗从 0.45 起缓
                        // 慢加深（旧版 0.58→0.82 跳到六成黑，
                        // 与下方每周趋势衔接突兀），标题区
                        // 仍够暗保白字，尾端与 pageBg 齐平
                        // 无硬边。浅色同理拉长过渡段。
                        // R147：尾段拉长多段缓过渡。旧版浅色
                        // 最后 7% 从深黑跳 pageBg 白，形成生硬
                        // 白带；现压暗峰值后逐段混向 pageBg，
                        // 深色同理逐段混向黑，无白边黑边。
                        // R153：参考 RexClone——标题组压在
                        // 海报深色画面上，压暗只在下部，
                        // 渐隐到 pageBg 只占最底部一小段，
                        // 不再长距离洗白一大块（dong 画圈区）。
                        // R154：全屏海报渐暗——标题组约在屏高
                        // 55% 处、每周趋势叠下半部，压暗从
                        // 0.42 起逐段加深衬白字与卡片标题，
                        // 最底部才融进 pageBg 接下方栏目；
                        // 浅色同样先压暗、尾段才淡出，不洗白
                        // 每周趋势区。
                        stops: const [
                          0.0, 0.18, 0.42, 0.58, 0.72, 0.88, 0.96, 1.0
                        ],
                        // R160：尾端不再纯黑/pageBg 实底——栏目
                        // 透明叠在最上层，间距处要透出固定海报
                        // （RexClone），只留半透明压暗衬白字。
                        colors: context.isDark
                            ? const [
                                Color(0x4D000000),
                                Colors.transparent,
                                Colors.transparent,
                                Color(0x40000000),
                                Color(0x73000000),
                                Color(0x8C000000),
                                Color(0x8C000000),
                                Color(0x59000000),
                              ]
                            : const [
                                Color(0x2E000000),
                                Colors.transparent,
                                Colors.transparent,
                                Color(0x40000000),
                                Color(0x73000000),
                                Color(0x8C000000),
                                Color(0x8C000000),
                                Color(0x59000000),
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
                  // R154：右侧留给预告声音小胶囊，标题不压它；
                  // 设计图 A 的白色播放按钮 dong 明确不要，不画。
                  right: 16,
                  // R158：每周趋势上提到首屏完整露出（标题约
                  // 距底 268、卡片片名行在悬浮底栏上方），标题组
                  // 随之上移，dots 在两者之间居中。
                  bottom: 336,
                  // R53：底部标题/评分/dots 纯展示、无交互，包
                  // IgnorePointer 让点按穿透到 hero 封面（否则标题
                  // 文字与 chips/dots 的色块会吞掉底部中央的点击）。
                  // 左上 pill 行有真按钮，不包，照常可点；pill 之间
                  // 的空白不命中 Row 子项，同样穿透到封面。
                  // R158：上滑时标题组先淡出，栏目盖过海报时
                  // 不再与栏目标题/卡片字叠字（dong 录屏实证）。
                  child: IgnorePointer(
                    child: ValueListenableBuilder<double>(
                      valueListenable: _heroPinOffset,
                      builder: (context, pinOffset, child) => Opacity(
                        opacity: (1 - pinOffset / 260).clamp(0.0, 1.0),
                        child: Transform.translate(offset: Offset(0, -pinOffset * 0.85), child: child),
                      ),
                      child: _heroBottomOverlay(current),
                    ),
                  ),
                ),
              // R154：轮播 dots 居中，落在评分行与每周趋势标题之间。
              // R158：随标题组/每周趋势上移，上滑同步淡出。
              if (current != null && heroItems.length > 1)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 316,
                  child: IgnorePointer(
                    child: ValueListenableBuilder<double>(
                      valueListenable: _heroPinOffset,
                      builder: (context, pinOffset, child) => Opacity(
                        opacity: (1 - pinOffset / 260).clamp(0.0, 1.0),
                        child: Transform.translate(offset: Offset(0, -pinOffset * 0.85), child: child),
                      ),
                      child: _dots(heroItems.length, heroIndex),
                    ),
                  ),
                ),
            ],
            ),
          ),
        // R158：每周趋势移出固定海报层，作为栏目随上滑
        // 盖过海报（RexClone「继续观看」同机制）。布局在
        // 整屏 hero 之后，上提 268 到海报下半部：标题约
        // 距底 268、横版卡与片名行完整露在悬浮底栏上方
        // （旧距底 56 把片名行压进底栏后方）。上滑后底衬
        // 渐黑盖住海报，卡片间不再透出片名/海报字。
        // R160：栏目透明、无整块底色，只留标题和卡片本身，
        // 间距处透出固定海报（dong：RexClone 卡片小、栏目
        // 透明，我们一整块黑底把卡片包住是错的）。
        if (heroShown)
          Transform.translate(
            offset: const Offset(0, -304),
            child: _section(_sections[0], overlay: true),
          ),
        // R57：诚实空态——已加载完但所有栏目皆空（无 TMDB Key、
        // 网络失败或接口无数据）时明说原因并给重试入口，不再只剩
        // pill 行 + 整页黑底让人猜。豆瓣态不提 TMDB Key。
        // R66：无 Key 的 TMDB 态单独分支——标题/说明只讲缺 Key，
        // 不与网络失败混在一起，并给「去设置填写 TMDB Key」入口；
        // 填 key 返回后点重新加载即用新 key（_loadAll 开头重建
        // _tmdb，见该方法注释）。
        if (_sections.every((s) => _model.section(s).isEmpty))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 48, 16, 0),
            child: Column(
              children: [
                Icon(Icons.movie_rounded, color: context.text3, size: 40),
                const SizedBox(height: 12),
                Text(
                  isTmdb && !TmdbConfig.instance.hasApiKey
                      ? '未填写 TMDB API Key'
                      : '暂无首页数据',
                  style: TextStyle(
                      color: context.text1,
                      fontSize: 17,
                      fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                Text(
                  isTmdb && !TmdbConfig.instance.hasApiKey
                      ? 'TMDB 首页需要 API Key，请在设置中填写后重新加载'
                      : isTmdb
                          ? '请检查网络，或确认已在设置中填写 TMDB API Key'
                          : '请检查网络后重试',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: context.text2, fontSize: 14),
                ),
                const SizedBox(height: 14),
                if (isTmdb && !TmdbConfig.instance.hasApiKey)
                  TextButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const TmdbSettingsPage(),
                      ),
                    ),
                    child: const Text('去设置填写 TMDB Key'),
                  ),
                TextButton(
                  onPressed: () => _loadAll(),
                  child: const Text('重新加载'),
                ),
              ],
            ),
          ),
          // R155：今日趋势起的栏目整体上提 50 叠进全屏海报
          // 底部——每周趋势卡底距海报底边 56，今日趋势标题
          // 紧贴其下约 18pt，不再隔着底栏避让的空白；海报
          // 渐暗尾端垫在标题后方，上滑栏目连续盖过海报。
          // 轮播关/无 hero 时不提，普通栏目排版不变。
          for (final section in _sections.skip(heroShown ? 1 : 0))
            if (heroShown && _model.section(_sections[0]).isNotEmpty)
              Transform.translate(
                // R158：每周趋势占布局高约188、上提 268 后
                // 底边约距屏底 80，今日趋势起上提 262 紧贴
                // 其下（间隙约 6），上滑时栏目一排接一排
                // 盖过固定海报；带 pageBg 实底衬，盖过时
                // 不透海报、不与片名叠字。
                offset: const Offset(0, -270),
                // R160：去掉 pageBg 实底，栏目透明透海报。
                child: _section(section, onPoster: true),
              )
            else
              _section(section),
        ],
      ),
    );
  }

  /// R69：hero 左上双胶囊拆开——左胶囊是当前源、右胶囊是当前
  /// 首页平台，两个功能、两个入口、两个底弹（R68 的错误：两枚
  /// 都接同一个「切换平台」底弹；见包内 R69-修改说明.md）：
  /// - 左胶囊：Store.activeSourceName（换源链 SourceSwapper 与
  ///   main() 的 _wireActiveSourceName 同步，setActiveSourceName
  ///   会 notifyListeners，本页 AnimatedBuilder 监听 Store，
  ///   换源成功即刷新为新源名）；无源时沿用既有默认「豆儿」。
  ///   点按开既有「切换资源」底弹（showSourceSwitchSheet，
  ///   与资源 Tab 同一条 SourceSwapper 链，不另造）。
  /// - 右胶囊：当前首页数据源标签——TMDB / 豆瓣|首页
  ///   （AppSettings.homeSource 只认 'tmdb'/'douban'，见
  ///   app_settings.dart 的 _normalizeHomeSource；视频里的
  ///   「我的|网盘」在 CatFlix 没有首页后端，不画假标签）。
  ///   点按开 R67 恢复的「切换平台」底弹（_showPlatformSheet），
  ///   选行走既有 _switchSource。
  /// - 两枚胶囊同一样式：半透明黑底白字（对标视频 f001/f006/
  ///   f007：两枚都是半透明，无一枚是实心浅灰；R66/R67 的
  ///   0xFF9A9AA0 实底选中态与帧不符，本轮去掉，不再分选中/
  ///   未选中底色）。
  /// （有直播时）再跟直播 pill。R57 已移除右上角「全部」分类
  /// 下拉，行内左对齐收紧。R46 抽出共用：轮播开时叠在海报左上，
  /// 轮播关时单独成行保留。
  Widget _pillRow(bool isTmdb) {
    final sourceName = widget.store.activeSourceName;
    final leftLabel = sourceName.isNotEmpty ? sourceName : '豆儿';
    final midLabel = isTmdb ? 'TMDB' : '豆瓣|首页';
    final showLive = LiveRegistry.instance.showLivePill;
    // R84：撤销 R82 居中（用户：两按钮中间空隙太大），改回
    // 挨着排——左源胶囊 + 间距 8 + TMDB 紧随其后（对标
    // biecuile 截图），直播贴右缘。左胶囊设最大宽度上限：
    // 414pt（行宽 382）上限 180，名字长时 TMDB 随之右移
    // 但左上限保证直播完整不被顶出屏；375pt（行宽 343）
    // 上限由剩余宽度算出（TMDB+直播时约 147）。三枚胶囊
    // 宽度用与渲染同字号/字重/textScaler 的 TextPainter
    // 实测后算术定位，不靠 Row 挤压猜位置。
    return LayoutBuilder(
      builder: (context, constraints) {
        final rowWidth = constraints.maxWidth;
        final scaler = MediaQuery.textScalerOf(context);
        const gap = 8.0;
        // 胶囊固有宽 = 边框 2 + 左右 padding 24 + 图标 + 间距 8
        // + 文字宽（见 _homeSourcePill）；+1 防亚像素提前省略。
        final midWidth = 2 + 24 + (isTmdb ? 18 : 24) + 8 +
            _measurePillText(midLabel, 16, scaler) + 1;
        // 直播 pill：边框 1.6 + padding 24 + 图标 18 + 间距 6
        // + 文字宽（见 _livePill/_pill/GlassSurface）。
        final liveWidth =
            1.6 + 24 + 18 + 6 + _measurePillText('直播', 15, scaler) + 1;
        const discWidth = 36.0;
        // R139 方案 A（dong 选定）：左源胶囊固定宽度——整行
        // 减 TMDB、直播、唱片入口与间距后剩余全给左胶囊，
        // 与长名字（ysp-…）时对称宽度一致；名字短靠左留白、
        // 长省略号。无直播胶囊时仍按有直播留位（该处留空），
        // TMDB/直播/唱片位置永远不动，换源顶部不跳动。
        final leftWidth = (rowWidth -
                gap -
                midWidth -
                gap -
                liveWidth -
                gap -
                discWidth)
            .clamp(0.0, rowWidth)
            .toDouble();
        final midLeft = leftWidth + gap;
        return SizedBox(
          height: 36,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned(
                left: 0,
                width: leftWidth,
                child: _homeSourcePill(
                  label: leftLabel,
                  icon: _doubanPillIcon(),
                  shrinkable: true,
                  // R139：短名字图标+文字整组居中，长名字靠左省略。
                  centerContent: 24 + 8 +
                          _measurePillText(leftLabel, 16, scaler) <=
                      leftWidth - 26,
                  onTap: () => _showSourceSheet(context),
                ),
              ),
              Positioned(
                left: midLeft,
                child: _homeSourcePill(
                  label: midLabel,
                  icon: isTmdb
                      ? Icon(Icons.layers,
                          // R88：浅色白玻璃上图标改深色。
                          color: context.isDark
                              ? Colors.white
                              : context.text1,
                          size: 18)
                      : _doubanPillIcon(),
                  onTap: () => _showPlatformSheet(context),
                ),
              ),
              // R54：当前源含直播时才出现直播入口（无直播不画
              // 假入口）；R55 showLivePill 含构成缓存保底。
              // R137 起贴唱片入口左侧，左胶囊上限已为两者
              // 留位，永不挤出。
              if (showLive)
                Positioned(
                  right: discWidth + gap,
                  child: _livePill(),
                ),
              // R137：音乐区唱片入口，行最右端、与胶囊同高；
              // 只在媒体首页胶囊行，不进电影播放页；预告
              // 播放时变淡约四成（dong 要求不挡画面）。
              Positioned(
                right: 0,
                child: _musicDiscButton(),
              ),
            ],
          ),
        );
      },
    );
  }

  /// R142 B 白玻璃版音乐入口（与胶囊同高 36）：白毛玻璃
  /// 圈+粉橙小唱片+中心音波，播放跳动暂停静止；
  /// 预告片播放时整钮变淡到约四成不挡画面（dong 问
  /// 「看电影时挡不挡」已答应）；点开音乐区，期间 hero
  /// 预告停播（与点封面进搜索页同口径）。
  Widget _musicDiscButton() {
    return AnimatedOpacity(
      opacity: _trailerPlaying ? 0.4 : 1.0,
      duration: const Duration(milliseconds: 300),
      child: GestureDetector(
        onTap: () => unawaited(_openMusicZone()),
        child: AnimatedBuilder(
          animation: Listenable.merge(<Listenable>[
            MusicKeepAlive.instance,
            LxPlaybackController.instance,
          ]),
          builder: (context, _) {
            final playing = MusicKeepAlive.instance.isPlaying;
            // R142 B 白玻璃版（dong 选定）：白色毛玻璃圈 +
            // 里面粉橙渐变小唱片，中心音波条播放时跳动、
            // 暂停静止；旧版整钮深粉橙渐变在浅色下太深。
            // 深色下白圈压低不透明度不过曝。
            final dark = context.isDark;
            return ClipOval(
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    // R143 3A：外圈改透明白玻璃（深 0.26→
                    // 0.16、浅 0.55→0.34），粉橙小唱片保留。
                    color: Colors.white
                        .withValues(alpha: dark ? 0.16 : 0.34),
                    border: Border.all(
                      color: Colors.white
                          .withValues(alpha: dark ? 0.60 : 0.85),
                      width: 0.8,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.18),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Center(
                    child: Container(
                      width: 26,
                      height: 26,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFFFF7BAC), Color(0xFFFFA26B)],
                        ),
                      ),
                      child: Center(
                        child: MusicWaveform(
                          playing: playing,
                          color: Colors.white,
                          barCount: 4,
                          height: 13,
                          barWidth: 2.4,
                          gap: 2.0,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _openMusicZone() async {
    AppLogger.instance.info(
      '[stage=music-home] open from=home-disc',
      screen: '首页',
      operation: 'music-home',
    );
    if (mounted) setState(() => _heroCoveredByRoute = true);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const MusicHomePage()),
    );
    if (mounted) setState(() => _heroCoveredByRoute = false);
  }

  /// R82/R84：按胶囊文字实际样式（字号/粗体/全局 textScaler）
  /// 实测文字宽，供 _pillRow 算术定位；与 Text 渲染同引擎
  /// 同参数，误差在亚像素级（调用方另加 1pt 余量）。
  double _measurePillText(String text, double fontSize, TextScaler scaler) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(fontSize: fontSize, fontWeight: FontWeight.bold),
      ),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    return painter.width;
  }

  /// R69：首页胶囊（左：当前源；右：首页平台，共用）：高 36pt、
  /// 圆角 18，半透明黑底（0.38）+ 85% 白字 + 细白边，对标视频
  /// f001/f006/f007 的两枚胶囊；两枚同一样式，不再分选中/
  /// 未选中（R66 的实底浅灰选中态与帧不符，见 _pillRow 注释）。
  Widget _homeSourcePill({
    required String label,
    required Widget icon,
    required VoidCallback onTap,
    bool shrinkable = false,
    bool centerContent = false,
  }) {
    // R88：浅色改白色毛玻璃+深字+细黑边；R114 浅色
    // 白罩 0.72→0.50。R143 3A 超透毛玻璃（dong
    // 定版「胶囊再透明一点」）：深色黑罩 0.38→0.16、
    // 浅色白罩 0.50→0.30（minLight 同步，否则
    // GlassSurface 浅色下限顶回），描边同步加强保
    // 轮廓，字加阴影保亮海报上可读。宽度口径不变
    // （边框 ~1.6+padding 24，_pillRow 算术按 2 估）。
    final dark = context.isDark;
    final labelColor =
        dark ? Colors.white.withOpacity(0.92) : context.text1;
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        height: 36,
        child: GlassSurface(
          borderRadius: const BorderRadius.all(Radius.circular(18)),
          tintOpacity: dark ? 0.16 : 0.30,
          tintColor: dark ? Colors.black : Colors.white,
          sigma: 18,
          minLightTintOpacity: 0.30,
          borderOpacity: dark ? 0.55 : 0.32,
          borderColor: dark ? Colors.white : Colors.black,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Align(
            // R139：左源胶囊固定宽，短名字整组居中、
            // 长名字靠左省略号。
            alignment: shrinkable && !centerContent
                ? Alignment.centerLeft
                : Alignment.center,
            widthFactor: 1.0,
            heightFactor: 1.0,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon,
                const SizedBox(width: 8),
                // R81：shrinkable 时文字单行省略号（父级 Flexible
                // 给有界宽度）；非 shrinkable 保持固有宽度。
                if (shrinkable)
                  Flexible(
                    child: Text(label,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: labelColor,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            shadows: dark
                                ? const [
                                    Shadow(
                                        color: Color(0x59000000),
                                        blurRadius: 6)
                                  ]
                                : null)),
                  )
                else
                  Text(label,
                      style: TextStyle(
                          color: labelColor,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          shadows: dark
                              ? const [
                                  Shadow(
                                      color: Color(0x59000000),
                                      blurRadius: 6)
                                ]
                              : null)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// R69：胶囊内黑底圆角方块 + 白色场记板图标（沿用视频 f004
  /// 帧内样式）：左胶囊（当前源）与右胶囊豆瓣态共用；右胶囊
  /// TMDB 态用 layers 图标（见 _pillRow）。
  Widget _doubanPillIcon() {
    return Container(
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.65),
        borderRadius: BorderRadius.circular(7),
      ),
      child: const Icon(Icons.movie, color: Colors.white, size: 16),
    );
  }

  /// R69：打开既有「切换资源」底弹（showSourceSwitchSheet，
  /// 见 source_switch_sheet.dart：标题「切换资源」+ 类型筛选
  /// 胶囊 + 源行，点行走与资源 Tab 完全相同的 SourceSwapper
  /// 全链；成功关弹层，失败留在弹层内并弹出 [stage] 报错）。
  /// 入口是左胶囊（当前源）。换源成功后 Store.setActiveSource /
  /// setActiveSourceName 发通知，本页 AnimatedBuilder 监听
  /// Store，左胶囊文字与 hero/栏目同步刷新为新源，不需手动
  /// setState。stage 日志见下。
  void _showSourceSheet(BuildContext context) {
    AppLogger.instance.info(
      '[stage=home-source-sheet] open source=${widget.store.activeSourceName}',
      screen: '首页',
      operation: 'home-source-sheet',
    );
    unawaited(showSourceSwitchSheet(context, widget.store));
  }

  /// R67：打开「切换平台」底弹（见文件末 [_PlatformSheet]，对标
  /// biecuile 视频：点右胶囊（首页平台）开弹，弹内点行才切换；
  /// 左胶囊（当前源）开「切换资源」，见 [_showSourceSheet]——
  /// R68 两枚都接本弹是错的，见包内 R69-修改说明.md）。弹层壳与
  /// 既有「切换资源」同款（0.72 屏高毛玻璃、顶部圆角 20），hero
  /// 仍露在弹层上方。首页源行点按走既有 [_switchSource]；站点行
  /// 点按按形态路由（R76，见 onSelectSite：直播站进直播页、
  /// 配置站开 ConfigPage、普通/音乐站进该站作用域搜索）。
  /// R72：底弹里常驻「配置中心」行点按开 ConfigPage
  /// （源自带配置页），不进空搜索页。
  void _showPlatformSheet(BuildContext context) {
    final homeSource = _model.source;
    AppLogger.instance.info(
      '[stage=home-platform-sheet] open source=$homeSource',
      screen: '首页',
      operation: 'home-platform-sheet',
    );
    unawaited(showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => SizedBox(
        height: MediaQuery.of(sheetCtx).size.height * 0.72,
        child: GlassSurface(
          borderRadius:
              const BorderRadius.vertical(top: Radius.circular(20)),
          // R88：浅色白罩提到 0.72（0.42 压深色遮罩发灰，
          // 真机截图）；深色 0.42 不变。
          tintOpacity: sheetCtx.isDark ? 0.42 : 0.72,
          // R87：弹层玻璃罩随主题（深色黑罩与默认一致，浅色白罩）。
          tintColor: sheetCtx.isDark ? Colors.black : Colors.white,
          borderColor: sheetCtx.text1,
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
            // R85：独立网页音乐资源行点按 = 关弹层打开保活
            // 音乐页（不换猫源，换源也不停播）。
            // R113：Apple Music 行改开原生音乐页（网页
            // 退后台解析，选歌经原生页「打开网页」进）；
            // 其他音乐资源行保持原行为。
            onOpenMusicEntry: (entry) {
              Navigator.pop(sheetCtx);
              final appleMusic = _isAppleMusicEntryName(entry.name);
              AppLogger.instance.info(
                '[stage=home-platform-music-entry] name=${entry.name} '
                'host=${Uri.tryParse(entry.address)?.host ?? '-'} '
                'nativePage=$appleMusic',
                screen: '首页',
                operation: 'home-platform-sheet',
              );
              if (appleMusic) {
                MusicKeepAlive.instance.openNativePage(
                  title: entry.name.isEmpty ? 'Apple Music' : entry.name,
                  url: entry.address,
                  siteKey: 'music:${entry.id}',
                  sourceId: '',
                );
              } else {
                MusicResources.openEntry(entry);
              }
            },
            onOpenConfig: () {
              Navigator.pop(sheetCtx);
              AppLogger.instance.info(
                '[stage=home-platform-config] source=$homeSource',
                screen: '首页',
                operation: 'home-platform-sheet',
              );
              // R77：配置中心先出二维码页（源下发地址/二维码，
              // 点卡片底单「在应用里打开」再进源自带配置页）。
              Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const ConfigQrPage(),
              ));
            },
            onSelectSite: (site) {
              Navigator.pop(sheetCtx);
              // R76：按站点形态路由（判定见 Site.kind，只用源
              // 自带标记）。顺序要紧：直播/音乐站在配置判定之前
              // ——isConfigSite 把 searchable=0 一律当配置站，
              // 浏览型直播/音乐站若 searchable=0 会被误送配置页。
              // 真机日志实证（R75）：豆儿源 lives=0，「直」直播与
              // Apple Music 都是 sites[] 里的普通 JS 蜘蛛站，旧版
              // 点站一律进通用搜索页，与点的站无关，用户原话
              // 「没有匹配，这个都是源自带的，你还没有适配」。
              if (site.isLiveSite) {
                AppLogger.instance.info(
                  '[stage=home-platform-live-site] siteKey=${site.key} '
                  'searchable=${site.searchable} type=${site.typeText}',
                  screen: '首页',
                  operation: 'home-platform-sheet',
                );
                Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => LivePage(
                    store: widget.store,
                    spiderSite: site,
                  ),
                ));
                return;
              }
              // R72：源内「配置」站（searchable=0 或名叫「配置 [设置]」/
              // 「配置中心」，见 ConfigPage.isConfigSite）点按开 ConfigPage
              // （源自带配置页），不进空搜索页（搜索池本就剔除它们，
              // 进搜索必空；用户视频 our-config.mp4 的问题）。
              // R76：音乐站豁免——searchable=0 的音乐站也要进
              // 作用域搜索（强制入池），不被配置判定截走。
              // R80：type=7 网页源（如豆儿 baseset webPages 的
              // Apple Music 站）点按直达源声明的 homeUrl
              // WebView——api 是 POST 派发前缀，进作用域搜索
              // 搜不到网页内容。外部 https 原样，相对形态拼
              // 源服务动态端口（activePort，不写死）。端口
              // 未就绪时不拼假地址，落回下方既有路由。
              // R81：打开改走保活单例（MusicKeepAlive）而非
              // push ConfigPage 路由——旧路径 pop 即销毁
              // WebView，播放中点返回就停播（用户原话）。
              // 保活层常驻 MainShell，返回只隐藏、迷你条
              // 回页、停止才销毁；同站重开复用不重载。
              if (site.isWebpage && site.homeUrl.trim().isNotEmpty) {
                final raw = site.homeUrl.trim();
                final port = AppRuntime.instance.manager.activePort;
                String? url;
                if (raw.startsWith('http://') ||
                    raw.startsWith('https://')) {
                  url = raw;
                } else if (port > 0) {
                  var path = raw.replaceAll(r'\/', '/');
                  if (!path.startsWith('/')) {
                    if (path.startsWith('./')) path = path.substring(2);
                    path = '/$path';
                  }
                  url = 'http://127.0.0.1:$port$path';
                }
                AppLogger.instance.info(
                  '[stage=home-platform-webpage-site] siteKey=${site.key} '
                  'kind=${site.kind.name} '
                  'homeUrlForm=${raw.startsWith('http') ? 'absolute' : 'relative'} '
                  'port=$port routed=${url != null}',
                  screen: '首页',
                  operation: 'home-platform-sheet',
                );
                if (url != null) {
                  // R113：Apple Music 网页站改开原生音乐
                  // 页（入口地址仍是源声明的 homeUrl，
                  // 原生页「打开网页」按此打开选歌）；
                  // 其他网页站保持直接打开网页。
                  if (_isAppleMusicEntryName(site.fullName)) {
                    MusicKeepAlive.instance.openNativePage(
                      title: site.fullName,
                      url: url,
                      siteKey: site.key,
                      sourceId: widget.store.activeSourceId,
                    );
                  } else {
                    MusicKeepAlive.instance.open(
                      title:
                          site.fullName.isEmpty ? '网页' : site.fullName,
                      url: url,
                      siteKey: site.key,
                      sourceId: widget.store.activeSourceId,
                    );
                  }
                  return;
                }
              }
              if (!site.isMusicSite && ConfigPage.isConfigSite(site)) {
                AppLogger.instance.info(
                  '[stage=home-platform-config-site] siteKey=${site.key}',
                  screen: '首页',
                  operation: 'home-platform-sheet',
                );
                // R77：配置站同配置中心，先出二维码页。
                Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => const ConfigQrPage(),
                ));
                return;
              }
              // R122：普通站与音乐站先开站点首页（分类标签+
              // 列表，miraplay 同款）；旧版 R76 起写死进作用域
              // 搜索页，带分类的站打开只有搜索框+历史、空白
              // 一片（2026-12-16 用户截图对比 TG搜）。站内
              // 搜索保留在站点首页右上搜索图标，进既有作用域
              // 搜索页行为不变；海报点按进详情同旧链。
              AppLogger.instance.info(
                '[stage=home-platform-site-home] siteKey=${site.key} '
                'kind=${site.kind.name} searchable=${site.searchable} '
                'type=${site.typeText}',
                screen: '首页',
                operation: 'home-platform-sheet',
              );
              // R123：站点首页返回（左上/右滑）回到平台表选
              // 站点状态，不落媒体页首页——push 带结果，返回
              // true 时重开平台表（站点清单/选中态由 Store
              // 现值重建，不造假滚动位置）。
              unawaited(Navigator.of(context)
                  .push<bool>(MaterialPageRoute<bool>(
                builder: (_) => SiteHomePage(
                  store: widget.store,
                  site: site,
                  returnToPlatformSheet: true,
                ),
              ))
                  .then((backToSheet) {
                if (backToSheet == true && context.mounted) {
                  _showPlatformSheet(context);
                }
              }));
            },
          ),
        ),
      ),
    ));
  }


  /// 毛玻璃圆角 pill（R66 起仅直播 pill 用；双数据源 pill 见
  /// _homeSourcePill，不走毛玻璃）：白字，细白边。
  /// R46：原黑 0.45 实心半透明无模糊，悬于 hero 海报之上改
  /// GlassSurface 真毛玻璃；同屏最多 3 枚，模糊面积小。
  Widget _pill(
      {required Widget child,
      void Function(BuildContext ctx)? onTap,
      Color? borderColor}) {
    final content = GlassSurface(
      borderRadius: const BorderRadius.all(Radius.circular(20)),
      // R88：浅色白毛玻璃+深字（与顶部双胶囊同口径）。
      // R143 3A 超透：与双胶囊同改（深 0.16/浅 0.30、
      // 描边加强），三枚胶囊一排观感一致。
      tintOpacity: context.isDark ? 0.16 : 0.30,
      sigma: 18,
      minLightTintOpacity: 0.30,
      tintColor: context.isDark ? Colors.black : Colors.white,
      borderOpacity: borderColor?.opacity ??
          (context.isDark ? 0.55 : 0.32),
      borderColor: context.isDark ? Colors.white : Colors.black,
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

  /// R54 直播 pill：点按进直播频道列表页（源胶囊/分组/搜索）。
  Widget _livePill() {
    return _pill(
      onTap: (ctx) => Navigator.of(ctx).push(MaterialPageRoute<void>(
        builder: (_) => LivePage(store: widget.store),
      )),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.live_tv,
              color: context.isDark ? Colors.white : context.text1,
              size: 18),
          const SizedBox(width: 6),
          Text('直播',
              style: TextStyle(
                  color:
                      context.isDark ? Colors.white : context.text1,
                  fontSize: 15,
                  fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  /// Hero 底部叠加层（R57 逐帧校准 biecuile TMDB 展示视频；R64 改
  /// 用横幅 backdrop 后复核；R70 按视频1 f001/f040 重排）：
  /// hero 图为 TMDB backdrop w780 横幅（无 backdrop 回落 poster，
  /// 见 tmdb_service.dart），美术字即标题，不再叠文字标题。底部居中：
  /// 第一行只有年份（如「2026」）；第二行是评分行（见 _scoresRow）：
  /// [TMDB pill] vote_average，豆瓣分存在时同一行再并排 [粉 ✓]
  /// 豆瓣分（f001 沙丘3：5.4 / 7.7；复联5：8.3 / 7.3）→ dots。
  /// 诚实规则：TMDB 分用 vote_average；豆瓣分只有豆瓣态/豆瓣
  /// feed 给出（remarks 为数字）时才画——TMDB 态 remarks 为
  /// 'movie'/'tv'（非数字），第二分恒不画，不编造、不画占位；
  /// 两分俱无时评分行整行不渲染、不留间距。
  Widget _heroBottomOverlay(VideoItem item) {
    final doubanRate = double.tryParse(item.remarks.trim());
    final tmdbScore = item.tmdbScore;
    const textShadow = <Shadow>[
      Shadow(color: Color(0x99000000), blurRadius: 10, offset: Offset(0, 1)),
    ];
    final hasScores = tmdbScore != null || doubanRate != null;
    // R154 A 版：标题组左对齐（片名大字 / 年份 / 评分），
    // dots 单独居中画在每周趋势上方，不再随标题组。
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 250),
          child: Column(
            key: ValueKey<String>('hero-${item.id}-${item.title}'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // R138：dong 问轮播海报没显示电影名字——叠加层
              // 此前只画年份/评分/圆点、从未渲染片名（R133 前
              // 亦然，非唱片入口挤掉；backdrop 本身不带片名
              // 文字）。补大字片名居中，压海报底部渐隐区，
              // 与顶部胶囊/唱片入口、右下预告小胶囊不重叠。
              if (item.title.trim().isNotEmpty) ...[
                Text(item.title.trim(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 32,
                        fontWeight: FontWeight.bold,
                        height: 1.15,
                        shadows: textShadow)),
                const SizedBox(height: 6),
              ],
              if (item.year.isNotEmpty)
                Text(item.year,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Color(0xD9FFFFFF),
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.5,
                        shadows: textShadow)),
              if (hasScores) ...[
                if (item.year.isNotEmpty) const SizedBox(height: 7),
                _scoresRow(tmdbScore, doubanRate),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// 评分行（R70，对标视频1 f001）：居中一行，只渲染真实存在
  /// 的分数。TMDB 分：青绿渐变「TMDB」pill + 值（vote_average）；
  /// 豆瓣分：粉色渐变 ✓ 圆 + 值（remarks 数字，豆瓣态/豆瓣 feed
  /// 给出时才有）。两分俱在时同一行并排、间距 18pt；只其一时
  /// 只画其一；俱无时调用方不渲染本行（本函数亦返回空盒）。
  /// R35：改为裸 Row（无外层 Padding），只供 _heroBottomOverlay 叠于
  /// 海报底部；无任何分数时返回 SizedBox，上层不留间距。
  Widget _scoresRow(double? tmdbScore, double? doubanRate) {
    if (tmdbScore == null && doubanRate == null) return const SizedBox();
    const textShadow = <Shadow>[
      Shadow(color: Color(0x99000000), blurRadius: 10, offset: Offset(0, 1)),
    ];
    return Row(
      // R154：评分行随标题组左对齐。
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
                  fontWeight: FontWeight.bold,
                  shadows: textShadow)),
        ],
        if (doubanRate != null) ...[
          if (tmdbScore != null) const SizedBox(width: 18),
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
            child:
                const Icon(Icons.check, color: Colors.white, size: 13),
          ),
          const SizedBox(width: 6),
          Text(doubanRate.toStringAsFixed(1),
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  shadows: textShadow)),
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

  /// [overlay] 为 R154 全屏海报上的每周趋势：白字标题 +
  /// 横版卡（backdrop 图），叠在渐暗区；普通栏目仍竖版海报卡。
  /// 「查看全部」无目标页，不渲染死按钮（与既有口径一致）。
  Widget _section(String name,
      {bool overlay = false, bool onPoster = false}) {
    final onDark = overlay || onPoster;
    final items = _model.section(name);
    if (items.isEmpty) return const SizedBox();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          // R57：对标 biecuile 参考图栏目标题（约 24-28pt 粗体，
          // 旧版 20pt 偏小）；「查看更多」无目标页仍不渲染。
          padding: overlay
              ? const EdgeInsets.fromLTRB(16, 0, 16, 10)
              : const EdgeInsets.fromLTRB(16, 28, 16, 12),
          child: Text(
            _sectionTitle(name),
            style: TextStyle(
                color: onDark ? Colors.white : context.text1,
                fontSize: overlay ? 22 : 25,
                fontWeight: FontWeight.bold,
                shadows: onDark
                    ? const [
                        Shadow(
                            color: Color(0x99000000),
                            blurRadius: 10,
                            offset: Offset(0, 1)),
                      ]
                    : null),
          ),
        ),
        SizedBox(
          // R57：旧高 212 装不下海报 186+间距 6+标题+年份行
          // （约 225），年份行被裁掉（R54 截图卡片下无年份）；
          // 给足 232，年份真实显示。overlay 横版卡 112+标题约 142。
          // R160 对效果图：每周趋势竖版小卡、今日起横版卡。
          height: overlay ? 168 : (onPoster ? 124 : 206),
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: items.length > 12 ? 12 : items.length,
            itemBuilder: (context, i) => overlay
                ? _poster(items[i], onPoster: true, width: 84)
                : onPoster
                    ? _landscapePoster(items[i])
                    : _poster(items[i]),
          ),
        ),
      ],
    );
  }

  /// R154：全屏海报上每周趋势的横版卡（设计图 A）——
  /// 用 backdrop 横幅图（heroPic，卡片尺寸降到 w780），
  /// 无 backdrop 回落竖版海报裁切；白字片名在卡下，
  /// 点按与栏目卡一致带片名进搜索。
  Widget _landscapePoster(VideoItem item) {
    var pic = item.heroPic.isNotEmpty ? item.heroPic : item.pic;
    pic = pic.replaceFirst('/w1280/', '/w780/');
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _onCoverTap(item),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: SizedBox(
          width: 168,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(
                width: 168,
                height: 94,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    color: const Color(0xFF2A2A33),
                    child: pic.isNotEmpty
                        ? CachedCoverImage(
                            url: pic,
                            fit: BoxFit.cover,
                            headers: picHeadersFor(pic),
                            placeholder: const Center(
                                child: Icon(Icons.movie_rounded,
                                    color: Colors.white54, size: 28)),
                            errorBuilder: (_, Object e) {
                              AppLogger.instance.error(
                                '[douban-poster] 每周趋势横版卡加载失败 host=${Uri.tryParse(pic)?.host ?? '?'} error=$e',
                                screen: '首页',
                                operation: 'poster',
                              );
                              return const Center(
                                  child: Icon(Icons.movie_rounded,
                                      color: Colors.white54, size: 28));
                            })
                        : const Center(
                            child: Icon(Icons.movie_rounded,
                                color: Colors.white54, size: 28)),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      shadows: [
                        Shadow(
                            color: Color(0x99000000),
                            blurRadius: 8,
                            offset: Offset(0, 1)),
                      ])),
            ],
          ),
        ),
      ),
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

  Widget _poster(VideoItem item,
      {bool onPoster = false, double width = 104}) {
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
          width: width,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(
                width: width,
                height: width * 1.5,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    color: context.surface,
                    child: item.pic.isNotEmpty
                        // R79：磁盘缓存封面——冷启动先显缓存图
                        // 不等网络；headers/占位/圆角（外层
                        // ClipRRect）/失败日志与旧版一致。
                        ? CachedCoverImage(
                            url: item.pic,
                            fit: BoxFit.cover,
                            headers: picHeadersFor(item.pic),
                            placeholder: Center(
                                child: Icon(Icons.movie_rounded,
                                    color: context.text3, size: 28)),
                            // R38 F4：失败只记 host + 错误对象（不记完整 URL，
                            // 避免把带参地址写进日志）；可见兜底不变，仍是灰图标。
                            errorBuilder: (_, Object e) {
                              AppLogger.instance.error(
                                '[douban-poster] 首页栏目卡片加载失败 host=${Uri.tryParse(item.pic)?.host ?? '?'} error=$e',
                                screen: '首页',
                                operation: 'poster',
                              );
                              return Center(
                                  child: Icon(Icons.movie_rounded,
                                      color: context.text3, size: 28));
                            })
                        : Center(
                            child: Icon(Icons.movie_rounded,
                                color: context.text3, size: 28)),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: onPoster ? Colors.white : context.text1,
                      fontSize: 14,
                      shadows: onPoster
                          ? const [
                              Shadow(
                                  color: Color(0x99000000),
                                  blurRadius: 8,
                                  offset: Offset(0, 1)),
                            ]
                          : null)),
              // R34 §九.2：年份行——TMDB 条目有真实年份（release_date /
              // first_air_date），显示在标题下方；豆瓣/缓存无年份时不渲染。
              if (item.year.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(item.year,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: onPoster
                            ? Colors.white70
                            : context.text3,
                        fontSize: 13)),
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

/// R67：「切换平台」底弹（点右胶囊（首页平台：TMDB / 豆瓣|首页）
/// 开，对标 biecuile 视频
/// ~/workspace/catflix-r64/video/biecuile-tmdb.mp4 与拼图
/// ~/workspace/catflix-r66/biecuile-contact.jpg；实现从 R64 取回）。
/// 左胶囊（当前源）开「切换资源」，不进本弹（R69 拆分，R68 两枚
/// 同入口是错的，见包内 R69-修改说明.md）。
///
/// 帧核对：
/// - 入口是右胶囊（首页平台：TMDB / 豆瓣|首页），点开后 hero 仍露
///   在弹层上方，弹层黑底、上圆角、顶部拖拽把手；R66 把点按改成
///   直接切换、删掉本弹层是错的，R67 恢复；R68 又把左胶囊也接进
///   本弹是错的，R69 拆回（左胶囊开「切换资源」）。
/// - 标题「切换平台」+ 右侧一排圆形图标钮 + X；行 = 平台名，
///   当前平台右侧粉色 ✓；TMDB 行带副文案「趋势、电影与剧集推荐」；
///   列表可滚动。点行即切换并关弹层。
///
/// 诚实映射（CatFlix 无对应物的不造假）：
/// - 「自定义组件」卡片省略：CatFlix 没有组件首页功能，放上来
///   就是死卡片。标题旁的 ◎ 图标省略：帧里功能未知，见
///   source_switch_sheet.dart 头注释同一口径（不放死按钮）；
///   ⇄ 在 R70 起用作进「切换资源」的圆钮（与既有列表图标同一
///   入口，只换图标、避免与九宫格切换的列表图标重样）。
/// - 「配置中心」行（R72）：常驻功能行，点按开 ConfigPage——当前源
///   自带的配置页（豆儿源截图实证：登录/设置/同步/备份 Tab + 网盘
///   Tab + 扫码二维码 + 复制/入库，源服务端自己的网页）。App 不画
///   任何配置项，只负责打开它。R70 把它省略是错的（用户原话：配置页
///   是源的配置页，不是我们自己软件的）。
/// - 「我的网盘」行省略：CatFlix 没有网盘浏览/播放后端。
/// - 「日期:20261208」行省略：biecuile 内含义不明的日期行，
///   CatFlix 无对应物，不画假行。
/// - 平台行 = 首页数据源（TMDB / 豆瓣|首页）+ 当前订阅内站点
///   （Store.sites，真清单）。站点名按 biecuile 样式带
///   「X」分类角标（如「盘」玩偶）+ 右侧 PY/JS 类型角标。
/// - ✓ 只打在当前首页数据源行：CatFlix 没有「当前激活站点」
///   这一状态（站点只是搜索池，见 Store.sites），不在站点行
///   伪造激活态。点 TMDB/豆瓣行走既有 _switchSource 全链。
/// - 站点行点按按形态路由（R76，判定见 Site.kind）：直播站
///   进直播页拉频道（蜘蛛 home/category），普通/音乐站进
///   该站作用域搜索（SearchPage.initialSiteKey，左栏预选
///   该站、该站强制入池），不再落到与点的站无关的通用
///   搜索页（R75 真机视频/日志实证的旧行为）。
/// - 例外（R72）：配置站不进搜索页——ConfigPage.isConfigSite
///   命中的站点行点按开 ConfigPage（源自带配置页）；直播/
///   音乐判定在配置判定之前，searchable=0 的浏览型直播/
///   音乐站不被误送配置页。
/// - 无站点时行内明示原因（HTML 源：无站点清单；其余：未部署），
///   不留白、不编造站点。
/// R70：列表/九宫格切换（视频1 f040：标题栏 ▦ 图标粉底激活态，
/// 弹内 TMDB 分组卡 + 两列站点卡片）。九宫格卡片 = 当前源真实
/// 站点（Store.sites，源内顺序，与列表同序），只画真实存在的站：
/// 视频里的 日期:20261208 / 我的|网盘只是源内站点名，有则以站点
/// 卡片出现（点按进搜索，与其它站点卡同款），无则不画；「配置|中心」
/// 这类源内配置站点名点按改开 ConfigPage（源自带配置页），不进空
/// 搜索页（R72，见 onSelectSite 拦截）。「自定义组件」卡片与 ⇄ /
/// ◎ 图标仍省略（无后端/功能未知）。豆瓣|首页格点按切豆瓣首页源
/// （TMDB 分组头点按切 TMDB），其余格点按进搜索。常驻「配置中心」
/// 行在列表与九宫格顶部都有（R72）。排布偏好 SharedPreferences 持久化
/// （键 r70_platform_sheet_grid，默认列表）。
class _PlatformSheet extends StatefulWidget {
  const _PlatformSheet({
    required this.store,
    required this.homeSource,
    required this.onSelectHomeSource,
    required this.onOpenSourceSwitch,
    required this.onOpenConfig,
    required this.onSelectSite,
    required this.onOpenMusicEntry,
  });

  final Store store;

  /// 当前首页数据源（'tmdb' / 'douban'），✓ 的唯一依据。
  final String homeSource;
  final void Function(String value) onSelectHomeSource;

  /// 标题栏列表图标：进订阅级「切换资源」弹层（既有实现）。
  final VoidCallback onOpenSourceSwitch;

  /// R72：常驻「配置中心」行：开 ConfigPage（当前源自带的配置页，
  /// 不是 App 自己设计的配置中心）。
  final VoidCallback onOpenConfig;

  /// 站点行点按：按形态路由（R76，见 onSelectSite 实现）。
  final void Function(Site site) onSelectSite;

  /// R85：独立网页音乐资源行点按（打开保活音乐页）。
  final void Function(SubscriptionEntry entry) onOpenMusicEntry;

  @override
  State<_PlatformSheet> createState() => _PlatformSheetState();
}

class _PlatformSheetState extends State<_PlatformSheet> {
  String _nameQuery = '';
  bool _searchOpen = false;
  final TextEditingController _searchController = TextEditingController();

  /// R70：列表/九宫格排布偏好（SharedPreferences 持久化，
  /// 默认列表 = R69 既有形态；切九宫格后下次打开仍是九宫格）。
  static const String _kGridLayoutKey = 'r70_platform_sheet_grid';
  bool _grid = false;

  /// R85：已登记的独立网页音乐资源（持久化读入，自动登记
  /// 后经 revision 刷新）。
  List<SubscriptionEntry> _musicEntries = const <SubscriptionEntry>[];

  @override
  void initState() {
    super.initState();
    MusicResources.revision.addListener(_onMusicResourcesChanged);
    // R85：打开平台表即扫当前源站点自动登记音乐资源
    // （登记完 revision 通知本表刷新出音乐行）。
    unawaited(MusicResources.registerFromSites(widget.store.sites)
        .then((_) => _loadMusicEntries()));
    unawaited(_loadMusicEntries());
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      final saved = prefs.getBool(_kGridLayoutKey);
      if (saved != null && saved != _grid) {
        setState(() => _grid = saved);
      }
    });
  }

  @override
  void dispose() {
    MusicResources.revision.removeListener(_onMusicResourcesChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onMusicResourcesChanged() {
    unawaited(_loadMusicEntries());
  }

  Future<void> _loadMusicEntries() async {
    final entries = await MusicResources.loadEntries();
    if (!mounted) return;
    setState(() => _musicEntries = entries);
  }

  /// R85：名称筛选后的音乐资源（搜「音乐」也能找到）。
  List<SubscriptionEntry> get _visibleMusicEntries {
    final q = _nameQuery.toLowerCase();
    if (q.isEmpty) return _musicEntries;
    return _musicEntries
        .where((e) =>
            e.name.toLowerCase().contains(q) || '音乐'.contains(q))
        .toList();
  }

  /// R70：切换排布并持久化（stage 日志记切换结果，不记站点名）。
  Future<void> _toggleLayout() async {
    final next = !_grid;
    setState(() => _grid = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kGridLayoutKey, next);
    AppLogger.instance.info(
      '[stage=home-platform-layout] grid=$next',
      screen: '首页',
      operation: 'home-platform-sheet',
    );
  }

  /// R81：可直达的网页站（type=7 且源下发了 homeUrl，如
  /// Apple Music / Audio Book）：平台表里置顶到站点区最前
  /// 并带「网页」标识，用户一眼找到（用户原话：TMDB 胶囊
  /// 二级菜单里适配源里面的 Apple Music）。homeUrl 缺失的
  /// type=7 无直达入口，不置顶不冒充，仍走既有路由。
  static bool _isWebpageEntry(Site site) =>
      site.isWebpage && site.homeUrl.trim().isNotEmpty;

  List<Site> get _visibleSites {
    final sites = widget.store.sites;
    final q = _nameQuery.toLowerCase();
    final filtered = q.isEmpty
        ? sites
        : sites
            .where((s) =>
                s.name.toLowerCase().contains(q) ||
                s.displayName.toLowerCase().contains(q) ||
                // 搜「网页」也能找到网页站（标识即入口名）。
                (_isWebpageEntry(s) && '网页'.contains(q)))
            .toList();
    // R85：已登记为独立音乐资源的外部网页站不再以源内站
    // 形态重复显示（同一 URL 只出音乐资源行）；本地
    // homeUrl 站未登记，仍按源内站显示。
    final musicKeys =
        _musicEntries.map((e) => MusicResources.urlKey(e.address)).toSet();
    final deduped = filtered
        .where((s) =>
            !(_isWebpageEntry(s) &&
                musicKeys.contains(MusicResources.urlKey(s.homeUrl))))
        .toList();
    // R81：网页站稳定置顶（组内保持源内顺序，其余站点
    // 相对顺序不变）；列表与九宫格共用本清单，两处一致。
    return <Site>[
      ...deduped.where(_isWebpageEntry),
      ...deduped.where((s) => !_isWebpageEntry(s)),
    ];
  }

  /// R72：常驻「配置中心」行是否显示：与站点同受名称筛选（搜
  /// 「配置」才出现；无查询时常驻）。
  bool get _showConfigRow =>
      _nameQuery.isEmpty || '配置中心'.contains(_nameQuery);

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
              color: context.text3,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        _buildHeader(),
        if (_searchOpen) _buildSearchField(),
        Expanded(child: _grid ? _buildGrid() : _buildList()),
      ],
    );
  }

  /// 标题行：大标题「切换平台」+ 切换圆钮（进切换资源，⇄ 图标，
  /// 对标视频 f040 标题栏首枚图标）+
  /// R70 九宫格切换圆钮（九宫格态粉底白字，对标视频 f040 的 ▦
  /// 激活态；列表态与其它圆钮同款）+ 搜索圆钮（按名称筛站点）
  /// + X 圆钮（对标帧；◎ 省略，原因见本文件头注释）。
  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 16, 4),
      child: Row(
        children: [
          const Text('切换平台',
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
          const Spacer(),
          _headerCircleButton(
            icon: Icons.swap_horiz,
            iconColor: AppTheme.pink,
            tooltip: '切换资源',
            onTap: widget.onOpenSourceSwitch,
          ),
          const SizedBox(width: 10),
          _headerCircleButton(
            icon: _grid ? Icons.grid_view : Icons.format_list_bulleted,
            iconColor: _grid ? Colors.white : AppTheme.pink,
            active: _grid,
            tooltip: '列表/九宫格切换',
            onTap: _toggleLayout,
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
            iconColor: context.text1,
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
    bool active = false,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: active
              ? AppTheme.pink
              : (context.isDark
                  ? Colors.white.withOpacity(0.1)
                  : context.chip),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, size: 20, color: iconColor),
      ),
    );
  }

  /// R70 九宫格（对标视频1 f040）：外层一块圆角深色面板；
  /// 顶部 TMDB 分组头（副文案「趋势、电影与剧集推荐」，当前
  /// 首页源是 TMDB 时右侧粉色 ✓，点按切 TMDB）；下方两列
  /// 站点卡片（源内顺序，与列表同序；卡片只画当前源真实存在
  /// 的站，见本文件头 R70 注释）。豆瓣|首页格点按切豆瓣首页源
  /// （当前是豆瓣时右侧粉色 ✓）；其余格点按进搜索页（与列表
  /// 站点行同款回调）。搜索过滤时卡片同步过滤；当前源无站点
  /// 时与列表同一句诚实空态。
  Widget _buildGrid() {
    final sites = _visibleSites;
    final allSites = widget.store.sites;
    // 当前源没有「豆瓣|首页」站点时，首格仍给豆瓣首页源入口
    // （它是真实的首页数据源选项，与 TMDB 分组头同类，不是
    // 编造的站点；搜索过滤时按名匹配才出现）。
    final hasDoubanSite =
        sites.any((s) => s.displayName == '豆瓣|首页');
    final showDoubanCell = !hasDoubanSite &&
        (_nameQuery.isEmpty ||
            '豆瓣|首页'.toLowerCase().contains(_nameQuery.toLowerCase()));
    final itemCount = sites.length + (showDoubanCell ? 1 : 0);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      decoration: BoxDecoration(
        color: context.surface,
        borderRadius: BorderRadius.circular(20),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        // R72：无站点/筛空的空态里「配置中心」行也保留（与列表同款，
        // 不因空态消失）；点按同样开 ConfigPage。
        child: allSites.isEmpty
            ? ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                children: [
                  if (_showConfigRow) ...[
                    _buildConfigRow(),
                    const SizedBox(height: 12),
                  ],
                  for (final entry in _visibleMusicEntries) ...[
                    _buildMusicRow(entry),
                    const SizedBox(height: 12),
                  ],
                  _buildNoSitesRow(),
                ],
              )
            : sites.isEmpty && !showDoubanCell
                ? ListView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                    children: [
                      if (_showConfigRow) ...[
                        _buildConfigRow(),
                        const SizedBox(height: 12),
                      ],
                      for (final entry in _visibleMusicEntries) ...[
                        _buildMusicRow(entry),
                        const SizedBox(height: 12),
                      ],
                      if (_visibleMusicEntries.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 14),
                          child: Text('没有符合条件的站点',
                              style:
                                  TextStyle(color: context.text2, fontSize: 14)),
                        ),
                    ],
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                    children: [
                      // R72：九宫格顶部同样常驻「配置中心」行（与列表同款）。
                      if (_showConfigRow) ...[
                        _buildConfigRow(),
                        const SizedBox(height: 12),
                      ],
                      // R85：独立网页音乐资源行（粉色音符，
                      // 与列表同款，保活中标识）。
                      for (final entry in _visibleMusicEntries) ...[
                        _buildMusicRow(entry),
                        const SizedBox(height: 12),
                      ],
                      _buildGridGroupHeader(),
                      const SizedBox(height: 12),
                      GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          mainAxisSpacing: 10,
                          crossAxisSpacing: 10,
                          // 对标 f040 卡片：约 170×52pt。
                          childAspectRatio: 3.3,
                        ),
                        itemCount: itemCount,
                        itemBuilder: (_, i) {
                          if (showDoubanCell && i == 0) {
                            return _buildGridDoubanCell();
                          }
                          final site =
                              sites[i - (showDoubanCell ? 1 : 0)];
                          if (site.displayName == '豆瓣|首页') {
                            // R77：真站点格显示源自带全名（保留「荐」等前缀）。
                            return _buildGridDoubanCell(site: site);
                          }
                          return _buildGridSiteCell(site);
                        },
                      ),
                    ],
                  ),
      ),
    );
  }

  /// 九宫格 TMDB 分组头：TMDB + 副文案 + 当前源 ✓；点按切 TMDB。
  Widget _buildGridGroupHeader() {
    final active = widget.homeSource == 'tmdb';
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => widget.onSelectHomeSource('tmdb'),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('TMDB',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 3),
                    Text('趋势、电影与剧集推荐',
                        style: TextStyle(fontSize: 13, color: context.text2),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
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

  /// R81：该网页站是否正是当前保活会话（同源同 siteKey）：
  /// 平台表标识随之变「保活中」，点按回同一页不重载。
  bool _isKeepAliveSite(Site site) {
    final keepAlive = MusicKeepAlive.instance;
    return keepAlive.hasSession &&
        keepAlive.siteKey == site.key &&
        keepAlive.sourceId == widget.store.activeSourceId;
  }

  /// R81：网页站标识小徽标（列表行/九宫格共用）：常态
  /// 「网页」，保活中「保活中」粉底，与 JS/PY 类型角标区分。
  Widget _webpageBadge(Site site) {
    final active = _isKeepAliveSite(site);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: active ? AppTheme.pink : context.chip,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(active ? '保活中' : '网页',
          style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              color: active ? Colors.white : AppTheme.pink)),
    );
  }

  /// 九宫格站点卡：深色圆角卡 + 站名（源内真实站点才有卡）。
  /// R81：网页站卡名下加一行「网页 · 返回不中断」并随保活
  /// 状态刷新（AnimatedBuilder 只包网页卡，普通卡不变）。
  Widget _buildGridSiteCell(Site site) {
    if (_isWebpageEntry(site)) {
      return AnimatedBuilder(
        animation: MusicKeepAlive.instance,
        builder: (_, __) => _buildGridSiteCellContent(site),
      );
    }
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => widget.onSelectSite(site),
        child: Container(
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: context.chip,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            // R77：九宫格原用 displayName 剥掉了「盘/直」等
            // 源自带前缀（真机帧平台表只剩核心名），改全名。
            site.fullName,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }

  /// R81：九宫格网页卡内容（站名原名 + 网页/保活中副行，
  /// 供 AnimatedBuilder 随保活状态重建）。
  Widget _buildGridSiteCellContent(Site site) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => widget.onSelectSite(site),
        child: Container(
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: context.chip,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Text(
                site.fullName,
                style: const TextStyle(
                    fontSize: 15, fontWeight: FontWeight.bold),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 2),
              Text(
                _isKeepAliveSite(site)
                    ? (_isAppleMusicEntryName(site.fullName)
                        ? '保活中 · 点按打开播放页'
                        : '保活中 · 点按回到页面')
                    : (_isAppleMusicEntryName(site.fullName)
                        ? '点按打开播放页'
                        : '网页 · 返回不中断播放'),
                style:
                    const TextStyle(fontSize: 11, color: AppTheme.pink),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 九宫格豆瓣|首页格：点按切豆瓣首页源；当前是豆瓣时右侧粉色 ✓。
  Widget _buildGridDoubanCell({Site? site}) {
    final active = widget.homeSource == 'douban';
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => widget.onSelectHomeSource('douban'),
        child: Container(
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: context.chip,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  // R77：有真站点时显示其全名（含前缀），无站点
                  // 时的合成入口格才用固定文案。
                  site?.fullName ?? '豆瓣|首页',
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (active)
                const Icon(Icons.check, size: 20, color: AppTheme.pink),
            ],
          ),
        ),
      ),
    );
  }

  /// R72：常驻「配置中心」行（列表与九宫格共用）：设置图标 +
  /// 「配置中心」+ 副文案「打开当前源自带的配置页」+ 右箭头；点按
  /// 开 ConfigPage（源自带页面，网盘登录在其中完成）。深色芯片底，
  /// 与站点行区分开。不画任何配置项。
  Widget _buildConfigRow() {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: widget.onOpenConfig,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: context.chip,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: AppTheme.pink,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: const Icon(Icons.settings_rounded,
                    color: Colors.white, size: 19),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('配置中心',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 3),
                    Text('打开当前源自带的配置页',
                        style: TextStyle(fontSize: 13, color: context.text2),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, size: 22, color: context.text2),
            ],
          ),
        ),
      ),
    );
  }

  /// R85：独立网页音乐资源行（列表/九宫格共用）：粉色音符
  /// + 名称原名 + 副行（保活中/网页音乐 · 返回后继续播放）
  /// + 音乐/保活中徽标；点按打开保活页，不换猫源。
  Widget _buildMusicRow(SubscriptionEntry entry) {
    return AnimatedBuilder(
      animation: MusicKeepAlive.instance,
      builder: (_, __) {
        final active = MusicResources.isPlayingEntry(entry);
        return Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => widget.onOpenMusicEntry(entry),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: context.chip,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: AppTheme.pink,
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: const Icon(Icons.music_note,
                        color: Colors.white, size: 19),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(entry.name,
                            style: const TextStyle(
                                fontSize: 16, fontWeight: FontWeight.bold),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        const SizedBox(height: 3),
                        Text(
                          active
                              ? (_isAppleMusicEntryName(entry.name)
                                  ? '保活中 · 点按打开播放页'
                                  : '保活中 · 点按回到页面')
                              : (_isAppleMusicEntryName(entry.name)
                                  ? '点按打开播放页 · 选歌在网页内'
                                  : '网页音乐 · 返回后继续播放'),
                          style: TextStyle(
                              fontSize: 13, color: context.text2),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: active ? AppTheme.pink : context.chip,
                      borderRadius: BorderRadius.circular(8),
                      border: active
                          ? null
                          : Border.all(
                              color: AppTheme.pink.withOpacity(0.5)),
                    ),
                    child: Text(active ? '保活中' : '音乐',
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: active ? Colors.white : AppTheme.pink)),
                  ),
                ],
              ),
            ),
          ),
        );
      },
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
          fillColor: context.chip,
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
  /// R72：行 = TMDB + 豆瓣|首页 + 配置中心（常驻功能行）+ 站点行。
  Widget _buildList() {
    final sites = _visibleSites;
    final allSites = widget.store.sites;
    // 行 = TMDB + 豆瓣|首页 + 配置中心 + 音乐资源行 + 站点行
    // （无站点/筛后无结果时各 1 行说明）。
    final musicEntries = _visibleMusicEntries;
    final siteRows =
        allSites.isEmpty ? 1 : (sites.isEmpty ? 1 : sites.length);
    final configOffset = _showConfigRow ? 1 : 0;
    final rowCount = 2 + configOffset + musicEntries.length + siteRows;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      decoration: BoxDecoration(
        color: context.surface,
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
            color: context.hairline,
            indent: 16,
            endIndent: 16,
          ),
          itemBuilder: (_, i) {
            if (i == 0) return _buildHomeSourceRow('tmdb');
            if (i == 1) return _buildHomeSourceRow('douban');
            if (configOffset == 1 && i == 2) return _buildConfigRow();
            final musicIndex = i - 2 - configOffset;
            if (musicIndex >= 0 && musicIndex < musicEntries.length) {
              return _buildMusicRow(musicEntries[musicIndex]);
            }
            if (allSites.isEmpty) return _buildNoSitesRow();
            if (sites.isEmpty) {
              return Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 14),
                child: Text('没有符合条件的站点',
                    style: TextStyle(color: context.text2, fontSize: 14)),
              );
            }
            return _buildSiteRow(
                sites[i - 2 - configOffset - musicEntries.length]);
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
                      Text('趋势、电影与剧集推荐',
                          style: TextStyle(fontSize: 13, color: context.text2),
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
        style: TextStyle(color: context.text2, fontSize: 14),
      ),
    );
  }

  /// 站点行（对标帧 b021）：名含「X」分类角标（如「盘」玩偶），
  /// 右侧 PY/JS 类型角标；无激活态，不画 ✓（见本文件头注释）。
  /// R81：网页站行置顶（见 _visibleSites），站名下加副行
  /// 「网页入口 · 返回后继续播放」、右侧徽标改「网页/保活中」
  /// 并随保活状态刷新；点按直达 homeUrl 保活页。普通站不变。
  Widget _buildSiteRow(Site site) {
    if (_isWebpageEntry(site)) {
      return AnimatedBuilder(
        animation: MusicKeepAlive.instance,
        builder: (_, __) => _buildWebpageSiteRow(site),
      );
    }
    // R77：直接显示源自带全名（旧版剥前缀再拼回，源名带
    // 空格等写法会被改样；全名原样最贴 biecuile）。
    final name = site.fullName;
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
                  color: context.chip,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(site.kindLabel,
                    style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: context.text2)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// R81：列表网页站行（站名原名 + 副行 + 网页/保活中徽标）。
  Widget _buildWebpageSiteRow(Site site) {
    final active = _isKeepAliveSite(site);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => widget.onSelectSite(site),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: AppTheme.pink,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: const Icon(Icons.music_note,
                    color: Colors.white, size: 19),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(site.fullName,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 3),
                    Text(
                      active
                          ? (_isAppleMusicEntryName(site.fullName)
                              ? '保活中 · 点按打开播放页'
                              : '保活中 · 点按回到页面')
                          : (_isAppleMusicEntryName(site.fullName)
                              ? '点按打开播放页 · 选歌在网页内'
                              : '网页入口 · 返回后继续播放'),
                      style: TextStyle(
                          fontSize: 13, color: context.text2),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _webpageBadge(site),
            ],
          ),
        ),
      ),
    );
  }
}
