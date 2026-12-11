import 'package:flutter/material.dart';

import '../../core/app_settings.dart';
import '../../data/store.dart';
import '../../player/media_badge.dart';
import '../../player/play_settings.dart';
import '../../services/trakt/trakt_service.dart';
import '../../widgets/theme.dart';
import '../config/config_page.dart';
import '../home/home_page.dart' show kDiagVersion;
import '../log/log_sessions_page.dart';
import '../player/play_settings_page.dart';
import '../settings/account_management_page.dart';
import '../settings/config_center_page.dart';
import '../settings/general_settings_pages.dart';
import '../settings/media_badge_settings_page.dart';
import '../settings/pan_login_status_page.dart';
import 'data_storage_page.dart';
import 'user_agreement_page.dart';

/// R30：设置 Tab 本页。
///
/// 此前 case 5 把 SourcesPage 挂在「设置」Tab 下（标题却是「订阅与源」），
/// 与 case 4 的误挂叠加，让用户以为资源页从没变过。R30 起：
/// - 资源 Tab = SourcesPage（添加/切换猫源与 PY 源、站点总览）；
/// - 设置 Tab = 本页：全局工具与信息的索引——配置中心、日志中心、
///   脚本缓存、关于；每项都复用既有页面/逻辑，不新造设置项。
/// 与资源页重复出现的入口（配置中心/日志/缓存）是全局工具，两处可达
/// 是有意保留，避免老用户在原位置找不到（见 R30 说明的取舍说明）。
///
/// R33：视觉对齐 biecuile 设置页（用户 2026-12-07 截图 eb0716fe）：
/// 去掉 AppBar，改用与 R32 资源页一致的页内大标题「设置」；5 个真实
/// 入口按「源与内容 / 诊断与存储 / 关于」分组，每组一张圆角深色卡片，
/// 每行彩色圆图标 + 粗标题 + 灰色副标题 + 右箭头。biecuile 的外观 /
/// 首页与导航 / 组件 / 搜索与输入 / 播放 / 媒体徽章 / 账号管理 /
/// AI 大模型 / AI 写改源在 CatFlix 没有对应功能（无播放设置页、无
/// AI、无组件与账号体系），一律省略，不造死行、开关或占位。5 个入口
/// 的导航与行为与 R32 完全一致，只改呈现。
///
/// R33 修订版：按用户 2026-12-07 晚新发的两张 biecuile 设置页全截图
/// （b57c2535…、ca1464a8…）逐行核对 CatFlix 真实能力后扩展，分组改
/// 为 biecuile 的「账号与服务 / 数据 / 关于」：
/// - 「猫源配置与网盘登录」→ 既有 ConfigPage（v1 的「配置中心」同
///   一个入口，仅改用 biecuile 的行名；副标题只写实话：打开当前源
///   自带配置页，网盘登录在该配置页内完成——CatFlix 没有独立的网盘
///   登录流程，见 video_detail_page.dart 的网盘未登录引导）。
/// - 「数据与存储」→ 新建 DataStoragePage：脚本缓存（实时大小 +
///   清除，原 v1 行原样移入）与搜索历史（条数 + 清除，复用
///   SearchPage 的 search_history_v1 键）；备份恢复、下载管理、观看
///   历史没有对应功能，不写进副标题、不做占位行。
/// - 「用户协议」→ 新建 UserAgreementPage：纯静态页，CatFlix 自己
///   写的简短协议文本 + 版本行，不抄 biecuile 的协议。
/// - 「关于 CatFlix」保留在「关于」组，行为与 v1 一致（无箭头、不可点）。
/// - 「通用」组整体省略：外观（app.dart 把 theme/darkTheme/themeMode
///   硬编码为 AppTheme.dark()/ThemeMode.dark，没有任何主题偏好存取，
///   本文件无权改 app.dart，存一个没人读的偏好就是假开关）、播放的
///   倍速/字幕/手势（仍无用户可调设置；R41 起默认内核与失败自动切换
///   是真实设置，见本页「播放」组）、首页与导航 / 搜索与输入 /
///   媒体徽章（无栏目显隐、轮播开关、搜索上限偏好；lib 内
///   badge/4K/HDR/Dolby 零命中）都没有真实对应物。
/// - 仍省略：组件、AI 大模型、AI 写/改源、TV友好功能、推送识别——
///   CatFlix 完全没有对应功能；账号管理：R41 起为真实入口（TMDB +
///   Trakt，见本页「账号管理」行）；Bangumi/服务代理同样不存在。
/// - 右上角粉色搜索图标是真实的：点按展开搜索框，按标题/副标题过滤
///   本页各行，空结果显示「没有匹配的设置」；过滤后空组整组隐藏。
/// R41：账号与服务组改挂「账号管理」容器行（TMDB + Trakt 两项，
/// 见 lib/ui/settings/account_management_page.dart）；「播放」组
/// 新增（默认内核 MPV/AVPlayer + 失败自动切换，见
/// lib/ui/player/play_settings_page.dart）。其余原入口的导航与
/// 行为与 v1 完全一致，只改呈现与分组位置。
///
/// R46 设置对齐（biecuile 设置视频逐帧核对后）：分组重组为
/// biecuile 的「通用 / 账号与服务 / 数据 / 关于」。此前「通用组
/// 整体省略」的结论作废——外观（主题/字号/液态玻璃，见
/// core/app_settings.dart + app.dart）、首页与导航（轮播海报/
/// 自动滚动/数据源）、搜索与输入（记录/清除搜索历史）现在都有
/// 真实接线，子页见 ui/settings/general_settings_pages.dart；
/// 播放、媒体徽章按 biecuile 位置并入通用组。仍省略（无后端、
/// 不做死行）：组件、AI 大模型、AI 写/改源、TV 友好、推送识别、
/// 匿名启动统计。原有全部入口（资源/猫源配置与网盘登录/账号
/// 管理/日志中心/数据与存储/用户协议/关于）保留，导航不变。
class SettingsTabPage extends StatefulWidget {
  const SettingsTabPage({super.key, required this.store});

  final Store store;

  @override
  State<SettingsTabPage> createState() => _SettingsTabPageState();
}

class _SettingsTabPageState extends State<SettingsTabPage> {
  final TextEditingController _searchController = TextEditingController();
  bool _searching = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    TraktService.instance.load();
    TraktService.instance.addListener(_onTraktChanged);
    PlaySettings.instance.addListener(_onTraktChanged);
    // R46：外观行右侧当前模式、播放行默认倍速随设置即时刷新。
    AppSettings.instance.addListener(_onTraktChanged);
  }

  @override
  void dispose() {
    TraktService.instance.removeListener(_onTraktChanged);
    PlaySettings.instance.removeListener(_onTraktChanged);
    AppSettings.instance.removeListener(_onTraktChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onTraktChanged() {
    if (mounted) setState(() {});
  }

  Color _surfaceColor() => Theme.of(context).brightness == Brightness.dark
      ? AppTheme.darkSurface
      : AppTheme.lightSurface;

  /// 搜索过滤：标题或副标题含查询串即保留；查询为空时全部保留。
  bool _matches(String title, String subtitle) {
    final q = _query.trim();
    if (q.isEmpty) return true;
    return title.contains(q) || subtitle.contains(q);
  }

  void _toggleSearch() {
    setState(() {
      _searching = !_searching;
      if (!_searching) {
        _query = '';
        _searchController.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // Trakt 行的副标题/状态文案由服务在 build 时计算，_matches 与
    // _buildRow 用同一份字符串，搜索「Trakt」「追剧同步」「未登录」
    // 等词才能命中本行。
    final trakt = TraktService.instance;
    final traktSubtitle = trakt.isLoggedIn
        ? '已登录：${trakt.username ?? '已登录'}，追剧与 Trakt 同步'
        : '登录后追剧与 Trakt watchlist 同步';
    // 每组先按查询过滤行，空组整组不渲染（_buildCard 会跳过 null 行，
    // 这里再以 any 决定组标题是否出现）。
    // R46：通用组（biecuile 顺序：外观 / 首页与导航 / 搜索与输入 /
    // 播放 / 媒体徽章；组件无对应功能省略）。外观行右侧显示当前
    // 模式中文，副标题随模式写实话（如「深色、液态玻璃、字号」）。
    final appSettings = AppSettings.instance;
    final appearanceSubtitle =
        '${appSettings.themeModeLabel}、液态玻璃、字号';
    final generalRows = <Widget?>[
      _matches('外观 深色 浅色 跟随系统', appearanceSubtitle)
          ? _buildRow(
              color: const Color(0xFF5E5CE6),
              icon: Icons.brightness_6_rounded,
              title: '外观',
              subtitle: appearanceSubtitle,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(appSettings.themeModeLabel,
                      style: const TextStyle(
                          fontSize: 15, color: Colors.grey)),
                  const Icon(Icons.chevron_right, color: Colors.grey),
                ],
              ),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const AppearanceSettingsPage()),
              ),
            )
          : null,
      _matches('首页与导航', '首页轮播海报、自动滚动与数据源')
          ? _buildRow(
              color: const Color(0xFF0A84FF),
              icon: Icons.home_rounded,
              title: '首页与导航',
              subtitle: '首页轮播海报、自动滚动与数据源',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const HomeNavSettingsPage()),
              ),
            )
          : null,
      _matches('搜索与输入', '搜索历史记录与清除')
          ? _buildRow(
              color: const Color(0xFF64D2FF),
              icon: Icons.keyboard_rounded,
              title: '搜索与输入',
              subtitle: '搜索历史记录与清除',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const SearchInputSettingsPage()),
              ),
            )
          : null,
    ];
    final accountRows = <Widget?>[
      // R71：配置中心（网盘登录 / 站源设置 / 综合设置 / 备份数据），
      // 与首页「切换平台」底弹「配置中心」行进同一页。
      _matches('配置中心 网盘登录 站源设置 综合设置 备份数据', '网盘登录 · 站源设置 · 综合设置 · 备份数据')
          ? _buildRow(
              color: const Color(0xFF5856D6),
              icon: Icons.settings_rounded,
              title: '配置中心',
              subtitle: '网盘登录 · 站源设置 · 综合设置 · 备份数据',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) =>
                        ConfigCenterPage(store: widget.store)),
              ),
            )
          : null,
      _matches('资源（订阅与源）', '添加 / 切换猫源与 PY 源、查看当前源站点')
          ? _buildRow(
              color: const Color(0xFF4A90E2),
              icon: Icons.inventory_2_rounded,
              title: '资源（订阅与源）',
              subtitle: '添加 / 切换猫源与 PY 源、查看当前源站点',
              onTap: () => widget.store.setSelectedTab('resource'),
            )
          : null,
      _matches('猫源配置与网盘登录', '打开当前源自带配置页，可在其中登录网盘')
          ? _buildRow(
              color: const Color(0xFFFF3B30),
              icon: Icons.public,
              title: '猫源配置与网盘登录',
              subtitle: '打开当前源自带配置页，可在其中登录网盘',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const ConfigPage()),
              ),
            )
          : null,
      // R70：网盘登录状态页（对标 biecuile 配置中心「网盘登录」：
      // 夸克/百度 Cookie 状态）。CatFlix 今天没有网盘登录存储，
      // 两卡如实显示「未配置」，登录仍在源配置页内完成，见子页注释。
      _matches('网盘登录 夸克 百度 Cookie 未配置', '夸克 / 百度登录状态：未配置时请在源配置页登录')
          ? _buildRow(
              color: const Color(0xFF32ADE6),
              icon: Icons.cloud_outlined,
              title: '网盘登录',
              subtitle: '夸克 / 百度登录状态：未配置时请在源配置页登录',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const PanLoginStatusPage()),
              ),
            )
          : null,
      // R41：Trakt 行移入「账号管理」容器页（TMDB + Trakt 两行），
      // 本页只留一个入口行；_matches 的标题/副标题含 TMDB、Trakt、
      // 账号管理关键词，搜索三词都能命中本行。
      _matches('账号管理 TMDB Trakt', 'TMDB 与 Trakt 账号 $traktSubtitle')
          ? _buildRow(
              color: AppTheme.pink,
              icon: Icons.manage_accounts,
              title: '账号管理',
              subtitle: 'TMDB 与 Trakt 账号',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const AccountManagementPage()),
              ),
            )
          : null,
    ];
    // R41 播放行 + R43 媒体徽章行，R46 起按 biecuile 位置并入
    // 通用组（接在搜索与输入之后）。
    final playSettings = PlaySettings.instance;
    final playSubtitle =
        '默认内核 ${playSettings.kernel.label} · 默认倍速 ${playSettings.defaultRate}x · 失败自动切换内核${playSettings.autoSwitchKernel ? '开' : '关'}';
    generalRows.addAll(<Widget?>[
      _matches('播放 内核 倍速', playSubtitle)
          ? _buildRow(
              color: const Color(0xFFFF9500),
              icon: Icons.play_circle_outline,
              title: '播放',
              subtitle: playSubtitle,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const PlaySettingsPage()),
              ),
            )
          : null,
      // R43：媒体徽章（biecuile「通用」组同名行，R46 起归通用组）。
      // 开关/徽章包是真实设置，见 media_badge_settings_page。
      _matches('媒体徽章', '4K、杜比、HDR 等规格徽章的开关、显示位置和徽章包')
          ? ListenableBuilder(
              listenable: MediaBadgeSettings.instance,
              builder: (context, _) {
                final badge = MediaBadgeSettings.instance;
                return _buildRow(
                  color: const Color(0xFFAF52DE),
                  icon: Icons.workspace_premium_outlined,
                  title: '媒体徽章',
                  subtitle: '4K、杜比、HDR 等规格徽章的开关、显示位置和徽章包',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(badge.enabled ? '徽章包' : '已关闭',
                          style: const TextStyle(
                              fontSize: 15, color: Colors.grey)),
                      const Icon(Icons.chevron_right, color: Colors.grey),
                    ],
                  ),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => const MediaBadgeSettingsPage()),
                  ),
                );
              },
            )
          : null,
    ]);
    final dataRows = <Widget?>[
      _matches('日志中心', '运行日志 / 引擎诊断 / 崩溃快照，可复制导出')
          ? _buildRow(
              color: const Color(0xFF34C759),
              icon: Icons.article_outlined,
              title: '日志中心',
              subtitle: '运行日志 / 引擎诊断 / 崩溃快照，可复制导出',
              onTap: () => Navigator.of(context).pushNamed('/logs'),
            )
          : null,
      // R64：运行日志（按启动会话落盘）：会话列表查看、导出某次、
      // 删除某次、清空全部；超 20 次自动删旧。
      _matches('运行日志 会话', '按每次启动会话查看、导出、删除日志')
          ? _buildRow(
              color: const Color(0xFF30B0C7),
              icon: Icons.history_rounded,
              title: '运行日志',
              subtitle: '按每次启动会话查看、导出、删除日志',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const LogSessionsPage()),
              ),
            )
          : null,
      _matches('数据与存储', '备份恢复、下载管理、缓存与观看历史')
          ? _buildRow(
              color: const Color(0xFF8E8E93),
              icon: Icons.archive,
              title: '数据与存储',
              subtitle: '备份恢复、下载管理、缓存与观看历史',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => DataStoragePage(store: widget.store)),
              ),
            )
          : null,
    ];
    final aboutRows = <Widget?>[
      _matches('用户协议', 'CatFlix 使用协议')
          ? _buildRow(
              color: const Color(0xFF5856D6),
              icon: Icons.description_outlined,
              title: '用户协议',
              subtitle: 'CatFlix 使用协议',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const UserAgreementPage()),
              ),
            )
          : null,
      _matches('关于 CatFlix', 'CatFlix $kDiagVersion · 部署目标 iOS 15.0')
          ? _buildRow(
              color: const Color(0xFF14B8A6),
              icon: Icons.info_outline,
              title: '关于 CatFlix',
              subtitle: 'CatFlix $kDiagVersion · 部署目标 iOS 15.0',
              onTap: null,
              showChevron: false,
            )
          : null,
    ];

    final hasAnyRow = generalRows.any((r) => r != null) ||
        accountRows.any((r) => r != null) ||
        dataRows.any((r) => r != null) ||
        aboutRows.any((r) => r != null);

    return Scaffold(
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
            child: Row(
              children: [
                const Text('设置',
                    style:
                        TextStyle(fontSize: 26, fontWeight: FontWeight.bold)),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.search,
                      color: AppTheme.pink, size: 26),
                  tooltip: '搜索设置',
                  onPressed: _toggleSearch,
                ),
              ],
            ),
          ),
          if (_searching)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
              child: TextField(
                controller: _searchController,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: '搜索设置',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.clear, size: 20),
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                        ),
                  filled: true,
                  fillColor: _surfaceColor(),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
          Expanded(
            child: hasAnyRow
                ? ListView(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    children: [
                      if (generalRows.any((r) => r != null)) ...[
                        _buildSectionHeader('通用'),
                        _buildCard(generalRows),
                      ],
                      if (accountRows.any((r) => r != null)) ...[
                        _buildSectionHeader('账号与服务'),
                        _buildCard(accountRows),
                      ],
                      if (dataRows.any((r) => r != null)) ...[
                        _buildSectionHeader('数据'),
                        _buildCard(dataRows),
                      ],
                      if (aboutRows.any((r) => r != null)) ...[
                        _buildSectionHeader('关于'),
                        _buildCard(aboutRows),
                      ],
                    ],
                  )
                : const Center(
                    child: Text('没有匹配的设置',
                        style: TextStyle(fontSize: 15, color: Colors.grey)),
                  ),
          ),
        ],
      ),
    );
  }

  /// biecuile 式分组标题：卡片上方的小号灰字。
  Widget _buildSectionHeader(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text,
        style: const TextStyle(fontSize: 13, color: Colors.grey),
      ),
    );
  }

  /// biecuile 式分组卡片：一张圆角深色卡片，行与行之间细分隔线
  /// （分隔线从图标右侧起，与 biecuile 截图一致）。null 行（被搜索
  /// 过滤掉的）直接跳过，不留空位与分隔线。
  Widget _buildCard(List<Widget?> rows) {
    final visible = rows.whereType<Widget>().toList();
    final children = <Widget>[];
    for (var i = 0; i < visible.length; i++) {
      if (i > 0) {
        children.add(const Divider(height: 1, indent: 72, endIndent: 0));
      }
      children.add(visible[i]);
    }
    return Container(
      decoration: BoxDecoration(
        color: _surfaceColor(),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(children: children),
    );
  }

  /// biecuile 式行：彩色圆图标 + 粗标题 + 灰色副标题（最多 2 行）+
  /// 右箭头。onTap 为 null 时整行不可点（关于行沿用 R32 的行为：无动作）。
  Widget _buildRow({
    required Color color,
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback? onTap,
    Widget? trailing,
    bool showChevron = true,
  }) {
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            child: Icon(icon, color: Colors.white, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.bold)),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, color: Colors.grey),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          trailing ??
              (showChevron
                  ? const Icon(Icons.chevron_right, color: Colors.grey)
                  : const SizedBox.shrink()),
        ],
      ),
    );
    if (onTap == null) return row;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: row,
      ),
    );
  }
}
