import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging/app_logger.dart';
import '../../widgets/theme.dart';
import '../config/config_page.dart';
import '../../widgets/glass_surface.dart';

/// R70：网盘登录状态页（设置 → 账号与服务 → 网盘登录状态）。
///
/// 对标 biecuile 配置中心「网盘登录」页（视频1末段帧：标题
/// 「网盘登录」、副文案「Cookie、TV Token 和网盘登录状态」、
/// 「刷新状态」按钮、每网盘一张卡：夸克网盘「已登录 NORMAL」/
/// 百度网盘「未配置」），但只画 CatFlix 能读到的真实状态：
///
/// - 登录态来源：SharedPreferences 里的网盘 Cookie（键
///   `pan.cookie.quark` / `pan.cookie.baidu`）。CatFlix 今天
///   没有任何地方写这两个键（网盘登录在猫源自带配置页内完成，
///   见 ConfigPage；蜘蛛 play 回的 Cookie 是单次解析的请求头，
///   不持久化为登录态），所以两卡今天都显示「未配置」——这是
///   实话，不是占位。将来某轮接入网盘登录时往这两个键写 Cookie，
///   本页无需改代码即显示「已登录 NORMAL」（契约见 R70 说明）。
/// - Cookie 值本身绝不显示、不记日志：卡片只写「夸克 Cookie」/
///   「百度 Cookie」这类来源名 + 状态词；stage 日志只记
///   quark=/baidu= 状态词。
/// - 登录本身无现成通道：本页不假装能登录，只给「打开源配置页」
///   入口（当前源自带配置页，网盘登录在其中完成）+ 诚实说明；
///   「刷新状态」按钮重新读一次存储（换源/配好 Cookie 后回来看）。
class PanLoginStatusPage extends StatefulWidget {
  const PanLoginStatusPage({super.key});

  @override
  State<PanLoginStatusPage> createState() => _PanLoginStatusPageState();
}

/// 网盘登录态：只分「已登录 NORMAL / 未配置」两档（与视频帧同款
/// 文案）。读不到 Cookie 即未配置，不猜、不编造中间态。
enum _PanLoginState { loggedIn, unconfigured }

class _PanLoginStatusPageState extends State<PanLoginStatusPage> {
  /// CatFlix 网盘 Cookie 存储键（今天无任何写入方；见本文件头注释）。
  static const String _kQuarkCookieKey = 'pan.cookie.quark';
  static const String _kBaiduCookieKey = 'pan.cookie.baidu';

  _PanLoginState _quark = _PanLoginState.unconfigured;
  _PanLoginState _baidu = _PanLoginState.unconfigured;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh(logOpen: true));
  }

  /// 重新读一次存储（只读 Cookie 是否存在，不读值、不记值）。
  Future<void> _refresh({bool logOpen = false}) async {
    setState(() => _loading = true);
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    final quark = _stateOf(prefs.getString(_kQuarkCookieKey));
    final baidu = _stateOf(prefs.getString(_kBaiduCookieKey));
    setState(() {
      _quark = quark;
      _baidu = baidu;
      _loading = false;
    });
    AppLogger.instance.info(
      '[stage=pan-login-status] ${logOpen ? 'open' : 'refresh'} '
      'quark=${_labelOf(quark)} baidu=${_labelOf(baidu)}',
      screen: '设置',
      operation: 'pan-login-status',
    );
  }

  static _PanLoginState _stateOf(String? cookie) =>
      cookie != null && cookie.isNotEmpty
          ? _PanLoginState.loggedIn
          : _PanLoginState.unconfigured;

  static String _labelOf(_PanLoginState state) =>
      state == _PanLoginState.loggedIn ? 'logged-in' : 'unconfigured';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('网盘登录')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Text(
            'Cookie、TV Token 和网盘登录状态',
            style: TextStyle(fontSize: 13, color: context.text2),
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
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => const ConfigPage()),
                  ),
                  icon: const Icon(Icons.public, size: 18),
                  label: const Text('打开源配置页'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else
            Container(
              decoration: BoxDecoration(
                color: context.surface,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Column(
                children: [
                  _buildPanRow(
                    name: '夸克网盘',
                    cookieLabel: '夸克 Cookie',
                    state: _quark,
                  ),
                  const Divider(height: 1, indent: 72, endIndent: 0),
                  _buildPanRow(
                    name: '百度网盘',
                    cookieLabel: '百度 Cookie',
                    state: _baidu,
                  ),
                ],
              ),
            ),
          const SizedBox(height: 16),
          Text(
            'CatFlix 不保存网盘 Cookie：网盘登录在当前猫源自带配置页内完成'
            '（资源页 → 对应猫源 → 配置）。配好后回本页点「刷新状态」，'
            '状态会随存储更新；未配置时盘搜点播可能解析不到文件，'
            '请先在源配置页登录对应网盘。',
            style: TextStyle(fontSize: 13, color: context.text2),
          ),
        ],
      )),
    );
  }

  /// 网盘卡行（对标视频帧）：名 + Cookie 来源副文案 + 右侧状态
  /// 筹（已登录 NORMAL 绿字 / 未配置灰字），不显示任何 Cookie 值。
  Widget _buildPanRow({
    required String name,
    required String cookieLabel,
    required _PanLoginState state,
  }) {
    final loggedIn = state == _PanLoginState.loggedIn;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.bold)),
                const SizedBox(height: 3),
                Text(cookieLabel,
                    style:
                        TextStyle(fontSize: 13, color: context.text2)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: loggedIn
                  ? const Color(0xFF34C759).withOpacity(0.15)
                  : (context.isDark
                      ? Colors.white.withOpacity(0.08)
                      : context.chip),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              loggedIn ? '已登录 NORMAL' : '未配置',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: loggedIn
                    ? const Color(0xFF34C759)
                    : context.text2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
