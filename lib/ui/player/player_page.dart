import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_player/video_player.dart';

import '../../core/app_toast.dart';
import '../../core/models/play_result.dart';
import '../../data/store.dart';
import '../../player/media_badge.dart';
import '../../player/play_settings.dart';
import '../../player/player_session.dart';
import '../../widgets/theme.dart';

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
/// 省略（无后端/无插件，不画死按钮）：评论、投屏、弹幕
/// （danmuSearchUrl 字段现代码未保留、协议不明）、参考图左侧
/// 音符/闪光与右侧电话锁三个语义不明图标。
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

/// 视频表面：全屏与停靠共用。同一 GlobalKey + 同一控制器，
/// 视图切换时元素保活（停靠窗在全屏卸载后才挂载，见
/// PlayerSession.fullscreenMounted 的防 duplicate key 说明）。
class PlayerSurface extends StatelessWidget {
  const PlayerSurface({super.key, required this.session});

  final PlayerSession session;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        session,
        PlaySettings.instance,
      ]),
      builder: (context, _) {
        if (!session.active || !session.prepared) {
          return const ColoredBox(color: Colors.black);
        }
        final fit = _fitOf(PlaySettings.instance.fitMode);
        if (session.kernel == PlayKernel.mpv) {
          final controller = session.videoController;
          if (controller == null) return const ColoredBox(color: Colors.black);
          return ColoredBox(
            color: Colors.black,
            child: Video(
              key: session.surfaceKey,
              controller: controller,
              fit: fit,
              // 自有控件层在外层，关掉 media_kit_video 默认控件。
              controls: NoVideoControls,
            ),
          );
        }
        final av = session.avController?.controller;
        if (av == null) return const ColoredBox(color: Colors.black);
        final w = session.videoWidth?.toDouble() ?? 16;
        final h = session.videoHeight?.toDouble() ?? 9;
        return ColoredBox(
          color: Colors.black,
          child: ClipRect(
            child: FittedBox(
              fit: fit,
              child: SizedBox(
                width: w,
                height: h,
                child: VideoPlayer(key: session.surfaceKey, av),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 加载/缓冲指示：转圈 + 真实下载速度（MPV cache-speed 属性）；
/// 速率取不到时显示缓冲进度百分比或「缓冲中」，绝不编造 KB/s。
class _LoadingOverlay extends StatelessWidget {
  const _LoadingOverlay({required this.session});

  final PlayerSession session;

  @override
  Widget build(BuildContext context) {
    final speed = session.cacheSpeedBytesPerSec;
    String label;
    if (speed != null) {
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
          const CircularProgressIndicator(color: Colors.white),
          const SizedBox(height: 10),
          Text(label,
              style: const TextStyle(color: Colors.white70, fontSize: 13)),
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

Future<T?> _showPlayerSheet<T>(
  BuildContext context, {
  required String title,
  required Widget child,
}) {
  return showModalBottomSheet<T>(
    context: context,
    backgroundColor: const Color(0xFF1C1C22),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => SafeArea(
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
          Flexible(child: child),
          const SizedBox(height: 12),
        ],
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
    backgroundColor: const Color(0xFF1C1C22),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetCtx) => SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(sheetCtx).height * 0.55,
        child: Column(
          children: [
            const SizedBox(height: 12),
            const Text('选集',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold)),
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
                  final current = i == session.currentEpisodePos;
                  return InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => Navigator.of(sheetCtx).pop(i),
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
                            ctx.episodes[i].name,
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

class _PlayerPageState extends State<PlayerPage> {
  late final PlayerSession _session;
  bool _controlsVisible = true;
  bool _locked = false;
  bool _landscape = false;
  bool _orientationInit = false;
  Timer? _hideTimer;
  double? _dragValue;
  Offset? _doubleTapPos;
  String? _seekFlash;
  bool _seekFlashLeft = true;
  Timer? _seekFlashTimer;
  double _pullDownDy = 0;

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
    _session.addListener(_onSessionChanged);
    _armHideTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_orientationInit) {
      _orientationInit = true;
      _landscape =
          MediaQuery.orientationOf(context) == Orientation.landscape;
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _seekFlashTimer?.cancel();
    _session.removeListener(_onSessionChanged);
    // 退出全屏恢复竖屏（main() 的默认方向集）。
    unawaited(SystemChrome.setPreferredOrientations(
        const <DeviceOrientation>[
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]));
    // 停靠/收起状态下会话继续；否则（返回手势/关闭）真停止。
    _session.fullscreenClosed();
    super.dispose();
  }

  void _onSessionChanged() {
    if (!mounted) return;
    if (!_session.isPlaying) {
      _hideTimer?.cancel();
      _hideTimer = null;
      if (!_controlsVisible && !_locked) {
        setState(() => _controlsVisible = true);
        return;
      }
    }
    setState(() {});
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _session.isPlaying && !_locked) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _poke() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _armHideTimer();
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _armHideTimer();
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

  Future<void> _close() async {
    _session.stop();
    if (mounted) Navigator.of(context).pop();
  }

  void _dockAndPop() {
    if (!_session.canDock) return;
    _session.dock();
    Navigator.of(context).pop();
  }

  Future<void> _toggleOrientation() async {
    _landscape = !_landscape;
    await SystemChrome.setPreferredOrientations(_landscape
        ? const <DeviceOrientation>[
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]
        : const <DeviceOrientation>[
            DeviceOrientation.portraitUp,
            DeviceOrientation.portraitDown,
          ]);
    _poke();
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
        ]),
        builder: (context, _) => Stack(
          fit: StackFit.expand,
          children: [
            PlayerSurface(session: _session),
            // 手势层：单击显隐、双击左右半屏 ±10s、下拉进小窗。
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _locked ? null : _toggleControls,
              onDoubleTapDown:
                  _locked ? null : (d) => _doubleTapPos = d.localPosition,
              onDoubleTap: _locked
                  ? null
                  : () {
                      final width = MediaQuery.sizeOf(context).width;
                      final left = (_doubleTapPos?.dx ?? width) < width / 2;
                      unawaited(_session.seekBy(
                          Duration(seconds: left ? -10 : 10)));
                      _flashSeek(left, left ? '-10s' : '+10s');
                    },
              onVerticalDragUpdate: (_locked || !_session.canDock)
                  ? null
                  : (d) => _pullDownDy += d.delta.dy,
              onVerticalDragEnd: (_locked || !_session.canDock)
                  ? null
                  : (_) {
                      final dy = _pullDownDy;
                      _pullDownDy = 0;
                      if (dy > 90) _dockAndPop();
                    },
              child: const SizedBox.expand(),
            ),
            if (_showLoading(_session) && !_locked)
              IgnorePointer(child: _LoadingOverlay(session: _session)),
            if (_seekFlash != null)
              IgnorePointer(
                child: Align(
                  alignment: _seekFlashLeft
                      ? const Alignment(-0.5, 0)
                      : const Alignment(0.5, 0),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(20),
                    ),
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
                      onPressed: () {
                        setState(() {
                          _locked = false;
                          _controlsVisible = true;
                        });
                        _armHideTimer();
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
                  child: _controlsOverlay(),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _errorOverlay() {
    final autoSwitchLine = PlaySettings.instance.autoSwitchLine;
    return Container(
      color: Colors.black87,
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
    bool enabled = true,
  }) {
    return IconButton(
      icon: Icon(icon, color: enabled ? Colors.white : Colors.white24),
      tooltip: tooltip,
      onPressed: enabled ? onPressed : null,
      style: IconButton.styleFrom(
        backgroundColor: Colors.black45,
        shape: const CircleBorder(),
      ),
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
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Text(
          label,
          style: TextStyle(
            color: selected
                ? const Color(0xFFFF4D6D)
                : dimmed
                    ? Colors.white38
                    : Colors.white,
            fontSize: 14,
            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
            shadows: const <Shadow>[
              Shadow(offset: Offset(0, 1), blurRadius: 4, color: Colors.black87),
            ],
          ),
        ),
      ),
    );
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
    final durationMs = _session.duration.inMilliseconds.toDouble();
    final positionMs = _dragValue ??
        _session.position.inMilliseconds
            .clamp(0, durationMs > 0 ? durationMs.toInt() : 0)
            .toDouble();
    final bufferedMs = _session.buffered.inMilliseconds
        .clamp(0, durationMs > 0 ? durationMs.toInt() : 0)
        .toDouble();

    return SafeArea(
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 顶栏：关闭 + 标题/集号 + 分辨率 + 徽章；右侧文字按钮行。
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[Colors.black54, Colors.transparent],
                ),
              ),
              padding: const EdgeInsets.fromLTRB(4, 4, 8, 18),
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
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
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
                                    style: const TextStyle(
                                        color: Colors.white70, fontSize: 12)),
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
                      if (_session.canDock)
                        IconButton(
                          icon: const Icon(Icons.picture_in_picture_alt,
                              color: Colors.white),
                          tooltip: '小窗播放',
                          onPressed: _dockAndPop,
                        ),
                    ],
                  ),
                  SingleChildScrollView(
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
                          _poke();
                          unawaited(_showKernelSheet(context, _session));
                        }),
                        _textButton('硬解',
                            selected: settings.hwdec &&
                                _session.kernel == PlayKernel.mpv,
                            dimmed: _session.kernel != PlayKernel.mpv,
                            onPressed: () => unawaited(_toggleHwdec())),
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
                    ),
                  ),
                ],
              ),
            ),
          ),
          // 左侧锁屏。
          Positioned(
            left: 12,
            top: 0,
            bottom: 0,
            child: Center(
              child: _circleButton(
                icon: Icons.lock_outline,
                tooltip: '锁屏',
                onPressed: () => setState(() => _locked = true),
              ),
            ),
          ),
          // 右侧旋转 + 截图。
          Positioned(
            right: 12,
            top: 0,
            bottom: 0,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _circleButton(
                    icon: Icons.screen_rotation,
                    tooltip: '旋转屏幕',
                    onPressed: () => unawaited(_toggleOrientation()),
                  ),
                  const SizedBox(height: 14),
                  _circleButton(
                    icon: Icons.photo_camera_outlined,
                    tooltip: '截图',
                    onPressed: () => unawaited(_screenshot()),
                  ),
                ],
              ),
            ),
          ),
          // 底部：进度 + 传输控制 + 文字行。
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: <Color>[Colors.black54, Colors.transparent],
                ),
              ),
              padding: const EdgeInsets.fromLTRB(12, 18, 12, 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Text(_fmtClock(_session.position),
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12)),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            activeTrackColor: AppTheme.pink,
                            inactiveTrackColor: Colors.white24,
                            secondaryActiveTrackColor: Colors.white54,
                            thumbColor: AppTheme.pink,
                            trackHeight: 3,
                            thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 7),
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
                              unawaited(_session
                                  .seek(Duration(milliseconds: v.round())));
                            },
                          ),
                        ),
                      ),
                      Text(_fmtClock(_session.duration),
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12)),
                    ],
                  ),
                  Row(
                    children: [
                      const SizedBox(width: 64),
                      Expanded(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (_session.hasEpisodes)
                              _circleButton(
                                icon: Icons.skip_previous,
                                tooltip: '上一集',
                                enabled: _session.hasPrev,
                                onPressed: () {
                                  _poke();
                                  unawaited(_session.switchEpisode(
                                      _session.currentEpisodePos - 1));
                                },
                              ),
                            _circleButton(
                              icon: Icons.replay_10,
                              tooltip: '后退 10 秒',
                              onPressed: () {
                                _poke();
                                unawaited(_session
                                    .seekBy(const Duration(seconds: -10)));
                              },
                            ),
                            const SizedBox(width: 6),
                            IconButton(
                              iconSize: 52,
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
                            const SizedBox(width: 6),
                            _circleButton(
                              icon: Icons.forward_10,
                              tooltip: '前进 10 秒',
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
                        width: 64,
                        child: _session.hasEpisodes
                            ? _textButton('选集', onPressed: () {
                                _poke();
                                unawaited(
                                    _showEpisodeSheet(context, _session));
                              })
                            : null,
                      ),
                    ],
                  ),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _textButton(
                          _session.rate == 1.0
                              ? '倍速'
                              : '倍速 ${_fmtRate(_session.rate)}x',
                          selected: _session.rate != 1.0,
                          onPressed: () {
                            _poke();
                            unawaited(_showRateSheet(context, _session));
                          },
                        ),
                        _textButton('字幕', onPressed: () {
                          _poke();
                          unawaited(_showTracksSheet(context, _session));
                        }),
                        _textButton('比例', onPressed: () {
                          _poke();
                          unawaited(_showFitSheet(context, _session));
                        }),
                        _textButton('画面', onPressed: () {
                          _poke();
                          unawaited(_showPictureSheet(context, _session));
                        }),
                        _textButton('信息', onPressed: () {
                          _poke();
                          unawaited(_showInfoSheet(context, _session));
                        }),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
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
    }
    setState(() {});
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _session.isPlaying) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _poke() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _armHideTimer();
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
              onTap: () {
                setState(() => _controlsVisible = !_controlsVisible);
                if (_controlsVisible) _armHideTimer();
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
                color: Colors.black87,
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
                        child: Container(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: <Color>[
                                Colors.black54,
                                Colors.transparent
                              ],
                            ),
                          ),
                          padding: const EdgeInsets.fromLTRB(8, 2, 2, 14),
                          child: Row(
                            children: [
                              _compactText('字幕',
                                  () => unawaited(
                                      _showTracksSheet(context, _session))),
                              _compactText('音轨',
                                  () => unawaited(
                                      _showTracksSheet(context, _session))),
                              _compactText(
                                _session.rate == 1.0
                                    ? '倍速'
                                    : '倍速 ${_fmtRate(_session.rate)}x',
                                () => unawaited(
                                    _showRateSheet(context, _session)),
                              ),
                              _compactText('比例',
                                  () => unawaited(
                                      _showFitSheet(context, _session))),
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
                        child: Container(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              colors: <Color>[
                                Colors.black54,
                                Colors.transparent
                              ],
                            ),
                          ),
                          padding: const EdgeInsets.fromLTRB(12, 14, 4, 2),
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
