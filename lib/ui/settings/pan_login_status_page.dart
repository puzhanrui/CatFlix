import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../core/logging/app_logger.dart';
import '../../services/pan_login_service.dart';
import '../../widgets/theme.dart';
import '../config/config_page.dart';

/// R71：网盘登录页（设置 → 配置中心 → 网盘登录；设置 → 账号与服务 →
/// 网盘登录仍可达）。对标 biecuile 配置中心「网盘登录」页（视频末段帧：
/// 标题「网盘登录」、副文案「Cookie、TV Token 和网盘登录状态」、
/// 「刷新状态」按钮、每网盘一张卡：夸克网盘「已登录 NORMAL」/
/// 百度网盘「未配置」）。
///
/// 状态真相来源（R70 的「无任何地方写这两个键」已作废）：
/// - 首选蜘蛛侧实测：`GET /website/api/status`（源服务端当场向网盘
///   校验 Cookie），状态词直接取服务端 `state`：未配置 / 已登录
///   NORMAL / 已登录 / 已失效。卡片下标明「蜘蛛侧已检测」。
/// - 蜘蛛侧不可达（引擎未就绪/旧源无此接口）时才用本地兜底：
///   SharedPreferences 键 `pan.cookie.quark` / `pan.cookie.baidu`
///   是否存在（R70 契约），状态词明确标「本地」，不冒充服务端校验。
/// - Cookie 值本身绝不显示、不记日志：卡片只写来源名 + 状态词；
///   stage 日志只记站点名与状态词/布尔值。
///
/// 登录通道（R70「登录本身无现成通道」已作废，三条都是真的）：
/// 1. 「去登录」打开当前源自带配置页（ConfigPage，源引擎本地网页，
///    网盘登录在其中完成——蜘蛛的 Cookie 本来就存在服务端凭据库，
///    源配置页写同一库）；回来后点「刷新状态」即见蜘蛛侧新状态。
/// 2. 「同步浏览器 Cookie」：读 WebView 里 pan.quark.cn /
///    pan.baidu.com 的 Cookie（`WebViewCookieManager.getCookies`，
///    webview_flutter 4.13 实有 API，iOS 读 WKWebsiteDataStore，
///    含 HttpOnly），读到即存本地键并写进蜘蛛凭据库。读不到是正常
///    结果——服务端登录不一定落 WebView，不代表没登录。
/// 3. 「粘贴 Cookie」：手动粘贴从浏览器复制的 Cookie（只保存在本机
///    与蜘蛛凭据库，不显示、不记日志）；蜘蛛同步失败时如实提示，
///    本地仍已保存。
/// 「清除」删本地键并尽力把蜘蛛侧凭据写空。
///
/// 主体抽成 [PanLoginStatusView]（无 Scaffold/AppBar），供配置中心
/// 「网盘登录」Tab 直接嵌入；[PanLoginStatusPage] 只是包一层 Scaffold
/// 的旧入口，行为与新 Tab 完全一致。
class PanLoginStatusPage extends StatelessWidget {
  const PanLoginStatusPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('网盘登录')),
      body: const PanLoginStatusView(),
    );
  }
}

class PanLoginStatusView extends StatefulWidget {
  const PanLoginStatusView({super.key});

  @override
  State<PanLoginStatusView> createState() => _PanLoginStatusViewState();
}

class _PanLoginStatusViewState extends State<PanLoginStatusView> {
  final PanLoginService _service = PanLoginService.instance;

  Map<PanProvider, PanLoginState> _states = const <PanProvider, PanLoginState>{};
  bool _loading = true;
  bool _syncing = false;
  bool _spiderReachable = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh(logOpen: true));
  }

  /// 刷新：先问蜘蛛侧，问不到再读本地键。只记状态词，不记任何值。
  Future<void> _refresh({bool logOpen = false}) async {
    setState(() => _loading = true);
    final spider = await _service.fetchSpiderStatus();
    Map<PanProvider, PanLoginState> states;
    var reachable = false;
    if (spider != null) {
      reachable = true;
      states = <PanProvider, PanLoginState>{
        PanProvider.quark: spider.quark,
        PanProvider.baidu: spider.baidu,
      };
    } else {
      states = <PanProvider, PanLoginState>{
        PanProvider.quark: await _service.localState(PanProvider.quark),
        PanProvider.baidu: await _service.localState(PanProvider.baidu),
      };
    }
    if (!mounted) return;
    setState(() {
      _states = states;
      _spiderReachable = reachable;
      _loading = false;
    });
    AppLogger.instance.info(
      '[stage=pan-login-status] ${logOpen ? 'open' : 'refresh'} '
      'source=${reachable ? 'spider' : 'local'} '
      'quark=${states[PanProvider.quark]?.stateLabel ?? '?'} '
      'baidu=${states[PanProvider.baidu]?.stateLabel ?? '?'}',
      screen: '设置',
      operation: 'pan-login-status',
    );
  }

  /// 去源配置页登录，回来后自动刷新一次蜘蛛侧状态。
  Future<void> _openSourceConfig() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const ConfigPage()),
    );
    if (!mounted) return;
    await _refresh();
  }

  /// 从 WebView Cookie 同步：读到即存本地并写蜘蛛；读不到如实提示。
  Future<void> _syncFromWebView() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    final result = await _service.syncFromWebView();
    if (!mounted) return;
    setState(() => _syncing = false);
    final found = PanProvider.values
        .where((p) => result[p]!.foundInWebView)
        .map((p) => p.displayName)
        .toList();
    final pushed = PanProvider.values
        .where((p) => result[p]!.pushedToSpider)
        .map((p) => p.displayName)
        .toList();
    if (found.isEmpty) {
      showAppToast(context, '浏览器里没有夸克/百度 Cookie：请先在源配置页登录，或手动粘贴 Cookie',
          isError: true);
    } else if (pushed.length == found.length) {
      showAppToast(context, '已同步${found.join('、')} Cookie 到蜘蛛');
    } else {
      showAppToast(
          context, '已保存${found.join('、')} Cookie 到本机，蜘蛛同步失败，请在源配置页内登录',
          isError: true);
    }
    await _refresh();
  }

  /// 手动粘贴 Cookie 对话框：只收用户自己粘贴的值，不回显、不记日志。
  Future<void> _pasteCookie(PanProvider provider) async {
    final controller = TextEditingController();
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: AppTheme.darkSurface,
        title: Text('粘贴${provider.displayName} Cookie',
            style: const TextStyle(color: Colors.white, fontSize: 16)),
        content: TextField(
          controller: controller,
          maxLines: 4,
          minLines: 3,
          style: const TextStyle(color: Colors.white, fontSize: 13),
          decoration: InputDecoration(
            hintText: '从浏览器复制 Cookie 后粘贴到这里，只保存在本机与蜘蛛凭据库，不会显示在任何地方。',
            hintStyle: const TextStyle(color: Colors.grey, fontSize: 13),
            filled: true,
            fillColor: Colors.white.withOpacity(0.06),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.pink,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final value = controller.text;
    controller.dispose();
    if (saved != true || value.trim().isEmpty || !mounted) return;
    final pushed = await _service.saveManualCookie(provider, value);
    if (!mounted) return;
    showAppToast(
        context,
        pushed
            ? '已保存并同步到蜘蛛'
            : '已保存到本机，蜘蛛同步失败，请在源配置页内登录',
        isError: !pushed);
    await _refresh();
  }

  /// 清除登录：删本地键并尽力写空蜘蛛侧凭据。
  Future<void> _clearLogin(PanProvider provider) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: AppTheme.darkSurface,
        title: Text('清除${provider.displayName}登录？',
            style: const TextStyle(color: Colors.white, fontSize: 16)),
        content: const Text('将删除本机保存的 Cookie 并尽力清除蜘蛛侧的登录态，盘搜点播可能随之解析不到文件。',
            style: TextStyle(color: Colors.white70, fontSize: 14)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.pink,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _service.clearPanLogin(provider);
    if (!mounted) return;
    showAppToast(context, '已清除${provider.displayName}登录');
    await _refresh();
  }

  Color _surfaceColor() => Theme.of(context).brightness == Brightness.dark
      ? AppTheme.darkSurface
      : AppTheme.lightSurface;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        const Text(
          'Cookie、TV Token 和网盘登录状态',
          style: TextStyle(fontSize: 13, color: Colors.grey),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _loading ? null : () => unawaited(_refresh()),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('刷新状态'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.pink,
                  foregroundColor: Colors.white,
                ),
                onPressed: _openSourceConfig,
                icon: const Icon(Icons.public, size: 18),
                label: const Text('去登录'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: _loading || _syncing ? null : _syncFromWebView,
            icon: const Icon(Icons.sync, size: 18),
            label: Text(_syncing ? '正在同步…' : '同步浏览器 Cookie'),
          ),
        ),
        const SizedBox(height: 16),
        if (_loading)
          const Center(child: CircularProgressIndicator())
        else
          Container(
            decoration: BoxDecoration(
              color: _surfaceColor(),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              children: [
                _buildPanCard(PanProvider.quark),
                const Divider(height: 1, indent: 72, endIndent: 0),
                _buildPanCard(PanProvider.baidu),
              ],
            ),
          ),
        const SizedBox(height: 12),
        Text(
          _spiderReachable
              ? '状态由蜘蛛侧实测（源服务端当场校验 Cookie）：「已登录 NORMAL」为服务端确认的有效登录，「已失效」请重新登录。'
              : '蜘蛛侧状态不可达（源引擎未就绪或旧源无状态接口），当前显示的是本机保存的记录，仅供参考。',
          style: const TextStyle(fontSize: 13, color: Colors.grey),
        ),
        const SizedBox(height: 8),
        const Text(
          '网盘登录在当前猫源自带配置页内完成（点「去登录」），蜘蛛直接读源服务端的凭据；「同步浏览器 Cookie」与「粘贴 Cookie」是同一凭据库的另外两个写入口。Cookie 值绝不在本页显示，也不会记进日志。',
          style: TextStyle(fontSize: 13, color: Colors.grey),
        ),
      ],
    );
  }

  /// 网盘卡（对标视频帧）：名 + Cookie 来源副文案 + 右侧状态筹
  /// （已登录绿字 / 未配置灰字 / 已失效橙字），不显示任何 Cookie 值；
  /// 下方给「粘贴 Cookie」与（已配置时）「清除」两个小操作。
  Widget _buildPanCard(PanProvider provider) {
    final state = _states[provider];
    final loggedIn = state?.loggedIn ?? false;
    final expired = state?.isExpired ?? false;
    final label = state?.stateLabel ?? '未配置';
    final chipColor = loggedIn
        ? const Color(0xFF34C759)
        : (expired ? Colors.orangeAccent : Colors.grey);
    final chipBg = loggedIn
        ? const Color(0xFF34C759).withOpacity(0.15)
        : Colors.white.withOpacity(0.08);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(provider.displayName,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 3),
                    Text(provider.cookieLabel,
                        style: const TextStyle(
                            fontSize: 13, color: Colors.grey)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: chipBg,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: chipColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              TextButton(
                style: TextButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => unawaited(_pasteCookie(provider)),
                child: const Text('粘贴 Cookie',
                    style: TextStyle(fontSize: 13)),
              ),
              if (state?.configured ?? false) ...[
                const SizedBox(width: 12),
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    foregroundColor: Colors.grey,
                  ),
                  onPressed: () => unawaited(_clearLogin(provider)),
                  child: const Text('清除', style: TextStyle(fontSize: 13)),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
