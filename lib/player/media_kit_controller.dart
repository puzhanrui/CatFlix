import 'dart:async';
import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';

import '../api/douban_service.dart';
import '../core/config/app_config.dart';
import '../core/channels/cat_bridge.dart';
import '../core/logging/app_logger.dart';
import 'mpv_props.dart';
import 'play_settings.dart';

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

  /// R44：open 代次。stop/dispose/新 open 作废旧代，迟到的
  /// _player.open 返回后按代次丢弃并停掉，不再冒充新尝试出声。
  int _openGeneration = 0;

  // ---- R43：播放页控件层要读的真实流状态（全部来自 mpv 本身，
  // 取不到就是 0/null，UI 据此不显示，绝不编造） ----

  /// 已缓冲到的位置（mpv demuxer cache 前沿）。
  Duration get buffered => _player.state.buffer;
  Stream<Duration> get bufferedStream => _player.stream.buffer;

  /// 视频流宽高（首帧后才有值，未知时为 null）。
  int? get videoWidth => _player.state.width;
  int? get videoHeight => _player.state.height;
  Stream<int?> get widthStream => _player.stream.width;
  Stream<int?> get heightStream => _player.stream.height;

  Stream<bool> get playingStream => _player.stream.playing;
  Stream<bool> get bufferingStream => _player.stream.buffering;
  Stream<Duration> get durationStream => _player.stream.duration;
  Stream<bool> get completedStream => _player.stream.completed;
  Stream<double> get rateStream => _player.stream.rate;
  double get rate => _player.state.rate;

  /// 流内轨道表与当前选中轨道（字幕/音轨面板数据源）。
  Tracks get tracks => _player.state.tracks;
  Track get track => _player.state.track;
  Stream<Tracks> get tracksStream => _player.stream.tracks;
  Stream<Track> get trackStream => _player.stream.track;

  /// R44：URL 脱敏（保留 Failed to open 等诊断词，只遮地址本身）。
  static String _sanitize(String text) {
    var out = text.replaceAllMapped(
      RegExp(r'https?://[^\s\]\)]+'),
      (match) {
        final uri = Uri.tryParse(match.group(0)!);
        return (uri == null || uri.host.isEmpty)
            ? '[url]'
            : '[url ${uri.host}]';
      },
    );
    if (out.length > 220) out = '${out.substring(0, 217)}…';
    return out;
  }

  Future<void> setRate(double rate) => _player.setRate(rate);
  Future<void> setVolume(double volume) => _player.setVolume(volume);
  Future<void> setAudioTrack(AudioTrack track) =>
      _player.setAudioTrack(track);
  Future<void> setSubtitleTrack(SubtitleTrack track) =>
      _player.setSubtitleTrack(track);

  /// 截当前帧（JPEG 字节）；无帧/失败返回 null，调用方如实提示。
  Future<Uint8List?> screenshot() async {
    try {
      return await _player.screenshot();
    } catch (e) {
      AppLogger.instance.warn('[stage=mpv-screenshot-failed] $e',
          screen: '播放', operation: 'mpv');
      return null;
    }
  }

  /// 打开 PreparedPlay：url 是本地代理 http（proxied）或真实地址，headers 原样透传。
  Future<void> open(PreparedPlay prepared,
      {Duration startAt = Duration.zero}) async {
    final generation = ++_openGeneration;
    bool current() => generation == _openGeneration;
    // R43：新一集/刷新重开时清掉上一集的时长，否则首帧日志的
    // first 判据与看门狗快照会拿旧时长冒充本集已回清单。
    _lastDuration = Duration.zero;
    _buffering = false;
    _lastPosition = startAt;
    // R43：打开前下发持久化的硬解与画面调节（mpv 属性）。
    // 失败只记日志（MpvProps 内部已吞异常），不阻断播放。
    final settings = PlaySettings.instance;
    // R44：属性下发有上限，挂起不阻塞 open（失败只影响画质/硬解，
    // MpvProps 内部已吞异常，这里再防 await 本身不返回）。
    Future<void> setBounded(String name, String value) async {
      try {
        await MpvProps.set(_player, name, value)
            .timeout(const Duration(seconds: 1));
      } on TimeoutException {
        AppLogger.instance.warn('[stage=mpv-prop-set-timeout] $name',
            screen: '播放', operation: 'mpv');
      }
    }

    await setBounded('hwdec', settings.hwdec ? 'auto' : 'no');
    // R73 续轮内核设置：缓冲大小（0 = 跟随内核默认，不下发）
    // 与磁盘缓存。属性下发失败只记日志（MpvProps 内部），
    // 不阻断播放；是否被当前 mpv 构建接受看日志
    // stage=mpv-prop-set-failed。
    if (settings.mpvBufferMb > 0) {
      await setBounded('demuxer-max-bytes',
          (settings.mpvBufferMb * 1024 * 1024).toString());
    }
    await setBounded(
        'cache-on-disk', settings.mpvDiskCache ? 'yes' : 'no');
    if (settings.brightness != 0) {
      await setBounded('brightness', settings.brightness.toString());
    }
    if (settings.contrast != 0) {
      await setBounded('contrast', settings.contrast.toString());
    }
    if (settings.saturation != 0) {
      await setBounded('saturation', settings.saturation.toString());
    }
    if (!current()) return;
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
        AppLogger.instance.warn('[stage=mpv-position-error] ${_sanitize(e.toString())}',
            screen: '播放', operation: 'mpv');
      },
    );
    _errorSub?.cancel();
    _errorSub = _player.stream.error.listen((msg) {
      // R44：mpv 错误常带完整签名代理 URL（Failed to open <url>），
      // 日志与上抛原因一律脱敏为 host，绝不铺满错误层/日志。
      final clean = _sanitize(msg);
      if (!_errors.isClosed) _errors.add(clean);
      AppLogger.instance.warn('[stage=mpv-error] $clean',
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
    if (!current()) {
      // R44：本代已被 stop/新尝试取代，迟到 open 不得出声。
      AppLogger.instance.info(
          '[stage=mpv-open-stale] 忽略迟到 open 结果并停播',
          screen: '播放',
          operation: 'mpv');
      try {
        await _player.stop().timeout(AppConfig.playKernelStopTimeout);
      } catch (_) {}
      return;
    }
    if (startAt > Duration.zero) {
      try {
        await _player.seek(startAt).timeout(AppConfig.playSeekTimeout);
      } on TimeoutException {
        AppLogger.instance.warn(
            '[stage=mpv-seek-timeout] 续播定位 '
            '${AppConfig.playSeekTimeout.inSeconds}s 未完成',
            screen: '播放',
            operation: 'mpv');
      }
    }
    if (!current()) return;
    AppLogger.instance.info(
        '[stage=mpv-open-ok] proxied=${prepared.proxied} '
        'headerKeys=${prepared.headers.keys.join(',')}，等待首帧',
        screen: '播放',
        operation: 'mpv');
  }

  Future<void> seek(Duration position) async {
    try {
      await _player.seek(position).timeout(AppConfig.playSeekTimeout);
      _lastPosition = position;
    } on TimeoutException {
      AppLogger.instance.warn(
          '[stage=mpv-seek-timeout] seek '
          '${AppConfig.playSeekTimeout.inSeconds}s 未返回',
          screen: '播放',
          operation: 'mpv');
    }
  }

  Future<void> pause() async {
    try {
      await _player.pause().timeout(AppConfig.playKernelStopTimeout);
    } catch (e) {
      AppLogger.instance.warn('[stage=mpv-pause-failed] $e',
          screen: '播放', operation: 'mpv');
    }
  }

  Future<void> play() async {
    try {
      await _player.play().timeout(AppConfig.playKernelStopTimeout);
    } catch (e) {
      AppLogger.instance.warn('[stage=mpv-play-failed] $e',
          screen: '播放', operation: 'mpv');
    }
  }

  Future<void> stop() async {
    // R44：作废进行中的 open；清活动快照，看门狗补查不拿旧集信号
    // 冒充本集活动。stop 本身有上限，挂起不阻塞恢复/切集。
    _openGeneration++;
    _isPlaying = false;
    _buffering = false;
    _lastDuration = Duration.zero;
    try {
      await _player.stop().timeout(AppConfig.playKernelStopTimeout);
    } on TimeoutException {
      AppLogger.instance.warn(
          '[stage=mpv-stop-timeout] stop '
          '${AppConfig.playKernelStopTimeout.inSeconds}s 未返回，继续不阻塞',
          screen: '播放',
          operation: 'mpv');
    } catch (e) {
      AppLogger.instance.warn('[stage=mpv-stop-failed] $e',
          screen: '播放', operation: 'mpv');
    }
  }

  void dispose() {
    _openGeneration++;
    _posSub?.cancel();
    _errorSub?.cancel();
    _durationSub?.cancel();
    _bufferingSub?.cancel();
    _playingSub?.cancel();
    _position.close();
    _errors.close();
    _activity.close();
    unawaited(() async {
      try {
        await _player.dispose().timeout(AppConfig.playKernelStopTimeout);
      } on TimeoutException {
        AppLogger.instance.warn(
            '[stage=mpv-dispose-timeout] dispose '
            '${AppConfig.playKernelStopTimeout.inSeconds}s 未返回，继续不阻塞',
            screen: '播放',
            operation: 'mpv');
      } catch (e) {
        AppLogger.instance.warn('[stage=mpv-dispose-failed] $e',
            screen: '播放', operation: 'mpv');
      }
    }());
  }
}
