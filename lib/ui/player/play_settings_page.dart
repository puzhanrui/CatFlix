import 'package:flutter/material.dart';

import '../../player/play_settings.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';

/// R41：播放设置页（设置 → 播放）。
///
/// 对标 biecuile 的播放设置页（用户 2026-12-08 截图
/// 17e64ce0…），只放 CatFlix 真实能用的行：
/// - 默认播放内核：MPV / AVPlayer（底部 sheet 二选一，当前项打勾）
/// - 播放失败自动切换内核：默认开
/// - 播放失败自动换线路：默认关（只换同一站点的下一条线路）
///
/// R43 补：MPV 硬件解码开关（mpv hwdec 属性 auto/no，经
/// mpv_props.dart 隔离层下发，播放页顶栏「硬解」同源）；AVPlayer
/// 侧硬解是系统默认，无开关，行内说明写明。
/// R44 补：重力旋转开关（播放页跟随手机重力横竖切换，默认开；
/// R46 起播放页旋转按钮点按打开「播放旋转」菜单、长按手动翻转，
/// 菜单里「自动感应方向」与本开关同源）。
/// R46 补：默认倍速（0.5–2.0 六档，新会话开始时 session.rate
/// 取此值、两内核开播下发；播放中临时改倍速不回写此偏好）。
/// 省掉的项（见 R41 说明 §4）：内核设置（缓冲/磁盘缓存/渲染器/
/// 播放日志）——两个 Dart 播放器都不暴露这些参数，日志已在日志中心；
/// KSPlayer/MDK——无官方 Flutter 插件，需手写原生插件，是独立的
/// 大任务，不列为可选。
class PlaySettingsPage extends StatefulWidget {
  const PlaySettingsPage({super.key});

  @override
  State<PlaySettingsPage> createState() => _PlaySettingsPageState();
}

class _PlaySettingsPageState extends State<PlaySettingsPage> {
  @override
  void initState() {
    super.initState();
    PlaySettings.instance.addListener(_onChanged);
  }

  @override
  void dispose() {
    PlaySettings.instance.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Color _surfaceColor() => Theme.of(context).brightness == Brightness.dark
      ? AppTheme.darkSurface
      : AppTheme.lightSurface;

  /// 默认内核选择 sheet（对标 biecuile 播放页底部的内核选择弹层）：
  /// 只有 MPV / AVPlayer 两项，当前项右侧粉色 ✓。
  Future<void> _pickKernel() async {
    final settings = PlaySettings.instance;
    final picked = await showModalBottomSheet<PlayKernel>(
      context: context,
      // R46：原 darkSurface 实心 sheet 改毛玻璃；浅色保持实心
      // （GlassSurface 是深色罩，浅色黑字会不可读）。
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final content = SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.grey.shade600,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 8),
            const Text('默认播放内核',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            for (final kernel in PlayKernel.values)
              ListTile(
                title: Text(kernel.label),
                subtitle: Text(
                  kernel == PlayKernel.mpv
                      ? 'media_kit，支持更多格式与网络流'
                      : '系统 AVPlayer，系统原生解码',
                ),
                trailing: kernel == settings.kernel
                    ? const Icon(Icons.check, color: AppTheme.pink)
                    : null,
                onTap: () => Navigator.of(ctx).pop(kernel),
              ),
            const SizedBox(height: 8),
          ],
        ),
        );
        if (Theme.of(ctx).brightness != Brightness.dark) {
          return Container(
            decoration: const BoxDecoration(
              color: AppTheme.lightSurface,
              borderRadius:
                  BorderRadius.vertical(top: Radius.circular(20)),
            ),
            child: content,
          );
        }
        return GlassSurface(
          borderRadius:
              const BorderRadius.vertical(top: Radius.circular(20)),
          tintOpacity: 0.42,
          child: content,
        );
      },
    );
    if (picked != null) {
      await settings.setKernel(picked);
    }
  }

  /// 默认倍速选择 sheet（同内核选择弹层样式）：六档，当前项粉色 ✓。
  Future<void> _pickDefaultRate() async {
    final settings = PlaySettings.instance;
    const rates = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    final picked = await showModalBottomSheet<double>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final content = SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.shade600,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 8),
              const Text('默认倍速',
                  style:
                      TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              for (final rate in rates)
                ListTile(
                  title: Text('${rate}x'),
                  trailing: rate == settings.defaultRate
                      ? const Icon(Icons.check, color: AppTheme.pink)
                      : null,
                  onTap: () => Navigator.of(ctx).pop(rate),
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
        if (Theme.of(ctx).brightness != Brightness.dark) {
          return Container(
            decoration: const BoxDecoration(
              color: AppTheme.lightSurface,
              borderRadius:
                  BorderRadius.vertical(top: Radius.circular(20)),
            ),
            child: content,
          );
        }
        return GlassSurface(
          borderRadius:
              const BorderRadius.vertical(top: Radius.circular(20)),
          tintOpacity: 0.42,
          child: content,
        );
      },
    );
    if (picked != null) {
      await settings.setDefaultRate(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = PlaySettings.instance;
    return Scaffold(
      appBar: AppBar(title: const Text('播放')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _buildSectionHeader('播放内核'),
          Container(
            decoration: BoxDecoration(
              color: _surfaceColor(),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              children: [
                _buildRow(
                  title: '默认播放内核',
                  subtitle: settings.kernel.label,
                  trailing: const Icon(Icons.chevron_right,
                      color: Colors.grey),
                  onTap: _pickKernel,
                ),
                const Divider(height: 1, indent: 16, endIndent: 0),
                _buildRow(
                  title: '默认倍速',
                  subtitle: '新播放开始时使用的倍速，播放中仍可临时调整',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('${settings.defaultRate}x',
                          style: const TextStyle(
                              fontSize: 15, color: Colors.grey)),
                      const Icon(Icons.chevron_right, color: Colors.grey),
                    ],
                  ),
                  onTap: _pickDefaultRate,
                ),
                const Divider(height: 1, indent: 16, endIndent: 0),
                SwitchListTile(
                  title: const Text('播放失败自动切换内核',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  subtitle: const Text(
                    '当前内核播放失败时，自动换另一个内核、从失败位置续播',
                    style: TextStyle(fontSize: 13, color: Colors.grey),
                  ),
                  value: settings.autoSwitchKernel,
                  activeColor: AppTheme.pink,
                  onChanged: (v) =>
                      settings.setAutoSwitchKernel(v),
                ),
                const Divider(height: 1, indent: 16, endIndent: 0),
                SwitchListTile(
                  title: const Text('MPV 硬件解码',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  subtitle: const Text(
                    'MPV 内核的硬解开关（hwdec）；关闭走软解。AVPlayer 为系统硬解，不受此开关影响',
                    style: TextStyle(fontSize: 13, color: Colors.grey),
                  ),
                  value: settings.hwdec,
                  activeColor: AppTheme.pink,
                  onChanged: (v) => settings.setHwdec(v),
                ),
                const Divider(height: 1, indent: 16, endIndent: 0),
                SwitchListTile(
                  title: const Text('播放失败自动换线路',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  subtitle: const Text(
                    '当前线路播放失败时，自动换同一站点的下一条线路',
                    style: TextStyle(fontSize: 13, color: Colors.grey),
                  ),
                  value: settings.autoSwitchLine,
                  activeColor: AppTheme.pink,
                  onChanged: (v) =>
                      settings.setAutoSwitchLine(v),
                ),
                const Divider(height: 1, indent: 16, endIndent: 0),
                SwitchListTile(
                  title: const Text('重力旋转',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  subtitle: const Text(
                    '播放页画面跟随手机重力方向横竖切换；关闭后方向锁定，'
                    '播放页旋转按钮点按可锁定/固定方向、长按手动翻转。'
                    '传感器不可用时自动改用系统旋转',
                    style: TextStyle(fontSize: 13, color: Colors.grey),
                  ),
                  value: settings.gravityRotation,
                  activeColor: AppTheme.pink,
                  onChanged: (v) => settings.setGravityRotation(v),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            '自动切换只影响本次播放：切换后默认内核偏好本身不变，下次播放仍从默认内核开始。跨站换源不在本轮。',
            style: TextStyle(fontSize: 13, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionHeader(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text,
        style: const TextStyle(fontSize: 13, color: Colors.grey),
      ),
    );
  }

  Widget _buildRow({
    required String title,
    required String subtitle,
    required Widget trailing,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(fontSize: 13, color: Colors.grey),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            trailing,
          ],
        ),
      ),
    );
  }
}
