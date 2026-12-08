import 'dart:async';

import 'dart:ui' show Size;

import 'package:video_player/video_player.dart';

import '../core/channels/cat_bridge.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';

/// AVPlayer 播放器封装（R41）：video_player 走 AVFoundation，与
/// MediaKitController 的 open/seek/pause/play/stop/position/errors
/// 接口对齐，PlayerPage 可按默认内核二选一。
///
/// 与 MPV 的三点差异（写死在实现里，不暴露给调用方）：
/// - video_player 没有 position 流：用 500ms Timer 轮询
///   controller.value.position 补进度（续播断点回写用）。
/// - 错误：读 value.hasError / value.errorDescription。
/// - httpHeaders：prepare() 产出本地代理 URL 时代理侧已注入请求头；
///   未代理直连时把蜘蛛给的 header 经 networkUrl(httpHeaders:)
///   一并传给 AVFoundation（R42 补，旧注释误称不支持）。
///
/// R42：首帧看门狗在 initialize 之前就启动，initialize 本身也有
/// 同等超时。旧版看门狗排在 initialize 之后，加密/慢 CDN 让
/// initialize 挂起时既无首帧、无错误、无日志，黑屏无限转圈
/// （视频 56-64s 实证）。每次 open 用 generation 隔离迟到结果，
/// stop/dispose 后旧 initialize 返回也不会再 play。
class AvPlayerController {
  VideoPlayerController? _controller;
  Timer? _posTimer;
  Timer? _watchdog;
  final StreamController<Duration> _position =
      StreamController<Duration>.broadcast();
  final StreamController<String> _errors =
      StreamController<String>.broadcast();
  final StreamController<void> _changes = StreamController<void>.broadcast();

  Stream<Duration> get position => _position.stream;
  Stream<String> get errors => _errors.stream;

  /// R43：value 变化通知（播放/暂停/缓冲/尺寸/时长）。
  /// video_player 的 value 是 ChangeNotifier，暂停时 position
  /// 轮询不再推进，控件层靠这条流即时刷新播放按钮与徽章。
  Stream<void> get changes => _changes.stream;

  Duration _lastPosition = Duration.zero;
  Duration get lastPosition => _lastPosition;

  bool _isPlaying = false;
  bool get isPlaying => _isPlaying;

  int _openGeneration = 0;
  bool _errorReported = false;
  bool _firstFrameSeen = false;
  bool _initializeDone = false;

  /// 暴露底层 controller，供 PlayerPage 构建 VideoPlayer 视图。
  VideoPlayerController? get controller => _controller;

  // ---- R43：控件层要读的真实状态（取不到就是 zero/null） ----
  Duration get duration => _controller?.value.duration ?? Duration.zero;
  Size get videoSize => _controller?.value.size ?? Size.zero;
  bool get isBuffering => _controller?.value.isBuffering ?? false;
  double get playbackSpeed => _controller?.value.playbackSpeed ?? 1.0;

  /// 已缓冲前沿（buffered 区间最大 end）；无区间时为 zero。
  Duration get buffered {
    final ranges = _controller?.value.buffered;
    if (ranges == null || ranges.isEmpty) return Duration.zero;
    var max = Duration.zero;
    for (final range in ranges) {
      if (range.end > max) max = range.end;
    }
    return max;
  }

  Future<void> setPlaybackSpeed(double speed) async =>
      _controller?.setPlaybackSpeed(speed);

  /// 打开 PreparedPlay：url 是本地代理 http（proxied）或真实地址。
  /// startAt > 0 时从断点续播。
  Future<void> open(PreparedPlay prepared,
      {Duration startAt = Duration.zero}) async {
    final generation = ++_openGeneration;
    await disposeController();
    if (generation != _openGeneration) return;
    final c = VideoPlayerController.networkUrl(Uri.parse(prepared.url),
        httpHeaders: prepared.headers);
    _controller = c;
    bool current() => generation == _openGeneration && identical(_controller, c);
    // R43：value 监听只挂在本代 controller 上，disposeController
    // 时随 controller 一起释放；迟到通知按 generation 丢弃。
    c.addListener(() {
      if (!current()) return;
      _isPlaying = c.value.isPlaying;
      if (!_changes.isClosed) _changes.add(null);
    });
    _errorReported = false;
    _firstFrameSeen = false;
    _initializeDone = false;
    _isPlaying = false;
    _lastPosition = startAt;
    final startedAt = DateTime.now();

    // 看门狗先于 initialize 启动：initialize 挂起也能按时报失败，
    // PlayerPage 据此进错误页/换线路，不再无限转圈。
    _watchdog?.cancel();
    _watchdog = Timer(AppConfig.playFirstFrameTimeout, () {
      if (!current() || _firstFrameSeen) return;
      final value = c.value;
      _reportError(
          '[stage=avplayer-first-frame-timeout] '
          '${AppConfig.playFirstFrameTimeout.inSeconds}s 无首帧 '
          'initializeDone=$_initializeDone pos=${value.position.inMilliseconds}ms '
          'duration=${value.duration.inMilliseconds}ms '
          'playing=${value.isPlaying} buffering=${value.isBuffering} '
          'error=${value.errorDescription ?? '-'}');
    });

    _posTimer?.cancel();
    _posTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!current()) return;
      final value = c.value;
      if (value.hasError) {
        _reportError(
            '[stage=avplayer-error] ${value.errorDescription ?? 'AVPlayer 播放错误'}');
        return;
      }
      _lastPosition = value.position;
      // 首帧判据：位置真实推进（续播时不能拿 startAt 本身冒充首帧）。
      if (!_firstFrameSeen &&
          value.position > startAt + const Duration(milliseconds: 500)) {
        _firstFrameSeen = true;
        _watchdog?.cancel();
        AppLogger.instance.info(
            '[stage=avplayer-first-frame] pos=${value.position.inMilliseconds}ms '
            'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms',
            screen: '播放',
            operation: 'avplayer');
      }
      if (!_position.isClosed) _position.add(value.position);
    });

    try {
      await c.initialize().timeout(AppConfig.playFirstFrameTimeout,
          onTimeout: () {
        throw TimeoutException(
            '[stage=avplayer-initialize-timeout] '
            '${AppConfig.playFirstFrameTimeout.inSeconds}s 未完成 initialize');
      });
    } catch (e) {
      if (current()) {
        _watchdog?.cancel();
        _posTimer?.cancel();
        _isPlaying = false;
      }
      rethrow;
    }
    if (!current()) {
      await c.dispose();
      return;
    }
    _initializeDone = true;
    AppLogger.instance.info(
        '[stage=avplayer-initialize-ok] '
        'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms '
        'duration=${c.value.duration.inMilliseconds}ms '
        'size=${c.value.size.width.toInt()}x${c.value.size.height.toInt()}',
        screen: '播放',
        operation: 'avplayer');
    if (startAt > Duration.zero) await c.seekTo(startAt);
    if (!current()) return;
    await c.play();
    if (!current()) return;
    _isPlaying = true;
    _lastPosition = startAt;
  }

  void _reportError(String message) {
    if (_errorReported) return;
    _errorReported = true;
    AppLogger.instance.warn('AVPlayer error: $message',
        screen: '播放', operation: 'avplayer');
    if (!_errors.isClosed) _errors.add(message);
  }

  Future<void> seek(Duration position) async {
    await _controller?.seekTo(position);
    _lastPosition = position;
  }

  Future<void> pause() async => _controller?.pause();
  Future<void> play() async => _controller?.play();

  Future<void> stop() async {
    // 作废进行中的 open：迟到的 initialize 返回后不再 play。
    _openGeneration++;
    _isPlaying = false;
    _watchdog?.cancel();
    _posTimer?.cancel();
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
    _openGeneration++;
    unawaited(disposeController());
    _position.close();
    _errors.close();
    _changes.close();
  }
}
