import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../danmu/danmu_store.dart';
import '../../player/play_settings.dart';
import '../../player/short_preload.dart';
import '../settings/danmu_sources_page.dart';
import 'play_settings_subpages.dart';
import '../../widgets/glass_surface.dart';

/// R73 续轮：播放设置页（设置 → 播放），照 biecuile 截图
/// IMG_3824/3825/3826 + 视频帧逐项重做：两组共 24 行，顺序、
/// 副文案、默认值、开关粉色形态与截图一致；彩色圆图标用
/// 系统图标近似，不复制 biecuile 素材。
///
/// 诚实收窄（副文案已改实话，详见 R73 修改说明对照表）：
/// - 内核设置：渲染器不可调，副文案去掉「渲染器」；
/// - 失败换线路、换源：只换同一站点下一条线路（跨站换源
///   无详情上下文），副文案写明；
/// - 屏显大小：播放页无电量屏显，副文案去掉「电量」。
/// 其余行均为真实行为（接线见 play_settings.dart 各字段
/// 注释与 player_page/player_session 实现）。原「重力旋转」
/// 行不在截图内，已移出本页，播放入口在播放页旋转菜单。
class PlaySettingsPage extends StatefulWidget {
  const PlaySettingsPage({super.key});

  @override
  State<PlaySettingsPage> createState() => _PlaySettingsPageState();
}

class _PlaySettingsPageState extends State<PlaySettingsPage> {
  /// 短剧预载缓存字节数（进页与清理后刷新；未加载完为 null，
  /// 右侧先显示「…」不编造 0）。
  int? _preloadCacheBytes;

  @override
  void initState() {
    super.initState();
    PlaySettings.instance.addListener(_onChanged);
    DanmuStore.instance.addListener(_onChanged);
    _refreshPreloadCache();
  }

  @override
  void dispose() {
    PlaySettings.instance.removeListener(_onChanged);
    DanmuStore.instance.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _refreshPreloadCache() async {
    final bytes = await ShortPreload.cacheBytes();
    if (mounted) setState(() => _preloadCacheBytes = bytes);
  }

  static String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(bytes < 10240 ? 1 : 0)} KB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  static String _fmtRate(double rate) {
    final text = rate.toStringAsFixed(2);
    return text.endsWith('0') ? text.substring(0, text.length - 1) : text;
  }

  Future<void> _pickKernel() async {
    final settings = PlaySettings.instance;
    final picked = await pickSettingOption<PlayKernel>(
      context,
      title: '默认内核',
      current: settings.kernel,
      options: const [
        (value: PlayKernel.mpv, label: 'MPV', subtitle: 'media_kit，支持更多格式与网络流'),
        (
          value: PlayKernel.avplayer,
          label: 'AVPlayer',
          subtitle: '系统 AVPlayer，系统原生解码'
        ),
      ],
    );
    if (picked != null) await settings.setKernel(picked);
  }

  Future<void> _pickDecode() async {
    final settings = PlaySettings.instance;
    final picked = await pickSettingOption<bool>(
      context,
      title: '默认解码',
      current: settings.hwdec,
      options: const [
        (
          value: true,
          label: '硬件解码',
          subtitle: 'MPV 走 hwdec 硬解；AVPlayer 恒为系统硬解'
        ),
        (value: false, label: '软件解码', subtitle: '仅 MPV 内核生效，兼容性更好、更耗电'),
      ],
    );
    if (picked != null) await settings.setHwdec(picked);
  }

  Future<void> _pickButtonStyle() async {
    final settings = PlaySettings.instance;
    final picked = await pickSettingOption<String>(
      context,
      title: '播放页按钮样式',
      current: settings.buttonStyle,
      options: const [
        (value: 'text', label: '文字', subtitle: '倍速、字幕、弹幕等显示成文字'),
        (value: 'icon', label: '图标', subtitle: '倍速、字幕、弹幕等显示成图标'),
      ],
    );
    if (picked != null) await settings.setButtonStyle(picked);
  }

  Future<void> _pickGestureSides() async {
    final settings = PlaySettings.instance;
    final picked = await pickSettingOption<String>(
      context,
      title: '播放手势位置',
      current: settings.gestureSides,
      options: const [
        (value: 'volumeLeft', label: '左侧音量 · 右侧亮度', subtitle: null),
        (value: 'brightnessLeft', label: '左侧亮度 · 右侧音量', subtitle: null),
      ],
    );
    if (picked != null) await settings.setGestureSides(picked);
  }

  Future<void> _pickDefaultRate() async {
    final settings = PlaySettings.instance;
    const rates = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    final picked = await pickSettingOption<double>(
      context,
      title: '默认倍速',
      current: settings.defaultRate,
      options: <({double value, String label, String? subtitle})>[
        for (final rate in rates)
          (
            value: rate,
            label: '${_fmtRate(rate)}x',
            subtitle: rate == 1.0 ? '正常速度' : null,
          ),
      ],
    );
    if (picked != null) await settings.setDefaultRate(picked);
  }

  Future<void> _pickOsdScale() async {
    final settings = PlaySettings.instance;
    const scales = <double>[0.8, 0.9, 1.0, 1.1, 1.25];
    final picked = await pickSettingOption<double>(
      context,
      title: '屏显大小',
      current: settings.osdScale,
      options: <({double value, String label, String? subtitle})>[
        for (final scale in scales)
          (value: scale, label: '${(scale * 100).round()}%', subtitle: null),
      ],
    );
    if (picked != null) await settings.setOsdScale(picked);
  }

  Future<void> _pickLongPressRate() async {
    final settings = PlaySettings.instance;
    const rates = <double>[1.5, 2.0, 2.5, 3.0];
    final picked = await pickSettingOption<double>(
      context,
      title: '长按倍速',
      current: settings.longPressRate,
      options: <({double value, String label, String? subtitle})>[
        for (final rate in rates)
          (value: rate, label: '${_fmtRate(rate)}x', subtitle: null),
      ],
    );
    if (picked != null) await settings.setLongPressRate(picked);
  }

  Future<void> _pickPlaybackBrightness() async {
    final settings = PlaySettings.instance;
    const values = <double>[-1, 0.2, 0.4, 0.6, 0.8, 1.0];
    final picked = await pickSettingOption<double>(
      context,
      title: '播放亮度',
      current: settings.playbackBrightness,
      options: <({double value, String label, String? subtitle})>[
        for (final value in values)
          (
            value: value,
            label: value < 0 ? '跟随系统' : '${(value * 100).round()}%',
            subtitle: value < 0 ? '打开视频时不改屏幕亮度' : null,
          ),
      ],
    );
    if (picked != null) await settings.setPlaybackBrightness(picked);
  }

  Future<void> _pickDetailEpisodeTap() async {
    final settings = PlaySettings.instance;
    final picked = await pickSettingOption<String>(
      context,
      title: '详情页点选集',
      current: settings.detailEpisodeTap,
      options: const [
        (value: 'dock', label: '小窗播放', subtitle: '在详情页顶部小窗播放，可展开全屏'),
        (value: 'fullscreen', label: '全屏播放', subtitle: '点了就全屏播放'),
      ],
    );
    if (picked != null) await settings.setDetailEpisodeTap(picked);
  }

  Future<void> _pickPreferredSubtitle() async {
    final settings = PlaySettings.instance;
    final picked = await pickSettingOption<String>(
      context,
      title: '优先字幕',
      current: settings.preferredSubtitle,
      options: const [
        (value: 'source', label: '跟随片源', subtitle: '用片源默认字幕轨'),
        (value: 'zh', label: '中文优先', subtitle: '有中文轨时自动选中文（仅 MPV）'),
        (value: 'en', label: '英文优先', subtitle: '有英文轨时自动选英文（仅 MPV）'),
        (value: 'off', label: '关闭字幕', subtitle: '打开视频时默认关闭字幕（仅 MPV）'),
      ],
    );
    if (picked != null) await settings.setPreferredSubtitle(picked);
  }

  Future<void> _pickShortPreloadLimit() async {
    final settings = PlaySettings.instance;
    const limits = <int>[3, 5, 10, 15];
    final picked = await pickSettingOption<int>(
      context,
      title: '预载时长上限',
      current: settings.shortPreloadLimitMinutes,
      options: <({int value, String label, String? subtitle})>[
        for (final limit in limits)
          (value: limit, label: '$limit 分钟', subtitle: null),
      ],
    );
    if (picked != null) await settings.setShortPreloadLimitMinutes(picked);
  }

  Future<void> _clearPreloadCache() async {
    final bytes = _preloadCacheBytes ?? 0;
    if (bytes <= 0) {
      showAppToast(context, '暂无短剧预载缓存');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清理短剧预载缓存'),
        content: Text('将删除 ${_fmtBytes(bytes)} 预载缓存，不含手动下载和内核磁盘缓存。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清理'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ShortPreload.clearCache();
    await _refreshPreloadCache();
    if (mounted) showAppToast(context, '短剧预载缓存已清理');
  }

  Widget _card(List<Widget> rows) {
    final children = <Widget>[];
    for (var i = 0; i < rows.length; i++) {
      if (i > 0) {
        children.add(const Divider(height: 1, indent: 76, endIndent: 0));
      }
      children.add(rows[i]);
    }
    // R137：实心灰卡换真毛玻璃，与设置主页统一。
    return GlassCard(
      radius: 24,
      child: Column(children: children),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = PlaySettings.instance;
    final danmu = DanmuStore.instance;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('播放')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          // 第一组（无组名）：截图 IMG_3824 + 视频帧后台播放行。
          _card([
            settingsRow(
              color: const Color(0xFF34C759),
              icon: Icons.play_circle_filled,
              title: '默认内核',
              value: settings.kernel.label,
              onTap: _pickKernel,
            ),
            settingsRow(
              color: const Color(0xFF5E5CE6),
              icon: Icons.replay_circle_filled_outlined,
              title: '默认解码',
              value: settings.hwdec ? '硬件解码' : '软件解码',
              onTap: _pickDecode,
            ),
            settingsRow(
              color: const Color(0xFF0A84FF),
              icon: Icons.tune,
              title: '内核设置',
              subtitle: '各内核的缓冲、磁盘缓存、播放日志',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const KernelSettingsPage()),
              ),
            ),
            settingsRow(
              color: const Color(0xFFFF9500),
              icon: Icons.swap_vert_circle_outlined,
              title: '播放失败自动切换内核',
              subtitle: '打不开时换其他内核重试，下一集仍用默认内核',
              trailing: settingsSwitch(
                value: settings.autoSwitchKernel,
                onChanged: (v) => settings.setAutoSwitchKernel(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFF34C759),
              icon: Icons.call_split,
              title: '播放失败自动换线路、换源',
              subtitle: '影视源打不开时自动换同一站点的下一条线路',
              trailing: settingsSwitch(
                value: settings.autoSwitchLine,
                onChanged: (v) => settings.setAutoSwitchLine(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFFFF3B30),
              icon: Icons.content_cut,
              title: '去除 m3u8 插播广告',
              subtitle: '点播的 m3u8 里插着别的来源的片段（如赌场广告）时自动去掉',
              trailing: settingsSwitch(
                value: settings.stripM3u8Ads,
                onChanged: (v) => settings.setStripM3u8Ads(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFF5E5CE6),
              icon: Icons.grid_view_rounded,
              title: '播放页按钮样式',
              subtitle: '倍速、字幕、弹幕、内核这些操作按钮显示成文字还是图标',
              value: settings.buttonStyle == 'icon' ? '图标' : '文字',
              onTap: _pickButtonStyle,
            ),
            settingsRow(
              color: const Color(0xFF30B0C7),
              icon: Icons.dashboard_customize_outlined,
              title: '播放页按钮布局',
              subtitle: '自己排按钮的顺序，决定放顶上、放底下还是不显示',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const ButtonLayoutPage()),
              ),
            ),
            settingsRow(
              color: const Color(0xFF5E5CE6),
              icon: Icons.public,
              title: '浏览器 UA',
              subtitle: '默认（各内核自带）。有的源要求特定浏览器标识才给视频时再填',
              value: BrowserUaPage.labelFor(settings.browserUa),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const BrowserUaPage()),
              ),
            ),
            settingsRow(
              color: const Color(0xFFAF52DE),
              icon: Icons.headphones_outlined,
              title: '后台播放',
              subtitle: '切到后台或锁屏时继续播放声音',
              trailing: settingsSwitch(
                value: settings.backgroundPlayback,
                onChanged: (v) => settings.setBackgroundPlayback(v),
              ),
            ),
          ]),
          const Padding(
            padding: EdgeInsets.fromLTRB(4, 22, 4, 8),
            child: Text(
              '播放设置',
              style: TextStyle(fontSize: 15, color: Colors.grey),
            ),
          ),
          // 第二组「播放设置」：截图 IMG_3825/3826。
          _card([
            settingsRow(
              color: const Color(0xFFAF52DE),
              icon: Icons.touch_app_outlined,
              title: '播放手势位置',
              subtitle: '上下滑动调整音量和屏幕亮度',
              value: settings.gestureSides == 'brightnessLeft'
                  ? '左侧亮度 · 右侧音量'
                  : '左侧音量 · 右侧亮度',
              onTap: _pickGestureSides,
            ),
            settingsRow(
              color: const Color(0xFF34C759),
              icon: Icons.swap_vert,
              title: '上下滑动换集',
              subtitle: '画面中央上滑下一集、下滑上一集',
              trailing: settingsSwitch(
                value: settings.swipeEpisode,
                onChanged: (v) => settings.setSwipeEpisode(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFFFF9500),
              icon: Icons.pan_tool_outlined,
              title: '双指滑动换集',
              subtitle: '防止误触；开启后单指只保留原播放手势',
              enabled: settings.swipeEpisode,
              trailing: settingsSwitch(
                value: settings.twoFingerSwipeEpisode,
                onChanged: settings.swipeEpisode
                    ? (v) => settings.setTwoFingerSwipeEpisode(v)
                    : null,
              ),
            ),
            settingsRow(
              color: const Color(0xFF64D2FF),
              icon: Icons.chat_bubble,
              title: '弹幕源',
              value: '${danmu.sources.length} 个',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const DanmuSourcesPage()),
              ),
            ),
            settingsRow(
              color: const Color(0xFF0A84FF),
              icon: Icons.chat_bubble,
              title: '默认显示弹幕',
              trailing: settingsSwitch(
                value: danmu.defaultShow,
                onChanged: (v) => danmu.setDefaultShow(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFF34C759),
              icon: Icons.speed,
              title: '默认倍速',
              value: '${_fmtRate(settings.defaultRate)}x',
              onTap: _pickDefaultRate,
            ),
            settingsRow(
              color: const Color(0xFFFF3B5C),
              icon: Icons.text_fields,
              iconText: 'AA',
              title: '屏显大小',
              subtitle: '同时调整时间、网速等文字和图标',
              value: '${(settings.osdScale * 100).round()}%',
              onTap: _pickOsdScale,
            ),
            settingsRow(
              color: const Color(0xFFFF453A),
              icon: Icons.fast_forward,
              title: '长按倍速',
              subtitle: '长按加速，上滑提高、下滑降低，右滑后松手固定',
              value: '${_fmtRate(settings.longPressRate)}x',
              onTap: _pickLongPressRate,
            ),
            settingsRow(
              color: const Color(0xFFFF9500),
              icon: Icons.wb_sunny_outlined,
              title: '播放亮度',
              subtitle: '打开视频时的亮度；各资源记住自己调过的亮度',
              value: settings.playbackBrightness < 0
                  ? '跟随系统'
                  : '${(settings.playbackBrightness * 100).round()}%',
              onTap: _pickPlaybackBrightness,
            ),
            settingsRow(
              color: const Color(0xFF34C759),
              icon: Icons.picture_in_picture_alt_outlined,
              title: '详情页点选集',
              subtitle: '手机竖屏的详情页；平板横屏、电视上点了就全屏播放',
              value:
                  settings.detailEpisodeTap == 'fullscreen' ? '全屏播放' : '小窗播放',
              onTap: _pickDetailEpisodeTap,
            ),
            settingsRow(
              color: const Color(0xFFFF9500),
              icon: Icons.subtitles_outlined,
              title: '优先字幕',
              value: switch (settings.preferredSubtitle) {
                'zh' => '中文优先',
                'en' => '英文优先',
                'off' => '关闭字幕',
                _ => '跟随片源',
              },
              onTap: _pickPreferredSubtitle,
            ),
            settingsRow(
              color: const Color(0xFFFF6482),
              icon: Icons.skip_next,
              title: '短剧预载',
              subtitle: '当前集少于 5 分钟时，提前预读下一集，不整集下载',
              trailing: settingsSwitch(
                value: settings.shortPreload,
                onChanged: (v) => settings.setShortPreload(v),
              ),
            ),
            settingsRow(
              color: const Color(0xFFFF9500),
              icon: Icons.schedule,
              title: '预载时长上限',
              subtitle: '当前集和下一集都需短于这个时间',
              value: '${settings.shortPreloadLimitMinutes} 分钟',
              onTap: _pickShortPreloadLimit,
            ),
            settingsRow(
              color: const Color(0xFF8E8E93),
              icon: Icons.delete_outline,
              title: '清理短剧预载缓存',
              subtitle: '含源的视频临时文件；不含手动下载和内核磁盘缓存',
              value: _preloadCacheBytes == null
                  ? '…'
                  : _fmtBytes(_preloadCacheBytes!),
              onTap: _clearPreloadCache,
            ),
          ]),
        ],
      )),
    );
  }
}
