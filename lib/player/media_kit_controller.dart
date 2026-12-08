import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../api/douban_service.dart';
import '../core/channels/cat_bridge.dart';
import '../core/logging/app_logger.dart';

/// MPV 播放器封装（P01）：Media.httpHeaders 传 header，进度/错误流，
/// 失败由 native_hls_safety 看门狗报告给 PlayerPage 切内核。
///
/// R42：订阅 duration/buffering/playing 活动流并记 stage 日志。
/// 真机日志只有「5s 无首帧」、没有任何 mpv 错误事件，无法区分
/// 清单没回来、KEY 取不到、分片慢还是解码失败；活动流能把
/// 「已拿到时长/正在缓冲」与「完全没回音」分开，看门狗据此分阶段。
class MediaKitController {
  MediaKitController({Player? player}) : _player = player ?? Player();

  final Player _player;

  /// 暴露底层 Player，供 media_kit_video 的 VideoController 构造。
  Player get player => _player;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<bool>? _bufferingSub;
  StreamSubscription<bool>? _playingSub;
  final StreamController<Duration> _position =
      StreamController<Duration>.broadcast();
  final StreamController<String> _errors =
      StreamController<String>.broadcast();
  final StreamController<void> _activity = StreamController<void>.broadcast();

  Stream<Duration> get position => _position.stream;
  Stream<String> get errors => _errors.stream;

  /// duration/buffering/playing 任一活动（清单已回、开始缓冲等）。
  Stream<void> get activity => _activity.stream;

  Duration _lastPosition = Duration.zero;
  Duration get lastPosition => _lastPosition;

  Duration _lastDuration = Duration.zero;
  Duration get lastDuration => _lastDuration;

  bool _isPlaying = false;
  bool get isPlaying => _isPlaying;

  bool _buffering = false;
  bool get buffering => _buffering;

  /// 打开 PreparedPlay：url 是本地代理 http（proxied）或真实地址，headers 原样透传。
  Future<void> open(PreparedPlay prepared,
      {Duration startAt = Duration.zero}) async {
    // 先订阅再 open：清单/缓冲事件可能在 open 返回前就到达，
    // 后订阅会漏掉首帧前的关键活动信号。
    _posSub?.cancel();
    _posSub = _player.stream.position.listen(
      (pos) {
        _lastPosition = pos;
        if (!_position.isClosed) _position.add(pos);
      },
      onError: (Object e) {
        if (!_errors.isClosed) _errors.add(e.toString());
        AppLogger.instance.warn('[stage=mpv-position-error] $e',
            screen: '播放', operation: 'mpv');
      },
    );
    _errorSub?.cancel();
    _errorSub = _player.stream.error.listen((msg) {
      if (!_errors.isClosed) _errors.add(msg);
      AppLogger.instance.warn('[stage=mpv-error] $msg',
          screen: '播放', operation: 'mpv');
    });
    _durationSub?.cancel();
    _durationSub = _player.stream.duration.listen((duration) {
      if (duration <= Duration.zero) return;
      final first = _lastDuration <= Duration.zero;
      _lastDuration = duration;
      if (first) {
        AppLogger.instance.info(
            '[stage=mpv-duration] duration=${duration.inMilliseconds}ms',
            screen: '播放',
            operation: 'mpv');
      }
      if (!_activity.isClosed) _activity.add(null);
    });
    _bufferingSub?.cancel();
    _bufferingSub = _player.stream.buffering.listen((buffering) {
      if (buffering == _buffering) return;
      _buffering = buffering;
      AppLogger.instance.info('[stage=mpv-buffering] buffering=$buffering',
          screen: '播放', operation: 'mpv');
      if (!_activity.isClosed) _activity.add(null);
    });
    _playingSub?.cancel();
    _playingSub = _player.stream.playing.listen((playing) {
      _isPlaying = playing;
      AppLogger.instance.info('[stage=mpv-playing] playing=$playing',
          screen: '播放', operation: 'mpv');
      if (playing && !_activity.isClosed) _activity.add(null);
    });

    // MPV httpHeaders：双保险之一（另一条是 Swift 本地代理显式注入）。
    // R42：蜘蛛没给 UA 时补 iPhone Safari UA，避免直连时落到
    // mpv/Lavf 默认 UA 被 CDN 拒。Referer 只透传蜘蛛给的，不臆造。
    final headers = Map<String, String>.from(prepared.headers);
    if (!headers.keys.any((k) => k.toLowerCase() == 'user-agent')) {
      headers['User-Agent'] = DoubanService.userAgent;
    }
    final media = Media(
      prepared.url,
      httpHeaders: headers,
    );
    await _player.open(media, play: true);
    if (startAt > Duration.zero) await _player.seek(startAt);
    AppLogger.instance.info(
        '[stage=mpv-open-ok] proxied=${prepared.proxied} '
        'headerKeys=${prepared.headers.keys.join(',')}，等待首帧',
        screen: '播放',
        operation: 'mpv');
  }

  Future<void> seek(Duration position) async {
    await _player.seek(position);
    _lastPosition = position;
  }

  Future<void> pause() async => _player.pause();
  Future<void> play() async => _player.play();

  Future<void> stop() async {
    _isPlaying = false;
    await _player.stop();
  }

  void dispose() {
    _posSub?.cancel();
    _errorSub?.cancel();
    _durationSub?.cancel();
    _bufferingSub?.cancel();
    _playingSub?.cancel();
    _position.close();
    _errors.close();
    _activity.close();
    _player.dispose();
  }
}
