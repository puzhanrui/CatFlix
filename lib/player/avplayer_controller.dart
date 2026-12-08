import 'dart:async';

import 'package:video_player/video_player.dart';

import '../core/channels/cat_bridge.dart';
import '../core/logging/app_logger.dart';

/// AVPlayer 播放器封装（R41）：video_player 走 AVFoundation，与
/// MediaKitController 的 open/seek/pause/play/stop/position/errors
/// 接口对齐，PlayerPage 可按默认内核二选一。
///
/// 与 MPV 的三点差异（写死在实现里，不暴露给调用方）：
/// - video_player 没有 position 流：用 500ms Timer 轮询
///   controller.value.position 补进度（续播断点回写用）。
/// - 错误：读 value.hasError / value.errorDescription；5 秒无首帧
///   看门狗与 MPV 侧 NativeHlsSafety 同规。
/// - 不收 httpHeaders：地址是 _native.prepare() 产出的本地代理
///   http://127.0.0.1 URL，代理侧已注入请求头；video_player 也
///   不支持逐请求 header。
class AvPlayerController {
  VideoPlayerController? _controller;
  Timer? _posTimer;
  Timer? _watchdog;
  final StreamController<Duration> _position =
      StreamController<Duration>.broadcast();
  final StreamController<String> _errors =
      StreamController<String>.broadcast();

  Stream<Duration> get position => _position.stream;
  Stream<String> get errors => _errors.stream;

  Duration _lastPosition = Duration.zero;
  Duration get lastPosition => _lastPosition;

  bool _isPlaying = false;
  bool get isPlaying => _isPlaying;

  /// 暴露底层 controller，供 PlayerPage 构建 VideoPlayer 视图。
  VideoPlayerController? get controller => _controller;

  /// 打开 PreparedPlay：url 是本地代理 http（proxied）或真实地址。
  /// startAt > 0 时从断点续播。
  Future<void> open(PreparedPlay prepared,
      {Duration startAt = Duration.zero}) async {
    await disposeController();
    final c = VideoPlayerController.networkUrl(Uri.parse(prepared.url));
    _controller = c;
    await c.initialize();
    if (startAt > Duration.zero) await c.seekTo(startAt);
    await c.play();
    _isPlaying = true;
    _lastPosition = startAt;

    _posTimer?.cancel();
    _posTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final value = _controller?.value;
      if (value == null) return;
      if (value.hasError) {
        _reportError(value.errorDescription ?? 'AVPlayer 播放错误');
        return;
      }
      _lastPosition = value.position;
      _position.add(value.position);
    });

    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 5), () {
      if (_lastPosition == Duration.zero && _isPlaying) {
        _reportError('5s 无首帧');
      }
    });
  }

  void _reportError(String message) {
    AppLogger.instance.warn('AVPlayer error: $message',
        screen: '播放', operation: 'avplayer');
    _errors.add(message);
  }

  Future<void> seek(Duration position) async {
    await _controller?.seekTo(position);
    _lastPosition = position;
  }

  Future<void> pause() async => _controller?.pause();
  Future<void> play() async => _controller?.play();

  Future<void> stop() async {
    _isPlaying = false;
    await _controller?.pause();
  }

  Future<void> disposeController() async {
    _posTimer?.cancel();
    _posTimer = null;
    _watchdog?.cancel();
    _watchdog = null;
    final c = _controller;
    _controller = null;
    await c?.dispose();
  }

  void dispose() {
    unawaited(disposeController());
    _position.close();
    _errors.close();
  }
}
