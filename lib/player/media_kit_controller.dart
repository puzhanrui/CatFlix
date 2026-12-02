import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../core/channels/cat_bridge.dart';
import '../core/logging/app_logger.dart';

/// MPV 播放器封装（P01）：Media.httpHeaders 传 header，进度/错误流，
/// 失败由 native_hls_safety 触发 Swift 回退。
class MediaKitController {
  MediaKitController({Player? player}) : _player = player ?? Player();

  final Player _player;

  /// 暴露底层 Player，供 media_kit_video 的 VideoController 构造。
  Player get player => _player;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<String>? _errorSub;
  final StreamController<Duration> _position = StreamController<Duration>.broadcast();
  final StreamController<String> _errors = StreamController<String>.broadcast();

  Stream<Duration> get position => _position.stream;
  Stream<String> get errors => _errors.stream;

  Duration _lastPosition = Duration.zero;
  Duration get lastPosition => _lastPosition;

  bool _isPlaying = false;
  bool get isPlaying => _isPlaying;

  /// 打开 PreparedPlay：url 是本地代理 http（proxied）或真实地址，headers 原样透传。
  Future<void> open(PreparedPlay prepared, {Duration startAt = Duration.zero}) async {
    // MPV httpHeaders：双保险之一（另一条是 Swift 本地代理显式注入）。
    final media = Media(
      prepared.url,
      httpHeaders: prepared.headers,
    );
    await _player.open(media, play: true);
    if (startAt > Duration.zero) await _player.seek(startAt);
    _isPlaying = true;

    _posSub?.cancel();
    _posSub = _player.stream.position.listen(
      (pos) {
        _lastPosition = pos;
        _position.add(pos);
      },
      onError: (Object e) {
        _errors.add(e.toString());
        AppLogger.instance.warn('MPV 进度流异常: $e', screen: '播放', operation: 'mpv');
      },
    );
    _errorSub?.cancel();
    _errorSub = _player.stream.error.listen((msg) {
      _errors.add(msg);
      AppLogger.instance.warn('MPV error: $msg', screen: '播放', operation: 'mpv');
    });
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
    _position.close();
    _errors.close();
    _player.dispose();
  }
}
