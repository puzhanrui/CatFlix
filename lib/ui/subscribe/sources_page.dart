import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/app_toast.dart';
import '../../core/config/app_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../data/live_registry.dart';
import '../../data/local_source_importer.dart';
import '../../data/local_source_store.dart';
import '../../data/match_collector.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import 'add_html_source_sheet.dart';
import 'source_swapper.dart';
import '../../engine/python_service_source.dart';
import '../music/music_home_page.dart';
import '../music/lx_runtime.dart';
import '../music/music_keepalive.dart';
import '../music/music_resources.dart';
import '../../engine/runtime.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import 'subscription_page.dart';

/// R31：资源页卡片排序方式（工具栏排序菜单）。
enum _SourceSort { original, name, latency }

/// 源管理页（Y01-Y05）：列表 / 添加 / 重命名 / 删除 / 切换（换源）/ 缓存清除 / 配置入口。
///
/// R30：本页即「资源」Tab 本体（此前资源 Tab 误挂 MatchResourcesPage，
/// 见 main_shell.dart 的 R30 说明）。新增当前源站点总览（biecuile
/// 「搜索哪些资源」面板的口径：站点总数 / 可搜索数 + 分组站点列表），
/// 站点数据直接读全局 Store（换源成功后由 sourceChanged 自动刷新）。
///
/// R31：视觉全面对齐 biecuile 资源页（用户视频 f026/f028）：页头
/// 大标题 + 胶囊工具栏、类型筛选胶囊、双列源卡片网格（类型图标 /
/// 延迟 / 日期 / 站点计数，激活卡蓝色描边）、站点总览收成胶囊下
/// 的可折叠细条、添加改为 f028 式底部弹层。本轮只动呈现与卡片
/// 数据（测速/计数/添加时间，见 SubscriptionEntry 的 R31 字段），
/// _swapTo 换源全链与 R30 行为保持不变。脚本缓存 / 配置中心 /
/// 日志入口已由设置页（SettingsTabPage）承载，本页不再重复列出。
class SourcesPage extends StatefulWidget {
  const SourcesPage({super.key, this.store, this.appBarTitle = '资源'});

  final Store? store;

  /// R30：Tab 场景标题。资源 Tab 传默认「资源」；旧的「订阅与源」标题
  /// 与 Tab 名不符正是用户困惑来源之一，不再使用。
  final String appBarTitle;

  @override
  State<SourcesPage> createState() => _SourcesPageState();
}

class _SourcesPageState extends State<SourcesPage> {
  SubscriptionManager? _subscriptions;
  late final SourceSwapper _swapper;

  /// R49：本地导入进行中锁（选择器打开到注册完成）。防连点
  /// 叠弹选择器/原生 busy 报错；重复点只记日志不静默吞。
  bool _importing = false;

  /// R81 非模态换源：本页不再持有换源锁/遮罩状态，正在切换与
  /// 排队中的条目、阶段文案全部读 [SourceSwapper] 的跨页静态
  /// 状态（切 tab 本页即重建，本地状态必然丢失；静态状态保证
  /// 切回来卡内转圈/阶段文案/排队标记仍在）。换源中页面照常
  /// 滚动、点其它卡（排队/覆盖/取消，见 SourceSwapper 类注释）、
  /// 开菜单、切 tab。
  String? get _swappingId => SourceSwapper.runningEntryId;
  String? get _queuedId => SourceSwapper.queuedEntryId;

  /// R31 呈现状态：类型筛选（null=全部）、名称搜索、排序方式、
  /// 站点总览展开、正在测速的条目集合、打开页自动测速只跑一次。
  SubscriptionKind? _typeFilter;
  String _nameQuery = '';
  bool _searchOpen = false;
  final TextEditingController _searchController = TextEditingController();
  _SourceSort _sort = _SourceSort.original;
  bool _overviewExpanded = false;
  final Set<String> _probing = <String>{};
  bool _autoProbed = false;

  /// R46：批量测速进度（视频 1:44 工具栏「16/57」口径）。
  /// _probeTotal 为 0 = 无批量测速在跑，工具栏不显示计数；
  /// 单卡测速/添加后测速不计入。
  int _probeTotal = 0;
  int _probeDone = 0;

  /// R32：卡片「…」菜单的落点（GestureDetector onTapDown 记录，
  /// showMenu 锚在该点弹出；菜单项与 R31 的 PopupMenuButton 一致）。
  Offset? _menuTapPosition;

  /// R43：长按拖拽排序状态（对标参考视频：长按浮起、其它卡动画
  /// 让位、松手落位）。[_dragOrder] 是拖动中的预览顺序（条目 id），
  /// 只驱动网格排位、不写盘；松手时卡中心落在网格内才经
  /// SubscriptionManager.reorderEntries 写盘，拖出网格松手直接
  /// 丢弃预览恢复 [_dragOriginalOrder]。[_dragGrabOffset] 是按下点
  /// 在卡内的偏移，用于把指针位置换算成浮起卡的中心来算目标格。
  String? _draggingId;
  List<String>? _dragOrder;
  List<String>? _dragOriginalOrder;
  Offset _dragGrabOffset = Offset.zero;
  final GlobalKey _gridKey = GlobalKey();

  /// R43：可拖条件——默认顺序 + 全部类型 + 无名称搜索时可见顺序
  /// 与 entries 顺序完全一致，落位映射无歧义；其余状态长按只提示
  /// 不进拖动（见 [_buildGridCell]）。R81：换源中照常可拖排序
  /// （条目按 id 标记 active，顺序变化不影响进行中的换源）。
  bool get _reorderEnabled =>
      _sort == _SourceSort.original && _typeFilter == null && _nameQuery.isEmpty;

  /// R30：站点总览的数据源。优先用壳层注入的 Store（与 MainShell 同一
  /// 实例）；未注入时回落 AppRuntime 的全局实例（main() 已 inject，
  /// 两者本就是同一个对象）。
  Store? _store;

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? AppRuntime.instance.store;
    _swapper = SourceSwapper(store: _store);
    _store?.addListener(_onStoreChanged);
    // R81：换源状态（进入/阶段/排队/取消/完成）变化时重画卡内进度。
    SourceSwapper.swapStateRevision.addListener(_onSwapStateChanged);
    // R85：音乐保活状态（卡片「保活中」标识）与自动登记
    // （新音乐资源出现）变化时刷新。
    MusicKeepAlive.instance.addListener(_onMusicChanged);
    MusicResources.revision.addListener(_onMusicResourcesChanged);
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      setState(() => _subscriptions = SubscriptionManager(prefs));
      // R85：进资源页也扫一遍当前源站点自动登记音乐资源
      // （与 MainShell 的 Store 监听同一入口，URL 去重）。
      final sites = _store?.sites ?? const <Site>[];
      if (sites.isNotEmpty) {
        unawaited(MusicResources.registerFromSites(sites));
      }
      // R31：条目就绪后自动测速一次（biecuile 卡片带延迟值），
      // 并发后台进行，不阻塞页面。
      _maybeAutoProbe();
    });
  }

  @override
  void dispose() {
    _store?.removeListener(_onStoreChanged);
    SourceSwapper.swapStateRevision.removeListener(_onSwapStateChanged);
    MusicKeepAlive.instance.removeListener(_onMusicChanged);
    MusicResources.revision.removeListener(_onMusicResourcesChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onSwapStateChanged() {
    if (mounted) setState(() {});
  }

  /// 换源成功 → sourceChanged → Store.setSites/notifyListeners → 总览刷新。
  void _onStoreChanged() {
    if (mounted) setState(() {});
    // R85：自动登记可能刚加了音乐资源（MainShell 监听同一
    // Store 事件异步登记），重读持久化条目同步本页实例。
    unawaited(_reloadEntries());
  }

  void _onMusicChanged() {
    if (mounted) setState(() {});
  }

  void _onMusicResourcesChanged() {
    unawaited(_reloadEntries());
  }

  /// R85：重读持久化订阅条目（自动登记/其它页增删后同步
  /// 本页 manager 实例）。签名相同不换实例，避免无谓重建
  /// 与测速回填竞态。
  Future<void> _reloadEntries() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    final fresh = SubscriptionManager(prefs);
    String sig(List<SubscriptionEntry> list) =>
        list.map((e) => '${e.id}|${e.name}|${e.address}|${e.kind}').join(';');
    if (_subscriptions == null ||
        sig(fresh.entries) != sig(_subscriptions!.entries)) {
      setState(() => _subscriptions = fresh);
    }
  }

  /// R46：打开添加表单 sheet（地址 / 粘贴两种模式，见
  /// subscription_page.dart）。添加成功后刷新列表、弹成功提示，
  /// 并立刻对新条目测速——卡片一出现就带真实延迟，不停在「未检测」
  /// 等下次进页（视频里添加后列表直接带延迟/日期）。
  Future<void> _openAdd({required bool pasteMode}) async {
    final manager = _subscriptions;
    if (manager == null) return;
    final added = await showAddSourceSheet(
      context,
      manager: manager,
      pasteMode: pasteMode,
    );
    if (added == null || added.isEmpty || !mounted) return;
    // 新卡必须立刻可见：清掉可能把它挡住的类型筛选与名称搜索
    // （排序不影响可见性，保留用户选择）。
    setState(() {
      _typeFilter = null;
      _nameQuery = '';
      _searchController.clear();
    });
    showAppToast(
      context,
      added.length == 1
          ? '已添加「${added.first.name}」，点卡片即可换源'
          : '已添加 ${added.length} 条资源',
    );
    for (final entry in added) {
      unawaited(_probeLatency(entry));
    }
  }

  /// R31：卡片/菜单的换源入口包装，换源本体是 [SourceSwapper.swap]。
  /// R81 非模态：本包装不再置任何页面锁——换源中点别的卡走
  /// SourceSwapper 的队列语义（排队/后点覆盖/再点排队卡取消/
  /// 点正在切换卡忽略），页面滚动、菜单、切 tab 全部照常；
  /// 卡内转圈与阶段文案读 SourceSwapper 静态状态。
  /// R63：[force] = 编辑当前源地址后强制按新地址重新激活
  /// （跳过下方「点当前源不做事」）；[switchToMedia] 编辑
  /// 场景传 false，保存后停留在资源页看结果。返回是否换源
  /// 成功（排队的请求等它真正跑完，取消则为 false），编辑
  /// 失败回滚靠它。
  Future<bool> _startSwap(SubscriptionEntry entry,
      {bool force = false, bool switchToMedia = true}) async {
    // R85：网页音乐独立资源点按 = 打开保活音乐页，不换源、
    // 不动当前猫源（卡片/菜单共用本入口）。
    if (entry.isMusic) {
      MusicResources.openEntry(entry);
      return true;
    }
    // R135：LX 音源点按 = 打开洛雪音源页，不换源。
    if (entry.isLx) {
      unawaited(Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => MusicHomePage(initialEntry: entry)),
      ));
      return true;
    }
    // R41：点当前源卡片不做事（与卡片「当前使用」标记同一真相源
    // Store.activeSourceId；旧版会重跑一次完整换源，白白转圈下载）。
    // R57 例外：当前源是 HTML 时点卡 = 回媒体页看网页整页，
    // 不是无反应。
    // R81 例外：有排队请求时点当前源 = 保持当前源，取消排队
    //（正在跑的那次不可取消，跑完仍会切过去，toast 明说）。
    final storeActiveId = _store?.activeSourceId ?? '';
    if (!force && storeActiveId.isNotEmpty && entry.id == storeActiveId) {
      // HTML 条目须已登记整页态才算「正在看网页」；同址升级
      // 为 HTML 的当前源尚未登记，落到下方换源链登记，
      // 否则点卡只切 tab 却看不到网页。
      if (!entry.isHtml || _store?.activeHtmlEntry?.id == entry.id) {
        final queuedId = _queuedId;
        if (queuedId != null) {
          final cancelled =
              SourceSwapper.cancelQueuedSwap(queuedId, reason: 'keep-current');
          if (cancelled != null && mounted) {
            showAppToast(context, '已取消排队切换到「$cancelled」');
          }
        } else if (SourceSwapper.isSwapRunning && mounted) {
          // 正在跑的换源不可取消，明说而不是无反应。
          showAppToast(context,
              '正在切换到「${SourceSwapper.runningEntryName}」，完成后生效');
        }
        if (entry.isHtml) _store?.setSelectedTab('media');
        return true;
      }
    }
    final ok = await _swapTo(entry);
    // R57：HTML 换源成功直接切到媒体页整页显示网页
    // （普通源保持停留在资源页的既有行为）。
    // R81：排队期间用户可能已切走，本页不在前台就不强行拽回
    // 媒体页（换源标记已由链内提交，回来点卡即可看网页）。
    if (ok && entry.isHtml && switchToMedia && mounted) {
      _store?.setSelectedTab('media');
    }
    return ok;
  }

  /// R31：打开页面自动测速只跑一次（条目加载完成后触发）。
  void _maybeAutoProbe() {
    if (_autoProbed || _subscriptions == null) return;
    _autoProbed = true;
    _probeAll();
  }

  /// R31：对全部条目并发测速（工具栏「全部测速」与自动测速共用），
  /// 单条结果各自回填，不阻塞 UI。
  void _probeAll() {
    final subs = _subscriptions;
    if (subs == null) return;
    // R47：本地源不测速（无网络地址，卡片显示「本地」）。
    final targets = subs.entries
        .where((e) => !e.isLocal && !_probing.contains(e.id))
        .toList();
    if (targets.isEmpty) return;
    setState(() {
      _probeTotal = targets.length;
      _probeDone = 0;
    });
    for (final e in targets) {
      unawaited(_probeLatency(e, countProgress: true));
    }
  }

  /// R31：测速目标 = 条目地址本身的主 URL（与换源的第一个请求
  /// 一致）：md5 源测其 .md5 文件、js 测脚本、py 测 .py、json 测配置。
  String _probeUrlFor(SubscriptionEntry entry) {
    // R57：按 effectiveKind 分发（无后缀 HTML 网页地址
    // classify 会落 json，测速目标仍是网页地址本身）。
    final d = SubscriptionDescriptor.classify(entry.address);
    switch (entry.effectiveKind) {
      case SubscriptionKind.md5:
        return d.md5Url ?? entry.address;
      case SubscriptionKind.js:
        return d.jsUrl ?? entry.address;
      case SubscriptionKind.py:
        return d.pyUrl ?? entry.address;
      case SubscriptionKind.json:
        return d.jsonUrl ?? entry.address;
      case SubscriptionKind.live:
        return d.liveUrl ?? entry.address;
      case SubscriptionKind.html:
        return d.htmlUrl ?? entry.address;
      case SubscriptionKind.music:
        return entry.address;
      case SubscriptionKind.lx:
        // 脚本链接本身（可能带 ?1 之类查询串，原样测）。
        return entry.address;
    }
  }

  /// R31：单个条目测速。只等响应头到达即停表（脚本正文可达数 MB，
  /// 不下载）：拿到任何 HTTP 响应即记耗时（状态码不论，测的是连通
  /// 与响应速度）；异常/超时记失败。结果经 SubscriptionManager
  /// 持久化，重启后仍显示；全程 mounted/disposed 守卫。
  Future<void> _probeLatency(SubscriptionEntry entry,
      {bool countProgress = false}) async {
    // R47：本地源跳过测速（合成 address 不是网络地址）。
    if (entry.isLocal) return;
    if (_probing.contains(entry.id)) return;
    _probing.add(entry.id);
    if (mounted) setState(() {});
    final sw = Stopwatch()..start();
    try {
      final client = http.Client();
      try {
        await client
            .send(http.Request('GET', Uri.parse(_probeUrlFor(entry))))
            .timeout(AppConfig.latencyProbeTimeout);
        sw.stop();
        _subscriptions?.recordLatency(entry.id, sw.elapsedMilliseconds);
      } finally {
        // 不读正文：关 client 即中断连接，响应体随之丢弃。
        client.close();
      }
    } catch (_) {
      sw.stop();
      _subscriptions?.recordLatencyFailure(entry.id);
    } finally {
      _probing.remove(entry.id);
      if (countProgress && _probeTotal > 0) {
        _probeDone++;
        if (_probeDone >= _probeTotal) {
          _probeTotal = 0;
          _probeDone = 0;
        }
      }
      if (mounted) setState(() {});
    }
  }

  /// R46：添加资源方式列表（对齐 biecuile 资源添加视频 0:05 的
  /// sheet：抓手 +「添加资源」标题 + 圆形 ×，分组标题下整块圆角
  /// 卡，行 = 40pt 彩色圆形图标 + 粗体标题 + 灰色副标题 +
  /// chevron）。R47 起第二组「从本地导入」真功能；R50 合并为
  /// 一行「导入文件」单选点选即导入（JS/PY/配置/ZIP 按扩展名
  /// 分流）——多选成套行与 ZIP 独立行已删（R49 真机日志实证
  /// 用户点了多选行，点文件只是勾选还要点「打开」，于是取消）。
  /// 成套 config 改导入后二选一提示。视频里的
  /// Emby/Jellyfin/Kazumi/网络挂载/直播/导入直播列表/
  /// 导入文件夹 CatFlix 无对应引擎，诚实省略、不放死行。
  /// R57：HTML 网页行已真功能（整页显示 + window.fm 桥）。
  Future<void> _showAddSheet() async {
    final dark = context.isDark;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => AddSheetShell(
        title: '添加资源',
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 8),
                child: Text('影视源',
                    style: TextStyle(fontSize: 13, color: context.text2)),
              ),
              Container(
                decoration: BoxDecoration(
                  color: dark
                      ? Colors.white.withValues(alpha: 0.07)
                      : const Color(0xFFF0F0F5),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Column(
                  children: [
                    _buildAddRow(
                      icon: Icons.layers,
                      color: const Color(0xFF2E7CF6),
                      title: 'TVBox 影视源',
                      subtitle: '填配置地址，聚合多个点播平台（.md5 / .js / .py / 直播 .m3u .txt）',
                      onTap: () {
                        Navigator.pop(ctx);
                        unawaited(_openAdd(pasteMode: false));
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 68),
                      child: Divider(
                        height: 0.5,
                        thickness: 0.5,
                        color: dark
                            ? Colors.white.withValues(alpha: 0.08)
                            : Colors.black.withValues(alpha: 0.06),
                      ),
                    ),
                    _buildAddRow(
                      icon: Icons.description_outlined,
                      color: const Color(0xFF35B6D9),
                      title: '粘贴站点 / 配置文本',
                      subtitle: '配置里的一个或几个站点（含 .js 源），或整份配置',
                      onTap: () {
                        Navigator.pop(ctx);
                        unawaited(_openAdd(pasteMode: true));
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 68),
                      child: Divider(
                        height: 0.5,
                        thickness: 0.5,
                        color: dark
                            ? Colors.white.withValues(alpha: 0.08)
                            : Colors.black.withValues(alpha: 0.06),
                      ),
                    ),
                    // R57：HTML 网页（biecuile 影视源组末尾行，
                    // 在粘贴站点之后，帧 f029；青色圆形地球
                    // 图标）。点开添加 HTML sheet（填网址或
                    // 导入 .html 文件）。
                    _buildAddRow(
                      icon: Icons.language,
                      color: const Color(0xFF14B8A6),
                      title: 'HTML 网页',
                      subtitle: '填网页地址或导入 .html 文件：网页应用（window.fm）、网页源、普通网页',
                      onTap: () {
                        Navigator.pop(ctx);
                        unawaited(_openAddHtml());
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 68),
                      child: Divider(
                        height: 0.5,
                        thickness: 0.5,
                        color: dark
                            ? Colors.white.withValues(alpha: 0.08)
                            : Colors.black.withValues(alpha: 0.06),
                      ),
                    ),
                    // R85：网页音乐独立资源（与猫源同列、独立
                    // 切换，换猫源不停播）。猫源里的 Apple
                    // Music 等外部网页站会自动登记到资源页，
                    // 这里是手动添加入口。
                    _buildAddRow(
                      icon: Icons.music_note,
                      color: AppTheme.pink,
                      title: '网页音乐',
                      subtitle: '填音乐网页地址：独立资源，点卡片打开，换源不停播',
                      onTap: () {
                        Navigator.pop(ctx);
                        unawaited(_openAddMusic());
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 68),
                      child: Divider(
                        height: 0.5,
                        thickness: 0.5,
                        color: dark
                            ? Colors.white.withValues(alpha: 0.08)
                            : Colors.black.withValues(alpha: 0.06),
                      ),
                    ),
                    // R135：洛雪 LX 音源独立资源（填脚本链接
                    // 或导入 .js 文件，内置 lx 接口层取链，
                    // 网易云/QQ 搜索播放，换猫源不停播）。
                    _buildAddRow(
                      icon: Icons.library_music,
                      color: AppTheme.orange,
                      title: '洛雪音源',
                      subtitle: '填 LX 脚本链接或导入文件：搜歌选音质播放，独立资源',
                      onTap: () {
                        Navigator.pop(ctx);
                        unawaited(_openAddLx());
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 8),
                child: Text('从本地导入',
                    style: TextStyle(fontSize: 13, color: context.text2)),
              ),
              Container(
                decoration: BoxDecoration(
                  color: dark
                      ? Colors.white.withValues(alpha: 0.07)
                      : const Color(0xFFF0F0F5),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Column(
                  children: [
                    // R50：只留一行单选点选即导入（对齐 biecuile；
                    // 多选模式点文件只是勾选、还要点右上角「打开」，
                    // 是「PY 点不动」的真因，R49 日志实证用户正是
                    // 点了多选行后取消）。ZIP 并进来按扩展名分流；
                    // 成套 config 导入后弹二选一再单选配对。
                    _buildAddRow(
                      icon: Icons.folder_open,
                      color: const Color(0xFFFF9F0A),
                      title: '导入文件',
                      subtitle: '点选即导入：JS 猫源 / PY 源 / TVBox 配置 / HTML / ZIP 本地包',
                      onTap: () {
                        Navigator.pop(ctx);
                        unawaited(_openLocalImport());
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// R57：添加 HTML 网页 sheet。网址添加成功清筛选、提示、
  /// 测速（与 _openAdd 同口径）；sheet 内「导入 .html 文件」
  /// 回到本页走既有单选导入链（入口名记日志）。
  Future<void> _openAddHtml() async {
    final manager = _subscriptions;
    if (manager == null) return;
    final added = await showAddHtmlSourceSheet(
      context,
      manager: manager,
      onImportLocal: () =>
          unawaited(_openLocalImport(entryLabel: '导入 .html 文件')),
    );
    if (added == null || !mounted) return;
    setState(() {
      _typeFilter = null;
      _nameQuery = '';
      _searchController.clear();
    });
    showAppToast(context, '已添加「${added.name}」，点卡片即可打开网页');
    unawaited(_probeLatency(added));
  }

  /// R85：手动添加网页音乐资源（名称可空、网址必填）。
  /// 同址已存在时明示不重复加；成功清筛选、测速、提示
  /// 点卡片打开（不换源）。
  Future<void> _openAddMusic() async {
    final manager = _subscriptions;
    if (manager == null) return;
    final nameController = TextEditingController();
    final addressController = TextEditingController();
    final added = await showDialog<SubscriptionEntry>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: ctx.isDark
            ? Colors.black.withValues(alpha: 0.85)
            : ctx.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
              color: ctx.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.08),
              width: 0.8),
        ),
        title: const Text('添加网页音乐'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '填音乐页的网址，不是猫源地址。豆儿等源自带的音乐'
                '打开一次平台表后会自动出现在这里，不用手动添加。',
                style: TextStyle(fontSize: 13, color: context.text2),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: '名称（可空）',
                  hintText: '如 Apple Music',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: addressController,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                maxLines: 3,
                minLines: 1,
                decoration: const InputDecoration(
                  labelText: '网址',
                  hintText: 'https://... 音乐网页地址',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              var url = addressController.text.trim();
              if (url.isEmpty) {
                showAppToast(ctx, '请输入音乐网页地址', isError: true);
                return;
              }
              if (!url.contains('://')) url = 'https://$url';
              final uri = Uri.tryParse(url);
              if (uri == null ||
                  (uri.scheme != 'http' && uri.scheme != 'https') ||
                  uri.host.isEmpty) {
                showAppToast(ctx, '地址格式不对，应为 http(s):// 开头的完整网址',
                    isError: true);
                return;
              }
              final ok = manager.addEntry(
                name: nameController.text.trim().isEmpty
                    ? null
                    : nameController.text.trim(),
                address: url,
                kind: SubscriptionKind.music,
              );
              if (!ok) {
                showAppToast(ctx, '该地址已存在，不用重复添加', isError: true);
                return;
              }
              AppLogger.instance.info(
                '[stage=music-resource-add] host=${uri.host}',
                screen: '资源',
                operation: 'music-resource',
              );
              final entry =
                  manager.entries.where((e) => e.address == url).toList();
              Navigator.pop(ctx, entry.isEmpty ? null : entry.first);
            },
            child: const Text('添加'),
          ),
        ],
      ),
    );
    if (added == null || !mounted) return;
    setState(() {
      _typeFilter = null;
      _nameQuery = '';
      _searchController.clear();
    });
    showAppToast(context, '已添加「${added.name}」，点卡片即可打开音乐');
    unawaited(_probeLatency(added));
  }

  /// R135：手动添加洛雪 LX 音源（名称可空 + 脚本链接，
  /// 或导入 .js 脚本文件）。链接原样登记显式 kind=lx
  /// （classify 永不猜，.js 链接不会被当 JS 猫源）；
  /// 同址已存在时明示不重复加。成功清筛选、测速、提示
  /// 点卡片打开（不换源）。日志只记 host。
  Future<void> _openAddLx() async {
    final manager = _subscriptions;
    if (manager == null) return;
    final nameController = TextEditingController();
    final addressController = TextEditingController();
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: ctx.isDark
            ? Colors.black.withValues(alpha: 0.85)
            : ctx.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
              color: ctx.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.08),
              width: 0.8),
        ),
        title: const Text('添加洛雪音源'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '填洛雪 LX 音源脚本的链接（或导入 .js 文件）。'
                '添加后点卡片打开，搜网易云/QQ 歌曲播放，'
                '与猫源互不影响。',
                style: TextStyle(fontSize: 13, color: context.text2),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: '名称（可空）',
                  hintText: '如 星海音源',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: addressController,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                maxLines: 3,
                minLines: 1,
                decoration: const InputDecoration(
                  labelText: '脚本链接',
                  hintText: 'https://... LX 脚本地址',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'import'),
            child: const Text('导入文件'),
          ),
          TextButton(
            onPressed: () {
              var url = addressController.text.trim();
              if (url.isEmpty) {
                showAppToast(ctx, '请输入 LX 脚本链接，或点「导入文件」',
                    isError: true);
                return;
              }
              if (!url.contains('://')) url = 'https://$url';
              final uri = Uri.tryParse(url);
              if (uri == null ||
                  (uri.scheme != 'http' && uri.scheme != 'https') ||
                  uri.host.isEmpty) {
                showAppToast(ctx, '地址格式不对，应为 http(s):// 开头的完整链接',
                    isError: true);
                return;
              }
              addressController.text = url;
              Navigator.pop(ctx, 'add');
            },
            child: const Text('添加'),
          ),
        ],
      ),
    );
    final name = nameController.text.trim();
    final url = addressController.text.trim();
    nameController.dispose();
    addressController.dispose();
    if (action == null || !mounted) return;
    if (action == 'import') {
      await _importLxFile(manager, name: name);
      return;
    }
    final ok = manager.addEntry(
      name: name.isEmpty ? null : name,
      address: url,
      kind: SubscriptionKind.lx,
    );
    if (!ok) {
      showAppToast(context, '该地址已存在，不用重复添加', isError: true);
      return;
    }
    AppLogger.instance.info(
      '[stage=lx-import] add-link host=${Uri.tryParse(url)?.host ?? '-'}',
      screen: '资源',
      operation: 'lx-import',
    );
    final added = manager.entries.where((e) => e.address == url).toList();
    setState(() {
      _typeFilter = null;
      _nameQuery = '';
      _searchController.clear();
    });
    showAppToast(
      context,
      '已添加「${added.isEmpty ? '洛雪音源' : added.first.name}」，点卡片即可打开',
    );
    if (added.isNotEmpty) unawaited(_probeLatency(added.first));
  }

  /// R135：导入 LX 脚本文件。单独调文件选择器读 .js，
  /// 不走 JS 猫源导入分流（那会把脚本登记成猫源）。
  /// 主副本落 localsources/<id>/ 与其它本地源同存储，
  /// 条目 localKind=lx + 显式 kind=lx；内容 md5 判重。
  Future<void> _importLxFile(
    SubscriptionManager manager, {
    required String name,
  }) async {
    if (_importing) {
      showAppToast(context, '正在导入，请稍候', isError: true);
      return;
    }
    _importing = true;
    Directory? staging;
    try {
      // 等添加对话框关闭动画走完再 present 系统选择器
      // （与 _openLocalImport 同口径，防 present 被吞）。
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (!mounted) return;
      final root = await LocalSourceStore.rootDir();
      staging = Directory('${root.path}/.staging-lx-${const Uuid().v4()}');
      await staging.create(recursive: true);
      final raw = await LocalSourceImporter.documentPickerChannel
          .invokeMethod<dynamic>('pickFiles', {
        'destDir': staging.path,
        'allowMultiple': false,
      });
      String? fileName;
      String? filePath;
      if (raw is List && raw.isNotEmpty && raw.first is Map) {
        final item = raw.first as Map;
        fileName = (item['name'] ?? '').toString();
        filePath = (item['path'] ?? '').toString();
      }
      if (fileName == null || fileName.isEmpty || filePath == null ||
          filePath.isEmpty) {
        // 用户取消（空列表）不提示；返回形态异常才报错。
        if (raw is List && raw.isNotEmpty && mounted) {
          showAppToast(context, '导入失败：文件选择器返回异常，请重试',
              isError: true);
        }
        return;
      }
      if (!fileName.toLowerCase().endsWith('.js')) {
        if (mounted) {
          showAppToast(context, '请选择 LX 音源的 .js 脚本文件', isError: true);
        }
        return;
      }
      final bytes = await File(filePath).readAsBytes();
      final text = utf8.decode(bytes, allowMalformed: true);
      if (text.trim().isEmpty || !text.contains('lx')) {
        if (mounted) {
          showAppToast(context, '这个文件不像 LX 音源脚本，请确认后重试',
              isError: true);
        }
        return;
      }
      final digest = md5.convert(bytes).toString();
      final existing = manager.findLocalByMd5(digest);
      if (existing != null) {
        if (mounted) {
          showAppToast(context, '该脚本已导入过（「${existing.name}」）',
              isError: true);
        }
        return;
      }
      final id = const Uuid().v4();
      final entryDir = Directory('${root.path}/$id');
      await entryDir.create(recursive: true);
      // 文件名只取末段并剔除路径分隔，防穿越写出条目目录。
      final safeName = fileName.split('/').last.split('\\').last;
      await File('${entryDir.path}/$safeName')
          .writeAsBytes(bytes, flush: true);
      var entryName = name;
      if (entryName.isEmpty) {
        entryName = safeName.toLowerCase().endsWith('.js')
            ? safeName.substring(0, safeName.length - 3)
            : safeName;
      }
      final entry = manager.addLocalEntry(
        id: id,
        name: entryName,
        address: 'local://$id/$safeName',
        localDir: '${LocalSourceStore.rootName}/$id',
        localKind: 'lx',
        localMd5: digest,
      );
      if (entry == null) {
        try {
          await entryDir.delete(recursive: true);
        } catch (_) {}
        if (mounted) {
          showAppToast(context, '导入失败：条目冲突，请重试', isError: true);
        }
        return;
      }
      AppLogger.instance.info(
        '[stage=lx-import] add-file bytes=${bytes.length}',
        screen: '资源',
        operation: 'lx-import',
      );
      if (!mounted) return;
      setState(() {
        _typeFilter = null;
        _nameQuery = '';
        _searchController.clear();
      });
      showAppToast(context, '已导入「${entry.name}」，点卡片即可打开');
    } catch (e) {
      AppLogger.instance.warn(
        'LX 脚本导入失败[stage=lx-import] ${e.runtimeType}',
        screen: '资源',
        operation: 'lx-import',
      );
      if (mounted) {
        showAppToast(context, '导入失败，请重试', isError: true);
      }
    } finally {
      _importing = false;
      try {
        if (staging != null && await staging.exists()) {
          await staging.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  /// R47：本地导入（系统文件选择器 → 归并注册，见
  /// LocalSourceImporter）。取消不提示；成功清筛选让新卡可见；
  /// 跳过/报错逐条拼进 toast 说明，不静默。本地条目不测速。
  /// R50：唯一入口单选点选即导入；JS 无伴生 config 时弹二选一
  /// （再选 config 文件 / 跳过），第二轮单选配对。每步带 stage
  /// 的 toast/日志，入口行名 + allowMultiple=false 记日志，
  /// 下次日志能直接定位点的是哪一行。
  Future<void> _openLocalImport({String entryLabel = '导入文件'}) async {
    final manager = _subscriptions;
    if (manager == null) {
      AppLogger.instance.error(
        '本地导入无订阅管理器[stage=import-manager]',
        screen: '订阅',
        operation: 'localImport',
      );
      if (mounted) {
        showAppToast(context, '导入失败[stage=import-manager]：源列表尚未就绪，请稍后重试',
            isError: true);
      }
      return;
    }
    if (_importing) {
      AppLogger.instance.warn(
        '本地导入重复点击忽略[stage=import-busy]',
        screen: '订阅',
        operation: 'localImport',
      );
      return;
    }
    _importing = true;
    try {
      // 等添加 sheet 的关闭动画走完再 present 系统选择器，
      // 避免原生 present 撞上弹层转场被吞（选择器打不开）。
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (!mounted) return;
      LocalImportResult result;
      try {
        AppLogger.instance.info(
          '本地导入入口[stage=import-entry] 入口=$entryLabel allowMultiple=false',
          screen: '订阅',
          operation: 'localImport',
        );
        result = await LocalSourceImporter.importPicked(
          manager: manager,
          entryLabel: entryLabel,
        );
      } on PlatformException catch (e) {
        AppLogger.instance.error(
          '本地导入选择器失败[stage=import-picker-${e.code}] ${e.message}',
          screen: '订阅',
          operation: 'localImport',
        );
        if (!mounted) return;
        showAppToast(
            context, '导入失败[stage=import-picker-${e.code}]：${e.message ?? e.code}',
            isError: true);
        return;
      } catch (e) {
        AppLogger.instance.error(
          '本地导入失败[stage=import] $e',
          screen: '订阅',
          operation: 'localImport',
        );
        if (!mounted) return;
        showAppToast(context, '导入失败[stage=import]：$e', isError: true);
        return;
      }
      if (!mounted || result.cancelled) return;
      // 成功或判重跳过都清筛选：判重时已导入的那张卡也要能
      // 在列表里被看到，而不是藏在类型筛选后面像没导入。
      if (result.added.isNotEmpty || result.notes.isNotEmpty) {
        setState(() {
          _typeFilter = null;
          _nameQuery = '';
          _searchController.clear();
        });
      }
      final parts = <String>[
        if (result.added.length == 1)
          '已导入「${result.added.first.name}」，点卡片即可换源'
        else if (result.added.isNotEmpty)
          '已导入 ${result.added.length} 条本地源，点卡片即可换源',
        ...result.notes,
      ];
      // R50：JS 主文件无伴生 config → 二选一提示。选「再选
      // config 文件」走第二轮单选配对；跳过/点外关闭即按单
      // 文件源用。配对结果并进同一条 toast，不叠弹。
      final pending = result.pendingConfigEntry;
      if (pending != null) {
        final wantConfig = await _askCompanionConfig(pending);
        if (!mounted) return;
        if (wantConfig) {
          // 等弹窗关闭动画走完再 present 系统选择器，避免原生
          // present 撞上转场被吞（与添加 sheet 同口径 350ms）。
          await Future<void>.delayed(const Duration(milliseconds: 350));
          if (!mounted) return;
          try {
            final attach = await LocalSourceImporter.attachCompanionConfig(
              entry: pending,
            );
            if (!mounted) return;
            if (attach.cancelled) {
              parts.add('未选 config，已按单文件导入');
            } else {
              parts.addAll(attach.notes);
            }
          } on PlatformException catch (e) {
            AppLogger.instance.error(
              '本地导入 config 选择器失败[stage=import-config-picker-${e.code}] '
              '${e.message}',
              screen: '订阅',
              operation: 'localImport',
            );
            if (!mounted) return;
            parts.add('config 配对失败[stage=import-config-picker-${e.code}]：'
                '${e.message ?? e.code}');
          } catch (e) {
            AppLogger.instance.error(
              '本地导入 config 配对失败[stage=import-config] $e',
              screen: '订阅',
              operation: 'localImport',
            );
            if (!mounted) return;
            parts.add('config 配对失败[stage=import-config]：$e');
          }
        } else {
          AppLogger.instance.info(
            '本地导入跳过 config 配对[stage=import-config-skipped] '
            'entry=${pending.name}',
            screen: '订阅',
            operation: 'localImport',
          );
        }
      }
      if (parts.isEmpty) {
        // 理论上到不了（取消已在上面返回）；真到这里也明确
        // 报错，不许静默没反应。
        showAppToast(context, '导入未完成[stage=import-result]：没有可导入的文件',
            isError: true);
        return;
      }
      showAppToast(context, parts.join('；'),
          isError: result.added.isEmpty);
    } finally {
      _importing = false;
    }
  }

  /// R50：JS 导入后配套 config 二选一。返回 true = 再选
  /// config 文件（第二轮单选配对）；false = 跳过（点外关闭
  /// 同跳过）。样式与删除/重命名弹窗一致（暗色半透明黑 +
  /// 细亮边近似玻璃）。
  Future<bool> _askCompanionConfig(SubscriptionEntry entry) async {
    final picked = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: ctx.isDark
            ? Colors.black.withValues(alpha: 0.85)
            : ctx.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
              color: ctx.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.08),
              width: 0.8),
        ),
        title: const Text('配套 config 文件'),
        content: Text('「${entry.name}」已导入。如果这个源还有配套的 '
            'index.config.js（或同名 .config.js），现在选上配对；'
            '没有就跳过，直接点卡片换源。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('跳过'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('再选 config 文件'),
          ),
        ],
      ),
    );
    return picked ?? false;
  }

  /// R46：添加方式行（固定高 68pt 防拉伸，414pt 宽下副标题单行
  /// 省略；图标圆 40pt 与视频一致）。
  Widget _buildAddRow({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
        height: 68,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                child: Icon(icon, color: Colors.white, size: 21),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 2),
                    Text(subtitle,
                        style:
                            TextStyle(color: context.text2, fontSize: 12),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: context.text3, size: 20),
            ],
          ),
        ),
      ),
    );
  }

  /// R32：卡片「…」菜单（替代 R31 的 PopupMenuButton，菜单项与
  /// 回调完全一致；唯一变化是触发器从 48px IconButton 换成
  /// 28px 的 GestureDetector，卡片第 1 行才降得下来）。
  Future<void> _showCardMenu(SubscriptionEntry entry) async {
    // R81：换源中菜单照常打开（测速/重命名/复制/删除其它源都
    // 不受影响）；正在切换条目的删除/编辑在各自入口定向拦截。
    final pos = _menuTapPosition ?? Offset.zero;
    final value = await showMenu<String>(
      context: context,
      // R46：菜单表面由框架绘制、无 BackdropFilter 入口，暗色下
      // 半透明黑 + 细亮边近似玻璃（无模糊）；浅色保持框架默认。
      color: context.isDark
          ? Colors.black.withValues(alpha: 0.85)
          : context.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
            color: context.isDark
                ? Colors.white.withValues(alpha: 0.18)
                : Colors.black.withValues(alpha: 0.08),
            width: 0.8),
      ),
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx, pos.dy),
      items: [
        PopupMenuItem(
            value: 'use',
            child: Text(entry.isMusic
                ? '打开音乐'
                : entry.isLx
                    ? '打开音源'
                    : '使用 / 换源')),
        // R47：本地源无测速；复制的是本地文件路径而非合成地址。
        if (!entry.isLocal)
          const PopupMenuItem(value: 'probe', child: Text('测速')),
        const PopupMenuItem(value: 'rename', child: Text('重命名')),
        // R63：编辑（名称 + 地址），与重命名并存不互删。
        const PopupMenuItem(value: 'edit', child: Text('编辑')),
        PopupMenuItem(
            value: 'copy',
            child: Text(entry.isLocal ? '复制本地路径' : '复制地址')),
        const PopupMenuItem(value: 'delete', child: Text('删除')),
      ],
    );
    if (value == null || !mounted) return;
    switch (value) {
      case 'use':
        _startSwap(entry);
        break;
      case 'probe':
        unawaited(_probeLatency(entry));
        break;
      case 'rename':
        _rename(entry);
        break;
      case 'edit':
        _edit(entry);
        break;
      case 'copy':
        unawaited(_copyAddress(entry));
        break;
      case 'delete':
        _confirmDelete(entry);
        break;
    }
  }

  /// R31：复制源地址（卡片菜单）。R47：本地源复制入口文件
  /// 的本地绝对路径（合成 address 对用户无意义）。
  Future<void> _copyAddress(SubscriptionEntry entry) async {
    if (entry.isLocal) {
      final path = await LocalSourceStore.entryFileAbs(entry);
      if (!mounted) return;
      if (path == null) {
        showAppToast(context, '本地路径解析失败', isError: true);
        return;
      }
      await Clipboard.setData(ClipboardData(text: path));
      if (!mounted) return;
      showAppToast(context, '本地路径已复制');
      return;
    }
    Clipboard.setData(ClipboardData(text: entry.address));
    showAppToast(context, '地址已复制');
  }

  /// R31：删除确认（替代旧版侧滑直接删除，防误删）。
  void _confirmDelete(SubscriptionEntry entry) {
    // R81：正在切换的条目不可删（链内提交会 setActive 到已删
    // id）；排队中的条目删除时先取消排队。只拦这一张卡，
    // 不挡页面其它操作。
    if (_swappingId == entry.id) {
      showAppToast(context, '「${entry.name}」正在切换中，完成后再删除',
          isError: true);
      return;
    }
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        // R46 毛玻璃扫查：AlertDialog 表面由框架绘制、无 BackdropFilter
        // 入口，暗色下半透明黑 + 细亮边近似玻璃（无模糊，见回报）；
        // 浅色保持框架默认，避免黑底黑字。
        backgroundColor: ctx.isDark
            ? Colors.black.withValues(alpha: 0.85)
            : ctx.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
              color: ctx.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.08),
              width: 0.8),
        ),
        title: const Text('删除源'),
        content: Text(entry.isLocal
            ? '确定删除「${entry.name}」？本地导入的文件也会一并删除。'
            : '确定删除「${entry.name}」？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              final wasActiveHtml =
                  entry.isHtml && entry.id == _store?.activeSourceId;
              // R85：删掉正在播的音乐资源才停保活（换源不停）。
              if (entry.isMusic && MusicResources.isPlayingEntry(entry)) {
                MusicKeepAlive.instance.stop(reason: 'resource-deleted');
              }
              // R135：删 LX 音源停播（若正在播）+ 卸 Worker
              // + 删脚本缓存（本地主副本下方统一删）。
              if (entry.isLx) {
                if (MusicKeepAlive.instance.externalActive &&
                    MusicKeepAlive.instance.externalEntryId == entry.id) {
                  MusicKeepAlive.instance.stop(reason: 'resource-deleted');
                }
                unawaited(LxRuntime.instance.forget(entry));
              }
              // R81：排队中的条目被删，先取消其排队请求。
              SourceSwapper.cancelQueuedSwap(entry.id, reason: 'deleted');
              _subscriptions?.deleteEntry(entry.id);
              // R47：本地源连带删主副本目录，不留孤儿文件。
              unawaited(LocalSourceStore.deleteEntryFiles(entry));
              // R55：删的若是直播构成所属条目，清空构成+构成
              // 缓存，不留已删源的直播胶囊。
              unawaited(LiveRegistry.instance.clearForDeletedEntry(entry.id));
              // R75：删的若是服务型 PY 源，停服并忘记服务记录
              // （构成清空监听也会停服，这里确保记录一并清）。
              unawaited(PythonServiceSource.instance.forget(entry.id));
              // R57：删的若是当前 HTML 源，媒体页退出网页整页
              // 回普通首页（持久化 active 已由 deleteEntry 落
              // 到首条，但运行时未激活，切换 sheet 会明示
              // 「未激活 · 点按重新激活」，不假装已切过去）；
              // fm.cache 按源隔离数据一并清掉。
              if (entry.isHtml) {
                unawaited(SharedPreferences.getInstance()
                    .then((prefs) => prefs.remove('html.fm.cache.${entry.id}')));
              }
              if (wasActiveHtml) {
                _store?.setSites(const <Site>[]);
                _store?.setActiveSource('');
                _store?.setActiveSourceName('');
              }
              Navigator.pop(ctx);
              if (mounted) setState(() {});
              showAppToast(context, '已删除');
            },
            child: const Text('删除'),
          ),
        ],
      ),
    );
  }

  /// Y05 换源入口：换源全链（下载 md5→校验→部署→SourceManager.swap，
  /// 含 stage 标签与最小回滚）已抽到 [SourceSwapper]
  ///（lib/ui/subscribe/source_swapper.dart，R35修正）：首页「切换
  /// 资源」弹层与本页共用同一条链；这里只做转发，不再各自复制
  /// 一份。R81：阶段文案由 SourceSwapper 静态状态统一发布
  ///（runningStageLabel + swapStateRevision），本页不再传
  /// onProgress 存本地状态。
  Future<bool> _swapTo(SubscriptionEntry entry) async {
    final subs = _subscriptions;
    if (subs == null) return false;
    return _swapper.swap(context, entry, subs);
  }

  void _rename(SubscriptionEntry entry) {
    final controller = TextEditingController(text: entry.name);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        // R46 毛玻璃扫查：AlertDialog 表面由框架绘制、无 BackdropFilter
        // 入口，暗色下半透明黑 + 细亮边近似玻璃（无模糊，见回报）；
        // 浅色保持框架默认，避免黑底黑字。
        backgroundColor: ctx.isDark
            ? Colors.black.withValues(alpha: 0.85)
            : ctx.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
              color: ctx.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.08),
              width: 0.8),
        ),
        title: const Text('重命名'),
        content: TextField(controller: controller),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              _subscriptions?.renameEntry(entry.id, controller.text);
              // R41：重命名当前源后同步 Store 里的显示名，否则首页药丸
              // 仍显示旧名（与切源卡住同病根）。
              if (entry.id == _store?.activeSourceId) {
                _store?.setActiveSourceName(entry.name);
              }
              Navigator.pop(ctx);
              setState(() {});
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  /// R63：按源类型校验编辑后的地址形态。返回 null = 通过，
  /// 非 null = 中文错误。只拦明显形态错误（空/非 http(s)/
  /// 后缀与类型对不上），不做网络可达性判断——那是测速与
  /// 换源的事，离线时也应能先改好地址。
  String? _validateEditedAddress(SubscriptionEntry entry, String address) {
    final addr = address.trim();
    if (addr.isEmpty) return '地址不能为空';
    final uri = Uri.tryParse(addr);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return '地址不是有效的 http(s) 链接';
    }
    final classified = SubscriptionDescriptor.classify(addr).kind;
    switch (entry.effectiveKind) {
      case SubscriptionKind.md5:
        // MD5 源地址有 .md5 与 index.js 两种登记形态，都认。
        if (classified != SubscriptionKind.md5 &&
            classified != SubscriptionKind.js) {
          return 'MD5 源地址应以 .md5 或 .js 结尾';
        }
        break;
      case SubscriptionKind.js:
        if (classified != SubscriptionKind.js &&
            classified != SubscriptionKind.md5) {
          return 'JS 源地址应以 .js 结尾';
        }
        break;
      case SubscriptionKind.py:
        if (classified != SubscriptionKind.py) {
          return 'PY 源地址应以 .py 结尾';
        }
        break;
      case SubscriptionKind.json:
        if (classified != SubscriptionKind.json) {
          return 'JSON 源地址形态不对（不应是脚本/直播/网页地址）';
        }
        break;
      case SubscriptionKind.live:
        // 直播列表 .m3u/.txt；无后缀地址靠换源时内容嗅探，
        // 与添加时口径一致放行，其余脚本形态拦下。
        if (classified != SubscriptionKind.live &&
            classified != SubscriptionKind.json) {
          return '直播源地址应以 .m3u 或 .txt 结尾';
        }
        break;
      case SubscriptionKind.html:
        // HTML 网页源多为无后缀普通 URL，只拦明显是脚本/
        // 直播文件的地址，防把类型改串。
        if (classified == SubscriptionKind.py ||
            classified == SubscriptionKind.md5 ||
            classified == SubscriptionKind.js ||
            classified == SubscriptionKind.live) {
          return 'HTML 源地址不应是脚本/直播文件地址';
        }
        break;
      case SubscriptionKind.music:
        // R85：网页音乐同 HTML 口径，只拦脚本/直播文件。
        if (classified == SubscriptionKind.py ||
            classified == SubscriptionKind.md5 ||
            classified == SubscriptionKind.js ||
            classified == SubscriptionKind.live) {
          return '网页音乐地址不应是脚本/直播文件地址';
        }
        break;
      case SubscriptionKind.lx:
        // R135：LX 脚本链接形态多样（.js 直链或带查询串
        // 的分发地址如 …/lx/?1），只要求 http(s) 完整
        // 链接（上方已校验），不按后缀拦。
        break;
    }
    return null;
  }

  /// R63：编辑源（卡片菜单「编辑」）。名称 + 地址同弹窗改，
  /// 样式与重命名弹窗一致（暗色半透明黑 + 细亮边近似玻璃）。
  /// 本地导入源地址是合成标识，置灰只改名并说明。保存后
  /// 持久化 + 卡片刷新；地址变化清测速/计数缓存并重新测速；
  /// 编辑的是当前源则提示后按新地址强制重新激活，失败回滚
  /// 旧名称/旧地址并重新激活旧源，不留半新半旧状态。
  /// 日志只记 host，不记完整地址（可能带签名参数）。
  void _edit(SubscriptionEntry entry) {
    // R81：正在切换的条目不可编辑（地址改动会与进行中的下载/
    // 提交打架，编辑回滚语义也会被排队结果污染）；排队中的
    // 条目可编辑，排队请求跑时读的是条目最新地址。
    if (_swappingId == entry.id) {
      showAppToast(context, '「${entry.name}」正在切换中，完成后再编辑',
          isError: true);
      return;
    }
    // R81：编辑当前源地址会强制重新激活并带失败回滚；已有换源
    // 在跑/排队时该请求只能排队且可能被后点覆盖取消，取消被
    // 误读为激活失败会触发回滚与用户新选择打架——定向拦截，
    // 等换源结束再编辑当前源（编辑其它源不受影响）。
    if (entry.id == _store?.activeSourceId &&
        (SourceSwapper.isSwapRunning || _queuedId != null)) {
      showAppToast(context, '换源进行中，完成后再编辑当前源', isError: true);
      return;
    }
    final nameController = TextEditingController(text: entry.name);
    final addressController = TextEditingController(text: entry.address);
    final kindLabel =
        SubscriptionDescriptor(kind: entry.effectiveKind).kindLabel;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: ctx.isDark
            ? Colors.black.withValues(alpha: 0.85)
            : ctx.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
              color: ctx.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.08),
              width: 0.8),
        ),
        title: Text('编辑源 · $kindLabel'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(labelText: '名称'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: addressController,
                enabled: !entry.isLocal,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                maxLines: 3,
                minLines: 1,
                decoration: InputDecoration(
                  labelText: '地址',
                  helperText: entry.isLocal
                      ? '本地导入源地址不可改，只能改名称；换文件请重新导入'
                      : null,
                  helperMaxLines: 2,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              final newName = nameController.text.trim();
              final newAddress = addressController.text.trim();
              if (newName.isEmpty) {
                showAppToast(ctx, '名称不能为空', isError: true);
                return;
              }
              if (!entry.isLocal) {
                final error = _validateEditedAddress(entry, newAddress);
                if (error != null) {
                  showAppToast(ctx, error, isError: true);
                  return;
                }
              }
              Navigator.pop(ctx);
              unawaited(_applyEdit(entry, newName, newAddress));
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  /// R63：落盘编辑并处理当前源重新激活/失败回滚（见 [_edit]）。
  Future<void> _applyEdit(
      SubscriptionEntry entry, String newName, String newAddress) async {
    final subs = _subscriptions;
    if (subs == null) return;
    final oldName = entry.name;
    final oldAddress = entry.address;
    final addressChanged = !entry.isLocal && newAddress != oldAddress;
    // 只认运行时当前源（Store.activeSourceId，与卡片「当前
    // 使用」同口径）；subs.activeId 冷启动默认首条，不能拿它
    // 判断，否则编辑首条会被误当当前源强制换源。
    final isActive = entry.id == _store?.activeSourceId;
    final error = subs.editEntry(entry.id,
        name: newName, address: entry.isLocal ? null : newAddress);
    if (error != null) {
      if (mounted) showAppToast(context, error, isError: true);
      return;
    }
    AppLogger.instance.info(
      '编辑源已保存[stage=source-edit] kind=${entry.effectiveKind.name} '
      'host=${Uri.tryParse(entry.address)?.host ?? '-'} '
      'addressChanged=$addressChanged active=$isActive local=${entry.isLocal}',
      screen: '资源',
      operation: 'editSource',
    );
    if (isActive) _store?.setActiveSourceName(entry.name);
    if (mounted) setState(() {});
    if (!addressChanged) {
      if (mounted) showAppToast(context, '已保存');
      return;
    }
    // R135：LX 脚本链接变了，卸旧 Worker + 清脚本缓存，
    // 下次打开按新链接下载初始化（正在播的直链不受影响）。
    if (entry.isLx) {
      unawaited(LxRuntime.instance.forget(entry));
    }
    if (!isActive) {
      if (mounted) showAppToast(context, '已保存，正在重新测速');
      unawaited(_probeLatency(entry));
      return;
    }
    // 当前源地址变了：按新地址重新激活，失败回滚旧源。
    if (mounted) showAppToast(context, '当前源地址已更新，正在重新激活');
    final ok = await _startSwap(entry, force: true, switchToMedia: false);
    if (ok) {
      if (mounted) showAppToast(context, '已按新地址重新激活');
      return;
    }
    subs.editEntry(entry.id, name: oldName, address: oldAddress);
    _store?.setActiveSourceName(oldName);
    if (mounted) setState(() {});
    AppLogger.instance.warn(
      '编辑当前源重新激活失败，已回滚旧地址[stage=source-edit-rollback] '
      'host=${Uri.tryParse(oldAddress)?.host ?? '-'}',
      screen: '资源',
      operation: 'editSource',
    );
    // 运行时可能已被失败的换源扰动，按旧地址再激活一次恢复；
    // 这次再失败也不循环重试，toast 明示让用户点卡片换源。
    final restored =
        await _startSwap(entry, force: true, switchToMedia: false);
    if (!mounted) return;
    showAppToast(
      context,
      restored
          ? '新地址激活失败，已恢复旧地址'
          : '新地址激活失败，已恢复旧地址记录，请点卡片重新换源',
      isError: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final subs = _subscriptions;
    return Scaffold(
      // R81 非模态：删除旧版换源全页黑幕遮罩（black45 Container
      // 盖满 Stack、居中转圈、吞掉全部手势——用户「有圈在的
      // 时候不能进行任何操作」的根因）。进度只留在目标卡内
      // （转圈 + 阶段文案），页面滚动/点按/切 tab 全程可用。
      // R132：氛围光晕底，资源卡 GlassCard 毛玻璃透出淡色。
      body: Stack(
        children: [
          const Positioned.fill(child: AmbientGlowBackground()),
          subs == null
              ? const Center(child: CircularProgressIndicator())
              : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(),
                if (_searchOpen) _buildSearchField(),
                _buildCapsules(subs),
                Expanded(
                  child: ListView(
                    cacheExtent: 600,
                    padding: const EdgeInsets.only(bottom: 16),
                    children: [
                      _buildOverviewStrip(subs),
                      const SizedBox(height: 8),
                      ..._buildGridSection(subs),
                    ],
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// R31 页头（对齐 biecuile f026）：大标题「资源」+ 右侧深色胶囊
  /// 工具栏（排序 / 搜索 / 添加 / 全部测速）。biecuile 工具栏的
  /// 时钟图标是源历史功能，CatFlix 没有该功能，故省略（见 R31 说明）。
  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
      child: Row(
        children: [
          Text(widget.appBarTitle,
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold)),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            decoration: BoxDecoration(
              color: context.chip,
              borderRadius: BorderRadius.circular(22),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PopupMenuButton<_SourceSort>(
                  // R46：同卡片菜单，暗色半透明黑 + 细亮边（无模糊）。
                  color: context.isDark
                      ? Colors.black.withValues(alpha: 0.85)
                      : context.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: BorderSide(
                        color: context.isDark
                            ? Colors.white.withValues(alpha: 0.18)
                            : Colors.black.withValues(alpha: 0.08),
                        width: 0.8),
                  ),
                  icon: const Icon(Icons.tune, size: 20),
                  tooltip: '排序',
                  initialValue: _sort,
                  onSelected: (v) => setState(() => _sort = v),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: _SourceSort.original, child: Text('默认顺序')),
                    PopupMenuItem(value: _SourceSort.name, child: Text('按名称')),
                    PopupMenuItem(value: _SourceSort.latency, child: Text('按延迟')),
                  ],
                ),
                _toolbarButton(Icons.search, '搜索资源名称、地址或类型', () {
                  setState(() {
                    _searchOpen = !_searchOpen;
                    if (!_searchOpen) {
                      _nameQuery = '';
                      _searchController.clear();
                    }
                  });
                }),
                _toolbarButton(Icons.add, '添加资源', _showAddSheet),
                // 批量测速中在图标旁显示完成计数（视频「16/57」），
                // 跑完自动收起；点按仍可对未测条目再触发一轮。
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _toolbarButton(Icons.speed, '全部测速', _probeAll),
                    if (_probeTotal > 0)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Text(
                          '$_probeDone/$_probeTotal',
                          style: TextStyle(
                              fontSize: 12, color: context.text2),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolbarButton(IconData icon, String tooltip, VoidCallback onTap) {
    return IconButton(
      icon: Icon(icon, size: 20),
      tooltip: tooltip,
      onPressed: onTap,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 38, minHeight: 38),
    );
  }

  /// R31：工具栏搜索展开的内联名称筛选框。
  Widget _buildSearchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: TextField(
        controller: _searchController,
        autofocus: true,
        decoration: InputDecoration(
          hintText: '搜索资源名称、地址或类型',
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

  /// R31 类型筛选胶囊（对齐 biecuile f026 顶部分类胶囊行）。
  /// biecuile 的胶囊是源分组；CatFlix 订阅没有分组字段，这里诚实
  /// 映射为按地址类型筛选：全部 + 实际存在的类型各一（带计数），
  /// 选中态用 App 粉（AppTheme.pink）填充白字（见 R31 说明）。
  Widget _buildCapsules(SubscriptionManager subs) {
    final counts = <SubscriptionKind, int>{};
    for (final e in subs.entries) {
      // R57：effectiveKind（含显式 kind），无后缀 HTML 不误计 JSON。
      final k = e.effectiveKind;
      counts[k] = (counts[k] ?? 0) + 1;
    }
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        children: [
          _capsule('全部 ${subs.entries.length}', _typeFilter == null,
              () => setState(() => _typeFilter = null)),
          for (final kind in SubscriptionKind.values)
            if ((counts[kind] ?? 0) > 0)
              _capsule(
                '${_kindName(kind)} ${counts[kind]}',
                _typeFilter == kind,
                () => setState(
                    () => _typeFilter = _typeFilter == kind ? null : kind),
              ),
        ],
      ),
    );
  }

  Widget _capsule(String label, bool selected, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? AppTheme.pink : context.chip,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.bold : FontWeight.normal,
              color: selected ? Colors.white : null,
            ),
          ),
        ),
      ),
    );
  }

  String _kindName(SubscriptionKind kind) {
    switch (kind) {
      case SubscriptionKind.md5:
        return 'MD5';
      case SubscriptionKind.js:
        return 'JS';
      case SubscriptionKind.json:
        return 'JSON';
      case SubscriptionKind.py:
        return 'PY';
      case SubscriptionKind.live:
        return '直播';
      case SubscriptionKind.html:
        return 'HTML';
      case SubscriptionKind.music:
        return '音乐';
      case SubscriptionKind.lx:
        return 'LX音源';
    }
  }

  /// R31：当前源站点总览收成胶囊下的一条可折叠细条（数据与口径
  /// 同 R30：Store.sites + MatchCollector.buildSearchPool，本页不
  /// 另行触发 Node 请求）。展开后按 biecuile r006 的分组行样式
  /// 列站点；无站点时一行说明文案，绝不留白。
  Widget _buildOverviewStrip(SubscriptionManager subs) {
    final sites = _store?.sites ?? const <Site>[];
    // R57：当前源是 HTML 网页时无站点清单，明示网页整页
    // 形态，不用「暂无站点清单」误导成没换源成功。
    final htmlEntry = _store?.activeHtmlEntry;
    if (htmlEntry != null && htmlEntry.id == _store?.activeSourceId) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
        child: Text(
          '当前源 ${_store?.activeSourceName.isNotEmpty == true ? _store!.activeSourceName : htmlEntry.name} · HTML 网页（媒体页整页显示，无站点清单）',
          style: TextStyle(color: context.text2, fontSize: 12),
        ),
      );
    }
    if (sites.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
        child: Text(
          '暂无站点清单：先添加源并点卡片换源，部署成功后这里会显示站点总数与可搜索数。',
          style: TextStyle(color: context.text2, fontSize: 12),
        ),
      );
    }
    final pool = MatchCollector().buildSearchPool(sites);
    final searchableKeys = pool.map((s) => s.key).toSet();
    final searchable =
        sites.where((s) => searchableKeys.contains(s.key)).toList();
    final others =
        sites.where((s) => !searchableKeys.contains(s.key)).toList();
    final activeId = _store?.activeSourceId ?? '';
    SubscriptionEntry? activeEntry;
    for (final e in subs.entries) {
      if (e.id == activeId) activeEntry = e;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _overviewExpanded = !_overviewExpanded),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '当前源 ${activeEntry?.name ?? '—'} · ${sites.length} 站 · 可搜索 ${pool.length}',
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w600),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Icon(
                  _overviewExpanded ? Icons.expand_less : Icons.expand_more,
                  size: 20,
                  color: context.text3,
                ),
              ],
            ),
          ),
        ),
        if (_overviewExpanded) ...[
          if (searchable.isNotEmpty) _buildSiteGroup('可搜索站点', searchable),
          if (others.isNotEmpty) _buildSiteGroup('配置 / 不可搜索站点', others),
        ],
      ],
    );
  }

  Widget _buildSiteGroup(String title, List<Site> group) {
    return ExpansionTile(
      title: Text('$title（${group.length}）'),
      initiallyExpanded: group.length <= 40,
      children: [
        for (final s in group)
          ListTile(
            dense: true,
            leading: Icon(
              s.isPython ? Icons.code : Icons.javascript,
              size: 20,
            ),
            title: Text(s.fullName,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle:
                Text(s.key, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: Colors.blueGrey.shade700,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                s.kindLabel,
                style: const TextStyle(color: Colors.white, fontSize: 10),
              ),
            ),
          ),
      ],
    );
  }

  /// R31：筛选（类型胶囊 + 名称搜索）与排序后的可见条目。
  List<SubscriptionEntry> _visibleEntries(SubscriptionManager subs) {
    final list = subs.entries.where((e) {
      if (_typeFilter != null && e.effectiveKind != _typeFilter) {
        return false;
      }
      if (_nameQuery.isNotEmpty) {
        // 视频 1:28 搜索口径：名称 / 地址 / 类型都可搜。
        final q = _nameQuery.toLowerCase();
        final kind = e.effectiveKind;
        if (!e.name.toLowerCase().contains(q) &&
            !e.address.toLowerCase().contains(q) &&
            !_kindName(kind).toLowerCase().contains(q)) {
          return false;
        }
      }
      return true;
    }).toList();
    switch (_sort) {
      case _SourceSort.original:
        break;
      case _SourceSort.name:
        list.sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        break;
      case _SourceSort.latency:
        // 已测速按毫秒升序；未测速/失败（lastLatencyMs 为 null）排最后。
        list.sort((a, b) =>
            (a.lastLatencyMs ?? (1 << 30)).compareTo(b.lastLatencyMs ?? (1 << 30)));
        break;
    }
    return list;
  }

  List<Widget> _buildGridSection(SubscriptionManager subs) {
    if (subs.entries.isEmpty) {
      // R46：空状态给真按钮直达添加列表，不只是一行提示文字。
      return [
        Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            children: [
              Text('还没有源，添加一个开始使用',
                  style: TextStyle(color: context.text2)),
              const SizedBox(height: 16),
              SizedBox(
                width: 180,
                height: 48,
                child: FilledButton.icon(
                  onPressed: _showAddSheet,
                  style: FilledButton.styleFrom(
                    backgroundColor: AppTheme.pink,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  icon: const Icon(Icons.add, size: 20),
                  label: const Text('添加资源'),
                ),
              ),
            ],
          ),
        ),
      ];
    }
    final visible = _visibleEntries(subs);
    if (visible.isEmpty) {
      return const [
        Padding(
          padding: const EdgeInsets.all(32),
          child: Center(child: Text('没有符合条件的源')),
        ),
      ];
    }
    // R43：网格改为绝对定位（Stack + AnimatedPositioned，key=条目
    // id）替代 GridView.builder——几何与 R33 完全一致（横边距 16、
    // 2 列、列/行间距 12、固定行高 116：实测 biecuile 真机截图
    // 卡片高约 115.7pt、宽 493px≈164.3pt @3x，行高验算见
    // _buildCard 注释），但顺序变化时每张卡会动画滑到新格，拖拽
    // 让位、排序切换都靠它。拖动中按预览顺序 _dragOrder 排位，
    // 其余时候按 visible。网格仍在外层 ListView 内、自身不滚动，
    // 行为与旧 shrinkWrap + NeverScrollable 一致。
    final byId = <String, SubscriptionEntry>{
      for (final e in visible) e.id: e,
    };
    final preview = _dragOrder;
    final ordered = preview == null
        ? visible
        : <SubscriptionEntry>[
            for (final id in preview)
              if (byId[id] != null) byId[id]!,
          ];
    // 防御：预览顺序与可见集对不上时回落 visible。理论上不会发生
    // ——拖动只在无筛选/默认顺序时启用，此时 visible == entries，
    // 且拖动中指针被占住、筛选/排序改不了。
    final display = ordered.length == visible.length ? ordered : visible;
    return [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: LayoutBuilder(
          builder: (context, constraints) {
            // 卡宽 =（可用宽 - 列间距 12）/ 2；可用宽即屏宽 - 32。
            final cardWidth = (constraints.maxWidth - 12) / 2;
            final rows = (display.length + 1) ~/ 2;
            final gridHeight = (rows * 116 + (rows - 1) * 12).toDouble();
            return SizedBox(
              key: _gridKey,
              height: gridHeight,
              child: Stack(
                // 让位动画途中卡片不被网格边界裁掉（ListView 视口
                // 本身仍会裁，页面观感不受影响）。
                clipBehavior: Clip.none,
                children: [
                  for (var i = 0; i < display.length; i++)
                    AnimatedPositioned(
                      key: ValueKey<String>(display[i].id),
                      duration: const Duration(milliseconds: 240),
                      curve: Curves.easeOutCubic,
                      left: (i % 2) * (cardWidth + 12),
                      top: (i ~/ 2) * 128.0,
                      width: cardWidth,
                      height: 116,
                      child: RepaintBoundary(
                        child: _buildGridCell(display[i], subs, cardWidth)),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    ];
  }

  /// R43：网格单格。筛选/搜索/非默认排序时长按只弹提示不进拖动；
  /// R81：换源中照常渲染可拖卡（点按走队列语义）；可拖时
  /// 用 LongPressDraggable 包卡：长按 400ms 浮起（同尺寸 + 阴影 +
  /// 放大 1.04，跟随手指），原格留 25% 透明度的影子卡占位并随
  /// 预览顺序移动。点按切源与「…」菜单都在卡内，长按获胜后点按
  /// 手势已被手势竞技场拒绝，松手不会误触发切源。网格在 ListView
  /// 内：手指先动则页面滚动获胜、按住不动到长按触发则拖拽接管，
  /// 两者不打架。已知限制：拖到屏幕边缘不自动滚动页面（长卡片
  /// 列表跨屏拖动需先滚到目标附近再长按），不假装支持。
  Widget _buildGridCell(
      SubscriptionEntry entry, SubscriptionManager subs, double cardWidth) {
    if (!_reorderEnabled) {
      return _buildCard(
        entry,
        subs,
        onLongPress: () =>
            showAppToast(context, '切回全部 / 默认顺序后可拖动排序'),
      );
    }
    return LongPressDraggable<String>(
      data: entry.id,
      delay: const Duration(milliseconds: 400),
      feedback: SizedBox(
        width: cardWidth,
        height: 116,
        child: Transform.scale(
          scale: 1.04,
          child: Material(
            // 透明 Material 只为给浮起卡提供默认文字样式（overlay
            // 里没有 Scaffold 的 DefaultTextStyle 兜底）；阴影由
            // 内层 DecoratedBox 的 boxShadow 画，卡面仍是卡片
            // 自己的 surface 色。
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x59000000),
                    blurRadius: 18,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              child: _buildCard(entry, subs, interactive: false),
            ),
          ),
        ),
      ),
      childWhenDragging: Opacity(
        opacity: 0.25,
        child: _buildCard(entry, subs, interactive: false),
      ),
      onDragStarted: () => _onDragStarted(entry, subs),
      onDragUpdate: (details) => _onDragUpdate(details, cardWidth),
      onDragEnd: (details) => _onDragEnd(details, subs, cardWidth),
      child: Listener(
        // 记录按下点在卡内的偏移（被动监听，不参与手势竞技场），
        // 拖动时用它把指针位置换算成浮起卡中心算目标格。
        onPointerDown: (event) => _dragGrabOffset = event.localPosition,
        child: _buildCard(entry, subs),
      ),
    );
  }

  /// R43：长按抬起——触感 + 以当前 entries 顺序为预览顺序起点
  /// （可拖条件保证此时 visible == entries）。
  void _onDragStarted(SubscriptionEntry entry, SubscriptionManager subs) {
    HapticFeedback.mediumImpact();
    setState(() {
      _draggingId = entry.id;
      _dragOriginalOrder = subs.entries.map((e) => e.id).toList();
      _dragOrder = List<String>.of(_dragOriginalOrder!);
    });
  }

  /// R43：拖动中——浮起卡中心落入哪一格，预览顺序就把被拖条目
  /// 移到哪一格，其余卡经 AnimatedPositioned 动画让位；换格时
  /// 轻触感。中心拖出网格（含 28pt 容差）时预览恢复原顺序，
  /// 提示松手即取消。只改预览、不写盘。
  void _onDragUpdate(DragUpdateDetails details, double cardWidth) {
    final draggingId = _draggingId;
    final order = _dragOrder;
    final original = _dragOriginalOrder;
    if (draggingId == null || order == null || original == null) return;
    final local = _dragCenterLocal(details.globalPosition, cardWidth);
    if (local == null) return;
    if (!_insideGrid(local, order.length, cardWidth)) {
      if (!_sameOrder(order, original)) {
        setState(() => _dragOrder = List<String>.of(original));
      }
      return;
    }
    final rows = (order.length + 1) ~/ 2;
    final col = _clampInt(
        ((local.dx - cardWidth / 2) / (cardWidth + 12)).round(), 0, 1);
    final row = _clampInt(((local.dy - 58) / 128).round(), 0, rows - 1);
    var target = row * 2 + col;
    if (target > order.length - 1) target = order.length - 1;
    final current = order.indexOf(draggingId);
    if (current < 0 || current == target) return;
    HapticFeedback.selectionClick();
    setState(() {
      final next = List<String>.of(order);
      next.removeAt(current);
      next.insert(target, draggingId);
      _dragOrder = next;
    });
  }

  /// R43：松手落位——以松手瞬间浮起卡中心是否在网格内（含 28pt
  /// 容差）为准：在内且顺序变了才 reorderEntries 写盘 + 触感；
  /// 在外（拖出网格取消）或顺序没变则丢弃预览、恢复原顺序，
  /// 不写盘。details.offset 是浮起卡左上角的全局坐标，加回抓取
  /// 偏移即指针全局坐标，走与拖动中同一套中心换算。
  void _onDragEnd(
      DraggableDetails details, SubscriptionManager subs, double cardWidth) {
    final order = _dragOrder;
    final original = _dragOriginalOrder;
    final local =
        _dragCenterLocal(details.offset + _dragGrabOffset, cardWidth);
    final commit = order != null &&
        original != null &&
        local != null &&
        _insideGrid(local, order.length, cardWidth) &&
        !_sameOrder(order, original);
    if (commit) {
      subs.reorderEntries(order);
      HapticFeedback.selectionClick();
    }
    if (mounted) {
      setState(() {
        _draggingId = null;
        _dragOrder = null;
        _dragOriginalOrder = null;
      });
    }
  }

  /// R43：指针全局坐标 → 浮起卡中心在网格内的局部坐标。网格
  /// 尚未布局（理论上不会）时返回 null，调用方按取消处理。
  Offset? _dragCenterLocal(Offset globalPointer, double cardWidth) {
    final gridContext = _gridKey.currentContext;
    if (gridContext == null) return null;
    final box = gridContext.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final centerGlobal =
        globalPointer - _dragGrabOffset + Offset(cardWidth / 2, 58);
    return box.globalToLocal(centerGlobal);
  }

  /// R43：卡中心是否在网格矩形内（四边各放宽 28pt 容差，贴边
  /// 松手仍算落位；拖到页头/底栏一带松手则算取消）。
  bool _insideGrid(Offset local, int count, double cardWidth) {
    final rows = (count + 1) ~/ 2;
    final width = cardWidth * 2 + 12;
    final height = (rows * 116 + (rows - 1) * 12).toDouble();
    return local.dx >= -28 &&
        local.dx <= width + 28 &&
        local.dy >= -28 &&
        local.dy <= height + 28;
  }

  bool _sameOrder(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  int _clampInt(int value, int low, int high) =>
      value < low ? low : (value > high ? high : value);

  /// R31 源卡片（对齐 biecuile f026）：深色圆角卡——类型小图标 +
  /// 粗体源名 + 「…」菜单 / 类型·host 副文案（激活时蓝色「当前
  /// 使用」）/ 彩色延迟 + 日期 / 站点数 + 可搜索数。激活卡整卡
  /// 蓝色描边。点卡 = 换源（沿用 R30 的 _swapTo 全链）；
  /// R81 非模态：换源中目标卡内转圈 + 阶段文案、排队卡显示
  /// 「排队中 · 点按取消」，其余卡/菜单/滚动/切 tab 全部照常。
  ///
  /// R33 紧凑验算（mainAxisExtent 116）：内边距上下 8+8=16；
  /// 第 1 行 34（类型图标 34 / 标题 14px ≈ 17 / 紧凑菜单 28，
  /// R31 的 PopupMenuButton 内含 48px IconButton 是旧行高
  /// 136 的主因，已改用 GestureDetector + showMenu）；
  /// 间隙 2 + 副文案 11px 两行 ≈ 27（最坏情况：副文案折行，
  /// 如 biecuile 真机截图「TVBox · 潇洒」；单行时约 14，
  /// 多余空间由 Spacer 吸收）+ 间隙 4 + 延迟行 12px ≈ 15；
  /// Spacer 吸剩余约 2；统计行 14px 图标 ≈ 16。
  /// 固定项合计 ≈ 114 ≤ 116，无溢出余量约 2px。
  /// [interactive] 为 false 时渲染纯展示卡（R43 拖拽浮起卡与原格
  /// 影子卡）：点按/菜单全禁用。[onLongPress] 只在不可拖状态传入
  /// （弹提示）；可拖状态必须为 null，否则 InkWell 的长按识别器会
  /// 与 LongPressDraggable 抢手势、拖拽起不来。
  Widget _buildCard(SubscriptionEntry entry, SubscriptionManager subs,
      {bool interactive = true, VoidCallback? onLongPress}) {
    // R41：卡片「当前使用」标记以 Store.activeSourceId 为准（与顶栏
    // 「当前源」同一真相源）。旧版读本页 SubscriptionManager 实例的
    // activeId，而换源由另一页的实例执行 setActive，本页实例的内存
    // 值收不到通知，直到重进 tab 重建实例才跟上——视频里顶栏已是
    // 唐三、豆儿卡还挂「当前使用」就是这个滞后。Store 为空时回退
    // 到 subs.activeId。
    final storeActiveId = _store?.activeSourceId ?? '';
    // R85/R135：独立音乐资源永不「当前使用」，播放中另行标识。
    final active = !entry.isStandaloneMusic &&
        entry.id == (storeActiveId.isNotEmpty ? storeActiveId : subs.activeId);
    final musicPlaying = entry.isMusic && MusicResources.isPlayingEntry(entry);
    final lxPlaying = entry.isLx &&
        MusicKeepAlive.instance.externalActive &&
        MusicKeepAlive.instance.externalEntryId == entry.id;
    // R57：卡片类型走 effectiveKind（显式 kind 优先）。
    final kind = entry.effectiveKind;
    final swappingThis = _swappingId == entry.id;
    final queuedThis = _queuedId == entry.id;
    // 站点计数：激活且与 Store 当前源一致时显示实时值，否则显示
    // 上次换源成功记下的值，未激活过显示「-」。
    int? siteCount = entry.lastSiteCount;
    int? searchableCount = entry.lastSearchableCount;
    if (active && storeActiveId.isNotEmpty) {
      final sites = _store?.sites ?? const <Site>[];
      if (sites.isNotEmpty) {
        siteCount = sites.length;
        searchableCount = MatchCollector().buildSearchPool(sites).length;
      }
    }
    // R132：资源卡实心灰底改 GlassCard 毛玻璃（半透明 +
    // 模糊 + 细亮边），当前使用态仍蓝边 1.5 标识。
    // R166：网格卡关背景模糊（见 GlassSurface.blur），
    // 几十张卡逐帧模糊是资源页滑动卡顿主因。
    return GlassCard(
      radius: 14,
      blur: false,
      borderColor: active ? Colors.blue : null,
      borderWidth: active ? 1.5 : 0.8,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          // R81：换源中点卡走队列语义（排队/覆盖/取消/忽略），不再禁用。
          onTap: !interactive ? null : () => _startSwap(entry),
          onLongPress: interactive ? onLongPress : null,
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 2, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _typeIcon(kind),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      entry.name,
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.bold),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (swappingThis)
                    const Padding(
                      padding: const EdgeInsets.all(5),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else if (queuedThis)
                    // R81：排队标记（时钟图标，点卡取消排队）。
                    const Padding(
                      padding: const EdgeInsets.all(5),
                      child: Icon(Icons.schedule, size: 18, color: AppTheme.pink),
                    )
                  else
                    // R32：PopupMenuButton 内含 48px IconButton，会把第 1 行
                    // 顶到 48px 高；改用 28px 的 GestureDetector 触发器 +
                    // showMenu，菜单项与 R31 完全一致（见 _showCardMenu）。
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapDown: interactive
                          ? (d) => _menuTapPosition = d.globalPosition
                          : null,
                      onTap: !interactive
                          ? null
                          : () => _showCardMenu(entry),
                      child: const Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(Icons.more_horiz, size: 20),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                // R79：换源中副文案换阶段文案（卡片高度不变）。
                // R81：排队中副文案明示可点按取消。
                swappingThis
                    ? (SourceSwapper.runningStageLabel ?? '切换中…')
                    : queuedThis
                        ? '排队中 · 点按取消'
                        : musicPlaying
                            ? '保活中 · 点按回到页面'
                            : lxPlaying
                                ? '播放中 · 点按打开音源'
                                : (active
                                    ? '当前使用'
                                    : _subLine(entry, kind)),
                style: TextStyle(
                  fontSize: 11,
                  color: (queuedThis || musicPlaying || lxPlaying)
                      ? AppTheme.pink
                      : (active ? Colors.blue : context.text2),
                ),
                // R33：真机截图副文案折两行（如「TVBox · 潇洒」），
                // 源名仍保持单行省略。
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  _latencyLabel(entry),
                  const SizedBox(width: 8),
                  Text(
                    _dateLabel(entry),
                    style: TextStyle(fontSize: 12, color: context.text2),
                  ),
                ],
              ),
              const Spacer(),
              if (entry.isMusic)
                Row(
                  children: [
                    Icon(Icons.music_note,
                        size: 14,
                        color: musicPlaying ? AppTheme.pink : context.text2),
                    const SizedBox(width: 4),
                    Text(musicPlaying ? '保活中' : '点按打开',
                        style: TextStyle(
                            fontSize: 12,
                            color:
                                musicPlaying ? AppTheme.pink : context.text2)),
                  ],
                )
              else if (entry.isLx)
                Row(
                  children: [
                    Icon(Icons.library_music,
                        size: 14,
                        color: lxPlaying ? AppTheme.pink : context.text2),
                    const SizedBox(width: 4),
                    Text(lxPlaying ? '播放中' : '点按打开',
                        style: TextStyle(
                            fontSize: 12,
                            color:
                                lxPlaying ? AppTheme.pink : context.text2)),
                  ],
                )
              else
                Row(
                children: [
                  Icon(Icons.layers_outlined, size: 14, color: context.text2),
                  const SizedBox(width: 4),
                  Text(siteCount?.toString() ?? '-',
                      style: const TextStyle(fontSize: 12)),
                  const SizedBox(width: 14),
                  Icon(Icons.search, size: 14, color: context.text2),
                  const SizedBox(width: 4),
                  Text(searchableCount?.toString() ?? '-',
                      style: const TextStyle(fontSize: 12)),
                ],
              ),
            ],
          ),
          ),
        ),
      ),
    );
  }

  /// 卡片左上角的类型小方图标（Material 图标复刻 biecuile 的
  /// 类型标识，不使用 biecuile 的任何素材）。
  Widget _typeIcon(SubscriptionKind kind) {
    final IconData icon;
    switch (kind) {
      case SubscriptionKind.md5:
        icon = Icons.movie;
        break;
      case SubscriptionKind.js:
        icon = Icons.movie;
        break;
      case SubscriptionKind.json:
        icon = Icons.data_object;
        break;
      case SubscriptionKind.py:
        icon = Icons.code;
        break;
      case SubscriptionKind.live:
        icon = Icons.live_tv;
        break;
      case SubscriptionKind.html:
        // R57：青色地球，与添加行同图标同色。
        icon = Icons.language;
        break;
      case SubscriptionKind.music:
        // R85：粉色音符，与添加行/平台表同图标同色。
        icon = Icons.music_note;
        break;
      case SubscriptionKind.lx:
        // R135：橙色乐库图标，与添加行同图标同色，
        // 与网页音乐粉色音符区分。
        icon = Icons.library_music;
        break;
    }
    return Container(
      // R33：真机截图类型图标约 35pt（x 95→201px，y 567→673px @3x），
      // 取 34；字形按 R32 比例放大（13/20 → 22/34），圆角同比例。
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: context.chip,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Icon(icon,
          size: 22,
          color: kind == SubscriptionKind.html
              ? const Color(0xFF14B8A6)
              : kind == SubscriptionKind.music
                  ? AppTheme.pink
                  : kind == SubscriptionKind.lx
                      ? AppTheme.orange
                      : context.isDark
                          ? Colors.grey.shade300
                          : context.text2),
    );
  }

  /// 副文案：类型 · host（如「MD5 · 9280.kstore.space」），对齐
  /// biecuile 卡片的「TVBox · 潇洒」二级信息位。
  String _subLine(SubscriptionEntry entry, SubscriptionKind kind) {
    // R75：服务型 PY 源卡片形态与普通 PY 一致，副文案标注
    // 直播（形态来自导入识别/激活落盘，未识别不猜）。
    final kindText = entry.pyShape == 'service' && kind == SubscriptionKind.py
        ? 'PY 直播'
        : _kindName(kind);
    // R47：本地源副文案显示本地导入 + 类型（合成 address 无 host）。
    if (entry.isLocal) return '$kindText · 本地导入';
    var host = '';
    try {
      host = Uri.parse(entry.address).host;
    } catch (_) {
      host = '';
    }
    return host.isEmpty ? kindText : '$kindText · $host';
  }

  /// 延迟文案（对齐 biecuile 配色）：<500ms 绿、500ms–2s 橙、
  /// >2s 红；测速中灰色「检测中…」；失败红色「超时」；
  /// 从未测速灰色「未检测」。<1s 显示 ms，≥1s 显示一位小数 s。
  Widget _latencyLabel(SubscriptionEntry entry) {
    // R47：本地源不测速，延迟位显示「本地」。
    if (entry.isLocal) {
      return const Text('本地',
          style: TextStyle(
              fontSize: 12, fontWeight: FontWeight.bold, color: Colors.blue));
    }
    if (_probing.contains(entry.id)) {
      return Text('检测中…',
          style: TextStyle(fontSize: 12, color: context.text2));
    }
    final ms = entry.lastLatencyMs;
    if (ms != null) {
      final label =
          ms < 1000 ? '${ms}ms' : '${(ms / 1000).toStringAsFixed(1)}s';
      final color =
          ms < 500 ? Colors.green : (ms <= 2000 ? Colors.orange : Colors.red);
      return Text(label,
          style: TextStyle(
              fontSize: 12, fontWeight: FontWeight.bold, color: color));
    }
    if (entry.latencyFailed) {
      return const Text('超时',
          style: TextStyle(
              fontSize: 12, fontWeight: FontWeight.bold, color: Colors.red));
    }
    return Text('未检测',
        style: TextStyle(fontSize: 12, color: context.text2));
  }

  /// 日期文案：近时用相对时间（「N 分钟前」，与 biecuile 一致），
  /// 更早用 yyyy-MM-dd；老条目无添加时间显示「—」，不伪造。
  String _dateLabel(SubscriptionEntry entry) {
    final t = entry.addedAt;
    if (t == null) return '—';
    final dt = DateTime.fromMillisecondsSinceEpoch(t);
    final now = DateTime.now();
    final diff = now.difference(dt);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24 && dt.day == now.day) return '${diff.inHours} 小时前';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)}';
  }
}
