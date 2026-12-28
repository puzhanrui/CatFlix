import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../api/tmdb_config.dart';
import '../../core/app_settings.dart';
import '../../core/app_toast.dart';
import '../../player/play_settings.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../tmdb/tmdb_settings_page.dart';

/// R46：通用设置子页（设置 → 通用），对齐 biecuile 设置视频的
/// 「外观 / 首页与导航 / 搜索与输入」三行，只放 CatFlix 真实能
/// 生效的项（接线见 core/app_settings.dart）：
/// - [AppearanceSettingsPage]：外观模式 / 字体与字号 / 液态玻璃 /
///   跟随设备方向自动旋转（与播放设置页重力旋转同源）；
/// - [HomeNavSettingsPage]：首页轮播海报 / 轮播自动滚动 / 首页数据源；
/// - [SearchInputSettingsPage]：记录搜索历史 / 清除搜索历史。
/// biecuile 的组件 / AI 大模型 / AI 写改源 / TV 友好 / 推送识别 /
/// 匿名启动统计无对应后端，省略，不做死行与假开关。
///
/// 行/卡片/粉色开关写法对齐 ui/player/play_settings_page.dart。

/// 分组卡片：圆角表面 + 行间细分隔线（同播放设置页）。
Widget _card(BuildContext context, List<Widget> rows) {
  final children = <Widget>[];
  for (var i = 0; i < rows.length; i++) {
    if (i > 0) {
      children.add(const Divider(height: 1, indent: 16, endIndent: 0));
    }
    children.add(rows[i]);
  }
  // R137：分组卡换真毛玻璃（dong：子页面显灰），与
  // 设置主页 GlassCard 统一。
  return GlassCard(
    radius: 20,
    child: Column(children: children),
  );
}

Widget _sectionHeader(BuildContext context, String text) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
    child: Text(
      text,
      style: TextStyle(fontSize: 13, color: context.text2),
    ),
  );
}

/// 普通行：粗标题 + 灰副标题 + 右侧 trailing（同播放设置页 _buildRow）。
Widget _row(BuildContext context, {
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
                  style: TextStyle(fontSize: 13, color: context.text2),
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

/// 粉色开关行（同播放设置页 SwitchListTile 写法）。
/// [enabled] 为 false 时整行置灰不可点（如轮播关时的自动滚动行）。
Widget _switchRow(BuildContext context, {
  required String title,
  required String subtitle,
  required bool value,
  required ValueChanged<bool> onChanged,
  bool enabled = true,
}) {
  return SwitchListTile(
    title: Text(title,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
    subtitle: Text(
      subtitle,
      style: TextStyle(fontSize: 13, color: context.text2),
    ),
    value: value,
    // R138：开关样式走主题 switchTheme（关态不再显灰）。
    onChanged: enabled ? onChanged : null,
  );
}

/// 右侧「当前值 + 箭头」trailing。
Widget _valueTrailing(BuildContext context, String value) {
  return Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(value, style: TextStyle(fontSize: 15, color: context.text2)),
      Icon(Icons.chevron_right, color: context.text3),
    ],
  );
}

/// 底部 sheet 单选（对齐播放设置页内核选择弹层：深色毛玻璃、
/// 浅色实心，当前项右侧粉色 ✓）。[options] 为 (值, 显示名)。
Future<String?> _pickOption(
  BuildContext context, {
  required String title,
  required List<(String, String)> options,
  required String current,
}) {
  return showModalBottomSheet<String>(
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
                color: context.isDark
                    ? Colors.grey.shade600
                    : Colors.black.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 8),
            Text(title,
                style:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            for (final option in options)
              ListTile(
                title: Text(option.$2),
                trailing: option.$1 == current
                    ? const Icon(Icons.check, color: AppTheme.pink)
                    : null,
                onTap: () => Navigator.of(ctx).pop(option.$1),
              ),
            const SizedBox(height: 8),
          ],
        ),
      );
      if (!ctx.isDark) {
        return Container(
          decoration: BoxDecoration(
            color: ctx.surface,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: content,
        );
      }
      return GlassSurface(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.42,
        child: content,
      );
    },
  );
}

/// 外观（设置 → 通用 → 外观）。
class AppearanceSettingsPage extends StatelessWidget {
  const AppearanceSettingsPage({super.key});

  Future<void> _pickThemeMode(BuildContext context) async {
    final settings = AppSettings.instance;
    final picked = await _pickOption(
      context,
      title: '外观模式',
      options: const <(String, String)>[
        ('dark', '深色'),
        ('light', '浅色'),
        ('system', '跟随系统'),
      ],
      current: settings.themeMode,
    );
    if (picked != null) {
      await settings.setThemeMode(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('外观')),
      body: AmbientPage(topInset: true, child: ListenableBuilder(
        listenable:
            Listenable.merge([AppSettings.instance, PlaySettings.instance]),
        builder: (context, _) {
          final settings = AppSettings.instance;
          final playSettings = PlaySettings.instance;
          final percent = (settings.textScale * 100).round();
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              _sectionHeader(context, '显示'),
              _card(context, [
                _row(context,
                  title: '外观模式',
                  subtitle: '深色 / 浅色 / 跟随系统',
                  trailing: _valueTrailing(context, settings.themeModeLabel),
                  onTap: () => _pickThemeMode(context),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Expanded(
                            child: Text('字体与字号',
                                style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold)),
                          ),
                          Text('$percent%',
                              style: TextStyle(
                                  fontSize: 15, color: context.text2)),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '全局字号缩放，拖动即时生效',
                        style: TextStyle(fontSize: 13, color: context.text2),
                      ),
                      Slider(
                        value: settings.textScale,
                        min: AppSettings.minTextScale,
                        max: AppSettings.maxTextScale,
                        // 85%–130% 每档 5%，共 9 档。
                        divisions: 9,
                        activeColor: AppTheme.pink,
                        onChanged: (v) => settings.setTextScale(v),
                      ),
                      // 预览行本身也受全局 textScaler 缩放，所见即所得。
                      const Text(
                        '预览：CatFlix 媒体首页 · 每周趋势 123',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15),
                      ),
                    ],
                  ),
                ),
                _switchRow(context,
                  title: '液态玻璃',
                  // 底栏胶囊是 main_shell 自有 BackdropFilter、不走
                  // GlassSurface，故副标题只承诺毛玻璃表面改纯色。
                  subtitle: '关后毛玻璃表面改用纯色',
                  value: settings.liquidGlass,
                  onChanged: (v) => settings.setLiquidGlass(v),
                ),
              ]),
              _sectionHeader(context, '方向'),
              _card(context, [
                _switchRow(context,
                  title: '跟随设备方向自动旋转',
                  subtitle: '播放页画面跟随手机重力方向横竖切换；'
                      '与播放页旋转菜单同一全局偏好，适用于所有影片'
                      '（关时固定方向，左右横屏在播放页菜单选）',
                  value: playSettings.gravityRotation,
                  onChanged: (v) => playSettings.setGravityRotation(v),
                ),
              ]),
            ],
          );
        },
      )),
    );
  }
}

/// 首页与导航（设置 → 通用 → 首页与导航）。
class HomeNavSettingsPage extends StatelessWidget {
  const HomeNavSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('首页与导航')),
      body: AmbientPage(topInset: true, child: ListenableBuilder(
        listenable:
            Listenable.merge([AppSettings.instance, TmdbConfig.instance]),
        builder: (context, _) {
          final settings = AppSettings.instance;
          final tmdb = TmdbConfig.instance;
          // 与 home_page 的 _defaultHomeSource 同口径：TMDB 开关开
          // 且已填 Key 才实际走 TMDB，否则豆瓣（右侧显示实际数据源）。
          final sourceLabel =
              tmdb.homeEnabled && tmdb.hasApiKey ? 'TMDB' : '豆瓣';
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              _sectionHeader(context, '首页'),
              _card(context, [
                _switchRow(context,
                  title: '首页轮播海报',
                  subtitle: '关闭后首页不显示顶部轮播海报，源与 TMDB 入口保留',
                  value: settings.homeCarousel,
                  onChanged: (v) => settings.setHomeCarousel(v),
                ),
                _switchRow(context,
                  title: '轮播自动滚动',
                  subtitle: settings.homeCarousel
                      ? '轮播海报每隔数秒自动切换到下一张'
                      : '首页轮播海报已关闭，开启后可调',
                  value: settings.carouselAutoScroll,
                  enabled: settings.homeCarousel,
                  onChanged: (v) => settings.setCarouselAutoScroll(v),
                ),
                _row(context,
                  title: '首页数据源',
                  subtitle: 'TMDB 首页数据开关与 API Key 在 TMDB 设置中',
                  trailing: _valueTrailing(context, sourceLabel),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => const TmdbSettingsPage()),
                  ),
                ),
              ]),
            ],
          );
        },
      )),
    );
  }
}

/// 搜索与输入（设置 → 通用 → 搜索与输入）。
class SearchInputSettingsPage extends StatelessWidget {
  const SearchInputSettingsPage({super.key});

  /// 真清搜索历史：删 SearchPage 的 search_history_v1 键
  /// （与数据与存储页的清除同一键），完成后药丸提示。
  Future<void> _clearHistory(BuildContext context) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('search_history_v1');
    } catch (_) {
      if (context.mounted) {
        showAppToast(context, '清除搜索历史失败', isError: true);
      }
      return;
    }
    if (context.mounted) {
      showAppToast(context, '搜索历史已清除');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('搜索与输入')),
      body: AmbientPage(topInset: true, child: ListenableBuilder(
        listenable: AppSettings.instance,
        builder: (context, _) {
          final settings = AppSettings.instance;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              _sectionHeader(context, '搜索'),
              _card(context, [
                _switchRow(context,
                  title: '记录搜索历史',
                  subtitle: '关闭后新搜索不再写入搜索历史，已有历史保留',
                  value: settings.recordSearchHistory,
                  onChanged: (v) => settings.setRecordSearchHistory(v),
                ),
                _row(context,
                  title: '清除搜索历史',
                  subtitle: '清除本机保存的全部搜索关键词',
                  trailing: Icon(Icons.chevron_right,
                      color: context.text3),
                  onTap: () => _clearHistory(context),
                ),
              ]),
            ],
          );
        },
      )),
    );
  }
}
