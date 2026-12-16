import 'dart:async';

import 'dart:ui' show Size;

import 'package:video_player/video_player.dart';

import '../core/channels/cat_bridge.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';

/// AVPlayer 播放器封装（R41）：video_player 走 AVFoundation，与
/// MediaKitController 的 open/seek/pause/play/stop/position/errors
/// 接口对齐，PlayerSession 可按内核二选一。
///
/// 与 MPV 的三点差异（写死在实现里，不暴露给调用方）：
/// - video_player 没有 position 流：用 500ms Timer 轮询
///   controller.value.position 补进度（续播断点回写用）。
/// - 错误：读 value.hasError / value.errorDescription。
/// - httpHeaders：prepare() 产出本地代理 URL 时代理侧已注入请求头；
///   未代理直连时把蜘蛛给的 header 经 networkUrl(httpHeaders:)
///   一并传给 AVFoundation（R42 补，旧注释误称不支持）。
///
/// R42/R44 看门狗时序：open 入口先记 stage=avplayer-open-start 并
/// 布防看门狗，之后才释放旧 controller（释放有 2s 上限、不阻塞），
/// 再 initialize。旧版先 await disposeController 再布防，旧控制器
/// 释放挂起时既无首帧、无错误、无日志，黑屏无限转圈（R43 真机
/// 「AVPlayer switch never logs outcome」）。预算与 MPV 统一：基础
/// [AppConfig.playFirstFrameTimeout]（12s），有活动信号（buffering/
/// duration）延长到 +[AppConfig.playFirstFrameActivityExtension]
/// （总 20s），截止以 kernel-open 时刻为基准（调用方传入
/// openStartedAt，prepare/stop 耗时计入）。每次 open 用 generation
/// 隔离迟到结果，stop/dispose 后旧 initialize 返回也不会再 play；
/// 看门狗已报过错时 initialize 的迟到超时被吞掉，不双重触发恢复。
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
  bool _watchdogExtended = false;
  DateTime? _openStartedAt;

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

  Future<void> setPlaybackSpeed(double speed) async {
    try {
      await _controller
          ?.setPlaybackSpeed(speed)
          .timeout(AppConfig.playKernelStopTimeout);
    } catch (e) {
      AppLogger.instance.warn('[stage=avplayer-rate-failed] $e',
          screen: '播放', operation: 'avplayer');
    }
  }

  /// 打开 PreparedPlay：url 是本地代理 http（proxied）或真实地址。
  /// startAt > 0 时从断点续播。[openStartedAt] 是 kernel-open 时刻，
  /// 看门狗/initialize 预算以它为基准。
  Future<void> open(PreparedPlay prepared,
      {Duration startAt = Duration.zero,
      DateTime? openStartedAt,
      bool slowStream = false}) async {
    final generation = ++_openGeneration;
    final startedAt = openStartedAt ?? DateTime.now();
    _openStartedAt = startedAt;
    // R123：本机引擎慢流首字节可达 15s+，12s 预算会把正在
    // 流动的 206 流杀掉；slowStream 用放宽预算（45+30s）。
    final base = slowStream
        ? AppConfig.loopbackPlayFirstFrameTimeout
        : AppConfig.playFirstFrameTimeout;
    final extendedTotal = base +
        (slowStream
            ? AppConfig.loopbackPlayFirstFrameActivityExtension
            : AppConfig.playFirstFrameActivityExtension);
    // R44：入口先日志、先布防，旧 controller 释放排在后面且有上限。
    AppLogger.instance.info(
        '[stage=avplayer-open-start] startAt=${startAt.inSeconds}s '
        'proxied=${prepared.proxied} '
        'plannedBase=${base.inSeconds}s plannedExtended=${extendedTotal.inSeconds}s '
        'elapsedAtArm=${DateTime.now().difference(startedAt).inMilliseconds}ms',
        screen: '播放',
        operation: 'avplayer');
    final old = _controller;
    final c = VideoPlayerController.networkUrl(Uri.parse(prepared.url),
        httpHeaders: prepared.headers);
    _controller = c;
    bool current() => generation == _openGeneration && identical(_controller, c);
    // R43：value 监听只挂在本代 controller 上，释放时随 controller
    // 一起失效；迟到通知按 generation 丢弃。
    c.addListener(() {
      if (!current()) return;
      _isPlaying = c.value.isPlaying;
      if (!_changes.isClosed) _changes.add(null);
    });
    _errorReported = false;
    _firstFrameSeen = false;
    _initializeDone = false;
    _watchdogExtended = false;
    _isPlaying = false;
    _lastPosition = startAt;

    void armWatchdog(Duration totalBudget) {
      _watchdog?.cancel();
      final remaining =
          startedAt.add(totalBudget).difference(DateTime.now());
      _watchdog = Timer(remaining.isNegative ? Duration.zero : remaining,
          () {
        if (!current() || _firstFrameSeen) return;
        final value = c.value;
        _reportError(
            '[stage=avplayer-first-frame-timeout] '
            'planned=${totalBudget.inSeconds}s '
            'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms 无首帧 '
            'initializeDone=$_initializeDone pos=${value.position.inMilliseconds}ms '
            'duration=${value.duration.inMilliseconds}ms '
            'playing=${value.isPlaying} buffering=${value.isBuffering} '
            'error=${value.errorDescription ?? '-'}');
      });
    }

    // 看门狗在释放旧 controller / initialize 之前布防：任一步挂起
    // 都能按时报失败进恢复梯子，不再无限转圈。
    armWatchdog(base);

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
      // 活动信号补查/延长：已拿到 duration 或正在缓冲说明清单已回、
      // 正在拉分片，总预算延长到 extendedTotal（只延长一次）。
      if (!_firstFrameSeen &&
          !_watchdogExtended &&
          (value.isBuffering || value.duration > Duration.zero)) {
        _watchdogExtended = true;
        AppLogger.instance.info(
            '[stage=avplayer-watchdog-extend] 已有活动信号，首帧总预算延长到 '
            '${extendedTotal.inSeconds}s '
            'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms',
            screen: '播放',
            operation: 'avplayer');
        armWatchdog(extendedTotal);
      }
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

    // 旧 controller 释放有上限、不阻塞新打开：超时记日志继续，
    // 迟到的释放结果与新一代无关（generation 已隔离）。
    if (old != null && !identical(old, c)) {
      await _disposeBounded(old, 'avplayer-dispose-old');
    }
    if (!current()) return;

    try {
      // initialize 超时按基础预算的剩余时间算（kernel-open 起算），
      // 不是从 initialize 调用点重新给满 12s。
      final remaining = startedAt.add(base).difference(DateTime.now());
      await c
          .initialize()
          .timeout(remaining.isNegative ? Duration.zero : remaining,
              onTimeout: () {
        throw TimeoutException(
            '[stage=avplayer-initialize-timeout] '
            'planned=${base.inSeconds}s '
            'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms '
            '未完成 initialize');
      });
    } catch (e) {
      if (!current() || _errorReported) {
        // 已被新一代取代、或看门狗已先报失败进恢复梯子：迟到的
        // initialize 失败吞掉，避免同一尝试双重触发恢复。
        AppLogger.instance.info(
            '[stage=avplayer-initialize-stale] 忽略迟到 initialize 结果：$e',
            screen: '播放',
            operation: 'avplayer');
        return;
      }
      _watchdog?.cancel();
      _posTimer?.cancel();
      _isPlaying = false;
      rethrow;
    }
    if (!current()) {
      await _disposeBounded(c, 'avplayer-dispose-stale');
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
    if (startAt > Duration.zero) {
      await c.seekTo(startAt).timeout(AppConfig.playSeekTimeout,
          onTimeout: () {
        throw TimeoutException(
            '[stage=avplayer-seek-timeout] 续播定位 '
            '${AppConfig.playSeekTimeout.inSeconds}s 未完成');
      });
    }
    if (!current()) return;
    await c.play().timeout(AppConfig.playKernelStopTimeout, onTimeout: () {
      throw TimeoutException(
          '[stage=avplayer-play-timeout] play '
          '${AppConfig.playKernelStopTimeout.inSeconds}s 未返回');
    });
    if (!current()) return;
    _isPlaying = true;
    _lastPosition = startAt;
  }

  void _reportError(String rawMessage) {
    if (_errorReported) return;
    _errorReported = true;
    // R44：errorDescription 可能带完整签名 URL，脱敏后才进日志/
    // 错误层（保留 stage 与诊断词）。
    var message = rawMessage.replaceAllMapped(
      RegExp(r'https?://[^\s\]\)]+'),
      (match) {
        final uri = Uri.tryParse(match.group(0)!);
        return (uri == null || uri.host.isEmpty)
            ? '[url]'
            : '[url ${uri.host}]';
      },
    );
    if (message.length > 220) message = '${message.substring(0, 217)}…';
    final elapsed = _openStartedAt == null
        ? -1
        : DateTime.now().difference(_openStartedAt!).inMilliseconds;
    AppLogger.instance.warn(
        'AVPlayer error: $message elapsed=${elapsed}ms',
        screen: '播放',
        operation: 'avplayer');
    if (!_errors.isClosed) _errors.add(message);
  }

  Future<void> _disposeBounded(
      VideoPlayerController c, String stage) async {
    try {
      await c.dispose().timeout(AppConfig.playKernelStopTimeout);
    } on TimeoutException {
      AppLogger.instance.warn(
          '[stage=$stage-timeout] dispose '
          '${AppConfig.playKernelStopTimeout.inSeconds}s 未返回，继续不阻塞',
          screen: '播放',
          operation: 'avplayer');
    } catch (e) {
      AppLogger.instance.warn('[stage=$stage-failed] $e',
          screen: '播放', operation: 'avplayer');
    }
  }

  Future<void> seek(Duration position) async {
    try {
      await _controller?.seekTo(position).timeout(AppConfig.playSeekTimeout);
      _lastPosition = position;
    } on TimeoutException {
      AppLogger.instance.warn(
          '[stage=avplayer-seek-timeout] seek '
          '${AppConfig.playSeekTimeout.inSeconds}s 未返回',
          screen: '播放',
          operation: 'avplayer');
    }
  }

  Future<void> pause() async {
    try {
      await _controller?.pause().timeout(AppConfig.playKernelStopTimeout);
    } catch (e) {
      AppLogger.instance.warn('[stage=avplayer-pause-failed] $e',
          screen: '播放', operation: 'avplayer');
    }
  }

  Future<void> play() async {
    try {
      await _controller?.play().timeout(AppConfig.playKernelStopTimeout);
    } catch (e) {
      AppLogger.instance.warn('[stage=avplayer-play-failed] $e',
          screen: '播放', operation: 'avplayer');
    }
  }

  Future<void> stop() async {
    // 作废进行中的 open：迟到的 initialize 返回后不再 play。
    _openGeneration++;
    _isPlaying = false;
    _watchdog?.cancel();
    _posTimer?.cancel();
    try {
      await _controller?.pause().timeout(AppConfig.playKernelStopTimeout);
    } on TimeoutException {
      AppLogger.instance.warn(
          '[stage=avplayer-stop-timeout] pause '
          '${AppConfig.playKernelStopTimeout.inSeconds}s 未返回，继续不阻塞',
          screen: '播放',
          operation: 'avplayer');
    } catch (e) {
      AppLogger.instance.warn('[stage=avplayer-stop-failed] $e',
          screen: '播放', operation: 'avplayer');
    }
  }

  Future<void> disposeController() async {
    _openGeneration++;
    _posTimer?.cancel();
    _posTimer = null;
    _watchdog?.cancel();
    _watchdog = null;
    final c = _controller;
    _controller = null;
    if (c != null) await _disposeBounded(c, 'avplayer-dispose');
  }

  void dispose() {
    _openGeneration++;
    _posTimer?.cancel();
    _watchdog?.cancel();
    final c = _controller;
    _controller = null;
    if (c != null) unawaited(_disposeBounded(c, 'avplayer-dispose'));
    _position.close();
    _errors.close();
    _changes.close();
  }
}
