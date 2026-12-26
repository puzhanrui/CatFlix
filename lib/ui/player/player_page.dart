import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_player/video_player.dart';

import '../../core/app_toast.dart';
import '../../core/channels/native_play_channel.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../danmu/danmu_client.dart';
import '../../danmu/danmu_settings.dart';
import '../../danmu/danmu_store.dart';
import '../../data/store.dart';
import '../../player/media_badge.dart';
import '../../player/orientation_sensor.dart';
import '../../player/play_settings.dart';
import '../../player/player_controls_channel.dart';
import '../../player/player_session.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import 'danmu_overlay.dart';
import 'danmu_panel.dart';

/// R43：播放页全功能 + 小窗停靠。
///
/// 架构：播放状态机已迁入 [PlayerSession]（跨路由存活），本文件
/// 只是视图层——[PlayerPage] 是会话的全屏视图，[DockedPlayerView]
/// 是详情页顶部停靠窗的紧凑视图，两者共用 session.surfaceKey
/// 保 Video 元素，展开/停靠不重建表面、不中断播放。
///
/// 控件对照参考播放页逐个真实现：刷新/内核/硬解/片头/跳过/片尾/
/// 锁屏/旋转/截图/倍速/字幕/音轨/比例/画面/信息/选集/上一集/
/// 下一集/±10s/进度拖动/单击显隐/双击快进退/加载速度（MPV
/// cache-speed 真实属性，取不到降级显示缓冲进度）。
/// 省略（无后端/无插件，不画死按钮）：评论、代理
/// （本地代理/直连由恢复梯子自动选，无用户级开关 API）、
/// 参考图左侧音符/闪光与右侧第三个语义不明图标。
/// 弹幕 R73 已真实现（弹幕源匹配 + 滚动渲染），R74 底部
/// 「弹幕」钮点开设置面板（见 danmu_panel.dart）；源自带
/// 弹幕通道仍无（danmuSearchUrl 字段现代码未保留、协议
/// 不明），面板该行做不可用态。
/// R46：投屏已真实现（底部「投屏」-> 系统 AirPlay 路由选择器；
/// MPV 内核先提示一键切 AVPlayer，见 _showAirPlay）；小窗图标
/// 移到底部文字行（投屏右侧，对齐参考视频）；旋转按钮点按改
/// 打开「播放旋转」菜单（自动感应/锁定当前/固定横屏左右/
/// 固定竖屏，长按仍手动翻转）；选集面板补正序/倒序切换。
/// R49：进度条对齐 biecuile 量测（下移、拉长、白轨白钮、
/// 14pt 时间字），右侧合一旋转钮拆为手动旋转/截图/播放
/// 旋转菜单三裸图标钮（详见 _bareSideButton 与进度行注释）。
///
/// R44：控件黑框修复（表面保活/子 widget 缓存、渐变减负+
/// IgnorePointer、sheet shrink-wrap+轻 barrier、手势按下即
/// 显示）+ 重力旋转（CoreMotion 传感器分类状态机，旋转按钮
/// 点按开关重力、长按手动翻转；竖屏不强制横屏，控件贴屏
/// 顶底、中间画面不被黑带框住）。详见各处 R44 注释。
///
/// 片头/片尾语义（参考视频未演示点按，本轮自定）：点「片头」把
/// 当前进度记为本剧片头结束点并持久化，之后每集自动跳过；点
/// 「片尾」记片尾开始点，到达自动下一集（无下一集则暂停）；
/// 点「跳过」立即跳到已记录片头点，无记录则快进 85 秒；
/// 长按「片头」/「片尾」清除对应记录。

String _fmtClock(Duration d) {
  final total = d.inSeconds < 0 ? 0 : d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final mm = m.toString().padLeft(2, '0');
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

String _fmtRate(double rate) {
  final text = rate.toStringAsFixed(2);
  return text.endsWith('0') ? text.substring(0, text.length - 1) : text;
}

String _fmtSpeed(double bytesPerSec) {
  if (bytesPerSec >= 1024 * 1024) {
    return '${(bytesPerSec / 1024 / 1024).toStringAsFixed(1)} MB/s';
  }
  return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
}

BoxFit _fitOf(String mode) => switch (mode) {
      'cover' => BoxFit.cover,
      'fill' => BoxFit.fill,
      _ => BoxFit.contain,
    };

/// R44 黑框修复：控件顶/底渐变带。
/// - 减负：black54 -> black38 且 stops 提前到 65% 即全透明，
///   中间画面不再被上下黑带框住（竖屏控件贴屏顶底也一样）；
/// - 渐变层 IgnorePointer：旧 Container(decoration:) 整带
///   吞点击，点顶/底空白无法显隐控件；现空白点击穿透到
///   手势层，只有真实按钮/滑杆吃事件。
/// R45：调用方必须把本带放在 SafeArea 之外全屏出血（内容
/// padding 自行叠加安全区内缩），否则横屏左右内缩会在带
/// 边缘形成笔直硬边，即用户说的「淡黑框」两边。
Widget _gradientBand({
  required bool top,
  required EdgeInsets padding,
  required Widget child,
}) {
  return Stack(
    children: [
      Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: top ? Alignment.topCenter : Alignment.bottomCenter,
                end: top ? Alignment.bottomCenter : Alignment.topCenter,
                colors: const <Color>[Colors.black38, Colors.transparent],
                stops: const <double>[0.0, 0.65],
              ),
            ),
          ),
        ),
      ),
      Padding(padding: padding, child: child),
    ],
  );
}

/// 视频表面：全屏与停靠共用。同一 GlobalKey + 同一控制器，
/// 视图切换时元素保活（停靠窗在全屏卸载后才挂载，见
/// PlayerSession.fullscreenMounted 的防 duplicate key 说明）。
///
/// R44 黑框修复（表面保活 + 子 widget 缓存）：
/// - 旧实现 `!active || !prepared` 整块换黑 ColoredBox：刷新/
///   换集/切内核时 prepared 被置 false，Video/VideoPlayer 被
///   卸载，旧帧瞬间消失只剩黑框，控件渐变叠上去就是用户看到
///   的「点控件出黑框」。现改为：active 且 controller 存在就
///   挂载表面，不看 prepared——同内核刷新/换集旧帧保留到新
///   首帧；切内核时先继续显示旧内核表面（不卸载），等新内核
///   prepared 后才一次性换表面（单表面切换而非双表面叠放：
///   两表面共用 session.surfaceKey 无法同时挂载，且旧内核
///   已被 session 停掉，双挂也保不住帧；取舍见 R44 说明）。
/// - session 每 250ms 节流 notify（进度/缓冲），旧实现每次都
///   重建 Video/VideoPlayer widget。现缓存子 widget 实例，
///   仅 kernel/controller identity/fit/surfaceKey/active（及
///   AVPlayer 画面尺寸）变化时才重建；其余 notify 返回同一
///   实例，框架 identical 短路，表面子树零重建。
class PlayerSurface extends StatefulWidget {
  const PlayerSurface({super.key, required this.session});

  final PlayerSession session;

  @override
  State<PlayerSurface> createState() => _PlayerSurfaceState();
}

class _PlayerSurfaceState extends State<PlayerSurface> {
  /// 当前实际显示的内核/控制器（切内核未 prepared 前停留在旧内核）。
  PlayKernel? _shownKernel;
  Object? _shownController;

  /// shown 表面所属会话的 surfaceKey；start() 换新 key 即新会话，
  /// 旧会话表面绝不保活到新会话。
  GlobalKey? _shownSurfaceKey;

  /// AVPlayer 显示尺寸（切内核保活期间 session 尺寸可能已被清，
  /// 用上次的尺寸维持 FittedBox 比例，不跳变）。
  double _shownWidth = 16;
  double _shownHeight = 9;

  /// 子 widget 缓存及其失效键。
  Widget? _cached;
  PlayKernel? _cachedKernel;
  Object? _cachedController;
  BoxFit? _cachedFit;
  GlobalKey? _cachedSurfaceKey;
  double _cachedWidth = 0;
  double _cachedHeight = 0;

  PlayerSession get _session => widget.session;

  Object? _controllerOf(PlayKernel kernel) => kernel == PlayKernel.mpv
      ? _session.videoController
      : _session.avController?.controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        _session,
        PlaySettings.instance,
      ]),
      builder: (context, _) {
        if (!_session.active) {
          _shownKernel = null;
          _shownController = null;
          _shownSurfaceKey = null;
          _cached = null;
          return const ColoredBox(color: Colors.black);
        }
        if (!identical(_shownSurfaceKey, _session.surfaceKey)) {
          _shownSurfaceKey = _session.surfaceKey;
          _shownKernel = null;
          _shownController = null;
          _shownWidth = 16;
          _shownHeight = 9;
          _cached = null;
        }
        final currentKernel = _session.kernel;
        final currentController = _controllerOf(currentKernel);
        // 采用当前内核表面的时机：首次挂载 / 同内核（刷新换集，
        // controller 可能已换新，如 AVPlayer 每 open 新建）/
        // 新内核已 prepared / 已进错误态（错误层覆盖，不再保活
        // 旧表面）。其余情况（切内核打开中）继续显示旧表面。
        final adopt = _shownKernel == null ||
            _shownKernel == currentKernel ||
            _session.prepared ||
            _session.error != null;
        if (adopt && currentController != null) {
          _shownKernel = currentKernel;
          _shownController = currentController;
        } else if (_shownController == null && currentController != null) {
          _shownKernel = currentKernel;
          _shownController = currentController;
        }
        final shownKernel = _shownKernel;
        final shownController = _shownController;
        if (shownKernel == null || shownController == null) {
          // 会话刚 start、controller 尚未建好（极短窗口）：黑底
          // + 外层加载指示，不算黑框。
          _cached = null;
          return const ColoredBox(color: Colors.black);
        }
        // 显示当前内核时同步真实尺寸；保活旧表面时维持旧尺寸。
        if (shownKernel == currentKernel) {
          final w = _session.videoWidth?.toDouble();
          final h = _session.videoHeight?.toDouble();
          if (w != null && h != null && w > 0 && h > 0) {
            _shownWidth = w;
            _shownHeight = h;
          }
        }
        final fit = _fitOf(PlaySettings.instance.fitMode);
        if (_cached != null &&
            _cachedKernel == shownKernel &&
            identical(_cachedController, shownController) &&
            _cachedFit == fit &&
            identical(_cachedSurfaceKey, _session.surfaceKey) &&
            (shownKernel == PlayKernel.mpv ||
                (_cachedWidth == _shownWidth &&
                    _cachedHeight == _shownHeight))) {
          return _cached!;
        }
        final Widget surface;
        if (shownKernel == PlayKernel.mpv) {
          surface = ColoredBox(
            color: Colors.black,
            child: Video(
              key: _session.surfaceKey,
              controller: shownController as VideoController,
              fit: fit,
              // 自有控件层在外层，关掉 media_kit_video 默认控件。
              controls: NoVideoControls,
            ),
          );
        } else {
          surface = ColoredBox(
            color: Colors.black,
            child: ClipRect(
              child: FittedBox(
                fit: fit,
                child: SizedBox(
                  width: _shownWidth,
                  height: _shownHeight,
                  child: VideoPlayer(
                    key: _session.surfaceKey,
                    shownController as VideoPlayerController,
                  ),
                ),
              ),
            ),
          );
        }
        _cached = surface;
        _cachedKernel = shownKernel;
        _cachedController = shownController;
        _cachedFit = fit;
        _cachedSurfaceKey = _session.surfaceKey;
        _cachedWidth = _shownWidth;
        _cachedHeight = _shownHeight;
        return surface;
      },
    );
  }
}

/// 加载/缓冲指示：转圈 + 真实下载速度（MPV cache-speed 属性）；
/// 速率取不到时显示缓冲进度百分比或「缓冲中」，绝不编造 KB/s。
class _LoadingOverlay extends StatelessWidget {
  const _LoadingOverlay({required this.session, this.osdScale = 1.0});

  final PlayerSession session;

  /// R73 续轮屏显大小：转圈与网速/缓冲文字随设置缩放。
  final double osdScale;

  @override
  Widget build(BuildContext context) {
    final speed = session.cacheSpeedBytesPerSec;
    String label;
    if (session.liveWaitText != null) {
      label = session.liveWaitText!;
    } else if (speed != null) {
      label = _fmtSpeed(speed);
    } else if (session.duration > Duration.zero &&
        session.buffered > session.position) {
      final percent =
          (session.buffered.inMilliseconds * 100 ~/ session.duration.inMilliseconds)
              .clamp(0, 100);
      label = '缓冲中 $percent%';
    } else {
      label = session.phase == PlayerPhase.loading ? '正在打开…' : '缓冲中…';
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox.square(
            dimension: 36 * osdScale,
            child: const CircularProgressIndicator(color: Colors.white),
          ),
          const SizedBox(height: 10),
          Text(label,
              style: TextStyle(
                  color: Colors.white70, fontSize: 13 * osdScale)),
        ],
      ),
    );
  }
}

bool _showLoading(PlayerSession session) =>
    session.error == null &&
    (session.phase == PlayerPhase.loading ||
        (session.buffering && session.phase == PlayerPhase.playing));

// ================= 弹层面板（全屏与停靠共用） =================

/// R44 黑框修复：sheet shrink-wrap。旧实现 Flexible 撑高 +
/// 默认深色 barrier，短列表（内核/倍速/比例）也撑成大半屏
/// 黑板，叠在画面上就是黑框。现改为内容多高 sheet 多高，
/// 上限屏高 60% 内部滚动，barrier 降为 black38 让画面透出。
/// 打开前取消控件隐藏定时器、关闭后 _poke 由调用方
/// _openSheet 统一处理（本函数只负责形态）。
Future<T?> _showPlayerSheet<T>(
  BuildContext context, {
  required String title,
  required Widget child,
}) {
  return showModalBottomSheet<T>(
    context: context,
    // R46：毛玻璃统一，sheet 透明底 + GlassSurface（原实心黑板）。
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black38,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => GlassSurface(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      tintOpacity: 0.55,
      child: SafeArea(
      child: ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.6),
        child: SingleChildScrollView(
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
              const SizedBox(height: 10),
              Text(title,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              child,
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
      ),
    ),
  );
}

Widget _sheetOption({
  required String label,
  String? subtitle,
  required bool selected,
  required VoidCallback onTap,
}) {
  return ListTile(
    dense: true,
    title: Text(label,
        style: TextStyle(
            color: selected ? AppTheme.pink : Colors.white, fontSize: 15)),
    subtitle: subtitle == null
        ? null
        : Text(subtitle,
            style: const TextStyle(color: Colors.white38, fontSize: 12)),
    trailing: selected ? const Icon(Icons.check, color: AppTheme.pink) : null,
    onTap: onTap,
  );
}

Widget _sheetMessage(String message) => Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
      child: Text(message,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white54, fontSize: 14)),
    );

Future<void> _showKernelSheet(BuildContext context, PlayerSession session) async {
  final picked = await _showPlayerSheet<PlayKernel>(
    context,
    title: '播放内核',
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final kernel in PlayKernel.values)
          _sheetOption(
            label: kernel.label,
            subtitle: kernel == PlayKernel.mpv
                ? 'media_kit，支持更多格式与网络流'
                : '系统 AVPlayer，系统原生解码',
            selected: kernel == session.kernel,
            onTap: () => Navigator.of(context).pop(kernel),
          ),
      ],
    ),
  );
  if (picked != null && picked != session.kernel) {
    await session.switchKernel(picked);
  }
}

Future<void> _showRateSheet(BuildContext context, PlayerSession session) async {
  const rates = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
  final picked = await _showPlayerSheet<double>(
    context,
    title: '倍速',
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final rate in rates)
          _sheetOption(
            label: rate == 1.0 ? '1.0x（正常）' : '${_fmtRate(rate)}x',
            selected: (session.rate - rate).abs() < 0.01,
            onTap: () => Navigator.of(context).pop(rate),
          ),
      ],
    ),
  );
  if (picked != null) await session.setRate(picked);
}

/// 字幕 + 音轨面板（仅 MPV 流内轨道；AVPlayer 无轨道选择 API，
/// 明确说明，不做死列表）。
Future<void> _showTracksSheet(BuildContext context, PlayerSession session) async {
  if (session.kernel != PlayKernel.mpv || session.mpvController == null) {
    await _showPlayerSheet<void>(
      context,
      title: '字幕与音轨',
      child: _sheetMessage(
          '字幕/音轨选择仅 MPV 内核支持。\n当前为 AVPlayer，使用系统默认轨道；可在顶栏切换到 MPV 后选择。'),
    );
    return;
  }
  final mpv = session.mpvController!;
  await _showPlayerSheet<void>(
    context,
    title: '字幕与音轨',
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text('字幕',
                style: TextStyle(color: Colors.white38, fontSize: 13)),
          ),
          _sheetOption(
            label: '关闭字幕',
            selected: mpv.track.subtitle.id == 'no',
            onTap: () async {
              await mpv.setSubtitleTrack(SubtitleTrack.no());
              if (context.mounted) Navigator.of(context).pop();
            },
          ),
          if (mpv.tracks.subtitle.isEmpty)
            _sheetMessage('当前流无字幕轨'),
          for (final track in mpv.tracks.subtitle)
            _sheetOption(
              label: track.title ?? track.language ?? '字幕轨 ${track.id}',
              subtitle: track.language,
              selected: mpv.track.subtitle.id == track.id,
              onTap: () async {
                await mpv.setSubtitleTrack(track);
                if (context.mounted) Navigator.of(context).pop();
              },
            ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text('音轨',
                style: TextStyle(color: Colors.white38, fontSize: 13)),
          ),
          _sheetOption(
            label: '自动',
            selected: mpv.track.audio.id == 'auto',
            onTap: () async {
              await mpv.setAudioTrack(AudioTrack.auto());
              if (context.mounted) Navigator.of(context).pop();
            },
          ),
          if (mpv.tracks.audio.isEmpty) _sheetMessage('当前流无可选音轨'),
          for (final track in mpv.tracks.audio)
            _sheetOption(
              label: track.title ?? track.language ?? '音轨 ${track.id}',
              subtitle: track.language,
              selected: mpv.track.audio.id == track.id,
              onTap: () async {
                await mpv.setAudioTrack(track);
                if (context.mounted) Navigator.of(context).pop();
              },
            ),
        ],
      ),
    ),
  );
}

Future<void> _showFitSheet(BuildContext context, PlayerSession session) async {
  const options = <(String, String, String)>[
    ('contain', '适应', '完整显示画面，可能有黑边'),
    ('cover', '填充', '铺满屏幕，边缘可能被裁切'),
    ('fill', '拉伸', '铺满屏幕，画面比例会被拉伸'),
  ];
  final picked = await _showPlayerSheet<String>(
    context,
    title: '画面比例',
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (mode, label, desc) in options)
          _sheetOption(
            label: label,
            subtitle: desc,
            selected: PlaySettings.instance.fitMode == mode,
            onTap: () => Navigator.of(context).pop(mode),
          ),
      ],
    ),
  );
  if (picked != null) await PlaySettings.instance.setFitMode(picked);
}

/// 画面调节（仅 MPV brightness/contrast/saturation 属性）。
Future<void> _showPictureSheet(BuildContext context, PlayerSession session) async {
  if (session.kernel != PlayKernel.mpv) {
    await _showPlayerSheet<void>(
      context,
      title: '画面',
      child: _sheetMessage(
          '亮度/对比度/饱和度调节仅 MPV 内核支持。\n当前为 AVPlayer，可在顶栏切换到 MPV 后调节。'),
    );
    return;
  }
  final settings = PlaySettings.instance;
  var brightness = settings.brightness;
  var contrast = settings.contrast;
  var saturation = settings.saturation;
  await _showPlayerSheet<void>(
    context,
    title: '画面',
    child: StatefulBuilder(
      builder: (ctx, setSheetState) {
        Widget slider(String label, String prop, int value,
            void Function(int) assign) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                SizedBox(
                  width: 52,
                  child: Text(label,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 14)),
                ),
                Expanded(
                  child: Slider(
                    value: value.toDouble(),
                    min: -100,
                    max: 100,
                    divisions: 40,
                    activeColor: AppTheme.pink,
                    label: '$value',
                    onChanged: (v) {
                      setSheetState(() => assign(v.round()));
                      unawaited(
                          session.setPictureProperty(prop, v.round()));
                    },
                    onChangeEnd: (_) => unawaited(settings.setPicture(
                      brightness: brightness,
                      contrast: contrast,
                      saturation: saturation,
                    )),
                  ),
                ),
                SizedBox(
                  width: 36,
                  child: Text('$value',
                      textAlign: TextAlign.right,
                      style: const TextStyle(
                          color: Colors.white54, fontSize: 13)),
                ),
              ],
            ),
          );
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            slider('亮度', 'brightness', brightness, (v) => brightness = v),
            slider('对比度', 'contrast', contrast, (v) => contrast = v),
            slider('饱和度', 'saturation', saturation, (v) => saturation = v),
            TextButton(
              onPressed: () {
                setSheetState(() {
                  brightness = 0;
                  contrast = 0;
                  saturation = 0;
                });
                unawaited(session.setPictureProperty('brightness', 0));
                unawaited(session.setPictureProperty('contrast', 0));
                unawaited(session.setPictureProperty('saturation', 0));
                unawaited(settings.setPicture(
                    brightness: 0, contrast: 0, saturation: 0));
              },
              child: const Text('重置画面',
                  style: TextStyle(color: AppTheme.pink)),
            ),
          ],
        );
      },
    ),
  );
}

String _fmtBitrate(String raw) {
  final value = double.tryParse(raw);
  if (value == null || value <= 0) return raw;
  if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(2)} Mbps';
  return '${(value / 1000).toStringAsFixed(0)} Kbps';
}

/// 信息面板：只显示真实取到的项（编码/码率仅 MPV 属性取到才有行）。
Future<void> _showInfoSheet(BuildContext context, PlayerSession session) async {
  await _showPlayerSheet<void>(
    context,
    title: '播放信息',
    child: FutureBuilder<Map<String, String>>(
      future: session.streamProperties(),
      builder: (ctx, snapshot) {
        final props = snapshot.data ?? const <String, String>{};
        final rows = <(String, String)>[
          (
            '分辨率',
            (session.videoWidth != null && session.videoHeight != null)
                ? '${session.videoWidth}×${session.videoHeight}'
                : '未知（首帧未到）'
          ),
          ('时长', _fmtClock(session.duration)),
          ('当前内核', session.kernel.label),
          (
            '缓冲',
            session.buffering
                ? '缓冲中，已缓冲到 ${_fmtClock(session.buffered)}'
                : '已缓冲到 ${_fmtClock(session.buffered)}'
          ),
          ('倍速', '${_fmtRate(session.rate)}x'),
          if (props['video-codec'] != null)
            ('视频编码', props['video-codec']!),
          if (props['audio-codec'] != null)
            ('音频编码', props['audio-codec']!),
          if (props['video-bitrate'] != null)
            ('视频码率', _fmtBitrate(props['video-bitrate']!)),
          if (props['audio-bitrate'] != null)
            ('音频码率', _fmtBitrate(props['audio-bitrate']!)),
          if (props['hwdec-current'] != null)
            ('当前解码', props['hwdec-current']!),
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (label, value) in rows)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 5),
                child: Row(
                  children: [
                    SizedBox(
                      width: 84,
                      child: Text(label,
                          style: const TextStyle(
                              color: Colors.white38, fontSize: 14)),
                    ),
                    Expanded(
                      child: Text(value,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 14)),
                    ),
                  ],
                ),
              ),
            if (snapshot.connectionState == ConnectionState.waiting)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white54),
                ),
              ),
          ],
        );
      },
    ),
  );
}

/// 选集面板：当前线路集数网格，当前集高亮。
Future<void> _showEpisodeSheet(BuildContext context, PlayerSession session) async {
  final ctx = session.episodeContext;
  if (ctx == null) return;
  final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
  final picked = await showModalBottomSheet<int>(
    context: context,
    // R46：毛玻璃统一（原实心黑板）。
    backgroundColor: Colors.transparent,
    // R44：选集面板保留约 55% 高（集数多需要网格空间），
    // 但 barrier 与其它 sheet 一样降轻，不再整屏压黑。
    barrierColor: Colors.black38,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetCtx) {
      // R46：正序/倒序切换（参考视频选集面板的「正序」钮）；
      // 只翻转展示顺序，点按仍回传真实集数下标。
      var reversed = false;
      return GlassSurface(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.55,
        child: SafeArea(
        child: StatefulBuilder(
          builder: (innerCtx, setSheetState) => SizedBox(
            height: MediaQuery.sizeOf(sheetCtx).height * 0.55,
            child: Column(
              children: [
                const SizedBox(height: 12),
                Row(
                  children: [
                    const SizedBox(width: 72),
                    const Expanded(
                      child: Text('选集',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.bold)),
                    ),
                    SizedBox(
                      width: 72,
                      child: TextButton(
                        onPressed: () =>
                            setSheetState(() => reversed = !reversed),
                        child: Text(reversed ? '倒序' : '正序',
                            style: const TextStyle(
                                color: Colors.white70, fontSize: 13)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: landscape ? 6 : 4,
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  childAspectRatio: 1.6,
                ),
                itemCount: ctx.episodes.length,
                itemBuilder: (_, i) {
                  final epIndex =
                      reversed ? ctx.episodes.length - 1 - i : i;
                  final current = epIndex == session.currentEpisodePos;
                  return InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => Navigator.of(sheetCtx).pop(epIndex),
                    child: Container(
                      decoration: BoxDecoration(
                        color: current
                            ? AppTheme.pink.withValues(alpha: 0.18)
                            : const Color(0xFF26262E),
                        borderRadius: BorderRadius.circular(10),
                        border: current
                            ? Border.all(color: AppTheme.pink)
                            : null,
                      ),
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            ctx.episodes[epIndex].name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color:
                                  current ? AppTheme.pink : Colors.white,
                              fontSize: 13,
                              fontWeight: current
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
                ),
                ),
              ],
            ),
          ),
        ),
        ),
      );
    },
  );
  if (picked != null) await session.switchEpisode(picked);
}

// ================= 全屏播放页 =================

/// 全屏播放视图。两种入口：
/// - [PlayerPage.session]：详情页已 start 会话（带集数上下文、
///   可停靠），本页只做视图；
/// - 默认构造（匹配页等旧入口）：本页负责 start 会话，无集数
///   上下文、不可停靠，退出即停播（与旧行为一致）。
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required PlayResult line,
    required String sessionKey,
    required Store store,
    required String title,
    this.onPlaybackFailed,
  })  : _line = line,
        _sessionKey = sessionKey,
        _store = store,
        _title = title,
        _session = null;

  const PlayerPage.session(PlayerSession session, {super.key})
      : _session = session,
        _line = null,
        _sessionKey = null,
        _store = null,
        _title = null,
        onPlaybackFailed = null;

  final PlayerSession? _session;
  final PlayResult? _line;
  final String? _sessionKey;
  final Store? _store;
  final String? _title;

  /// 播放失败（两个内核都已尽力）且会话停止时回调，参数为失败
  /// 原因；详情页据此决定是否自动换线路。null = 无换线路上下文。
  final void Function(String reason)? onPlaybackFailed;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage>
    with WidgetsBindingObserver {
  late final PlayerSession _session;
  bool _controlsVisible = true;
  bool _locked = false;
  Timer? _hideTimer;
  double? _dragValue;
  Offset? _doubleTapPos;
  String? _seekFlash;
  bool _seekFlashLeft = true;
  Timer? _seekFlashTimer;
  double _pullDownDy = 0;

  // ---- R73 续轮手势状态（音量/亮度/换集/长按倍速） ----
  /// 垂直拖动起点与累计位移；模式按起点横向三分区定：
  /// 左/右区 = 音量或亮度（设置「播放手势位置」决定哪边
  /// 是哪个），中央区 = 下拉小窗/上下滑动换集。
  Offset? _dragStartPos;
  double _dragDyTotal = 0;
  String _dragMode = 'none'; // none / volume / brightness / center
  double? _dragStartValue;
  double? _currentVolume;
  double? _currentBrightness;

  /// 拖动期间最大同时触点数（双指滑动换集判定）。
  final Set<int> _activePointers = <int>{};
  int _maxPointersDuringDrag = 0;

  /// 中央提示药丸（音量/亮度/倍速/换集反馈）。
  String? _hudText;
  Timer? _hudTimer;

  /// 长按倍速：按下前倍速、当前长按倍速、是否已右滑固定。
  double? _longPressPrevRate;
  double _longPressCurrentRate = 2.0;
  bool _longPressLocked = false;
  Offset? _longPressStartPos;

  /// 进入播放页前屏幕亮度与是否改过（退出恢复，避免把
  /// 播放亮度带到全 App）。
  double? _entryBrightness;
  bool _brightnessChanged = false;

  /// 单击按下时控件是否可见（onTapDown 即时显示 / onTap 隐藏
  /// 的判定依据，见手势层注释）。
  bool _tapDownWasVisible = true;

  /// sheet 打开期间不自动隐藏控件（关闭后 _poke 恢复计时）。
  bool _sheetOpen = false;

  /// 页面级状态签名排除 position/buffer 高频字段，由底部进度控件单独监听。
  int _lastSessionUiSignature = 0;
  String _lastDanmuPlaybackIdentity = '';

  // ---- R73 弹幕状态 ----
  /// 本次播放弹幕开关（初始取设置「默认显示弹幕」）。
  /// R74：面板「显示弹幕」改动即写回「默认显示弹幕」
  /// （同一开关两个入口，下次进播放页/设置页看到一致）。
  bool _danmuOn = DanmuStore.instance.defaultShow;
  List<DanmuComment> _danmuComments = const <DanmuComment>[];

  /// R74 当前已匹配弹幕名（「番剧 · 集名」，面板「选择弹幕」
  /// 行副文案；null = 未匹配到，副文案照截图提示手动选择）。
  String? _danmuMatchedLabel;

  /// 当前片名|集名 key 与已完成加载的 key（换集即变，触发
  /// 重新匹配；弹幕关时只记 key 不请求，开时再补加载）。
  String _danmuKey = '';
  String _danmuLoadedKey = '';
  int _danmuGen = 0;

  /// 弹幕小提示（未匹配/未配置/已加载条数），顶部小药丸
  /// 短暂显示，不挡画面、不进控件显隐逻辑。
  String? _danmuHint;
  Timer? _danmuHintTimer;
  bool _danmuNoSourceHintShown = false;

  // ---- R44 重力旋转状态机 ----
  static const OrientationSensor _sensor = OrientationSensor();
  final OrientationClassifier _classifier = OrientationClassifier();
  StreamSubscription<GravitySample>? _gravitySub;

  /// 传感器启动流程进行中/已运行（防重复 start）。
  bool _gravityActive = false;

  /// 传感器不可用已降级系统自动旋转（本页内不再重试，
  /// 重新点开重力开关或重进播放页才再试）。
  bool _sensorFailed = false;

  /// App 在前台（paused 时停传感器，resumed 恢复）。
  bool _appResumed = true;

  /// 代次：每次 start/stop/dispose 自增，迟到的异步结果作废。
  int _orientationGen = 0;

  /// 已下发的单一方向（null = 尚未下发/系统自动/手动双横屏）。
  DeviceOrientation? _appliedOrientation;

  /// 待确认候选与连续样本数（连续 3 帧才下发）。
  DeviceOrientation? _candidate;
  int _candidateCount = 0;

  /// 上次下发时刻（两次下发间隔 ≥500ms）。
  DateTime? _lastOrientationSentAt;

  /// 进入页面时重力关闭的初始冻结只做一次。
  bool _initialFreezeDone = false;

  @override
  void initState() {
    super.initState();
    _session = widget._session ?? PlayerSession.instance;
    if (widget._session == null) {
      // 旧入口（匹配页）：同会话重进则复用，否则新 start。
      final reuse = _session.active &&
          _session.sessionKey == widget._sessionKey &&
          _session.phase != PlayerPhase.error;
      if (!reuse) {
        _session.start(
          line: widget._line!,
          sessionKey: widget._sessionKey!,
          store: widget._store!,
          title: widget._title!,
          canDock: false,
          onPlaybackFailed: widget.onPlaybackFailed,
        );
      }
    }
    _session.beginFullscreen();
    _lastSessionUiSignature = _sessionUiSignature();
    _lastDanmuPlaybackIdentity =
        '${_session.title}\u0000${_session.episodeName ?? ''}';
    _session.addListener(_onSessionChanged);
    // R73 续轮播放亮度：各资源记住的 > 设置固定值 > 跟随
    // 系统（不动）。进入前亮度先记下，dispose 恢复。
    unawaited(_applyEntryBrightness());
    unawaited(PlayerControlsChannel.getVolume().then((value) {
      if (mounted) _currentVolume = value;
    }));
    // 首帧后再匹配弹幕（提示药丸要 setState，避开 initState）。
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _maybeLoadDanmu());
    WidgetsBinding.instance.addObserver(this);
    PlaySettings.instance.addListener(_onPlaySettingsChanged);
    _armHideTimer();
    // 重力旋转：默认开则立即跟随传感器；关则在
    // didChangeDependencies 里冻结进入时的方向。
    _syncGravity();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialFreezeDone) return;
    _initialFreezeDone = true;
    if (!PlaySettings.instance.gravityRotation) {
      // 重力关：冻结进入时的方向。竖屏进就锁 portraitUp；
      // 横屏进无法从 MediaQuery 分辨左右，给双横屏让系统
      // 停在当前一侧（右侧手动旋转钮可翻转）。
      final landscape =
          MediaQuery.orientationOf(context) == Orientation.landscape;
      unawaited(SystemChrome.setPreferredOrientations(landscape
          ? const <DeviceOrientation>[
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const <DeviceOrientation>[DeviceOrientation.portraitUp]));
      _appliedOrientation =
          landscape ? null : DeviceOrientation.portraitUp;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _appResumed = false;
      _syncGravity();
    } else if (state == AppLifecycleState.resumed) {
      _appResumed = true;
      // 回前台重新确认方向（后台期间手机可能已转过）。
      _classifier.reset();
      _resetCandidate();
      _syncGravity();
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _seekFlashTimer?.cancel();
    _danmuHintTimer?.cancel();
    _hudTimer?.cancel();
    // R73 续轮：退出恢复进入前亮度（只在改过时）。
    if (_brightnessChanged && _entryBrightness != null) {
      unawaited(
          PlayerControlsChannel.setBrightness(_entryBrightness!));
    }
    _danmuGen++;
    _session.removeListener(_onSessionChanged);
    WidgetsBinding.instance.removeObserver(this);
    PlaySettings.instance.removeListener(_onPlaySettingsChanged);
    // 先停传感器（代次作废迟到结果 + 取消订阅 + 原生 stop），
    // 再恢复竖屏，避免迟到帧把方向又下发成横屏。
    _orientationGen++;
    unawaited(_gravitySub?.cancel() ?? Future<void>.value());
    _gravitySub = null;
    unawaited(_sensor.stop());
    // 退出全屏恢复竖屏正向（main() 的默认方向集，R44 起
    // 不再含 portraitDown）。
    unawaited(SystemChrome.setPreferredOrientations(
        const <DeviceOrientation>[DeviceOrientation.portraitUp]));
    // 停靠/收起状态下会话继续；否则（返回手势/关闭）真停止。
    _session.fullscreenClosed();
    super.dispose();
  }

  /// 页面结构相关状态签名。播放进度/缓冲位置不参与签名，避免每个
  /// position tick 都触发 PlayerPage 整体 build。
  int _sessionUiSignature() => Object.hashAll(<Object?>[
        _session.phase,
        _session.title,
        _session.episodeName,
        _session.error,
        _session.buffering,
        _session.duration,
        _session.videoWidth,
        _session.videoHeight,
        _session.kernel,
        _session.isLive,
        _session.currentEpisodePos,
        _session.dockState,
        _session.cacheSpeedBytesPerSec,
        _session.videoCodec,
        _session.audioCodec,
        _session.liveWaitText,
        _session.rate,
        _session.hasEpisodes,
      ]);

  void _onSessionChanged() {
    if (!mounted) return;
    var needsPageRebuild = false;

    // 换集/换片才重新匹配弹幕，不在进度通知时重复执行。
    final playbackIdentity =
        '${_session.title}\u0000${_session.episodeName ?? ''}';
    if (playbackIdentity != _lastDanmuPlaybackIdentity) {
      _lastDanmuPlaybackIdentity = playbackIdentity;
      _maybeLoadDanmu();
    }

    final signature = _sessionUiSignature();
    if (signature != _lastSessionUiSignature) {
      _lastSessionUiSignature = signature;
      needsPageRebuild = true;
    }

    if (!_session.isPlaying) {
      // 暂停/加载/错误：控件常显，不自动隐藏。
      _hideTimer?.cancel();
      _hideTimer = null;
      if (!_controlsVisible && !_locked) {
        _controlsVisible = true;
        needsPageRebuild = true;
      }
    } else if (_controlsVisible &&
        !_locked &&
        !_sheetOpen &&
        !(_hideTimer?.isActive ?? false)) {
      // 恢复播放后重新计时（暂停期间定时器已被取消）。
      _armHideTimer();
    }

    if (needsPageRebuild) setState(() {});
  }

  /// R73 当前集号：集名解析优先（第12集/EP12），解析不出
  /// 用集列表下标+1，电影/无集上下文为 1。
  int get _danmuEpisode {
    final parsed = DanmuClient.parseEpisodeNumber(_session.episodeName);
    if (parsed != null) return parsed;
    if (_session.currentEpisodePos >= 0) {
      return _session.currentEpisodePos + 1;
    }
    return 1;
  }

  /// R73 弹幕加载入口（进页 / 换集 / 手动开弹幕时调）：
  /// 直播不挂弹幕；弹幕关时不请求；按源顺序匹配、匹配到
  /// 即停（DanmuClient 内部），同集重复进走内存缓存。
  /// R74：面板「自动匹配弹幕」关时不自动请求（手动
  /// 「选择弹幕」仍可用，且不写 _danmuLoadedKey，之后
  /// 打开自动匹配可补加载）。
  void _maybeLoadDanmu() {
    final key = '${_session.title}|${_session.episodeName ?? ''}';
    if (key != _danmuKey) {
      _danmuKey = key;
      _danmuGen++;
      if (_danmuComments.isNotEmpty) {
        _danmuComments = const <DanmuComment>[];
      }
      _danmuMatchedLabel = null;
    }
    if (_session.isLive || !_danmuOn) return;
    if (!DanmuSettings.instance.autoMatch) return;
    if (_danmuLoadedKey == key) return;
    _danmuLoadedKey = key;
    if (DanmuStore.instance.enabledSources.isEmpty) {
      if (!_danmuNoSourceHintShown) {
        _danmuNoSourceHintShown = true;
        _showDanmuHint('未配置弹幕源（设置 → 播放 → 弹幕源）');
      }
      return;
    }
    final gen = _danmuGen;
    final title = _session.title;
    final episode = _danmuEpisode;
    unawaited(() async {
      final result = await DanmuClient.instance
          .fetchForPlayback(title: title, episode: episode);
      if (!mounted || gen != _danmuGen) return;
      if (result == null || result.comments.isEmpty) {
        setState(() {
          _danmuComments = const <DanmuComment>[];
          _danmuMatchedLabel = null;
        });
        _showDanmuHint('未匹配到弹幕');
      } else {
        setState(() {
          _danmuComments = result.comments;
          _danmuMatchedLabel = result.matchedLabel;
        });
        _showDanmuHint('已加载弹幕 ${result.comments.length} 条');
      }
    }());
  }

  void _showDanmuHint(String text) {
    _danmuHintTimer?.cancel();
    if (mounted) setState(() => _danmuHint = text);
    _danmuHintTimer = Timer(const Duration(milliseconds: 3500), () {
      if (mounted) setState(() => _danmuHint = null);
    });
  }

  /// R74：底部「弹幕」钮点开设置面板（照 biecuile 视频；
  /// R73 的点按开关改为面板内「显示弹幕」开关）。按钮本身
  /// 仍服从播放页按钮布局/文字图标样式（_layoutButtons），
  /// 选中态粉色 = 当前显示弹幕。_openSheet 统一处理控件
  /// 隐藏定时器（面板打开期间控件不自动消失）。
  void _openDanmuPanel() {
    unawaited(_openSheet(
      () => showDanmuPanel(
        context,
        show: _danmuOn,
        matchedLabel: _danmuMatchedLabel,
        title: _session.title,
        episode: _danmuEpisode,
        onShowChanged: _onDanmuShowChanged,
        onManualPick: _onDanmuManualPick,
        onAutoMatchTurnedOn: _onDanmuAutoMatchTurnedOn,
      ),
    ));
  }

  /// 面板「显示弹幕」：改当前状态并写回设置页「默认显示
  /// 弹幕」（同一开关）。打开且当前无弹幕、自动匹配开时
  /// 补一次匹配（关时换过集/从未加载/上次未匹配都重试）；
  /// 自动匹配关时不自动请求，等用户手动「选择弹幕」。
  void _onDanmuShowChanged(bool value) {
    if (!mounted) return;
    setState(() => _danmuOn = value);
    unawaited(DanmuStore.instance.setDefaultShow(value));
    if (value &&
        _danmuComments.isEmpty &&
        DanmuSettings.instance.autoMatch &&
        DanmuStore.instance.enabledSources.isNotEmpty) {
      _danmuLoadedKey = '';
      _maybeLoadDanmu();
    }
  }

  /// 面板「自动匹配弹幕」由关转开：当前显示中且无弹幕
  /// 时立即补一次自动匹配，不用退出重进。
  void _onDanmuAutoMatchTurnedOn() {
    if (!_danmuOn || _danmuComments.isNotEmpty) return;
    if (DanmuStore.instance.enabledSources.isEmpty) return;
    _danmuLoadedKey = '';
    _maybeLoadDanmu();
  }

  /// 面板手动选中一条弹幕轨：替换当前弹幕、记匹配名，
  /// 并回填自动匹配缓存（同集退出再进仍是手动选的）；
  /// _danmuLoadedKey 置当前 key，自动匹配不再覆盖。
  void _onDanmuManualPick(DanmuFetchResult result) {
    if (!mounted) return;
    _danmuGen++;
    setState(() {
      _danmuComments = result.comments;
      _danmuMatchedLabel = result.matchedLabel;
    });
    _danmuLoadedKey = _danmuKey;
    DanmuClient.instance.rememberManualPick(
      title: _session.title,
      episode: _danmuEpisode,
      result: result,
    );
    _showDanmuHint('已加载弹幕 ${result.comments.length} 条');
  }

  /// R74「覆盖整个屏幕（含黑边）」关时的弹幕层矩形：
  /// 按视频真实宽高 + 比例模式算画面矩形——contain 为
  /// 居中内接矩形（黑边在矩形外，弹幕不进黑边）；
  /// cover/fill 画面本就铺满全屏，矩形即全屏；视频尺寸
  /// 尚未取到时退回全屏（不假装知道画面位置）。
  Rect _danmuRect(Size screen) {
    if (DanmuSettings.instance.coverScreen) {
      return Offset.zero & screen;
    }
    if (PlaySettings.instance.fitMode != 'contain') {
      return Offset.zero & screen;
    }
    final w = _session.videoWidth?.toDouble();
    final h = _session.videoHeight?.toDouble();
    if (w == null || h == null || w <= 0 || h <= 0) {
      return Offset.zero & screen;
    }
    final scale = (screen.width / w) < (screen.height / h)
        ? screen.width / w
        : screen.height / h;
    final rectW = w * scale;
    final rectH = h * scale;
    return Rect.fromLTWH(
      (screen.width - rectW) / 2,
      (screen.height - rectH) / 2,
      rectW,
      rectH,
    );
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _session.isPlaying && !_locked && !_sheetOpen) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _poke() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _armHideTimer();
  }

  /// 打开 sheet 的统一入口：打开前取消隐藏定时器（控件在
  /// sheet 后面不许自己消失），关闭后 _poke 恢复显示+计时。
  Future<void> _openSheet(Future<void> Function() open) async {
    _hideTimer?.cancel();
    _hideTimer = null;
    _sheetOpen = true;
    try {
      await open();
    } finally {
      _sheetOpen = false;
      if (mounted) _poke();
    }
  }

  void _flashSeek(bool left, String text) {
    _seekFlashTimer?.cancel();
    setState(() {
      _seekFlash = text;
      _seekFlashLeft = left;
    });
    _seekFlashTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _seekFlash = null);
    });
  }

  /// R73 续轮：进入播放页应用播放亮度（各资源记住的优先，
  /// 其次设置固定值，跟随系统不动）。原生取不到亮度时整段
  /// 无动作，不假装已调。
  Future<void> _applyEntryBrightness() async {
    final entry = await PlayerControlsChannel.getBrightness();
    if (!mounted || entry == null) return;
    _entryBrightness = entry;
    _currentBrightness = entry;
    final settings = PlaySettings.instance;
    final target = settings.resourceBrightnessFor(_session.ownerKey) ??
        (settings.playbackBrightness >= 0
            ? settings.playbackBrightness
            : null);
    if (target == null || (target - entry).abs() < 0.01) return;
    final ok = await PlayerControlsChannel.setBrightness(target);
    if (ok && mounted) {
      _currentBrightness = target;
      _brightnessChanged = true;
      AppLogger.instance.info(
          '[stage=playback-brightness] applied='
          '${(target * 100).round()}% entry=${(entry * 100).round()}%',
          screen: '播放',
          operation: 'brightness');
    }
  }

  void _showHud(String text) {
    _hudTimer?.cancel();
    if (mounted) setState(() => _hudText = text);
    _hudTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _hudText = null);
    });
  }

  /// R73 续轮垂直拖动开始：按起点横向三分区定模式。左/右区
  /// 音量/亮度（设置决定左右），中央区下拉小窗/滑动换集。
  /// 锁屏时手势层整体禁用（build 处传 null），不到这里。
  void _onVerticalDragStart(DragStartDetails details) {
    _dragStartPos = details.localPosition;
    _dragDyTotal = 0;
    _pullDownDy = 0;
    _maxPointersDuringDrag = _activePointers.length;
    final width = MediaQuery.sizeOf(context).width;
    final x = details.localPosition.dx;
    if (x < width / 3 || x > width * 2 / 3) {
      final leftSide = x < width / 3;
      final volumeLeft =
          PlaySettings.instance.gestureSides == 'volumeLeft';
      _dragMode = (leftSide == volumeLeft) ? 'volume' : 'brightness';
      _dragStartValue =
          _dragMode == 'volume' ? _currentVolume : _currentBrightness;
      // 起始值未知（原生还没回）时异步补取，补到前拖动
      // 不生效，绝不拿猜测值乱调系统音量/亮度。
      if (_dragStartValue == null) {
        final mode = _dragMode;
        unawaited(() async {
          final value = mode == 'volume'
              ? await PlayerControlsChannel.getVolume()
              : await PlayerControlsChannel.getBrightness();
          if (!mounted || value == null) return;
          if (mode == 'volume') {
            _currentVolume = value;
          } else {
            _currentBrightness = value;
            _entryBrightness ??= value;
          }
          if (_dragMode == mode && _dragStartValue == null) {
            _dragStartValue = value;
          }
        }());
      }
    } else {
      _dragMode = 'center';
      _dragStartValue = null;
    }
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    _dragDyTotal += details.delta.dy;
    if (_activePointers.length > _maxPointersDuringDrag) {
      _maxPointersDuringDrag = _activePointers.length;
    }
    if (_dragMode == 'center') {
      _pullDownDy = _dragDyTotal;
      return;
    }
    final start = _dragStartValue;
    if (start == null) return;
    // 全屏高滑动约调满量程：上滑增大、下滑减小。
    final height = MediaQuery.sizeOf(context).height;
    final value =
        (start - _dragDyTotal / (height * 0.8)).clamp(0.0, 1.0).toDouble();
    if (_dragMode == 'volume') {
      if (_currentVolume != null &&
          (value - _currentVolume!).abs() < 0.01) {
        return;
      }
      _currentVolume = value;
      unawaited(PlayerControlsChannel.setVolume(value));
      _showHud('音量 ${(value * 100).round()}%');
    } else if (_dragMode == 'brightness') {
      if (_currentBrightness != null &&
          (value - _currentBrightness!).abs() < 0.01) {
        return;
      }
      _currentBrightness = value;
      _brightnessChanged = true;
      unawaited(PlayerControlsChannel.setBrightness(value));
      _showHud('亮度 ${(value * 100).round()}%');
    }
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    final mode = _dragMode;
    final dy = _dragDyTotal;
    _dragMode = 'none';
    _dragStartPos = null;
    _dragStartValue = null;
    _dragDyTotal = 0;
    _pullDownDy = 0;
    if (mode == 'brightness' && _currentBrightness != null) {
      // 各资源记住自己调过的亮度（设置行副文案）。
      unawaited(PlaySettings.instance.setResourceBrightness(
          _session.ownerKey, _currentBrightness!));
      return;
    }
    if (mode != 'center') return;
    final settings = PlaySettings.instance;
    // 上下滑动换集优先于下拉小窗：上滑下一集、下滑上一集。
    // 双指模式开启时单指不换集（只保留下拉小窗原手势）。
    if (settings.swipeEpisode &&
        !_session.isLive &&
        _session.hasEpisodes &&
        dy.abs() > 60 &&
        (!settings.twoFingerSwipeEpisode ||
            _maxPointersDuringDrag >= 2)) {
      if (dy < 0) {
        if (_session.hasNext) {
          _showHud('下一集');
          unawaited(
              _session.switchEpisode(_session.currentEpisodePos + 1));
        } else {
          _showHud('已是最后一集');
        }
      } else {
        if (_session.hasPrev) {
          _showHud('上一集');
          unawaited(
              _session.switchEpisode(_session.currentEpisodePos - 1));
        } else {
          _showHud('已是第一集');
        }
      }
      _poke();
      return;
    }
    if (dy > 90 && _session.canDock) _dockAndPop();
  }

  /// R73 续轮长按倍速：长按加速到设置值，上滑提高、下滑
  /// 降低（每 60pt 一档 0.5x），右滑超 70pt 后松手固定，
  /// 否则松手恢复长按前倍速。直播无倍速语义，不触发。
  void _onLongPressStart(LongPressStartDetails details) {
    if (_session.isLive) return;
    _longPressPrevRate = _session.rate;
    _longPressCurrentRate = PlaySettings.instance.longPressRate;
    _longPressLocked = false;
    _longPressStartPos = details.localPosition;
    unawaited(_session.setRate(_longPressCurrentRate));
    _showHud('${_fmtRate(_longPressCurrentRate)}x');
  }

  void _onLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    final start = _longPressStartPos;
    if (start == null || _longPressPrevRate == null) return;
    final offset = details.localPosition - start;
    if (offset.dx > 70 && !_longPressLocked) {
      _longPressLocked = true;
      _showHud('已固定 ${_fmtRate(_longPressCurrentRate)}x');
      return;
    }
    final steps = (-offset.dy / 60).floor();
    final rate = (PlaySettings.instance.longPressRate + steps * 0.5)
        .clamp(0.5, 4.0)
        .toDouble();
    if ((rate - _longPressCurrentRate).abs() > 0.01) {
      _longPressCurrentRate = rate;
      unawaited(_session.setRate(rate));
      _showHud(_longPressLocked
          ? '已固定 ${_fmtRate(rate)}x'
          : '${_fmtRate(rate)}x');
    }
  }

  void _onLongPressEnd(LongPressEndDetails details) {
    final prev = _longPressPrevRate;
    _longPressPrevRate = null;
    _longPressStartPos = null;
    if (prev == null) return;
    if (!_longPressLocked) {
      unawaited(_session.setRate(prev));
    }
    _longPressLocked = false;
  }

  void _onLongPressCancel() {
    final prev = _longPressPrevRate;
    _longPressPrevRate = null;
    _longPressStartPos = null;
    _longPressLocked = false;
    if (prev != null) unawaited(_session.setRate(prev));
  }

  Future<void> _close() async {
    _session.stop();
    if (mounted) Navigator.of(context).pop();
  }

  void _dockAndPop() {
    if (!_session.canDock) return;
    _session.dock();
    Navigator.of(context).pop();
  }

  // ---- 重力旋转 ----

  void _onPlaySettingsChanged() {
    if (mounted) _syncGravity();
  }

  void _resetCandidate() {
    _candidate = null;
    _candidateCount = 0;
  }

  /// 按当前条件（设置开关/锁屏/前台/传感器可用）启停传感器。
  /// 锁屏与切后台都走这里停，解锁/回前台走这里恢复并
  /// 重新确认（调用方负责 reset 分类器）。
  void _syncGravity() {
    final shouldRun = PlaySettings.instance.gravityRotation &&
        !_locked &&
        _appResumed &&
        !_sensorFailed;
    if (shouldRun && !_gravityActive) {
      _gravityActive = true;
      unawaited(_startGravity(++_orientationGen));
    } else if (!shouldRun && _gravityActive) {
      _stopGravity();
    }
  }

  Future<void> _startGravity(int gen) async {
    bool stale() => gen != _orientationGen || !mounted;
    final available = await _sensor.isAvailable();
    if (stale()) return;
    if (!available) {
      _degradeToSystemRotation('传感器不可用');
      return;
    }
    _gravitySub = _sensor.samples.listen(
      _onGravitySample,
      onError: (Object error) {
        if (!stale()) _degradeToSystemRotation('传感器流错误: $error');
      },
    );
    final started = await _sensor.start();
    if (stale()) return;
    if (!started) {
      _degradeToSystemRotation('传感器启动失败');
    }
  }

  void _stopGravity() {
    _orientationGen++;
    _gravityActive = false;
    unawaited(_gravitySub?.cancel() ?? Future<void>.value());
    _gravitySub = null;
    unawaited(_sensor.stop());
    _resetCandidate();
    // 关重力时冻结当前方向：已下发的单一方向保持不变；若
    // 此前是系统自动/手动双横屏（_appliedOrientation 为
    // null），按当前屏向收紧（横屏分不清左右，保留双横屏
    // 停当前侧）。锁屏/切后台只停传感器不收紧——解锁/回
    // 前台会重新确认下发，降级系统自动时也不被锁死。
    if (!PlaySettings.instance.gravityRotation &&
        _appliedOrientation == null &&
        mounted) {
      final landscape =
          MediaQuery.orientationOf(context) == Orientation.landscape;
      unawaited(SystemChrome.setPreferredOrientations(landscape
          ? const <DeviceOrientation>[
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const <DeviceOrientation>[DeviceOrientation.portraitUp]));
      if (!landscape) _appliedOrientation = DeviceOrientation.portraitUp;
    }
  }

  /// 传感器不可用降级：放开三方向交给系统自动旋转
  /// （受 iOS 旋转锁影响，如实日志+toast，不假装重力生效）。
  void _degradeToSystemRotation(String reason) {
    _orientationGen++;
    _gravityActive = false;
    _sensorFailed = true;
    unawaited(_gravitySub?.cancel() ?? Future<void>.value());
    _gravitySub = null;
    unawaited(_sensor.stop());
    _resetCandidate();
    _appliedOrientation = null;
    AppLogger.instance.warn(
        '[orientation] $reason，降级为系统自动旋转 '
        '[portraitUp, landscapeLeft, landscapeRight]',
        screen: '播放',
        operation: 'gravity-rotation');
    unawaited(SystemChrome.setPreferredOrientations(
        const <DeviceOrientation>[
          DeviceOrientation.portraitUp,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]));
    if (mounted) {
      showAppToast(context, '重力传感器不可用，已改用系统自动旋转');
    }
  }

  void _onGravitySample(GravitySample sample) {
    if (!_gravityActive || _locked || !_appResumed) return;
    final candidate = _classifier.classify(sample);
    if (candidate == null || candidate == _appliedOrientation) {
      // 死区/倒置/平放无候选，或已是当前方向：不下发。
      _resetCandidate();
      return;
    }
    if (candidate == _candidate) {
      _candidateCount++;
    } else {
      _candidate = candidate;
      _candidateCount = 1;
    }
    if (_candidateCount < 3) return; // 连续 3 样本确认
    final now = DateTime.now();
    final last = _lastOrientationSentAt;
    if (last != null && now.difference(last).inMilliseconds < 500) {
      return; // 节流：保留候选，下一帧再试
    }
    _lastOrientationSentAt = now;
    _appliedOrientation = candidate;
    _resetCandidate();
    AppLogger.instance.info('[orientation] 重力旋转 -> ${candidate.name}',
        screen: '播放', operation: 'gravity-rotation');
    unawaited(
        SystemChrome.setPreferredOrientations(<DeviceOrientation>[candidate]));
  }

  /// R46 播放旋转菜单钮点按：打开「播放旋转」菜单（对齐参考视频
  /// 20–24s 的弹层）。只列现有机制真能做到的项：自动感应
  /// （重力传感器，持久化开关与设置页同源）、锁定当前方向、
  /// 固定横屏（左/右）、固定竖屏（后三者仅本次播放，不冒充
  /// 参考视频里「以后沿用」的持久化默认方向——PlaySettings
  /// 无此字段，本轮不画假承诺）。R49 起手动横竖翻转是右侧独立钮。
  Future<void> _showRotationSheet() async {
    _poke();
    final gravity = PlaySettings.instance.gravityRotation;
    String? choice;
    await _openSheet(() async {
      choice = await _showPlayerSheet<String>(
        context,
        title: '播放旋转',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _sheetOption(
              label: '自动感应方向',
              subtitle: '四方向感应，系统锁定旋转时也可转屏',
              selected: gravity,
              onTap: () => Navigator.of(context).pop('auto'),
            ),
            _sheetOption(
              label: '锁定当前方向',
              subtitle: '保持此刻屏幕的方向，直到重新选择',
              selected: !gravity && _appliedOrientation == null,
              onTap: () => Navigator.of(context).pop('lock'),
            ),
            _sheetOption(
              label: '固定横屏（左）',
              subtitle: '本次播放固定为此横屏方向',
              selected: !gravity &&
                  _appliedOrientation == DeviceOrientation.landscapeLeft,
              onTap: () => Navigator.of(context).pop('left'),
            ),
            _sheetOption(
              label: '固定横屏（右）',
              subtitle: '本次播放固定为此横屏方向',
              selected: !gravity &&
                  _appliedOrientation == DeviceOrientation.landscapeRight,
              onTap: () => Navigator.of(context).pop('right'),
            ),
            _sheetOption(
              label: '固定竖屏',
              subtitle: '本次播放固定为竖屏',
              selected: !gravity &&
                  _appliedOrientation == DeviceOrientation.portraitUp,
              onTap: () => Navigator.of(context).pop('portrait'),
            ),
          ],
        ),
      );
    });
    if (!mounted || choice == null) return;
    await _applyRotationMode(choice!);
  }

  Future<void> _applyRotationMode(String mode) async {
    if (mode == 'auto') {
      _sensorFailed = false;
      _classifier.reset();
      _resetCandidate();
      if (PlaySettings.instance.gravityRotation) {
        // 开关本就开着但可能已降级停传感器：手动再同步一次。
        _syncGravity();
      } else {
        // notify -> _onPlaySettingsChanged -> _syncGravity 启动。
        await PlaySettings.instance.setGravityRotation(true);
      }
      if (mounted) showAppToast(context, '已切换为自动感应方向');
      return;
    }
    // 其余模式都先关重力（_stopGravity 冻结当前方向），固定
    // 方向再在其后下发单一方向，覆盖冻结下发（通道顺序执行）。
    if (PlaySettings.instance.gravityRotation) {
      await PlaySettings.instance.setGravityRotation(false);
    }
    if (!mounted) return;
    if (mode == 'lock') {
      showAppToast(context, '已锁定当前方向');
      return;
    }
    final target = switch (mode) {
      'left' => DeviceOrientation.landscapeLeft,
      'right' => DeviceOrientation.landscapeRight,
      _ => DeviceOrientation.portraitUp,
    };
    _appliedOrientation = target;
    _lastOrientationSentAt = DateTime.now();
    await SystemChrome.setPreferredOrientations(
        <DeviceOrientation>[target]);
    if (!mounted) return;
    showAppToast(
      context,
      switch (mode) {
        'left' => '已固定为横屏（左）',
        'right' => '已固定为横屏（右）',
        _ => '已固定为竖屏',
      },
    );
  }

  /// R49 手动旋转钮点按：手动横竖翻转并关重力。
  /// 横屏给双方向让系统停在手持一侧，不强扭 180°。
  Future<void> _manualRotate() async {
    _poke();
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    if (PlaySettings.instance.gravityRotation) {
      await PlaySettings.instance.setGravityRotation(false);
    }
    _appliedOrientation = landscape ? DeviceOrientation.portraitUp : null;
    _lastOrientationSentAt = DateTime.now();
    await SystemChrome.setPreferredOrientations(landscape
        ? const <DeviceOrientation>[DeviceOrientation.portraitUp]
        : const <DeviceOrientation>[
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]);
    if (!mounted) return;
    showAppToast(
      context,
      landscape ? '已手动切换为竖屏，重力旋转已关闭' : '已手动切换为横屏，重力旋转已关闭',
    );
  }

  Future<void> _screenshot() async {
    _poke();
    if (_session.kernel != PlayKernel.mpv) {
      showAppToast(context, '截图仅 MPV 内核支持，当前为 AVPlayer');
      return;
    }
    final name = await _session.screenshotToSandbox();
    if (!mounted) return;
    showAppToast(
      context,
      name != null ? '截图已保存到应用沙盒：$name' : '截图失败（当前无画面）',
      isError: name == null,
    );
  }

  /// R46 投屏：弹系统 AirPlay 路由选择器。
  /// AVPlayer 内核直接弹（选定后画面+声音投到接收端）；
  /// MPV 内核画面走纹理渲染投不过去（只能路由音频），先弹层
  /// 说明并提供一键切 AVPlayer 再投，或保持 MPV 仅投声音。
  Future<void> _showAirPlay() async {
    _poke();
    if (_session.kernel == PlayKernel.mpv) {
      String? choice;
      await _openSheet(() async {
        choice = await _showPlayerSheet<String>(
          context,
          title: '投屏（AirPlay）',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _sheetMessage(
                  '当前为 MPV 内核，画面无法投到电视（只能投声音）。\n切换到 AVPlayer 后可投画面+声音。'),
              _sheetOption(
                label: '切换到 AVPlayer 并投屏',
                subtitle: '从当前进度继续播放',
                selected: false,
                onTap: () => Navigator.of(context).pop('switch'),
              ),
              _sheetOption(
                label: '保持 MPV，仅投声音',
                subtitle: '画面仍留在手机上',
                selected: false,
                onTap: () => Navigator.of(context).pop('audioOnly'),
              ),
            ],
          ),
        );
      });
      if (!mounted || choice == null) return;
      if (choice == 'switch') {
        showAppToast(context, '正在切换到 AVPlayer…');
        await _session.switchKernel(PlayKernel.avplayer);
        if (!mounted) return;
        // 切换失败（错误态/仍停在 MPV）时不弹选择器冒充能投画面。
        if (_session.error != null ||
            _session.kernel != PlayKernel.avplayer) {
          showAppToast(context, '切换 AVPlayer 失败，未打开投屏',
              isError: true);
          return;
        }
      }
    }
    final shown = await NativePlayChannel().showAirPlayPicker();
    if (!mounted) return;
    if (!shown) {
      showAppToast(context, '投屏选择器打开失败，请稍后再试', isError: true);
    }
  }

  Future<void> _toggleHwdec() async {
    _poke();
    if (_session.kernel != PlayKernel.mpv) {
      showAppToast(context, '硬解开关仅 MPV 内核可用，AVPlayer 为系统硬解');
      return;
    }
    final target = !PlaySettings.instance.hwdec;
    final applied = await _session.setHwdec(target);
    if (!mounted) return;
    showAppToast(
      context,
      target
          ? (applied ? '已开启硬件解码' : '已记录开启硬解，下次打开生效')
          : (applied ? '已关闭硬件解码（软解）' : '已记录关闭硬解，下次打开生效'),
    );
  }

  Future<void> _markIntro() async {
    _poke();
    final pos = _session.position.inSeconds.toDouble();
    if (pos < 2) {
      showAppToast(context, '当前进度太靠前，播到片头结束处再点「片头」记录');
      return;
    }
    await PlaySettings.instance.setIntroEnd(_session.ownerKey, pos);
    if (mounted) {
      showAppToast(
          context, '已记录片头结束点 ${_fmtClock(_session.position)}，之后每集自动跳过');
    }
  }

  Future<void> _clearIntro() async {
    _poke();
    if (PlaySettings.instance.introEndFor(_session.ownerKey) == null) {
      showAppToast(context, '尚无片头记录');
      return;
    }
    await PlaySettings.instance.setIntroEnd(_session.ownerKey, null);
    if (mounted) showAppToast(context, '已清除片头记录');
  }

  Future<void> _skipIntro() async {
    _poke();
    final intro = PlaySettings.instance.introEndFor(_session.ownerKey);
    if (intro != null) {
      await _session.seek(Duration(seconds: intro.toInt()));
      if (mounted) showAppToast(context, '已跳到片头结束点');
    } else {
      await _session.seekBy(const Duration(seconds: 85));
      if (mounted) showAppToast(context, '无片头记录，已快进 85 秒');
    }
  }

  Future<void> _markOutro() async {
    _poke();
    final pos = _session.position.inSeconds.toDouble();
    if (pos < 10) {
      showAppToast(context, '当前进度太靠前，播到片尾开始处再点「片尾」记录');
      return;
    }
    await PlaySettings.instance.setOutroStart(_session.ownerKey, pos);
    if (mounted) {
      showAppToast(
          context, '已记录片尾开始点 ${_fmtClock(_session.position)}，到达自动下一集');
    }
  }

  Future<void> _clearOutro() async {
    _poke();
    if (PlaySettings.instance.outroStartFor(_session.ownerKey) == null) {
      showAppToast(context, '尚无片尾记录');
      return;
    }
    await PlaySettings.instance.setOutroStart(_session.ownerKey, null);
    if (mounted) showAppToast(context, '已清除片尾记录');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[
          PlaySettings.instance,
          MediaBadgeSettings.instance,
          // R74：「覆盖整个屏幕」切换时弹幕层矩形立即跟随。
          DanmuSettings.instance,
        ]),
        builder: (context, _) => Stack(
          fit: StackFit.expand,
          children: [
            // 视频纹理独立绘制，控件状态变化不让整张画面参与重绘。
            RepaintBoundary(child: PlayerSurface(session: _session)),
            // R73 弹幕层：画面之上、控件之下，IgnorePointer
            // 不挡手势；横竖屏共用。R74 矩形由面板「覆盖
            // 整个屏幕（含黑边）」决定：开 = 全屏，关 =
            // 视频画面矩形（见 _danmuRect）。
            if (!_session.isLive)
              Positioned.fromRect(
                rect: _danmuRect(MediaQuery.sizeOf(context)),
                child: DanmuOverlay(
                  session: _session,
                  comments: _danmuComments,
                  visible: _danmuOn,
                  settings: DanmuSettings.instance,
                ),
              ),
            if (_danmuHint != null)
              IgnorePointer(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: EdgeInsets.only(
                        top: MediaQuery.paddingOf(context).top + 64),
                    child: GlassSurface(
                      borderRadius: BorderRadius.circular(16),
                      tintOpacity: 0.45,
                      tintColor: Colors.black,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Text(_danmuHint!,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 13)),
                    ),
                  ),
                ),
              ),
            // 手势层：单击显隐、双击左右半屏 ±10s、下拉进小窗。
            // R44：控件渐变层已 IgnorePointer（见 _controlsOverlay），
            // 点顶/底带空白也能落到这里显隐，不再被渐变黑带吞掉。
            // 显示不等双击判定：onTapDown 时若隐藏立即显示；
            // onTap 只处理「按下时可见 -> 隐藏」；双击时 onTap
            // 不触发（手势竞技场落败），seek 不误隐藏控件。
            // R73 续轮：Listener 只数触点（双指滑动换集判定），
            // translucent 不抢手势竞技场。
            Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (event) =>
                  _activePointers.add(event.pointer),
              onPointerUp: (event) =>
                  _activePointers.remove(event.pointer),
              onPointerCancel: (event) =>
                  _activePointers.remove(event.pointer),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: _locked
                    ? null
                    : (_) {
                        _tapDownWasVisible = _controlsVisible;
                        if (!_controlsVisible) _poke();
                      },
                onTap: _locked
                    ? null
                    : () {
                        if (_tapDownWasVisible && _controlsVisible) {
                          _hideTimer?.cancel();
                          _hideTimer = null;
                          setState(() => _controlsVisible = false);
                        } else {
                          _poke();
                        }
                      },
                onDoubleTapDown:
                    _locked ? null : (d) => _doubleTapPos = d.localPosition,
                // R54：直播双击不 seek（无进度语义）。
                onDoubleTap: (_locked || _session.isLive)
                    ? null
                    : () {
                        final width = MediaQuery.sizeOf(context).width;
                        final left = (_doubleTapPos?.dx ?? width) < width / 2;
                        unawaited(_session.seekBy(
                            Duration(seconds: left ? -10 : 10)));
                        _flashSeek(left, left ? '-10s' : '+10s');
                        _poke();
                      },
                // R73 续轮：垂直拖动分区——左/右区音量/亮度，
                // 中央区下拉小窗/上下滑动换集（见 _onVerticalDrag*）。
                onVerticalDragStart:
                    _locked ? null : _onVerticalDragStart,
                onVerticalDragUpdate:
                    _locked ? null : _onVerticalDragUpdate,
                onVerticalDragEnd: _locked ? null : _onVerticalDragEnd,
                // R73 续轮长按倍速（直播不触发，方法内守卫）。
                onLongPressStart: _locked ? null : _onLongPressStart,
                onLongPressMoveUpdate:
                    _locked ? null : _onLongPressMoveUpdate,
                onLongPressEnd: _locked ? null : _onLongPressEnd,
                onLongPressCancel: _locked ? null : _onLongPressCancel,
                child: const SizedBox.expand(),
              ),
            ),
            if (_showLoading(_session) && !_locked)
              IgnorePointer(
                  child: _LoadingOverlay(
                      session: _session,
                      osdScale: PlaySettings.instance.osdScale)),
            // R73 续轮中央提示药丸（音量/亮度/倍速/换集）。
            if (_hudText != null)
              IgnorePointer(
                child: Center(
                  child: GlassSurface(
                    borderRadius: BorderRadius.circular(20),
                    tintOpacity: 0.45,
                    tintColor: Colors.black,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 9),
                    child: Text(_hudText!,
                        style: TextStyle(
                            color: Colors.white,
                            fontSize:
                                16 * PlaySettings.instance.osdScale,
                            fontWeight: FontWeight.bold)),
                  ),
                ),
              ),
            if (_seekFlash != null)
              IgnorePointer(
                child: Align(
                  alignment: _seekFlashLeft
                      ? const Alignment(-0.5, 0)
                      : const Alignment(0.5, 0),
                  child: GlassSurface(
                    borderRadius: BorderRadius.circular(20),
                    tintOpacity: 0.45,
                    tintColor: Colors.black,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 8),
                    child: Text(_seekFlash!,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.bold)),
                  ),
                ),
              ),
            if (_session.error != null) _errorOverlay(),
            if (_locked)
              SafeArea(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 12),
                    child: _circleButton(
                      icon: Icons.lock_open,
                      tooltip: '解锁',
                      size: 44,
                      onPressed: () {
                        setState(() {
                          _locked = false;
                          _controlsVisible = true;
                        });
                        _armHideTimer();
                        // 解锁恢复重力并重新确认方向（锁屏期间
                        // 手机可能已转过，不沿用旧候选）。
                        _classifier.reset();
                        _resetCandidate();
                        _syncGravity();
                      },
                    ),
                  ),
                ),
              )
            else
              AnimatedOpacity(
                opacity: _controlsVisible ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: RepaintBoundary(child: _controlsOverlay()),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _errorOverlay() {
    final autoSwitchLine = PlaySettings.instance.autoSwitchLine;
    // R44：black87 -> black54，错误层下旧帧仍可辨认，
    // 不再是一整块黑板（表面保活后底下有画面）。
    return Container(
      color: Colors.black54,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 56, color: Colors.orange),
              const SizedBox(height: 12),
              Text(_session.error ?? '播放失败',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70)),
              if (autoSwitchLine) ...[
                const SizedBox(height: 8),
                const Text('关闭后将按设置自动换下一条线路重试',
                    style: TextStyle(color: Colors.white38, fontSize: 12)),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FilledButton(
                    onPressed: () => unawaited(_session.refresh()),
                    child: const Text('重试'),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton(
                    onPressed: _close,
                    child: const Text('关闭',
                        style: TextStyle(color: Colors.white)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _circleButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    VoidCallback? onLongPress,
    bool enabled = true,
    bool showDot = false,
    double size = 48,
  }) {
    // R46：圆钮改真毛玻璃（原黑 alpha 0.30 无模糊黑底）。
    // R48：旋转钮去红——旧 selected 粉罩 + 粉图标与其它深色
    // 毛玻璃白图标不一致、显得突兀（IMG_3781）；状态改由
    // 图标差异（自动感应/锁定旋转）+ 右下小粉点指示，按钮
    // 本体与锁/拍照完全一致。尺寸写死 SizedBox + shrinkWrap：
    // 旧实现只给 minimumSize，IconButton 默认 tapTarget 填充
    // 会把 44/40 钮实际撑回约 48，缩小不生效；图标随钮同比
    // 缩放（48->24、44->22、40->20）。
    // R73 续轮屏显大小：圆钮与图标随设置缩放。
    size = size * PlaySettings.instance.osdScale;
    final iconSize = size >= 48 ? 24.0 * PlaySettings.instance.osdScale : size / 2;
    Widget button = SizedBox.square(
      dimension: size,
      child: GlassSurface(
        borderRadius: BorderRadius.all(Radius.circular(size / 2)),
        tintOpacity: 0.30,
        tintColor: Colors.black,
        child: IconButton(
          icon: Icon(
            icon,
            size: iconSize,
            color: enabled ? Colors.white : Colors.white24,
          ),
          tooltip: tooltip,
          onPressed: enabled ? onPressed : null,
          style: IconButton.styleFrom(
            minimumSize: Size.square(size),
            padding: EdgeInsets.all((size - iconSize) / 2),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            backgroundColor: Colors.transparent,
            shape: const CircleBorder(),
          ),
        ),
      ),
    );
    if (showDot) {
      button = Stack(
        clipBehavior: Clip.none,
        children: [
          button,
          // 状态小圆点压在钮右下边缘，IgnorePointer 不挡点按。
          const Positioned(
            right: 3,
            bottom: 3,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: AppTheme.pink,
                  shape: BoxShape.circle,
                  border: Border.fromBorderSide(
                    BorderSide(color: Colors.white, width: 1.5),
                  ),
                ),
                child: SizedBox.square(dimension: 8),
              ),
            ),
          ),
        ],
      );
    }
    if (onLongPress == null || !enabled) return button;
    // IconButton 无长按回调，外包 GestureDetector 只抢长按，
    // 短按仍落到 IconButton（手势竞技场自动裁决）。
    return GestureDetector(onLongPress: onLongPress, child: button);
  }

  /// R49 右侧裸图标钮（对照 biecuile 播放按钮视频逐帧量测：
  /// 无圆底/无毛玻璃，白色裸图标 + 轻阴影；图标约 22–26pt，
  /// 钮心距约 48pt）。热区仍给满 44×44（图标居中），只去
  /// 视觉圆底，不缩小可点范围。showDot 语义同 _circleButton
  /// （重力自动感应开启指示）。
  Widget _bareSideButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    required double iconSize,
    bool showDot = false,
  }) {
    // R73 续轮屏显大小：裸图标随设置缩放，热区仍 44。
    iconSize = iconSize * PlaySettings.instance.osdScale;
    Widget button = SizedBox.square(
      dimension: 44,
      child: IconButton(
        icon: Icon(
          icon,
          size: iconSize,
          color: Colors.white,
          shadows: const <Shadow>[
            Shadow(offset: Offset(0, 1), blurRadius: 6, color: Colors.black87),
          ],
        ),
        tooltip: tooltip,
        onPressed: onPressed,
        style: IconButton.styleFrom(
          minimumSize: const Size.square(44),
          padding: EdgeInsets.all((44 - iconSize) / 2),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          backgroundColor: Colors.transparent,
          shape: const CircleBorder(),
        ),
      ),
    );
    if (!showDot) return button;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        button,
        const Positioned(
          right: 6,
          bottom: 6,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: AppTheme.pink,
                shape: BoxShape.circle,
                border: Border.fromBorderSide(
                  BorderSide(color: Colors.white, width: 1.5),
                ),
              ),
              child: SizedBox.square(dimension: 8),
            ),
          ),
        ),
      ],
    );
  }

  Widget _textButton(
    String label, {
    required VoidCallback onPressed,
    VoidCallback? onLongPress,
    bool selected = false,
    bool dimmed = false,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onPressed,
      onLongPress: onLongPress,
      child: Padding(
        // R48：vertical 6 -> 5；R49：5 -> 3，底文字行再收
        // 约 4pt 帮进度条下移对齐 biecuile（见进度行注释）；
        // 顶行文字钮同步略收紧无碍。
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          label,
          style: TextStyle(
            color: selected
                ? const Color(0xFFFF4D6D)
                : dimmed
                    ? Colors.white38
                    : Colors.white,
            // R73 续轮屏显大小。
            fontSize: 14 * PlaySettings.instance.osdScale,
            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
            shadows: const <Shadow>[
              Shadow(offset: Offset(0, 1), blurRadius: 4, color: Colors.black87),
            ],
          ),
        ),
      ),
    );
  }

  /// R73 续轮：可布局操作按钮（倍速/字幕/弹幕/比例/画面/
  /// 信息/投屏/小窗）。样式设置决定文字还是图标；图标模式
  /// 下倍速钮带当前倍速小字、选中态粉色，与文字模式同义。
  Widget _actionButton({
    required String label,
    required IconData icon,
    required VoidCallback onPressed,
    bool selected = false,
    bool dimmed = false,
    String? badge,
  }) {
    if (PlaySettings.instance.buttonStyle != 'icon') {
      return _textButton(
        badge == null ? label : '$label $badge',
        selected: selected,
        dimmed: dimmed,
        onPressed: onPressed,
      );
    }
    final osd = PlaySettings.instance.osdScale;
    final color = selected
        ? const Color(0xFFFF4D6D)
        : dimmed
            ? Colors.white38
            : Colors.white;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onPressed,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 20 * osd,
              color: color,
              shadows: const <Shadow>[
                Shadow(
                    offset: Offset(0, 1),
                    blurRadius: 4,
                    color: Colors.black87),
              ],
            ),
            if (badge != null) ...[
              const SizedBox(width: 3),
              Text(
                badge,
                style: TextStyle(
                  color: color,
                  fontSize: 12 * osd,
                  fontWeight:
                      selected ? FontWeight.bold : FontWeight.normal,
                  shadows: const <Shadow>[
                    Shadow(
                        offset: Offset(0, 1),
                        blurRadius: 4,
                        color: Colors.black87),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// R73 续轮：按「播放页按钮布局」设置生成某位置（top/
  /// bottom）的操作按钮行，顺序即设置顺序，hidden 不渲染。
  /// 直播隐藏倍速/弹幕、无宿主隐藏小窗的既有规则不变。
  List<Widget> _layoutButtons(String place) {
    final buttons = <Widget>[];
    for (final item in PlaySettings.instance.buttonLayout) {
      if (item.place != place) continue;
      final widget = switch (item.id) {
        'rate' => _session.isLive
            ? null
            : _actionButton(
                label: '倍速',
                icon: Icons.speed,
                badge: _session.rate == 1.0
                    ? null
                    : '${_fmtRate(_session.rate)}x',
                selected: _session.rate != 1.0,
                onPressed: () {
                  unawaited(_openSheet(
                      () => _showRateSheet(context, _session)));
                },
              ),
        'subtitle' => _actionButton(
            label: '字幕',
            icon: Icons.subtitles_outlined,
            onPressed: () {
              unawaited(
                  _openSheet(() => _showTracksSheet(context, _session)));
            },
          ),
        'danmu' => _session.isLive
            ? null
            : _actionButton(
                label: '弹幕',
                icon: Icons.chat_bubble_outline,
                selected: _danmuOn,
                dimmed: !_danmuOn,
                // R74：点开弹幕设置面板（显示开关在面板内）。
                onPressed: _openDanmuPanel,
              ),
        'fit' => _actionButton(
            label: '比例',
            icon: Icons.aspect_ratio,
            onPressed: () {
              unawaited(
                  _openSheet(() => _showFitSheet(context, _session)));
            },
          ),
        'picture' => _actionButton(
            label: '画面',
            icon: Icons.tune,
            onPressed: () {
              unawaited(
                  _openSheet(() => _showPictureSheet(context, _session)));
            },
          ),
        'info' => _actionButton(
            label: '信息',
            icon: Icons.info_outline,
            onPressed: () {
              unawaited(
                  _openSheet(() => _showInfoSheet(context, _session)));
            },
          ),
        'airplay' => _actionButton(
            label: '投屏',
            icon: Icons.airplay,
            onPressed: () => unawaited(_showAirPlay()),
          ),
        'dock' => !_session.canDock
            ? null
            : _actionButton(
                label: '小窗',
                icon: Icons.picture_in_picture_alt,
                onPressed: _dockAndPop,
              ),
        _ => null,
      };
      if (widget != null) buttons.add(widget);
    }
    return buttons;
  }

  List<String> _badgeLabels() {
    final labels = <String>[];
    void addAll(List<String> items) {
      for (final item in items) {
        if (item.isNotEmpty && !labels.contains(item)) labels.add(item);
      }
    }

    addAll(streamBadgeLabels(
      width: _session.videoWidth,
      height: _session.videoHeight,
      videoCodec: _session.videoCodec,
      audioCodec: _session.audioCodec,
    ));
    addAll(nameBadgeLabels(_session.episodeName ?? _session.title));
    return labels;
  }

  String? _resolutionLine() {
    final w = _session.videoWidth;
    final h = _session.videoHeight;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    final tier = w >= 3800
        ? '·4K'
        : w >= 2500
            ? '·2K'
            : w >= 1900
                ? '·1080P'
                : w >= 1200
                    ? '·720P'
                    : '';
    return '$w×$h$tier';
  }

  Widget _controlsOverlay() {
    final settings = PlaySettings.instance;
    final badgeSettings = MediaBadgeSettings.instance;
    final showBadges = badgeSettings.enabled &&
        badgeSettings.showInPlayer &&
        (!badgeSettings.followControls || _controlsVisible);
    final labels = showBadges ? _badgeLabels() : const <String>[];
    final resolution = _resolutionLine();
    final titleLine = _session.episodeName == null
        ? _session.title
        : '${_session.title}  ${_session.episodeName}';
    // R45 黑框修复：渐变带全屏出血，交互内容留安全区。
    // 旧实现整层 SafeArea：横屏左右各内缩约 47pt，顶/底渐变
    // 只覆盖 SafeArea 矩形，边缘形成笔直硬边——用户看到的
    // 「左边带锁、右边拍照是两个边，中间一个淡黑框」正是这块
    // 内缩矩形（IMG_3766/3767/3773）；竖屏同理，顶带在状态栏
    // 下、底带在横条上各留一条横边。现 Stack 贴满全屏，渐变
    // 带贴屏顶/底/左右出血；内容 padding 叠加 safe 内缩，
    // 按钮/文字/进度条位置与旧版逐像素一致。
    final safe = MediaQuery.paddingOf(context);
    return Stack(
      fit: StackFit.expand,
      children: [
          // 顶栏：关闭 + 标题/集号 + 分辨率 + 徽章；右侧文字按钮行。
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: _PlayerTopControls(child: _gradientBand(
              top: true,
              padding: EdgeInsets.fromLTRB(
                  4 + safe.left, 2 + safe.top, 8 + safe.right, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.close, color: Colors.white),
                        tooltip: '关闭并停止播放',
                        onPressed: _close,
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                titleLine,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white,
                                  // R73 续轮屏显大小。
                                  fontSize:
                                      16 * PlaySettings.instance.osdScale,
                                  fontWeight: FontWeight.bold,
                                  shadows: <Shadow>[
                                    Shadow(
                                        offset: Offset(0, 1),
                                        blurRadius: 4,
                                        color: Colors.black87),
                                  ],
                                ),
                              ),
                              if (resolution != null)
                                Text(resolution,
                                    style: TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12 *
                                            PlaySettings
                                                .instance.osdScale)),
                              if (labels.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: MediaBadgeRow(
                                      labels: labels, compact: true),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  // 视口只占内容宽（右对齐）：左侧空白点击穿透
                  // 到手势层显隐，不被滚动视口吞掉。
                  Align(
                    alignment: Alignment.centerRight,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _textButton('刷新', onPressed: () {
                            _poke();
                            unawaited(_session.refresh());
                            showAppToast(context, '正在刷新当前集…');
                          }),
                          _textButton(_session.kernel.label, onPressed: () {
                            unawaited(_openSheet(
                                () => _showKernelSheet(context, _session)));
                          }),
                          _textButton('硬解',
                              selected: settings.hwdec &&
                                  _session.kernel == PlayKernel.mpv,
                              dimmed: _session.kernel != PlayKernel.mpv,
                              onPressed: () => unawaited(_toggleHwdec())),
                          // R54：直播无片头/片尾语义，隐藏三钮
                          // （刷新/内核/硬解保留，刷新即重连）。
                          if (!_session.isLive) ...[
                            _textButton('片头',
                                selected:
                                    settings.introEndFor(_session.ownerKey) !=
                                        null,
                                onPressed: () => unawaited(_markIntro()),
                                onLongPress: () => unawaited(_clearIntro())),
                            _textButton('跳过',
                                onPressed: () => unawaited(_skipIntro())),
                            _textButton('片尾',
                                selected:
                                    settings.outroStartFor(_session.ownerKey) !=
                                        null,
                                onPressed: () => unawaited(_markOutro()),
                                onLongPress: () => unawaited(_clearOutro())),
                          ],
                          // R73 续轮：布局设为顶栏的操作按钮接在
                          // 固定行之后（本行可横向滚动）。
                          ..._layoutButtons('top'),
                          ],
                      ),
                    ),
                  ),
                ],
              ),
            )),
          ),
          // 左侧锁屏（位置与旧 SafeArea 内一致：safe 内缩 + 12）。
          Positioned(
            left: 12 + safe.left,
            top: safe.top,
            bottom: safe.bottom,
            child: _PlayerCenterControls(child: Center(
              child: _circleButton(
                icon: Icons.lock_outline,
                tooltip: '锁屏',
                // R48：侧钮 48 -> 44（用户反馈右边按钮偏大），
                // 左右同步，图标 24 -> 22。
                size: 44,
                onPressed: () {
                  setState(() => _locked = true);
                  // 锁屏暂停重力处理（方向冻结），解锁恢复。
                  _syncGravity();
                },
              ),
            )),
          ),
          // R49 右侧三钮拆分对齐 biecuile（视频逐帧量测，
          // 1920×886 帧按 XS Max 896×414pt 换算，约 2.14px/pt）：
          // 自上而下 手动旋转 / 截图 / 播放旋转菜单，均为白色
          // 裸图标无圆底，图标约 26/22/22pt，钮心距约 48pt，
          // 钮心距右边缘横屏约 73pt（safe.right 44 + 29）、
          // 竖屏约 30pt，故 right = 7 + safe.right、热区 44、
          // 间距 4（44+4=48 钮心距），整列垂直居中。
          // 旧合一钮（点按菜单 + 长按手动）拆开：手动钮点按
          // 直接横竖翻转（复用 _manualRotate，关重力并下发
          // 方向）；菜单钮点按仍开原「播放旋转」菜单（自动
          // 感应/锁定/固定横竖，功能不丢），重力开时右下小
          // 粉点指示（R48 去红保留）。投屏/选集在底部行，
          // 不受影响。横屏验算：整列高 3×44+2×4=140，居中
          // 底缘 y≈277；进度条心 y≈305（见下），thumb 顶
          // ≈297，恒留约 20pt，不挡截图/菜单钮。
          Positioned(
            right: 7 + safe.right,
            top: safe.top,
            bottom: safe.bottom,
            child: _PlayerCenterControls(child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _bareSideButton(
                    icon: Icons.screen_rotation,
                    tooltip: '手动旋转（点按切换横竖屏）',
                    iconSize: 26,
                    onPressed: () => unawaited(_manualRotate()),
                  ),
                  const SizedBox(height: 4),
                  _bareSideButton(
                    // biecuile 相机为实心图标，故用 photo_camera
                    // 而非旧描边版。
                    icon: Icons.photo_camera,
                    tooltip: '截图',
                    iconSize: 22,
                    onPressed: () => unawaited(_screenshot()),
                  ),
                  const SizedBox(height: 4),
                  _bareSideButton(
                    icon: Icons.screen_lock_rotation,
                    tooltip: settings.gravityRotation
                        ? '播放旋转：自动感应（点按打开菜单）'
                        : '播放旋转：已锁定（点按打开菜单）',
                    iconSize: 24,
                    showDot: settings.gravityRotation,
                    onPressed: () => unawaited(_showRotationSheet()),
                  ),
                ],
              ),
            )),
          ),
          // 底部：进度 + 传输控制 + 文字行。
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: AnimatedBuilder(
              animation: _session,
              builder: (context, _) {
                final durationMs =
                    _session.duration.inMilliseconds.toDouble();
                final positionMs = _dragValue ??
                    _session.position.inMilliseconds
                        .clamp(0, durationMs > 0 ? durationMs.toInt() : 0)
                        .toDouble();
                final bufferedMs = _session.buffered.inMilliseconds
                    .clamp(0, durationMs > 0 ? durationMs.toInt() : 0)
                    .toDouble();
                return _PlayerBottomControls(child: _gradientBand(
              top: false,
              // R49：左右 12 -> 15（biecuile 时间文字距安全区
              // 边缘约 15pt，横竖屏一致）；底 4+safe -> safe，
              // 帮进度条下移。顶 10 只影响渐变带高度，不动。
              padding: EdgeInsets.fromLTRB(
                  15 + safe.left, 10, 15 + safe.right, safe.bottom),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                  children: [
                    // R49 进度条对齐 biecuile（视频逐帧量测，
                    // 1920×886 帧按 XS Max 896×414pt 换算，
                    // 约 2.14px/pt；竖屏帧同比例）：条心距底边
                    // 横屏约 104pt；track 长横屏约 625pt
                    // （占宽 70%）、竖屏约 230pt（占宽 56%）；
                    // track 粗约 3.7pt，已播纯白、缓冲白约
                    // 55%、未播白约 25%，thumb 白色实心圆直径
                    // 约 15pt；当前/总时长 14pt 白字在 track
                    // 两端外侧，文字宽约 38pt，与 track 端间隙
                    // 约 39pt；条心距下方按钮行中心约 45pt。
                    // R48 的左右各内缩 52 把条缩短了约 104pt
                    // （用户反馈太短），且条心距底约 127pt
                    // （太高）。R49 去掉内缩，靠右侧三钮改裸
                    // 图标 + 整列上收（底缘 y≈277）与条下移
                    // 避让，不再横向躲：间隙 = SizedBox 24 +
                    // Slider overlay 内缩 14 ≈ 38。验算横屏
                    // 896：内宽 896-2×(15+44)=778，track≈
                    // 778-2×38(字)-2×24(隙)-2×14(内缩)=
                    // 626≈biecuile 625；竖屏 414：384-76-
                    // 48-28=232≈230。条心距底横屏 = safe.bottom
                    // 21 + 文字行约 26 + 传输行 48 + 本行半高
                    // 14 ≈ 109（R48 约 127，biecuile 104；
                    // 我们底行是传输+文字两行、biecuile 合
                    // 一行，不合并底行时 109 为不挤压按钮的
                    // 下限附近）；竖屏 = 34+26+48+14=122
                    // （biecuile 竖屏三行底栏，条心距底约
                    // 196，本就比我们高，不追）。thumb 顶横屏
                    // y≈414-109-7.5=297.5，右侧列底缘 277，
                    // 不挡截图/菜单钮；时长文字右端距右边缘
                    // 15+44=59，右侧列左缘距右边缘 7+44+44=
                    // 95，文字在列下方（y≈298-316 vs 列底
                    // 277）不重叠。小时级时长文字变宽时 track
                    // 自动缩短，不裁切。
                    // R54：直播无可拖进度，进度行换直播指示
                    // （红点 + 直播中 + 已播时长），高度与进度行
                    // 一致（28），下方按钮行位置不动。
                    if (_session.isLive)
                      SizedBox(
                        height: 28,
                        child: Row(
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: const BoxDecoration(
                                color: Color(0xFFFF3B30),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 8),
                            const Text('直播中',
                                style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 14,
                                    fontWeight: FontWeight.bold)),
                            const SizedBox(width: 12),
                            Text(_fmtClock(_session.position),
                                style: const TextStyle(
                                    color: Colors.white70, fontSize: 14)),
                          ],
                        ),
                      )
                    else
                    Row(
                      children: [
                        Text(_fmtClock(_session.position),
                            style: TextStyle(
                                color: Colors.white,
                                fontSize:
                                    14 * PlaySettings.instance.osdScale)),
                        const SizedBox(width: 24),
                        Expanded(
                          child: SizedBox(
                            height: 28,
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                activeTrackColor: Colors.white,
                                inactiveTrackColor: Colors.white24,
                                secondaryActiveTrackColor: Colors.white54,
                                thumbColor: Colors.white,
                                trackHeight: 3.5,
                                thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 7.5),
                                overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 14),
                              ),
                              child: Slider(
                                value: durationMs > 0 ? positionMs : 0,
                                max: durationMs > 0 ? durationMs : 1,
                                secondaryTrackValue:
                                    durationMs > 0 ? bufferedMs : null,
                                onChanged: durationMs > 0
                                    ? (v) {
                                        _poke();
                                        setState(() => _dragValue = v);
                                      }
                                    : null,
                                onChangeEnd: (v) {
                                  setState(() => _dragValue = null);
                                  unawaited(_session.seek(
                                      Duration(milliseconds: v.round())));
                                },
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 24),
                        Text(_fmtClock(_session.duration),
                            style: TextStyle(
                                color: Colors.white,
                                fontSize:
                                    14 * PlaySettings.instance.osdScale)),
                      ],
                    ),
                  Row(
                    children: [
                      // R44 竖屏紧凑：两侧 64 -> 52、圆钮 48 -> 40、
                      // 播放钮 52 -> 44，下一集不再被挤出/与选集重叠
                      // （IMG_3765 竖屏证据）。R49 横屏传输行
                      // 56 -> 48 帮进度条下移：圆钮 48 -> 44
                      // （与 R48 侧钮同档）、播放钮 52 -> 46，
                      // 行高由 constraints 48 定。
                      SizedBox(
                          width: MediaQuery.sizeOf(context).width < 500
                              ? 52
                              : 64),
                      Expanded(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (_session.hasEpisodes)
                              _circleButton(
                                icon: Icons.skip_previous,
                                tooltip: '上一集',
                                size: MediaQuery.sizeOf(context).width < 500
                                    ? 40
                                    : 44,
                                enabled: _session.hasPrev,
                                onPressed: () {
                                  _poke();
                                  unawaited(_session.switchEpisode(
                                      _session.currentEpisodePos - 1));
                                },
                              ),
                            // R54：直播隐藏 ±10s（无可 seek 进度）。
                            if (!_session.isLive)
                              _circleButton(
                              icon: Icons.replay_10,
                              tooltip: '后退 10 秒',
                              size: MediaQuery.sizeOf(context).width < 500
                                    ? 40
                                    : 44,
                              onPressed: () {
                                _poke();
                                unawaited(_session
                                    .seekBy(const Duration(seconds: -10)));
                              },
                            ),
                            SizedBox(
                                width: MediaQuery.sizeOf(context).width < 500
                                    ? 2
                                    : 6),
                            IconButton(
                              iconSize:
                                  MediaQuery.sizeOf(context).width < 500
                                      ? 44
                                      : 46,
                              // R48：padding 8 -> 2 降行高；
                              // R49 横屏 padding 1 + 图标 46，
                              // 行高 48，热区仍 48。
                              padding: EdgeInsets.all(
                                  MediaQuery.sizeOf(context).width < 500
                                      ? 2
                                      : 1),
                              constraints: BoxConstraints(
                                minWidth: 48,
                                minHeight: 48,
                              ),
                              icon: Icon(
                                _session.isPlaying
                                    ? Icons.pause_circle_filled
                                    : Icons.play_circle_filled,
                                color: Colors.white,
                              ),
                              tooltip: _session.isPlaying ? '暂停' : '播放',
                              onPressed: () {
                                _poke();
                                unawaited(_session.togglePlay());
                              },
                            ),
                            SizedBox(
                                width: MediaQuery.sizeOf(context).width < 500
                                    ? 2
                                    : 6),
                            if (!_session.isLive)
                              _circleButton(
                              icon: Icons.forward_10,
                              tooltip: '前进 10 秒',
                              size: MediaQuery.sizeOf(context).width < 500
                                    ? 40
                                    : 44,
                              onPressed: () {
                                _poke();
                                unawaited(_session
                                    .seekBy(const Duration(seconds: 10)));
                              },
                            ),
                            if (_session.hasEpisodes)
                              _circleButton(
                                icon: Icons.skip_next,
                                tooltip: '下一集',
                                size: MediaQuery.sizeOf(context).width < 500
                                    ? 40
                                    : 44,
                                enabled: _session.hasNext,
                                onPressed: () {
                                  _poke();
                                  unawaited(_session.switchEpisode(
                                      _session.currentEpisodePos + 1));
                                },
                              ),
                          ],
                        ),
                      ),
                      SizedBox(
                        width: MediaQuery.sizeOf(context).width < 500
                            ? 52
                            : 64,
                        child: _session.hasEpisodes
                            ? _textButton('选集', onPressed: () {
                                unawaited(_openSheet(() =>
                                    _showEpisodeSheet(context, _session)));
                              })
                            : null,
                      ),
                    ],
                  ),
                  // R73 续轮：底栏操作按钮按「播放页按钮布局」
                  // 设置渲染（顺序/顶底/隐藏 + 文字/图标样式）；
                  // 默认布局与 R73 前一致（倍速/字幕/弹幕/比例/
                  // 画面/信息/投屏/小窗），本行可横向滚动不裁切。
                  Center(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: _layoutButtons('bottom'),
                      ),
                    ),
                  ),
                ],
              ),
            ));
              },
            ),
          ),
      ],
    );
  }
}

// ================= 停靠小窗 =================

/// 详情页顶部停靠窗（16:9）：点按出紧凑控件——顶行
/// 字幕/音轨/倍速/比例（参考图还有弹幕，无后端省略），中央暂停，
/// 底部进度 + 全屏展开；✕ 真停止会话；上滑收起（窗口隐藏、
/// 会话继续，详情页下拉恢复）。
class DockedPlayerView extends StatefulWidget {
  const DockedPlayerView({
    super.key,
    required this.session,
    required this.onExpand,
  });

  final PlayerSession session;

  /// 展开全屏（详情页负责 beginFullscreen + push 路由）。
  final VoidCallback onExpand;

  @override
  State<DockedPlayerView> createState() => _DockedPlayerViewState();
}

class _DockedPlayerViewState extends State<DockedPlayerView> {
  bool _controlsVisible = true;
  Timer? _hideTimer;
  double? _dragValue;
  double _swipeUpDy = 0;
  bool _tapDownWasVisible = true;
  bool _sheetOpen = false;

  PlayerSession get _session => widget.session;

  @override
  void initState() {
    super.initState();
    _session.addListener(_onChanged);
    _armHideTimer();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _session.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    if (!_session.isPlaying) {
      _hideTimer?.cancel();
      _hideTimer = null;
      if (!_controlsVisible) {
        setState(() => _controlsVisible = true);
        return;
      }
    } else if (_controlsVisible &&
        !_sheetOpen &&
        !(_hideTimer?.isActive ?? false)) {
      _armHideTimer();
    }
    setState(() {});
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _session.isPlaying && !_sheetOpen) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _poke() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _armHideTimer();
  }

  /// 与全屏一致：sheet 打开前取消隐藏定时器，关闭后 _poke。
  Future<void> _openSheet(Future<void> Function() open) async {
    _hideTimer?.cancel();
    _hideTimer = null;
    _sheetOpen = true;
    try {
      await open();
    } finally {
      _sheetOpen = false;
      if (mounted) _poke();
    }
  }

  Widget _compactText(String label, VoidCallback onPressed) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () {
        _poke();
        onPressed();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
        child: Text(label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              shadows: <Shadow>[
                Shadow(
                    offset: Offset(0, 1),
                    blurRadius: 4,
                    color: Colors.black87),
              ],
            )),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final durationMs = _session.duration.inMilliseconds.toDouble();
    final positionMs = _dragValue ??
        _session.position.inMilliseconds
            .clamp(0, durationMs > 0 ? durationMs.toInt() : 0)
            .toDouble();
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ColoredBox(
        color: Colors.black,
        child: Stack(
          fit: StackFit.expand,
          children: [
            PlayerSurface(session: _session),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              // 与全屏一致：按下即显示（渐变带已 IgnorePointer，
              // 点顶/底空白同样生效），onTap 只处理隐藏。
              onTapDown: (_) {
                _tapDownWasVisible = _controlsVisible;
                if (!_controlsVisible) _poke();
              },
              onTap: () {
                if (_tapDownWasVisible && _controlsVisible) {
                  _hideTimer?.cancel();
                  _hideTimer = null;
                  setState(() => _controlsVisible = false);
                } else {
                  _poke();
                }
              },
              onVerticalDragUpdate: (d) => _swipeUpDy += d.delta.dy,
              onVerticalDragEnd: (_) {
                final dy = _swipeUpDy;
                _swipeUpDy = 0;
                if (dy < -60) _session.hideDock();
              },
              child: const SizedBox.expand(),
            ),
            if (_showLoading(_session))
              IgnorePointer(child: _LoadingOverlay(session: _session)),
            if (_session.error != null)
              Container(
                // R44：与全屏一致 black87 -> black54。
                color: Colors.black54,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline,
                            size: 36, color: Colors.orange),
                        const SizedBox(height: 8),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Text(_session.error ?? '播放失败',
                              textAlign: TextAlign.center,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 13)),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                            children: [
                              FilledButton(
                                onPressed: () => unawaited(_session.refresh()),
                                child: const Text('重试'),
                              ),
                              const SizedBox(width: 10),
                              OutlinedButton(
                                onPressed: _session.stop,
                                child: const Text('关闭',
                                    style: TextStyle(color: Colors.white)),
                              ),
                            ],
                      ),
                    ],
                  ),
                ),
              )
            else
              AnimatedOpacity(
                opacity: _controlsVisible ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // 顶行：字幕/音轨/倍速/比例 + 收起 + 关闭。
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: _gradientBand(
                          top: true,
                          padding: const EdgeInsets.fromLTRB(8, 0, 2, 8),
                          child: Row(
                            children: [
                              _compactText(
                                  '字幕',
                                  () => unawaited(_openSheet(() =>
                                      _showTracksSheet(context, _session)))),
                              _compactText(
                                  '音轨',
                                  () => unawaited(_openSheet(() =>
                                      _showTracksSheet(context, _session)))),
                              _compactText(
                                _session.rate == 1.0
                                    ? '倍速'
                                    : '倍速 ${_fmtRate(_session.rate)}x',
                                () => unawaited(_openSheet(() =>
                                    _showRateSheet(context, _session))),
                              ),
                              _compactText(
                                  '比例',
                                  () => unawaited(_openSheet(() =>
                                      _showFitSheet(context, _session)))),
                              const Spacer(),
                              IconButton(
                                icon: const Icon(Icons.expand_less,
                                    color: Colors.white),
                                tooltip: '上滑收起',
                                onPressed: _session.hideDock,
                              ),
                              IconButton(
                                icon: const Icon(Icons.close,
                                    color: Colors.white),
                                tooltip: '关闭并停止播放',
                                onPressed: _session.stop,
                              ),
                            ],
                          ),
                        ),
                      ),
                      // 中央暂停/播放。
                      Center(
                        child: IconButton(
                          iconSize: 56,
                          icon: Icon(
                            _session.isPlaying
                                ? Icons.pause_circle_filled
                                : Icons.play_circle_filled,
                            color: Colors.white,
                          ),
                          tooltip: _session.isPlaying ? '暂停' : '播放',
                          onPressed: () {
                            _poke();
                            unawaited(_session.togglePlay());
                          },
                        ),
                      ),
                      // 底部：上滑收起提示 + 进度 + 全屏。
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: _gradientBand(
                          top: false,
                          padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                              children: [
                                const Text('上滑收起',
                                    style: TextStyle(
                                        color: Colors.white54, fontSize: 11)),
                                Row(
                                  children: [
                                    Text(_fmtClock(_session.position),
                                        style: const TextStyle(
                                            color: Colors.white, fontSize: 11)),
                                    Expanded(
                                      child: SliderTheme(
                                        data: SliderTheme.of(context).copyWith(
                                          activeTrackColor: AppTheme.pink,
                                          inactiveTrackColor: Colors.white24,
                                          thumbColor: AppTheme.pink,
                                          trackHeight: 3,
                                          thumbShape:
                                              const RoundSliderThumbShape(
                                                  enabledThumbRadius: 6),
                                        ),
                                        child: Slider(
                                          value: durationMs > 0 ? positionMs : 0,
                                          max: durationMs > 0 ? durationMs : 1,
                                          onChanged: durationMs > 0
                                              ? (v) {
                                                  _poke();
                                                  setState(
                                                      () => _dragValue = v);
                                                }
                                              : null,
                                          onChangeEnd: (v) {
                                            setState(() => _dragValue = null);
                                            unawaited(_session.seek(Duration(
                                                milliseconds: v.round())));
                                          },
                                        ),
                                      ),
                                    ),
                                    Text(_fmtClock(_session.duration),
                                        style: const TextStyle(
                                            color: Colors.white, fontSize: 11)),
                                    IconButton(
                                      icon: const Icon(Icons.fullscreen,
                                          color: Colors.white),
                                      tooltip: '全屏播放',
                                      onPressed: widget.onExpand,
                                    ),
                                  ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}


/// 顶部操作区：与底部进度区分离，避免进度刷新触发顶部绘制。
class _PlayerTopControls extends StatelessWidget {
  const _PlayerTopControls({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => RepaintBoundary(child: child);
}

/// 中央侧边操作区独立绘制。
class _PlayerCenterControls extends StatelessWidget {
  const _PlayerCenterControls({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => RepaintBoundary(child: child);
}

/// 底部进度与传输控制区单独监听播放会话。
class _PlayerBottomControls extends StatelessWidget {
  const _PlayerBottomControls({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => RepaintBoundary(child: child);
}
