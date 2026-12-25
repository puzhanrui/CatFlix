import 'package:flutter/material.dart';

import '../../api/douban_service.dart';
import '../../core/app_toast.dart';
import '../../player/play_settings.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import '../log/log_sessions_page.dart';

/// R73 续轮：设置 → 播放 的三个子页（内核设置 / 播放页按钮
/// 布局 / 浏览器 UA）。与 play_settings_page.dart 共用行形态：
/// 彩色圆图标 + 粗标题 + 灰副文案 + 右侧值/开关，分组深灰
/// 圆角卡片，分隔线从图标右侧起。

// R137：实心面改半透明（dong：子页面显灰），压氛围
// 光晕透出毛玻璃感。
Color _surfaceColor(BuildContext context) => context.surface;

Widget _card(BuildContext context, List<Widget> rows) {
  final children = <Widget>[];
  for (var i = 0; i < rows.length; i++) {
    if (i > 0) {
      children.add(const Divider(height: 1, indent: 76, endIndent: 0));
    }
    children.add(rows[i]);
  }
  // R137：分组卡换真毛玻璃，与设置主页统一。
  return GlassCard(
    radius: 24,
    child: Column(children: children),
  );
}

Widget _sectionHeader(String text) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
    child: Text(
      text,
      style: const TextStyle(fontSize: 14, color: Colors.grey),
    ),
  );
}

/// 通用行：[value] 为右侧灰字（可空），[trailing] 覆盖右侧
/// 控件（开关等），[onTap] 为空时整行不可点（纯说明行）。
Widget settingsRow({
  required Color color,
  required IconData icon,
  String? iconText,
  required String title,
  String? subtitle,
  String? value,
  Widget? trailing,
  VoidCallback? onTap,
  bool enabled = true,
}) {
  final row = Padding(
    padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
    child: Row(
      children: [
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          child: iconText != null
              ? Center(
                  child: Text(
                    iconText,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                )
              : Icon(icon, color: Colors.white, size: 24),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                  color: enabled ? null : Colors.grey,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, color: Colors.grey),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: 8),
        if (trailing != null)
          trailing
        else ...[
          if (value != null)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 168),
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15, color: Colors.grey),
              ),
            ),
          if (onTap != null)
            const Icon(Icons.chevron_right, color: Colors.grey),
        ],
      ],
    ),
  );
  if (onTap == null) return row;
  return Material(
    color: Colors.transparent,
    child: InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(24),
      child: row,
    ),
  );
}

/// 粉色开关（截图形态：开 = 粉红轨道白钮，关 = 深灰轨道白钮；
/// 灰置时钮变灰，与截图双指滑动换集行一致）。
Widget settingsSwitch({
  required bool value,
  required ValueChanged<bool>? onChanged,
}) {
  return Builder(
    builder: (context) => Switch(
    value: value,
    onChanged: onChanged,
    activeThumbColor: Colors.white,
    activeTrackColor: const Color(0xFFFF3B5C),
    inactiveThumbColor: onChanged == null ? Colors.grey : Colors.white,
    // R138：关轨道改半透明毛玻璃（原实心灰 3A3A3C 显灰
    // 像禁用，dong 反馈），与主题 switchTheme 同口径。
    inactiveTrackColor: context.isDark
        ? Colors.white.withValues(alpha: 0.18)
        : Colors.black.withValues(alpha: 0.16),
    trackOutlineColor: WidgetStatePropertyAll(context.isDark
        ? Colors.white.withValues(alpha: 0.35)
        : Colors.black.withValues(alpha: 0.20)),
    ),
  );
}

/// 选项底部弹层（毛玻璃，与播放页 sheet 同形态）：当前项粉色 ✓。
Future<T?> pickSettingOption<T>(
  BuildContext context, {
  required String title,
  required List<({T value, String label, String? subtitle})> options,
  required T current,
}) {
  return showModalBottomSheet<T>(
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
            Text(title,
                style: const TextStyle(
                    fontSize: 17, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            for (final option in options)
              ListTile(
                title: Text(option.label),
                subtitle:
                    option.subtitle == null ? null : Text(option.subtitle!),
                trailing: option.value == current
                    ? const Icon(Icons.check, color: AppTheme.pink)
                    : null,
                onTap: () => Navigator.of(ctx).pop(option.value),
              ),
            const SizedBox(height: 8),
          ],
        ),
      );
      if (Theme.of(ctx).brightness != Brightness.dark) {
        return Container(
          decoration: const BoxDecoration(
            color: AppTheme.lightSurface,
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

/// 内核设置子页：只放真实可调项。MPV 缓冲（demuxer-max-bytes）
/// / 磁盘缓存（cache-on-disk）/ 硬件解码（hwdec，与「默认
/// 解码」同源）/ 播放日志（运行日志会话页）；AVPlayer 缓冲与
/// 解码由系统管理，无参数可调，如实说明；渲染器由 media_kit
/// 固定，不可调，页脚写明，不画假行。
class KernelSettingsPage extends StatefulWidget {
  const KernelSettingsPage({super.key});

  @override
  State<KernelSettingsPage> createState() => _KernelSettingsPageState();
}

class _KernelSettingsPageState extends State<KernelSettingsPage> {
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

  Future<void> _pickBuffer() async {
    final settings = PlaySettings.instance;
    final picked = await pickSettingOption<int>(
      context,
      title: 'MPV 缓冲大小',
      current: settings.mpvBufferMb,
      options: const [
        (value: 0, label: '跟随内核默认', subtitle: '不下发缓冲参数'),
        (value: 32, label: '32 MB', subtitle: '省内存，弱网更易缓冲'),
        (value: 64, label: '64 MB', subtitle: null),
        (value: 128, label: '128 MB', subtitle: null),
        (value: 256, label: '256 MB', subtitle: '弱网更稳，占内存更多'),
      ],
    );
    if (picked != null) await settings.setMpvBufferMb(picked);
  }

  @override
  Widget build(BuildContext context) {
    final settings = PlaySettings.instance;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('内核设置')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _sectionHeader('MPV 内核'),
          _card(context, [
            settingsRow(
              color: const Color(0xFF0A84FF),
              icon: Icons.tune,
              title: '缓冲大小',
              subtitle: '预读缓冲上限，下次打开播放时生效',
              value: settings.mpvBufferMb == 0
                  ? '跟随默认'
                  : '${settings.mpvBufferMb} MB',
              onTap: _pickBuffer,
            ),
            settingsRow(
              color: const Color(0xFF5E5CE6),
              icon: Icons.storage_outlined,
              title: '磁盘缓存',
              subtitle: '缓冲落盘，重复播放同一流更快；缓存目录由内核管理',
              trailing: settingsSwitch(
                value: settings.mpvDiskCache,
                onChanged: (v) => settings.setMpvDiskCache(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFFAF52DE),
              icon: Icons.memory_outlined,
              title: '硬件解码',
              subtitle: '与「默认解码」同一开关；关闭走软件解码',
              trailing: settingsSwitch(
                value: settings.hwdec,
                onChanged: (v) => settings.setHwdec(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFF34C759),
              icon: Icons.article_outlined,
              title: '播放日志',
              subtitle: '按启动会话查看、导出运行日志',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const LogSessionsPage()),
              ),
            ),
          ]),
          _sectionHeader('AVPlayer 内核'),
          _card(context, [
            settingsRow(
              color: const Color(0xFF8E8E93),
              icon: Icons.play_circle_outline,
              title: '系统管理',
              subtitle: '缓冲、解码与渲染均由系统 AVFoundation 管理，无可调参数',
            ),
          ]),
          const SizedBox(height: 12),
          const Text(
            '渲染器由播放内核固定（MPV 走 media_kit、AVPlayer 走系统），'
            '当前不可切换，故不在本页提供选项。',
            style: TextStyle(fontSize: 13, color: Colors.grey),
          ),
        ],
      )),
    );
  }
}

/// 播放页按钮布局子页：拖动排序，点右侧位置钮循环
/// 底栏 → 顶栏 → 不显示。顺序与位置即时落盘，播放页下次
/// 打开（或控件重建）即按新布局渲染。
class ButtonLayoutPage extends StatefulWidget {
  const ButtonLayoutPage({super.key});

  @override
  State<ButtonLayoutPage> createState() => _ButtonLayoutPageState();
}

class _ButtonLayoutPageState extends State<ButtonLayoutPage> {
  static const Map<String, (String, IconData, Color)> _meta =
      <String, (String, IconData, Color)>{
    'rate': ('倍速', Icons.speed, Color(0xFF34C759)),
    'subtitle': ('字幕', Icons.subtitles_outlined, Color(0xFFFF9500)),
    'danmu': ('弹幕', Icons.chat_bubble_outline, Color(0xFF0A84FF)),
    'fit': ('比例', Icons.aspect_ratio, Color(0xFF5E5CE6)),
    'picture': ('画面', Icons.tune, Color(0xFFAF52DE)),
    'info': ('信息', Icons.info_outline, Color(0xFF64D2FF)),
    'airplay': ('投屏', Icons.airplay, Color(0xFFFF6482)),
    'dock': ('小窗', Icons.picture_in_picture_alt, Color(0xFF30B0C7)),
  };

  static String _placeLabel(String place) => switch (place) {
        'top' => '顶栏',
        'hidden' => '不显示',
        _ => '底栏',
      };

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

  Future<void> _cyclePlace(int index) async {
    final layout = List<PlayButtonLayout>.from(
        PlaySettings.instance.buttonLayout);
    final item = layout[index];
    final next = switch (item.place) {
      'bottom' => 'top',
      'top' => 'hidden',
      _ => 'bottom',
    };
    layout[index] = item.copyWith(place: next);
    await PlaySettings.instance.setButtonLayout(layout);
  }

  Future<void> _reorder(int oldIndex, int newIndex) async {
    final layout = List<PlayButtonLayout>.from(
        PlaySettings.instance.buttonLayout);
    if (newIndex > oldIndex) newIndex -= 1;
    final item = layout.removeAt(oldIndex);
    layout.insert(newIndex, item);
    await PlaySettings.instance.setButtonLayout(layout);
  }

  @override
  Widget build(BuildContext context) {
    final layout = PlaySettings.instance.buttonLayout;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('播放页按钮布局')),
      body: AmbientPage(topInset: true, child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: Text(
              '拖动排顺序，点右侧按钮决定放底栏、放顶栏还是不显示。'
              '直播时倍速/弹幕钮自动隐藏，不受此布局影响。',
              style: TextStyle(fontSize: 13, color: Colors.grey),
            ),
          ),
          Expanded(
            child: ReorderableListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              itemCount: layout.length,
              onReorder: _reorder,
              itemBuilder: (context, index) {
                final item = layout[index];
                final meta = _meta[item.id]!;
                return Padding(
                  key: ValueKey<String>(item.id),
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Container(
                    decoration: BoxDecoration(
                      color: _surfaceColor(context),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: settingsRow(
                      color: meta.$3,
                      icon: meta.$2,
                      title: meta.$1,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextButton(
                            onPressed: () => _cyclePlace(index),
                            child: Text(
                              _placeLabel(item.place),
                              style: TextStyle(
                                fontSize: 15,
                                color: item.place == 'hidden'
                                    ? Colors.grey
                                    : AppTheme.pink,
                              ),
                            ),
                          ),
                          const Icon(Icons.drag_handle, color: Colors.grey),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      )),
    );
  }
}

/// 浏览器 UA 子页：预设三档 + 自定义输入。空 = 默认（各内核
/// 自带/蜘蛛给的）；非空时播放请求头 User-Agent 覆盖为此值。
class BrowserUaPage extends StatefulWidget {
  const BrowserUaPage({super.key});

  /// 设置行右侧显示名：空 = 默认，命中预设 = 预设名，否则自定义。
  static String labelFor(String ua) {
    if (ua.isEmpty) return '默认';
    for (final preset in _BrowserUaPageState.presets) {
      if (preset.$2 == ua) return preset.$1;
    }
    return '自定义';
  }

  @override
  State<BrowserUaPage> createState() => _BrowserUaPageState();
}

class _BrowserUaPageState extends State<BrowserUaPage> {
  /// 预设（名称, UA）。iPhone Safari 与全 App 图片/直连兜底
  /// 同一串（DoubanService.userAgent），不另造一份。
  static const List<(String, String)> presets = <(String, String)>[
    ('iPhone Safari', DoubanService.userAgent),
    (
      'Android Chrome',
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
    ),
    (
      '桌面 Chrome',
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
    ),
  ];

  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller =
        TextEditingController(text: PlaySettings.instance.browserUa);
    PlaySettings.instance.addListener(_onChanged);
  }

  @override
  void dispose() {
    PlaySettings.instance.removeListener(_onChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _save(String ua) async {
    await PlaySettings.instance.setBrowserUa(ua);
    if (!mounted) return;
    _controller.text = PlaySettings.instance.browserUa;
    showAppToast(
        context, ua.trim().isEmpty ? '已恢复默认 UA' : '浏览器 UA 已保存，下次播放生效');
  }

  @override
  Widget build(BuildContext context) {
    final current = PlaySettings.instance.browserUa;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('浏览器 UA')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _card(context, [
            settingsRow(
              color: const Color(0xFF5E5CE6),
              icon: Icons.public,
              title: '默认（各内核自带）',
              subtitle: '用蜘蛛给的或内核自带的浏览器标识',
              trailing: current.isEmpty
                  ? const Icon(Icons.check, color: AppTheme.pink)
                  : const SizedBox.shrink(),
              onTap: () => _save(''),
            ),
            for (final preset in presets)
              settingsRow(
                color: const Color(0xFF0A84FF),
                icon: Icons.language,
                title: preset.$1,
                subtitle: preset.$2,
                trailing: current == preset.$2
                    ? const Icon(Icons.check, color: AppTheme.pink)
                    : const SizedBox.shrink(),
                onTap: () => _save(preset.$2),
              ),
          ]),
          _sectionHeader('自定义'),
          Container(
            decoration: BoxDecoration(
              color: _surfaceColor(context),
              borderRadius: BorderRadius.circular(24),
            ),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _controller,
                  maxLines: 3,
                  minLines: 1,
                  decoration: const InputDecoration(
                    hintText: '粘贴完整的 User-Agent 字符串',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: () => _save(_controller.text),
                  child: const Text('保存'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            '有的源要求特定浏览器标识才给视频时再填。填写后播放请求'
            '（代理与直连）的 User-Agent 一律用此值，覆盖源给的标识；'
            '下次打开播放时生效。',
            style: TextStyle(fontSize: 13, color: Colors.grey),
          ),
        ],
      )),
    );
  }
}
