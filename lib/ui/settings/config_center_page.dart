import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_settings.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../data/backup_service.dart';
import '../../data/download_manager.dart';
import '../../data/store.dart';
import '../../engine/runtime.dart';
import '../../player/play_settings.dart';
import '../../services/pan_login_service.dart';
import '../../widgets/theme.dart';
import '../config/config_page.dart';
import '../home/source_switch_sheet.dart';
import '../player/play_settings_page.dart';
import 'backup_restore_page.dart';
import 'general_settings_pages.dart';
import 'media_badge_settings_page.dart';
import 'pan_login_status_page.dart';
import '../../widgets/glass_surface.dart';

/// R71：配置中心（首页「切换平台」底弹「配置中心」行、设置 Tab
/// 「配置中心」行、盘搜失败「去配置中心登录」都进同一页）。
///
/// 对标 biecuile 配置中心（~/workspace/catflix-r70/video/
/// biecuile-tmdb-top.mp4 帧与拼图 contact-tmdb.jpg）：点「配置中心」
/// 进一整页，顶部状态行 + 四个分组。本页只画 CatFlix 真实有的：
///
/// - 顶部状态行：登录状态是否已检测（蜘蛛侧 /status 实测成功即
///   「登录状态已检测」，否则「登录状态未检测」）· 本地配置字节数
///   （GET /config 响应体真实长度，取不到就不画该段）· 服务地址
///   （动态端口 127.0.0.1:PORT，引擎未就绪时写「源引擎未就绪」，
///   不画假端口）。biecuile 的扫码配置页、通用配置页（弹幕服务 /
///   Apple Music 行）在 CatFlix 没有后端，一律不画。
/// - 四个 Tab：网盘登录 / 站源设置 / 综合设置 / 备份数据。
///   网盘登录嵌 R70 状态页抽出的 PanLoginStatusView；站源设置
///   进既有资源/源管理（不另造）；综合设置复用既有设置项（播放/
///   外观等真实项）；备份数据复用 R43 本地备份/恢复。没有的项
///   不画假行。
/// - 站点名启发式 [isConfigSite]：部分源的站点清单里自带一个
///   叫「配置 [设置]」/「配置中心」的站点（用户视频 our-config.mp4
///   的平台底弹九宫格里就有，点按原先进空搜索页）。这种站点名不
///   是可搜的片源，点按改开本页；判断只看站点名，不动站点数据。
///   不依赖该启发式的可靠入口是底弹里常驻的「配置中心」行。
class ConfigCenterPage extends StatefulWidget {
  const ConfigCenterPage({
    super.key,
    required this.store,
    this.initialTab = 0,
  });

  final Store store;

  /// 打开时默认选中的 Tab（0 网盘登录 / 1 站源设置 /
  /// 2 综合设置 / 3 备份数据）。盘搜失败直达网盘登录传 0。
  final int initialTab;

  /// 源站点清单里的「配置」站点：名是「配置」「配置中心」或以
  /// 「配置 / 配置[ / 配置| / 配置中心」开头的站点。点按应开
  /// 配置中心，而不是进空搜索页。只看站点名，不改站点数据。
  static bool isConfigSite(Site site) {
    final name = site.displayName.trim();
    return name == '配置' ||
        name == '配置中心' ||
        name.startsWith('配置 ') ||
        name.startsWith('配置[') ||
        name.startsWith('配置|') ||
        name.startsWith('配置中心');
  }

  @override
  State<ConfigCenterPage> createState() => _ConfigCenterPageState();
}

class _ConfigCenterPageState extends State<ConfigCenterPage> {
  @override
  void initState() {
    super.initState();
    AppLogger.instance.info(
      '[stage=config-center] open initialTab=${widget.initialTab}',
      screen: '设置',
      operation: 'config-center',
    );
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      initialIndex: widget.initialTab.clamp(0, 3),
      child: Scaffold(
      extendBodyBehindAppBar: true,
        appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
          title: const Text('配置中心'),
          bottom: const TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
              Tab(text: '网盘登录'),
              Tab(text: '站源设置'),
              Tab(text: '综合设置'),
              Tab(text: '备份数据'),
            ],
          ),
        ),
        body: AmbientPage(topInset: true, child: Column(
          children: [
            const _ConfigStatusCard(),
            Expanded(
              child: TabBarView(
                children: [
                  const PanLoginStatusView(),
                  _SourceSettingsTab(store: widget.store),
                  const _GeneralSettingsTab(),
                  const _BackupTab(),
                ],
              ),
            ),
          ],
        )),
      ),
    );
  }
}

/// 顶部状态卡：登录状态检测结果 · 本地配置字节数 · 服务地址。
/// 全部取真实值：字节数取不到就不画该段，端口未就绪写明未就绪。
class _ConfigStatusCard extends StatefulWidget {
  const _ConfigStatusCard({super.key});

  @override
  State<_ConfigStatusCard> createState() => _ConfigStatusCardState();
}

class _ConfigStatusCardState extends State<_ConfigStatusCard> {
  bool? _statusDetected;
  int? _configBytes;
  int _port = 0;

  @override
  void initState() {
    super.initState();
    _port = AppRuntime.instance.manager.activePort;
    unawaited(_load());
  }

  Future<void> _load() async {
    final service = PanLoginService.instance;
    final status = await service.fetchSpiderStatus();
    final bytes = await service.fetchLocalConfigBytes();
    if (!mounted) return;
    setState(() {
      _statusDetected = status != null;
      _configBytes = bytes;
      _port = AppRuntime.instance.manager.activePort;
    });
  }

  @override
  Widget build(BuildContext context) {
    final detected = _statusDetected ?? false;
    final segments = <String>[];
    segments.add(detected ? '登录状态已检测' : '登录状态未检测');
    if (_configBytes != null) segments.add('本地配置 $_configBytes 字节');
    segments.add(_port > 0 ? '127.0.0.1:$_port' : '源引擎未就绪');
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: context.surface,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: detected
                  ? const Color(0xFF34C759)
                  : Colors.grey,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              segments.join(' · '),
              style: TextStyle(fontSize: 13, color: context.text2),
              maxLines: 2,
            ),
          ),
        ],
      ),
    );
  }
}

/// 站源设置 Tab：当前源摘要 + 既有资源/源管理入口（不另造）。
class _SourceSettingsTab extends StatelessWidget {
  const _SourceSettingsTab({super.key, required this.store});

  final Store store;

  @override
  Widget build(BuildContext context) {
    final port = AppRuntime.instance.manager.activePort;
    final sourceName =
        store.activeSourceName.isEmpty ? '未选择' : store.activeSourceName;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            color: context.surface,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('当前源：$sourceName',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(
                '站点 ${store.sites.length} 个 · '
                '${port > 0 ? '服务 127.0.0.1:$port' : '源引擎未就绪'}',
                style: const TextStyle(fontSize: 13, color: Colors.grey),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        _navCard(context, [
          _navRow(
            context,
            color: const Color(0xFF4A90E2),
            icon: Icons.inventory_2_rounded,
            title: '打开资源页',
            subtitle: '添加 / 切换猫源与 PY 源、查看当前源站点',
            onTap: () {
              Navigator.of(context).pop();
              store.setSelectedTab('resource');
            },
          ),
          _navRow(
            context,
            color: const Color(0xFFFF9500),
            icon: Icons.swap_horiz,
            title: '切换资源',
            subtitle: '换一个订阅源（与首页左胶囊同一入口）',
            onTap: () =>
                unawaited(showSourceSwitchSheet(context, store)),
          ),
          _navRow(
            context,
            color: const Color(0xFFFF3B30),
            icon: Icons.public,
            title: '打开源配置页',
            subtitle: '源引擎自带配置页，可在其中登录网盘',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const ConfigPage()),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        const Text(
          '站源的增删改在资源页完成；源自带配置页（含网盘登录）在源引擎的本地网页内完成。',
          style: TextStyle(fontSize: 13, color: Colors.grey),
        ),
      ],
    );
  }
}

/// 综合设置 Tab：复用既有设置子页（真实项），没有的项不画。
class _GeneralSettingsTab extends StatelessWidget {
  const _GeneralSettingsTab({super.key});

  @override
  Widget build(BuildContext context) {
    final appSettings = AppSettings.instance;
    final playSettings = PlaySettings.instance;
    final playSubtitle =
        '默认内核 ${playSettings.kernel.label} · 默认倍速 ${playSettings.defaultRate}x · 失败自动切换内核${playSettings.autoSwitchKernel ? '开' : '关'}';
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        _navCard(context, [
          _navRow(
            context,
            color: const Color(0xFF5E5CE6),
            icon: Icons.brightness_6_rounded,
            title: '外观',
            subtitle: '${appSettings.themeModeLabel}、液态玻璃、字号',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const AppearanceSettingsPage()),
            ),
          ),
          _navRow(
            context,
            color: const Color(0xFF0A84FF),
            icon: Icons.home_rounded,
            title: '首页与导航',
            subtitle: '首页轮播海报、自动滚动与数据源',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const HomeNavSettingsPage()),
            ),
          ),
          _navRow(
            context,
            color: const Color(0xFF64D2FF),
            icon: Icons.keyboard_rounded,
            title: '搜索与输入',
            subtitle: '搜索历史记录与清除',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const SearchInputSettingsPage()),
            ),
          ),
          _navRow(
            context,
            color: const Color(0xFFFF9500),
            icon: Icons.play_circle_outline,
            title: '播放',
            subtitle: playSubtitle,
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const PlaySettingsPage()),
            ),
          ),
          _navRow(
            context,
            color: const Color(0xFFAF52DE),
            icon: Icons.workspace_premium_outlined,
            title: '媒体徽章',
            subtitle: '4K、杜比、HDR 等规格徽章的开关、显示位置和徽章包',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const MediaBadgeSettingsPage()),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        const Text(
          '只列 CatFlix 真实有的设置项；组件、AI、TV 友好等无后端的功能不在此列。',
          style: TextStyle(fontSize: 13, color: Colors.grey),
        ),
      ],
    );
  }
}

/// 备份数据 Tab：复用 R43 本地备份/恢复（摘要 + 入口，不另造页）。
class _BackupTab extends StatefulWidget {
  const _BackupTab({super.key});

  @override
  State<_BackupTab> createState() => _BackupTabState();
}

class _BackupTabState extends State<_BackupTab> {
  int _fileCount = 0;
  int _totalBytes = 0;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final files = await BackupService.listBackupFiles();
      if (!mounted) return;
      setState(() {
        _fileCount = files.length;
        _totalBytes = files.fold<int>(0, (sum, f) => sum + f.bytes);
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            color: context.surface,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            _loading
                ? '备份文件统计中…'
                : '已有 $_fileCount 个备份文件 · 共 ${DownloadManager.formatBytes(_totalBytes)}',
            style: const TextStyle(fontSize: 15),
          ),
        ),
        const SizedBox(height: 16),
        _navCard(context, [
          _navRow(
            context,
            color: const Color(0xFF34C759),
            icon: Icons.backup_outlined,
            title: '打开备份与恢复',
            subtitle: '导出到文件、从文件恢复（只新增不覆盖）',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const BackupRestorePage()),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        const Text(
          '备份只含 CatFlix 本地数据；Trakt/TMDB 密钥、网盘凭据和下载直链不会进入备份。',
          style: TextStyle(fontSize: 13, color: Colors.grey),
        ),
      ],
    );
  }
}

/// 分组卡片：圆角表面 + 行间细分隔线（同设置页 _buildCard 写法）。
Widget _navCard(BuildContext context, List<Widget> rows) {
  // R137：实心深灰卡（浅色也黑）换真毛玻璃。
  return GlassCard(
    radius: 20,
    child: Column(
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0)
            const Divider(height: 1, indent: 72, endIndent: 0),
          rows[i],
        ],
      ],
    ),
  );
}

/// 导航行：彩色圆图标 + 粗标题 + 灰副标题 + 右箭头（同设置页行式）。
Widget _navRow(
  BuildContext context, {
  required Color color,
  required IconData icon,
  required String title,
  required String subtitle,
  required VoidCallback onTap,
}) {
  return Material(
    color: Colors.transparent,
    child: InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: Colors.white, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 2),
                  Text(subtitle,
                      style:
                          const TextStyle(fontSize: 13, color: Colors.grey)),
                ],
              ),
            ),
            const Icon(Icons.chevron_right, color: Colors.grey),
          ],
        ),
      ),
    ),
  );
}
