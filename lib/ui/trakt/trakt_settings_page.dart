import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../services/trakt/trakt_models.dart';
import '../../services/trakt/trakt_service.dart';
import '../../widgets/theme.dart';
import 'trakt_sheet.dart';
import '../../widgets/glass_surface.dart';

/// R36：Trakt 账号设置页（设置 → 账号与服务 → Trakt 账号）。
///
/// biecuile 的「我的 · 追剧」接 Trakt watchlist；本页是 CatFlix 的
/// Trakt 接入点：粘贴自建应用的 Client ID / Client Secret
/// （trakt.tv/oauth/applications 注册，名称 CatFlix，Redirect URI
/// 填 urn:ietf:wg:oauth:2.0:oob），设备码登录，登录后可把本地追剧
/// 与 Trakt watchlist 同步。
///
/// 密钥只保存在本机（TraktService 经 SharedPreferences 存取），
/// 输入框永不回显已保存的密钥；屏幕上唯一可出现的 Trakt 值是
/// 设备码登录的 user_code（本来就是给用户看的）。
/// 没有「打开浏览器」按钮：url_launcher 不是本工程依赖，用户自行
/// 在浏览器打开 trakt.tv/activate 输入授权码。
class TraktSettingsPage extends StatefulWidget {
  const TraktSettingsPage({super.key});

  @override
  State<TraktSettingsPage> createState() => _TraktSettingsPageState();
}

class _TraktSettingsPageState extends State<TraktSettingsPage> {
  final TextEditingController _clientIdController = TextEditingController();
  final TextEditingController _clientSecretController =
      TextEditingController();
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    TraktService.instance.load();
    TraktService.instance.addListener(_onTraktChanged);
  }

  @override
  void dispose() {
    TraktService.instance.removeListener(_onTraktChanged);
    _clientIdController.dispose();
    _clientSecretController.dispose();
    super.dispose();
  }

  void _onTraktChanged() {
    if (mounted) setState(() {});
  }

  void _showSnack(String text, {bool isError = false}) {
    if (!mounted) return;
    showAppToast(context, text, isError: isError);
  }

  /// 保存密钥：两空都非空才调 saveCredentials；已保存的密钥不回显，
  /// 输入框里的值只在本次输入后保留，不从服务读回。
  void _saveCredentials() {
    final id = _clientIdController.text.trim();
    final secret = _clientSecretController.text.trim();
    if (id.isEmpty || secret.isEmpty) {
      _showSnack('请先填写 Client ID 与 Client Secret', isError: true);
      return;
    }
    TraktService.instance.saveCredentials(id, secret);
    // 服务保存后会 notifyListeners 刷新本页；这里也直接刷新一次，
    // 登录按钮的可用态不依赖通知时序。
    setState(() {});
    _showSnack('密钥已保存');
  }

  Future<void> _login() async {
    await showTraktSheet(context);
    if (!mounted) return;
    // 登录成功后服务已 notify（弹层内已有「✓ 已连接」成功态，
    // 这里不再重复弹 SnackBar）；再刷新一次确保状态一致。
    setState(() {});
  }

  Future<void> _sync() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final result = await TraktService.instance.syncFollowing();
      if (!mounted) return;
      if (result.added == 0 && result.pushed == 0) {
        _showSnack('已是最新，无新增');
      } else {
        _showSnack('同步完成：新增 ${result.added} 部，推送 ${result.pushed} 部');
      }
    } on TraktException catch (e) {
      if (!mounted) return;
      _showSnack(e.message, isError: true);
    } catch (_) {
      if (!mounted) return;
      _showSnack('同步失败，请稍后重试', isError: true);
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _logout() async {
    final confirm = await showDialog<bool>(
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
        title: const Text('退出登录'),
        content:
            const Text('退出后仅清除登录令牌，密钥保留，本地追剧不受影响'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child:
                const Text('确定退出', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    TraktService.instance.clearTokens();
    setState(() {});
    _showSnack('已退出登录');
  }

  @override
  Widget build(BuildContext context) {
    final trakt = TraktService.instance;
    final loggedIn = trakt.isLoggedIn;
    final hasCreds = trakt.hasCredentials;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('Trakt 账号')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _buildSectionHeader('登录状态'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Icon(
                  loggedIn
                      ? Icons.check_circle
                      : Icons.account_circle_outlined,
                  color: loggedIn ? Colors.green : context.text2,
                  size: 28,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    loggedIn
                        ? '已登录：${trakt.username ?? '已登录'}'
                        : '未登录 Trakt',
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          ),
          _buildSectionHeader('应用密钥'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: _clientIdController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Client ID',
                    hintText: '粘贴你的 Trakt 应用 Client ID',
                  ),
                ),
                TextField(
                  controller: _clientSecretController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Client Secret',
                    hintText: '粘贴你的 Trakt 应用 Client Secret',
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '已保存的密钥不会回显，重新粘贴可覆盖',
                  style: TextStyle(fontSize: 13, color: context.text2),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '在 trakt.tv/oauth/applications 注册应用（名称 CatFlix，Redirect URI 填 urn:ietf:wg:oauth:2.0:oob），把得到的 Client ID 与 Client Secret 粘贴到这里。密钥只保存在本机，不会上传。',
            style: TextStyle(fontSize: 13, color: context.text2),
          ),
          const SizedBox(height: 16),
          _pinkButton('保存密钥', _saveCredentials),
          const SizedBox(height: 12),
          _pinkButton('登录 Trakt', hasCreds ? _login : null),
          if (!hasCreds) ...[
            const SizedBox(height: 8),
            Text(
              '请先填写并保存 Client ID 与 Client Secret',
              style: TextStyle(fontSize: 13, color: context.text2),
            ),
          ],
          if (loggedIn) ...[
            const SizedBox(height: 12),
            _outlinedButton(
                _syncing ? '同步中…' : '同步追剧', _syncing ? null : _sync),
            const SizedBox(height: 12),
            TextButton(
              onPressed: _logout,
              child: const Text('退出登录',
                  style: TextStyle(color: Colors.red)),
            ),
          ],
        ],
      )),
    );
  }

  Widget _buildSectionHeader(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text,
        style: TextStyle(fontSize: 13, color: context.text2),
      ),
    );
  }

  Widget _pinkButton(String label, VoidCallback? onPressed) {
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.pink,
          foregroundColor: Colors.white,
          disabledBackgroundColor:
              context.chip,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: Text(label,
            style:
                const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      ),
    );
  }

  Widget _outlinedButton(String label, VoidCallback? onPressed) {
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: OutlinedButton(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          foregroundColor: AppTheme.pink,
          side: const BorderSide(color: AppTheme.pink),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: Text(label,
            style:
                const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      ),
    );
  }
}
