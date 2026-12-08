import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_player/video_player.dart';

import '../../core/channels/cat_bridge.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../data/store.dart';
import '../../data/user_library.dart';
import '../../player/avplayer_controller.dart';
import '../../player/media_kit_controller.dart';
import '../../player/native_hls_safety.dart';
import '../../player/play_settings.dart';

/// 播放页壳（P01/P02/P03）：双内核播放 + 失败自动切换 + 续播统一 Store 记账。
///
/// R41：MPV（media_kit）与 AVPlayer（video_player）是两个真实内核，
/// 默认内核取自设置 → 播放；播放失败且「自动切换内核」开着时真切到
/// 另一内核、从上次位置续播（只影响本次播放，不改默认内核偏好）。
/// 两个内核都失败 → 错误页；页面退出时经 onPlaybackFailed 把失败
/// 原因回传详情页，由详情页按「自动换线路」偏好试下一条同源线路。
/// 旧版的 Swift 占位回退（_nativeFallbackView + fallbackToNative，
/// 只有一张静态图、并无 AVPlayer 在播）已删除。
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.line,
    required this.sessionKey,
    required this.store,
    required this.title,
    this.onPlaybackFailed,
  });

  final PlayResult line;
  final String sessionKey;
  final Store store;
  final String title;

  /// 播放失败（两个内核都已尽力）时页面退出后回调，参数为失败原因；
  /// 详情页据此决定是否自动换线路。null = 匹配页等无换线路上下文的入口。
  final void Function(String reason)? onPlaybackFailed;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  final MediaKitController _controller = MediaKitController();
  final AvPlayerController _avController = AvPlayerController();
  late final NativeHlsSafety _safety;
  VideoController? _videoController;

  /// _native.prepare() 的结果只做一次（本地代理改写），切换内核复用。
  PreparedPlay? _preparedPlay;

  PlayKernel _currentKernel = PlayKernel.mpv;
  final Set<PlayKernel> _triedKernels = <PlayKernel>{};
  bool _opening = false;
  bool _switchingKernel = false;
  bool _prepared = false;
  String? _error;

  StreamSubscription<Duration>? _mpvPosSub;
  StreamSubscription<String>? _avErrorSub;

  /// R34：最近一次上报给 UserLibrary 的进度（秒）与时间——
  /// 进度流每秒都来，写 SharedPreferences 节流到每 10 秒一次，
  /// 退出页时再补一次最终进度（见 dispose）。
  double _lastPositionSeconds = 0;
  DateTime? _lastLibrarySync;

  @override
  void initState() {
    super.initState();
    _videoController = VideoController(_controller.player);
    _safety = NativeHlsSafety(controller: _controller);
    // AVPlayer 的错误流只订阅一次（控制器内部的 _errors 在多次 open
    // 间保持不变）；错误到达即走内核切换流程。
    _avErrorSub =
        _avController.errors.listen((msg) => _handleKernelFailure(msg, _avController.lastPosition));
    _open();
  }

  Future<void> _open() async {
    if (_opening) return;
    _opening = true;
    try {
      _triedKernels.clear();
      if (mounted) {
        setState(() {
          _error = null;
          _prepared = false;
        });
      }
      // P03：Swift 安全链前置，把 m3u8/分片/KEY 改写为本地 http（trust-all）。
      // 只准备一次，内核切换复用同一份 PreparedPlay。
      _preparedPlay ??=
          await CatBridge.instance.prepare(widget.line.url, widget.line.headers);
      final resume = widget.store.resumePosition(widget.sessionKey);
      final kernel = PlaySettings.instance.kernel;
      _triedKernels.add(kernel);
      await _openWithKernel(
          kernel, Duration(seconds: resume.toInt()));
    } catch (e) {
      if (!mounted) return;
      await _handleKernelFailure(e.toString(),
          Duration(seconds: widget.store.resumePosition(widget.sessionKey).toInt()));
    } finally {
      _opening = false;
    }
  }

  /// 用指定内核打开（失败时抛错，由 _open / _handleKernelFailure 接住）。
  Future<void> _openWithKernel(PlayKernel kernel, Duration startAt) async {
    _currentKernel = kernel;
    final prepared = _preparedPlay;
    if (prepared == null) throw '播放地址尚未准备好';
    if (kernel == PlayKernel.mpv) {
      // MPV 初始化兜底（Q2/P01）：若启动期 MediaKit.ensureInitialized() 失败，
      // 这里在真正播放前再尝试一次。media_kit 内部幂等，重复调用安全。
      try {
        MediaKit.ensureInitialized();
      } catch (error) {
        AppLogger.instance.warn(
          'MediaKit 播放前初始化失败: $error',
          screen: '播放',
          operation: 'mpv',
        );
      }
      await _controller.open(prepared, startAt: startAt);
      if (!mounted) return;
      setState(() => _prepared = true);
      _mpvPosSub?.cancel();
      _mpvPosSub = _controller.position.listen(_onPosition);
      _safety.watch(
        onFirstFrame: () {},
        onFailure: (reason, pos) => _handleKernelFailure(reason, pos),
      );
    } else {
      await _avController.open(prepared, startAt: startAt);
      if (!mounted) return;
      setState(() => _prepared = true);
    }
  }

  /// 某内核播放失败：按设置决定真切换另一内核（从失败位置续播），
  /// 或两个内核都试过/开关关闭 → 进错误页。
  Future<void> _handleKernelFailure(String reason, Duration pos) async {
    if (_switchingKernel || _error != null) return;
    final failed = _currentKernel;
    final settings = PlaySettings.instance;
    if (settings.autoSwitchKernel && !_triedKernels.contains(failed.other)) {
      _switchingKernel = true;
      AppLogger.instance.warn(
          '播放失败自动切换内核：${failed.label} → ${failed.other.label}（$reason）',
          screen: '播放',
          operation: 'kernel-switch');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text('${failed.label} 播放失败，正在切换到 ${failed.other.label}…')),
        );
      }
      _triedKernels.add(failed);
      // 停掉失败的内核：MPV 停播后可复用；AVPlayer 下次 open 时内部释放。
      if (failed == PlayKernel.mpv) {
        _safety.dispose();
        await _controller.stop();
      } else {
        await _avController.stop();
      }
      if (!mounted) {
        _switchingKernel = false;
        return;
      }
      setState(() => _prepared = false);
      try {
        await _openWithKernel(failed.other, pos);
      } catch (e) {
        if (!mounted) return;
        await _handleKernelFailure(e.toString(), pos);
      } finally {
        _switchingKernel = false;
      }
      return;
    }
    // 两个内核都试过（或开关关闭）：进错误页；页面退出时经
    // onPlaybackFailed 把原因回传详情页（见 dispose）。
    if (!mounted) return;
    AppLogger.instance.warn('播放失败（${failed.label}）：$reason',
        screen: '播放', operation: 'playback');
    setState(() => _error = '播放失败：$reason');
  }

  /// 续播记忆（P02）：进度统一写 Store；同一进度节流回写
  /// UserLibrary（我的·历史的断点），每 10 秒一次；无历史条目时
  /// updatePosition 不新建条目。
  void _onPosition(Duration pos) {
    widget.store.updateProgress(widget.sessionKey, pos.inSeconds.toDouble());
    _lastPositionSeconds = pos.inSeconds.toDouble();
    final now = DateTime.now();
    if (_lastLibrarySync == null ||
        now.difference(_lastLibrarySync!).inSeconds >= 10) {
      _lastLibrarySync = now;
      unawaited(UserLibrary.instance
          .updatePosition(_libraryKey, _lastPositionSeconds));
    }
  }

  /// R34：sessionKey 前两段即历史条目 key（站点::id）。
  /// 详情页 sessionKey = 站点::id::线路::集序号；匹配页 = 站点::id。
  String get _libraryKey {
    final parts = widget.sessionKey.split('::');
    return parts.length >= 2 ? '${parts[0]}::${parts[1]}' : widget.sessionKey;
  }

  @override
  void dispose() {
    // R34：退出播放页时补一次最终进度（节流窗口内没写到的部分），
    // 播放中途杀进程则以最近一次节流写为准。
    if (_lastPositionSeconds > 0) {
      unawaited(UserLibrary.instance
          .updatePosition(_libraryKey, _lastPositionSeconds));
    }
    // R41：最终失败态退出时，把原因回传详情页（microtask 保证 pop
    // 已完成、详情页上下文可用；成功播放后退出 _error 为 null，不触发）。
    final error = _error;
    final onFailed = widget.onPlaybackFailed;
    if (error != null && onFailed != null) {
      Future.microtask(() => onFailed(error));
    }
    _mpvPosSub?.cancel();
    _avErrorSub?.cancel();
    _safety.dispose();
    _controller.dispose();
    _avController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final avController = _avController.controller;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text(widget.title, style: const TextStyle(fontSize: 14)),
      ),
      body: Center(
        child: _error != null
            ? _errorView()
            : _prepared
                ? _currentKernel == PlayKernel.avplayer
                    ? avController != null
                        ? AspectRatio(
                            aspectRatio:
                                avController.value.aspectRatio,
                            child: VideoPlayer(avController),
                          )
                        : const CircularProgressIndicator()
                    : _videoController != null
                        ? Video(controller: _videoController!)
                        : const CircularProgressIndicator()
                : const CircularProgressIndicator(),
      ),
    );
  }

  Widget _errorView() {
    final autoSwitchLine = PlaySettings.instance.autoSwitchLine;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.error_outline, size: 64, color: Colors.orange),
        const SizedBox(height: 12),
        Text(_error ?? '播放失败', style: const TextStyle(color: Colors.white70)),
        if (autoSwitchLine) ...[
          const SizedBox(height: 8),
          const Text('返回后将按设置自动换下一条线路重试',
              style: TextStyle(color: Colors.white38, fontSize: 12)),
        ],
        const SizedBox(height: 16),
        FilledButton(onPressed: _open, child: const Text('重试')),
      ],
    );
  }
}
