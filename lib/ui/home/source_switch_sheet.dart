import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_toast.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../music/music_home_page.dart';
import '../music/music_keepalive.dart';
import '../music/music_resources.dart';
import '../subscribe/source_swapper.dart';

/// 首页源胶囊点开的「切换资源」底部弹层（R35修正）。
///
/// 依据：用户 2026-12-07 21:57 发来的 biecuile 截图
/// （`~/workspace/user/media_library/image/bb3e51cf92400f4e6bd1336709044470.png`）——
/// R35 初版点胶囊跳「资源」Tab 是错的；biecuile 里点左上源胶囊是
/// 在首页上打开这个弹层，hero 海报仍露在弹层上方。
///
/// 弹层内容（全部取自 SubscriptionManager / Store 的真实数据）：
/// 拖拽把手 + 「切换资源」标题 + 搜索 + X；类型筛选胶囊
/// （「全部 N」+ 实际存在的类型各一）；每行 = 圆角胶片图标 +
/// 源名 + 类型副文案 + 当前源右侧粉色 ✓。点行即换源，走与
/// 「资源」Tab 完全相同的 [SourceSwapper] 全链（同一 stage 标签、
/// 同一回滚语义）；成功关弹层，失败留在弹层内并弹出 [stage] 报错。
///
/// 诚实映射（与 R31 资源页胶囊同一口径）：
/// - biecuile 的胶囊是源分组；CatFlix 订阅没有分组字段，胶囊按
///   地址类型筛选（MD5 / JS / JSON / PY），计数来自真实订阅表。
/// - biecuile 行副文案是「TVBox 影视源」；CatFlix 的类型文案是
///   kindLabel（MD5 / JS / JSON / PY），副文案用「MD5 猫源」等
///   类型文本，不写「TVBox 影视源」。
/// - biecuile 每源有品牌图标（如红色蝴蝶）；CatFlix 没有任何源
///   的品牌素材，统一用胶片 glyph，不编造图标。
/// - biecuile 列表里有直播频道行；CatFlix 没有直播源，不渲染。
/// - 标题旁的 ⇄ 图标省略：它在 biecuile 里的功能未知；CatFlix
///   唯一可映射的是「全部测速」，但本弹层行内不显示延迟，测速
///   没有任何可见效果，放上来就是死按钮。测速仍在「资源」页
///   工具栏（那里每卡都显示延迟值）。见 R35 说明。
/// R65：[hint] 为可选副标题（如 push 解析无候选站时
/// 「选个猫源来解析这条夸克网盘分享」），只说明此次打开的
/// 用途，不改换源行为；不传时弹层与原来完全一致。
Future<void> showSourceSwitchSheet(BuildContext context, Store store,
    {String? hint}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    // R46：原实心黑底 sheet 改毛玻璃（hero 仍露在上方，模糊可见）；
    // 高度仍由 SizedBox 写死 0.72 屏高，GlassSurface 只做表面。
    backgroundColor: Colors.transparent,
    builder: (ctx) => SizedBox(
      height: MediaQuery.of(ctx).size.height * 0.72,
      child: GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        // R88：浅色白罩 0.42 压在深色遮罩+海报上发灰发蒙
        // （真机截图），浅色提到 0.72 白毛玻璃；深色 0.42
        // 黑罩不变。内层列表卡 surface 白面与外层靠细边
        // + chip 图标底区分，仍可读。
        tintOpacity: ctx.isDark ? 0.42 : 0.72,
        child: _SourceSwitchSheet(store: store, hint: hint),
      ),
    ),
  );
}

class _SourceSwitchSheet extends StatefulWidget {
  const _SourceSwitchSheet({required this.store, this.hint});

  final Store store;
  final String? hint;

  @override
  State<_SourceSwitchSheet> createState() => _SourceSwitchSheetState();
}

class _SourceSwitchSheetState extends State<_SourceSwitchSheet> {
  SubscriptionManager? _subscriptions;
  late final SourceSwapper _swapper;

  /// 类型筛选（null=全部）、名称搜索、搜索框展开态、正在换源的行。
  SubscriptionKind? _typeFilter;
  String _nameQuery = '';
  bool _searchOpen = false;
  final TextEditingController _searchController = TextEditingController();

  /// R81 非模态换源：本弹层不再持有换源锁——旧版行内转圈 +
  /// 其它行全禁用 + PopScope 锁死关闭（根源是链内提交依赖
  /// context 存活，已在 SourceSwapper._finishSwap 修正）。
  /// 现在换源中可滚动、可点其它行（排队/后点覆盖/再点排队行
  /// 取消，见 SourceSwapper 类注释）、可拖走/X 关闭弹层，
  /// 换源在后台继续并照常提交；重开弹层仍能看到进行中/排队
  /// 行（状态读 SourceSwapper 跨页静态状态，含资源页发起的）。
  String? get _swappingId => SourceSwapper.runningEntryId;
  String? get _queuedId => SourceSwapper.queuedEntryId;

  @override
  void initState() {
    super.initState();
    _swapper = SourceSwapper(store: widget.store);
    // R41：同时监听 Store——当前源以 Store.activeSourceId 为准，换源
    // 成功后 Store 通知到本弹层时勾选立即跟上，不依赖本页 manager 实例。
    widget.store.addListener(_onStoreChanged);
    // R81：换源状态变化（进入/阶段/排队/取消/完成）重画行内进度。
    SourceSwapper.swapStateRevision.addListener(_onSwapStateChanged);
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      final manager = SubscriptionManager(prefs);
      manager.addListener(_onSubscriptionsChanged);
      setState(() => _subscriptions = manager);
    });
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    SourceSwapper.swapStateRevision.removeListener(_onSwapStateChanged);
    _subscriptions?.removeListener(_onSubscriptionsChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onSwapStateChanged() {
    if (mounted) setState(() {});
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  void _onSubscriptionsChanged() {
    if (mounted) setState(() {});
  }

  /// R55：运行时已激活判定——Store.activeSourceId 是运行时真相
  /// 源（R41 口径）。持久化 active（subs.activeId）与运行时
  /// 不一致 = 冷启动恢复未完成/失败，该行必须可点重试（旧版
  /// 把持久化 active 行直接禁用，恢复失败后在弹层里点不动、
  /// 无法重试，只能去资源页）。
  bool _isRuntimeActive(SubscriptionEntry entry) =>
      widget.store.activeSourceId.isNotEmpty &&
      entry.id == widget.store.activeSourceId;

  /// 持久化 active 但运行时未激活（冷启动恢复失败/进行中）。
  bool _isPersistedNotActive(
          SubscriptionEntry entry, SubscriptionManager subs) =>
      entry.id == subs.activeId && !_isRuntimeActive(entry);

  /// 点行换源：与「资源」Tab 的卡片点按同一条链（见 [SourceSwapper]）。
  /// 成功且弹层还在时关弹层（首页胶囊随 Store 通知刷新为新源名）；
  /// 失败留在弹层内，[stage] 报错已由换源链弹出。运行时已激活的
  /// 行不做任何事；持久化 active 但未激活的行走全链重新激活（R55）。
  /// R81 非模态：换源中点其它行走队列语义（排队/覆盖/取消/忽略），
  /// 中途关弹层换源照常在后台完成并提交，不再锁关闭。
  Future<void> _startSwap(SubscriptionEntry entry) async {
    final subs = _subscriptions;
    if (subs == null) return;
    // R85：网页音乐独立资源点行 = 关弹层打开保活音乐页，
    // 不换猫源。
    if (entry.isMusic) {
      Navigator.pop(context);
      MusicResources.openEntry(entry);
      return;
    }
    // R135：LX 音源点行 = 关弹层打开洛雪音源页，不换猫源。
    if (entry.isLx) {
      final navigator = Navigator.of(context);
      navigator.pop();
      unawaited(navigator.push(
        MaterialPageRoute<void>(builder: (_) => MusicHomePage(initialEntry: entry)),
      ));
      return;
    }
    // R57：当前源已是该 HTML 网页时点行 = 关弹层回媒体页
    // 看网页（本弹层也从 HTML 工具条打开）；普通当前源行
    // 仍不做事。R81：有排队请求时点当前源 = 取消排队保持现状
    //（与 sources_page 同口径）。
    if (_isRuntimeActive(entry)) {
      // 同址升级为 HTML 的当前源尚未登记整页态时不早退，
      // 落到换源链登记（与 sources_page 同口径）。
      if (!entry.isHtml || widget.store.activeHtmlEntry?.id == entry.id) {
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
        if (entry.isHtml) Navigator.pop(context);
        return;
      }
    }
    final ok = await _swapper.swap(context, entry, subs);
    if (!mounted) return;
    if (ok) {
      // R57：切到 HTML 后确保落在媒体页整页显示网页。
      if (entry.isHtml) widget.store.setSelectedTab('media');
      Navigator.pop(context);
    }
  }

  /// 类型筛选胶囊（与 sources_page._buildCapsules 同口径：全部 +
  /// 实际存在的类型各一，带计数；选中态 App 粉填充白字）。
  List<SubscriptionEntry> _visibleEntries(SubscriptionManager subs) {
    return subs.entries.where((e) {
      // R57：effectiveKind（含显式 kind）。
      if (_typeFilter != null && e.effectiveKind != _typeFilter) {
        return false;
      }
      if (_nameQuery.isNotEmpty &&
          !e.name.toLowerCase().contains(_nameQuery.toLowerCase())) {
        return false;
      }
      return true;
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final subs = _subscriptions;
    // R81：删除 PopScope(canPop: !_swapping) 锁关闭——换源中
    // 可拖走/X/点遮罩关闭弹层，换源后台继续并照常提交。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 拖拽把手（对标截图弹层顶部）。
        Center(
          child: Container(
            margin: const EdgeInsets.only(top: 10, bottom: 6),
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: context.text1.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        _buildHeader(),
        if (widget.hint != null && widget.hint!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Text(
              widget.hint!,
              style: TextStyle(color: context.text2, fontSize: 13),
            ),
          ),
        if (_searchOpen) _buildSearchField(),
        if (subs != null) _buildCapsules(subs),
        Expanded(
          child: subs == null
              ? const Center(child: CircularProgressIndicator())
              : _buildList(subs),
        ),
      ],
    );
  }

  /// 标题行：大标题「切换资源」+ 搜索圆钮 + X 圆钮（对标截图；
  /// ⇄ 图标省略，原因见本文件头注释）。
  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 16, 4),
      child: Row(
        children: [
          Text('切换资源',
              style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  color: context.text1)),
          const Spacer(),
          _headerCircleButton(
            icon: Icons.search,
            iconColor: AppTheme.pink,
            tooltip: '按名称搜索',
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
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: context.text1.withValues(alpha: 0.1),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, size: 20, color: iconColor),
      ),
    );
  }

  /// 搜索展开的内联名称筛选框（与 sources_page._buildSearchField 同款）。
  Widget _buildSearchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      child: TextField(
        controller: _searchController,
        autofocus: true,
        decoration: InputDecoration(
          hintText: '按名称筛选源',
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

  Widget _buildCapsules(SubscriptionManager subs) {
    final counts = <SubscriptionKind, int>{};
    for (final e in subs.entries) {
      final k = e.effectiveKind;
      counts[k] = (counts[k] ?? 0) + 1;
    }
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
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
              // 选中粉底白字保留；未选中 chip 面上走语义色。
              color: selected ? Colors.white : context.text1,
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

  /// 行副文案：类型文本（诚实映射，见本文件头注释；不用「TVBox 影视源」）。
  String _subLine(SubscriptionEntry entry) {
    // R47：本地导入源标明来源（合成 address 无 host 可显示）。
    final prefix = entry.isLocal ? '本地 · ' : '';
    switch (entry.effectiveKind) {
      case SubscriptionKind.md5:
        return '${prefix}MD5 猫源';
      case SubscriptionKind.js:
        return '${prefix}JS 猫源';
      case SubscriptionKind.json:
        return '${prefix}JSON 配置';
      case SubscriptionKind.py:
        return '${prefix}PY 源';
      case SubscriptionKind.live:
        return '${prefix}直播列表';
      case SubscriptionKind.html:
        return '${prefix}HTML 网页';
      case SubscriptionKind.music:
        return '${prefix}网页音乐 · 独立切换';
      case SubscriptionKind.lx:
        return '${prefix}洛雪音源 · 独立切换';
    }
  }

  Widget _buildList(SubscriptionManager subs) {
    if (subs.entries.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.movie_outlined, size: 40, color: context.text3),
            const SizedBox(height: 12),
            Text('还没有源',
                style: TextStyle(fontSize: 16, color: context.text1)),
            const SizedBox(height: 6),
            Text('去「资源」页点 + 添加订阅',
                style: TextStyle(color: context.text2, fontSize: 13)),
            const SizedBox(height: 16),
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                widget.store.setSelectedTab('resource');
              },
              child: const Text('去资源页添加'),
            ),
          ],
        ),
      );
    }
    final visible = _visibleEntries(subs);
    if (visible.isEmpty) {
      return const Center(child: Text('没有符合条件的源'));
    }
    // 内层列表卡（对标截图：胶囊下方一块圆角深色面板装全部行）。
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
          itemCount: visible.length,
          separatorBuilder: (_, __) => Divider(
            height: 1,
            thickness: 1,
            color: context.text1.withValues(alpha: 0.06),
            indent: 72,
            endIndent: 16,
          ),
          itemBuilder: (_, i) => _buildRow(visible[i], subs),
        ),
      ),
    );
  }

  /// 源行（对标截图）：圆角胶片图标 + 源名 + 类型副文案 + 当前源
  /// 右侧粉色 ✓；换源中的行显示粉色转圈 + 阶段文案，排队行显示
  /// 时钟 + 「排队中 · 点按取消」。
  /// R55：运行时已激活才显示 ✓；持久化 active 但未激活的行
  /// 副文案明示「未激活 · 点按重新激活」且可点。
  /// R81 非模态：换源中所有行可点（排队/覆盖/取消/忽略走队列
  /// 语义）；当前源行仅在有换源进行/排队时可点（取消排队或
  /// 明示不可取消），空闲时仍禁用；当前 HTML 行照常可点回网页。
  Widget _buildRow(SubscriptionEntry entry, SubscriptionManager subs) {
    // R85/R135：独立音乐资源无当前/未激活态，播放中另行标识。
    final active = !entry.isStandaloneMusic && _isRuntimeActive(entry);
    final notActivated =
        !entry.isStandaloneMusic && _isPersistedNotActive(entry, subs);
    final musicPlaying =
        entry.isMusic && MusicResources.isPlayingEntry(entry);
    final lxPlaying = entry.isLx &&
        MusicKeepAlive.instance.externalActive &&
        MusicKeepAlive.instance.externalEntryId == entry.id;
    final swappingThis = _swappingId == entry.id;
    final queuedThis = _queuedId == entry.id;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: (active &&
                !entry.isHtml &&
                !SourceSwapper.isSwapRunning &&
                _queuedId == null)
            ? null
            : () => _startSwap(entry),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: context.chip,
                  borderRadius: BorderRadius.circular(12),
                ),
                // R57：HTML 行青色地球；R85 音乐行粉色音符；
                // 其余胶片图标不变。
                child: Icon(
                  entry.isMusic
                      ? Icons.music_note
                      : entry.isLx
                          ? Icons.library_music
                          : entry.isHtml
                              ? Icons.language
                              : Icons.movie,
                  size: 24,
                  color: entry.isMusic
                      ? AppTheme.pink
                      : entry.isLx
                          ? AppTheme.orange
                          : entry.isHtml
                              ? const Color(0xFF14B8A6)
                              : context.text1,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.name,
                      style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: context.text1),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      // R79：换源中副文案换阶段文案（行高不变）。
                      // R81：排队中副文案明示可点按取消。
                      swappingThis
                          ? (SourceSwapper.runningStageLabel ?? '切换中…')
                          : queuedThis
                              ? '排队中 · 点按取消'
                              : musicPlaying
                                  ? '保活中 · 点按回到页面'
                                  : lxPlaying
                                      ? '播放中 · 点按打开音源'
                                      : (notActivated
                                      ? '未激活 · 点按重新激活'
                                      : _subLine(entry)),
                      style: TextStyle(
                          fontSize: 13,
                          color: (swappingThis ||
                                  queuedThis ||
                                  notActivated ||
                                  musicPlaying ||
                                  lxPlaying)
                              ? AppTheme.pink
                              : context.text2),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (swappingThis)
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor:
                        AlwaysStoppedAnimation<Color>(AppTheme.pink),
                  ),
                )
              else if (queuedThis)
                const Icon(Icons.schedule, size: 20, color: AppTheme.pink)
              else if (active)
                const Icon(Icons.check, size: 24, color: AppTheme.pink)
              else if (notActivated)
                const Icon(Icons.refresh, size: 22, color: AppTheme.pink),
            ],
          ),
        ),
      ),
    );
  }
}
