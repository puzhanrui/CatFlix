import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../core/app_toast.dart';
import '../core/channels/cat_bridge.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/play_result.dart';
import '../core/root_messenger.dart';
import '../data/store.dart';
import '../data/user_library.dart';
import 'avplayer_controller.dart';
import 'media_kit_controller.dart';
import 'mpv_props.dart';
import 'native_hls_safety.dart';
import 'play_settings.dart';

/// R43：播放会话阶段（控件层据此显隐转圈/错误页/播放按钮）。
enum PlayerPhase { idle, loading, playing, paused, error }

/// R43：会话的停靠状态。
/// - fullscreen：全屏播放页在栈顶展示；
/// - docked：停靠在详情页顶部小窗，详情内容在下方滚动；
/// - hidden：小窗已上滑收起，会话继续（音频继续），详情页下拉恢复；
/// - closed：无会话。
enum DockState { fullscreen, docked, hidden, closed }

/// 集数上下文里的一集（名称用于标题/选集面板/徽章解析，
/// index 是线路内原始集序号，sessionKey 构造用它）。
class EpisodeEntry {
  const EpisodeEntry({required this.name, required this.index});
  final String name;
  final int index;
}

/// R43：集数上下文，由详情页传入。上一集/下一集/选集面板/片尾
/// 自动下一集全部走它；无上下文入口（匹配页）不传，相关按钮隐藏，
/// 绝不假装有集数。
class EpisodeContext {
  const EpisodeContext({
    required this.episodes,
    required this.currentPos,
    required this.resolve,
    required this.sessionKeyFor,
  });

  /// 当前线路全部集（顺序即播放顺序）。
  final List<EpisodeEntry> episodes;

  /// 当前集在 [episodes] 中的下标（不是原始集序号）。
  final int currentPos;

  /// 解析第 pos 集的播放地址：内部走详情页现有的 play 解析与
  /// 历史记录，失败返回 null 且已 toast（会话保持当前集继续播）。
  final Future<PlayResult?> Function(int pos) resolve;

  /// 第 pos 集的 sessionKey（续播断点按集隔离，与详情页同格式）。
  final String Function(int pos) sessionKeyFor;
}

/// R43：播放会话（单例，跨路由存活）。
///
/// 旧结构里 PlayerPage 是路由页、dispose 即停播，无法停靠小窗。
/// 现把双内核状态机整体迁入本会话：MediaKitController/
/// AvPlayerController、当前 PlayResult、sessionKey、标题、集数
/// 上下文、_open/_openWithKernel/_handleKernelFailure/看门狗/
/// 续播记账（stage 日志原样保留）。PlayerPage 只是会话的全屏
/// 视图，详情页顶部停靠窗是同一会话的紧凑视图；两者共用
/// [surfaceKey] 保 Video 元素，切换不重建表面。
///
/// 全 App 同时只允许一个会话：新 start 先 stop 旧会话。
/// 详情页销毁时若会话属于本标题则 stop（防音频泄漏与回调指向
/// 已销毁页面，取舍见详情页 dispose 注释）。
class PlayerSession extends ChangeNotifier {
  PlayerSession._();

  static final PlayerSession instance = PlayerSession._();

  // ---- 会话身份 ----
  bool active = false;
  String title = '';
  String? episodeName;
  String sessionKey = '';

  /// 历史条目 key（站点::id）：片头/片尾标记与 UserLibrary
  /// 断点回写都按它归一；详情页据此判断会话是否属于本标题。
  String ownerKey = '';

  /// 是否允许停靠小窗（详情页入口 true；匹配页无宿主 false，
  /// 全屏页不画小窗按钮、下拉不触发停靠）。
  bool canDock = false;

  DockState dockState = DockState.closed;

  /// 全屏视图是否已挂载。停靠窗只在 docked 且全屏已卸载后才
  /// 渲染同一 GlobalKey 表面，避免 pop 动画期间两处同 key 共存
  /// 触发 duplicate GlobalKey；反之展开时先置 true 让停靠窗
  /// 卸载、再 push 全屏页。
  bool fullscreenMounted = false;

  /// Video 表面 GlobalKey：全屏/停靠两视图共用，每次 start 换新。
  GlobalKey surfaceKey = GlobalKey();

  // ---- 播放状态 ----
  PlayerPhase phase = PlayerPhase.idle;
  String? error;
  PlayKernel kernel = PlayKernel.mpv;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  Duration buffered = Duration.zero;
  bool buffering = false;
  int? videoWidth;
  int? videoHeight;
  double rate = 1.0;

  /// MPV cache-speed 属性读到的真实下载速率（字节/秒）。
  /// 属性取不到/为 0 时为 null，UI 降级显示缓冲进度，绝不编造 KB/s。
  double? cacheSpeedBytesPerSec;

  /// MPV video-codec/audio-codec 属性读到的真实编码名（徽章行用）；
  /// 取不到为 null，徽章不显示对应标签，绝不编造（如无音频编码
  /// 信息就不显示 AAC）。AVPlayer 无此信息，恒为 null。
  String? videoCodec;
  String? audioCodec;

  EpisodeContext? episodeContext;
  int currentEpisodePos = -1;

  bool get hasEpisodes =>
      episodeContext != null && episodeContext!.episodes.length > 1;
  bool get hasPrev => hasEpisodes && currentEpisodePos > 0;
  bool get hasNext =>
      hasEpisodes &&
      currentEpisodePos >= 0 &&
      currentEpisodePos < episodeContext!.episodes.length - 1;
  bool get isPlaying => phase == PlayerPhase.playing;

  // ---- 内部状态机（自旧 PlayerPage 迁入，语义不变） ----
  MediaKitController? _mpv;
  AvPlayerController? _av;
  NativeHlsSafety? _safety;
  VideoController? videoController;

  MediaKitController? get mpvController => _mpv;
  AvPlayerController? get avController => _av;

  PlayResult? _line;
  Store? _store;
  void Function(String reason)? _onPlaybackFailed;
  PreparedPlay? _preparedPlay;
  final Set<PlayKernel> _triedKernels = <PlayKernel>{};
  bool _opening = false;

  /// 打开进行中又收到刷新/换集时排队的下一次打开参数（只留最新
  /// 一次）。没有它，加载期点下一集会被 _opening 守卫吞掉，
  /// 会话停在新集标题+旧集画面。
  ({bool forcePrepare, Duration? startAt, PlayKernel? kernel, bool intro})?
      _pendingOpen;
  bool _switchingKernel = false;
  bool _switchingEpisode = false;
  bool _prepared = false;
  bool get prepared => _prepared;
  int _gen = 0;
  bool _failedFired = false;
  bool _outroTriggered = false;
  bool _completedHandled = false;

  final Set<PlayKernel> _firstFrameLogged = <PlayKernel>{};
  DateTime? _openStartedAt;
  Duration _currentStartAt = Duration.zero;
  double _lastPositionSeconds = 0;
  DateTime? _lastLibrarySync;
  DateTime? _lastNotifyAt;
  Timer? _cacheSpeedTimer;
  final List<StreamSubscription<dynamic>> _subs =
      <StreamSubscription<dynamic>>[];

  String get _libraryKey => ownerKey;

  void _toast(String message, {bool isError = false}) {
    final ctx = rootMessengerKey.currentContext;
    if (ctx != null) showAppToast(ctx, message, isError: isError);
  }

  /// 开始一个新会话并立即打开播放。已有会话先 stop（同一时刻
  /// 只播一路）。调用方随后 push 全屏视图（先调 [beginFullscreen]）。
  void start({
    required PlayResult line,
    required String sessionKey,
    required Store store,
    required String title,
    String? episodeName,
    EpisodeContext? episodeContext,
    bool canDock = false,
    void Function(String reason)? onPlaybackFailed,
  }) {
    if (active) stop();
    _gen++;
    active = true;
    _line = line;
    this.sessionKey = sessionKey;
    _store = store;
    this.title = title;
    this.episodeName = episodeName;
    this.episodeContext = episodeContext;
    currentEpisodePos = episodeContext?.currentPos ?? -1;
    this.canDock = canDock;
    _onPlaybackFailed = onPlaybackFailed;
    final parts = sessionKey.split('::');
    ownerKey = parts.length >= 2 ? '${parts[0]}::${parts[1]}' : sessionKey;
    dockState = DockState.fullscreen;
    fullscreenMounted = false;
    surfaceKey = GlobalKey();
    rate = 1.0;
    position = Duration.zero;
    duration = Duration.zero;
    buffered = Duration.zero;
    videoWidth = null;
    videoHeight = null;
    cacheSpeedBytesPerSec = null;
    videoCodec = null;
    audioCodec = null;
    error = null;
    _failedFired = false;
    _preparedPlay = null;

    _mpv = MediaKitController();
    _av = AvPlayerController();
    videoController = VideoController(_mpv!.player);
    _safety = NativeHlsSafety(controller: _mpv!);
    _subscribe();
    _pendingOpen = null;
    _cacheSpeedTimer?.cancel();
    _cacheSpeedTimer =
        Timer.periodic(const Duration(seconds: 1), (_) => _pollCacheSpeed());
    notifyListeners();
    unawaited(_open(applyIntroSkip: true));
  }

  void _subscribe() {
    for (final sub in _subs) {
      sub.cancel();
    }
    _subs.clear();
    final mpv = _mpv!;
    final av = _av!;
    // MPV 流：只在当前内核为 MPV 时采信（切到 AVPlayer 后 MPV
    // 迟到事件不得污染状态，与旧版 failedKernel 识别同理）。
    _subs.add(mpv.position.listen((pos) {
      if (kernel != PlayKernel.mpv) return;
      _onPosition(pos);
    }));
    _subs.add(mpv.durationStream.listen((d) {
      if (kernel != PlayKernel.mpv || d <= Duration.zero) return;
      duration = d;
      notifyListeners();
    }));
    _subs.add(mpv.bufferedStream.listen((b) {
      if (kernel != PlayKernel.mpv) return;
      buffered = b;
      _notifyThrottled();
    }));
    _subs.add(mpv.bufferingStream.listen((b) {
      if (kernel != PlayKernel.mpv) return;
      buffering = b;
      if (!b) cacheSpeedBytesPerSec = null;
      notifyListeners();
    }));
    _subs.add(mpv.playingStream.listen((playing) {
      if (kernel != PlayKernel.mpv || !_prepared || error != null) return;
      phase = playing ? PlayerPhase.playing : PlayerPhase.paused;
      notifyListeners();
    }));
    _subs.add(mpv.widthStream.listen((w) {
      if (kernel != PlayKernel.mpv) return;
      videoWidth = w;
      notifyListeners();
    }));
    _subs.add(mpv.heightStream.listen((h) {
      if (kernel != PlayKernel.mpv) return;
      videoHeight = h;
      notifyListeners();
    }));
    _subs.add(mpv.rateStream.listen((r) {
      if (kernel != PlayKernel.mpv) return;
      rate = r;
      notifyListeners();
    }));
    _subs.add(mpv.completedStream.listen((completed) {
      if (kernel != PlayKernel.mpv || !completed) return;
      _onCompleted();
    }));
    // AVPlayer 流：错误/进度只订阅一次（控制器内部流在多次 open
    // 间保持不变）。错误带明确内核标识，防旧内核迟到错误误触发。
    _subs.add(av.errors.listen((msg) => _handleKernelFailure(
        msg, av.lastPosition,
        failedKernel: PlayKernel.avplayer)));
    _subs.add(av.position.listen((pos) {
      if (kernel != PlayKernel.avplayer) return;
      if (pos > _currentStartAt + const Duration(milliseconds: 500)) {
        _logFirstFrame(PlayKernel.avplayer, pos);
      }
      _onPosition(pos);
      _checkAvCompleted();
    }));
    _subs.add(av.changes.listen((_) {
      if (kernel != PlayKernel.avplayer) return;
      final c = av.controller;
      if (c == null) return;
      final value = c.value;
      if (value.duration > Duration.zero) duration = value.duration;
      buffered = av.buffered;
      buffering = value.isBuffering;
      final size = value.size;
      if (size.width > 0 && size.height > 0) {
        videoWidth = size.width.round();
        videoHeight = size.height.round();
      }
      if (_prepared && error == null) {
        phase =
            value.isPlaying ? PlayerPhase.playing : PlayerPhase.paused;
      }
      _notifyThrottled();
    }));
  }

  void _notifyThrottled() {
    final now = DateTime.now();
    if (_lastNotifyAt != null &&
        now.difference(_lastNotifyAt!).inMilliseconds < 250) {
      return;
    }
    _lastNotifyAt = now;
    notifyListeners();
  }

  void _logFirstFrame(PlayKernel kernel, Duration pos) {
    if (!_firstFrameLogged.add(kernel)) return;
    final elapsed = _openStartedAt == null
        ? -1
        : DateTime.now().difference(_openStartedAt!).inMilliseconds;
    AppLogger.instance.info(
        '[stage=first-frame] kernel=${kernel.label} pos=${pos.inMilliseconds}ms '
        'elapsed=${elapsed}ms',
        screen: '播放',
        operation: 'playback');
  }

  /// 打开当前集。[forcePrepare] 重新走本地代理准备（刷新/重试）；
  /// [startAtOverride] 给定时从该位置续播（刷新/手动切内核保位），
  /// 否则读 Store 断点；[kernelOverride] 给定时用该内核（刷新保
  /// 当前内核），否则用设置默认内核；[applyIntroSkip] 仅新集打开
  /// 时为 true，刷新/切内核不重复跳片头。
  Future<void> _open({
    bool forcePrepare = false,
    Duration? startAtOverride,
    PlayKernel? kernelOverride,
    bool applyIntroSkip = false,
  }) async {
    if (!active) return;
    if (_opening) {
      _pendingOpen = (
        forcePrepare: forcePrepare,
        startAt: startAtOverride,
        kernel: kernelOverride,
        intro: applyIntroSkip,
      );
      return;
    }
    _opening = true;
    final gen = _gen;
    _openStartedAt = DateTime.now();
    _outroTriggered = false;
    _completedHandled = false;
    try {
      _triedKernels.clear();
      _firstFrameLogged.clear();
      error = null;
      _prepared = false;
      phase = PlayerPhase.loading;
      notifyListeners();
      final line = _line;
      if (line == null || line.url.isEmpty) {
        _finalizeFailure(
            PlaySettings.instance.kernel, '[stage=prepare-empty] 播放地址为空');
        return;
      }
      // P03：Swift 安全链前置，把 m3u8/分片/KEY 改写为本地 http（trust-all）。
      // 只准备一次，内核切换复用同一份 PreparedPlay；刷新/错误重试时
      // forcePrepare 重新走一遍代理准备（刷新代理 header 快照）。
      if (forcePrepare) _preparedPlay = null;
      try {
        // R43 离线下载：本地文件不走 Swift 代理准备，直接喂内核。
        if (line.url.startsWith('file://') || line.url.startsWith('/')) {
          _preparedPlay ??= PreparedPlay(url: line.url);
        } else {
          _preparedPlay ??= await CatBridge.instance
              .prepare(line.url, line.headers)
              .timeout(const Duration(seconds: 10));
        }
      } catch (e) {
        // prepare 失败与内核无关，绝不拿它去触发切内核（旧版会把
        // prepared=null 的二次失败吞在 _switchingKernel 里无限转圈）。
        if (gen == _gen) {
          _finalizeFailure(PlaySettings.instance.kernel,
              '[stage=prepare] 播放地址准备失败：$e');
        }
        return;
      }
      if (gen != _gen || !active) return;
      final prepared = _preparedPlay!;
      final preparedUri = Uri.tryParse(prepared.url);
      AppLogger.instance.info(
          '[stage=prepared] proxied=${prepared.proxied} '
          'host=${preparedUri?.host ?? '?'} '
          'headerKeys=${prepared.headers.keys.join(',')}',
          screen: '播放',
          operation: 'playback');
      final resume = startAtOverride ??
          Duration(seconds: (_store?.resumePosition(sessionKey) ?? 0).toInt());
      final targetKernel = kernelOverride ?? PlaySettings.instance.kernel;
      _triedKernels.add(targetKernel);
      // 换集/刷新时旧内核可能还在出声（尤其默认内核与当前内核
      // 不同时），打开前先停掉两边，杜绝双路音频叠播。
      _safety?.dispose();
      try {
        await _mpv?.stop();
      } catch (_) {}
      try {
        await _av?.stop();
      } catch (_) {}
      if (gen != _gen || !active) return;
      try {
        await _openWithKernel(targetKernel, resume);
      } catch (e) {
        if (gen != _gen || !active) return;
        await _handleKernelFailure(e.toString(), resume,
            failedKernel: targetKernel);
        return;
      }
      if (gen != _gen || !active || error != null) return;
      // R43 片头自动跳过：断点在片头结束点之前才跳；已看过片头
      // （断点在标记之后）不回跳。只在新集打开时执行一次。
      if (applyIntroSkip) {
        final intro = PlaySettings.instance.introEndFor(_libraryKey);
        if (intro != null && intro > 1 && resume.inSeconds < intro - 1) {
          AppLogger.instance.info(
              '[stage=skip-intro] 自动跳过片头到 ${intro.toInt()}s',
              screen: '播放',
              operation: 'playback');
          await seek(Duration(seconds: intro.toInt()));
          _toast('已跳过片头');
        }
      }
    } finally {
      _opening = false;
      final pending = _pendingOpen;
      _pendingOpen = null;
      if (pending != null && active) {
        unawaited(_open(
          forcePrepare: pending.forcePrepare,
          startAtOverride: pending.startAt,
          kernelOverride: pending.kernel,
          applyIntroSkip: pending.intro,
        ));
      }
    }
  }

  /// 用指定内核打开（失败时抛错，由 _open / _handleKernelFailure 接住）。
  Future<void> _openWithKernel(PlayKernel targetKernel, Duration startAt) async {
    kernel = targetKernel;
    _currentStartAt = startAt;
    position = startAt;
    final prepared = _preparedPlay;
    if (prepared == null) throw '[stage=prepare] 播放地址尚未准备好';
    AppLogger.instance.info(
        '[stage=kernel-open] kernel=${targetKernel.label} '
        'startAt=${startAt.inSeconds}s proxied=${prepared.proxied}',
        screen: '播放',
        operation: 'playback');
    notifyListeners();
    if (targetKernel == PlayKernel.mpv) {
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
      await _mpv!
          .open(prepared, startAt: startAt)
          .timeout(AppConfig.playFirstFrameTimeout, onTimeout: () {
        throw TimeoutException(
            '[stage=mpv-open-timeout] '
            '${AppConfig.playFirstFrameTimeout.inSeconds}s 未完成 open');
      });
      if (!active) return;
      if (error != null) {
        await _mpv!.stop();
        return;
      }
      _prepared = true;
      phase = PlayerPhase.playing;
      notifyListeners();
      _safety!.watch(
        startAt: startAt,
        onFirstFrame: () => _logFirstFrame(PlayKernel.mpv, _mpv!.lastPosition),
        onFailure: (reason, pos) =>
            _handleKernelFailure(reason, pos, failedKernel: PlayKernel.mpv),
      );
      if (rate != 1.0) await _mpv!.setRate(rate);
      unawaited(_fetchCodecs());
    } else {
      await _av!.open(prepared, startAt: startAt);
      if (!active) return;
      if (error != null) {
        await _av!.stop();
        return;
      }
      _prepared = true;
      phase = PlayerPhase.playing;
      notifyListeners();
      AppLogger.instance.info(
          '[stage=kernel-open-ok] kernel=${targetKernel.label} initialize 已返回，等待首帧',
          screen: '播放',
          operation: 'playback');
      if (rate != 1.0) await _av!.setPlaybackSpeed(rate);
    }
  }

  void _finalizeFailure(PlayKernel failedKernel, String reason) {
    if (!active || error != null) return;
    AppLogger.instance.warn(
        '[stage=playback-failed] kernel=${failedKernel.label} '
        'tried=${_triedKernels.map((k) => k.label).join(',')} reason=$reason',
        screen: '播放',
        operation: 'playback');
    _prepared = false;
    error = '播放失败：$reason';
    phase = PlayerPhase.error;
    notifyListeners();
  }

  /// 某内核播放失败：按设置决定真切换另一内核（从失败位置续播），
  /// 或两个内核都试过/开关关闭 → 进错误态。
  ///
  /// R42 状态机修复（原样保留）：旧版第二内核同步打开失败时，
  /// catch 里递归调用本函数，但 _switchingKernel 仍为 true，
  /// 递归被直接吞掉，最终无错误页、无日志、黑屏无限转圈。
  /// 现改为：切换前先把另一内核记入 _triedKernels，切换尝试的
  /// 失败直接 _finalizeFailure；切换期间旧内核的迟到错误按
  /// failedKernel 识别并忽略，不误杀正在打开的新内核。
  Future<void> _handleKernelFailure(String reason, Duration pos,
      {PlayKernel? failedKernel}) async {
    if (!active || error != null) return;
    final failed = failedKernel ?? kernel;
    if (_switchingKernel) {
      if (failed != kernel) {
        AppLogger.instance.info(
            '[stage=kernel-stale-error] 忽略旧内核 ${failed.label} 迟到错误：$reason',
            screen: '播放',
            operation: 'kernel-switch');
        return;
      }
      _switchingKernel = false;
      _finalizeFailure(failed, reason);
      return;
    }
    if (failed != kernel) {
      AppLogger.instance.info(
          '[stage=kernel-stale-error] 忽略非当前内核 ${failed.label} 错误：$reason',
          screen: '播放',
          operation: 'kernel-switch');
      return;
    }
    final settings = PlaySettings.instance;
    if (settings.autoSwitchKernel && !_triedKernels.contains(failed.other)) {
      final other = failed.other;
      _switchingKernel = true;
      _triedKernels.add(other);
      AppLogger.instance.warn(
          '[stage=kernel-switch] ${failed.label} → ${other.label}（$reason）',
          screen: '播放',
          operation: 'kernel-switch');
      _toast('${failed.label} 播放失败，正在切换到 ${other.label}…');
      // 停掉失败的内核：MPV 停播后可复用；AVPlayer 下次 open 时内部释放。
      try {
        if (failed == PlayKernel.mpv) {
          _safety?.dispose();
          await _mpv?.stop();
        } else {
          await _av?.stop();
        }
      } catch (e) {
        AppLogger.instance.warn('停掉失败内核 ${failed.label} 异常: $e',
            screen: '播放', operation: 'kernel-switch');
      }
      if (!active) {
        _switchingKernel = false;
        return;
      }
      _prepared = false;
      phase = PlayerPhase.loading;
      notifyListeners();
      try {
        await _openWithKernel(other, pos);
        AppLogger.instance.info(
            '[stage=kernel-switch-open-ok] kernel=${other.label}，等待首帧',
            screen: '播放',
            operation: 'kernel-switch');
      } catch (e) {
        if (active) _finalizeFailure(other, e.toString());
      } finally {
        _switchingKernel = false;
      }
      return;
    }
    _finalizeFailure(failed, reason);
  }

  /// 续播记忆（P02）：进度统一写 Store；同一进度节流回写
  /// UserLibrary（我的·历史的断点），每 10 秒一次；无历史条目时
  /// updatePosition 不新建条目。
  void _onPosition(Duration pos) {
    if (!active) return;
    position = pos;
    _store?.updateProgress(sessionKey, pos.inSeconds.toDouble());
    _lastPositionSeconds = pos.inSeconds.toDouble();
    final now = DateTime.now();
    if (_lastLibrarySync == null ||
        now.difference(_lastLibrarySync!).inSeconds >= 10) {
      _lastLibrarySync = now;
      unawaited(
          UserLibrary.instance.updatePosition(_libraryKey, _lastPositionSeconds));
    }
    // R43 片尾自动下一集：到达标记点且标记确实在时长之内才触发
    // （标记超出本集时长时交给 completed 处理）；每集只触发一次。
    if (!_outroTriggered && error == null) {
      final outro = PlaySettings.instance.outroStartFor(_libraryKey);
      if (outro != null &&
          duration.inSeconds > outro &&
          pos.inSeconds >= outro) {
        _outroTriggered = true;
        AppLogger.instance.info(
            '[stage=skip-outro] 到达片尾标记 ${outro.toInt()}s，'
            'hasNext=$hasNext',
            screen: '播放',
            operation: 'playback');
        if (hasNext) {
          _toast('已跳过片尾，播放下一集');
          unawaited(switchEpisode(currentEpisodePos + 1));
        } else {
          unawaited(pause());
          _toast('已到达片尾标记');
        }
      }
    }
    _notifyThrottled();
  }

  void _checkAvCompleted() {
    if (duration <= Duration.zero || _completedHandled) return;
    final c = _av?.controller;
    if (c == null) return;
    if (!c.value.isPlaying &&
        position >= duration - const Duration(milliseconds: 500) &&
        position > _currentStartAt + const Duration(seconds: 1)) {
      _onCompleted();
    }
  }

  void _onCompleted() {
    if (!active || _completedHandled || error != null) return;
    _completedHandled = true;
    AppLogger.instance.info(
        '[stage=completed] kernel=${kernel.label} hasNext=$hasNext',
        screen: '播放',
        operation: 'playback');
    if (hasNext) {
      _toast('播放下一集');
      unawaited(switchEpisode(currentEpisodePos + 1));
    } else {
      phase = PlayerPhase.paused;
      notifyListeners();
    }
  }

  Future<void> _fetchCodecs() async {
    if (_mpv == null) return;
    // 编码属性要在流真正打开后才有值，稍等再读；读不到保持 null。
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!active || kernel != PlayKernel.mpv || _mpv == null) return;
    final props = await MpvProps.getAll(
        _mpv!.player, const <String>['video-codec', 'audio-codec']);
    if (!active) return;
    videoCodec = props['video-codec'];
    audioCodec = props['audio-codec'];
    if (videoCodec != null || audioCodec != null) notifyListeners();
  }

  Future<void> _pollCacheSpeed() async {
    if (!active || kernel != PlayKernel.mpv || _mpv == null) return;
    if (!buffering && phase != PlayerPhase.loading) return;
    final raw = await MpvProps.get(_mpv!.player, 'cache-speed');
    final value = raw == null ? null : double.tryParse(raw);
    final next = (value != null && value > 0) ? value : null;
    if (next != cacheSpeedBytesPerSec) {
      cacheSpeedBytesPerSec = next;
      notifyListeners();
    }
  }

  // ---- 控件层操作 ----

  Future<void> play() async {
    if (kernel == PlayKernel.mpv) {
      await _mpv?.play();
    } else {
      await _av?.play();
    }
  }

  Future<void> pause() async {
    if (kernel == PlayKernel.mpv) {
      await _mpv?.pause();
    } else {
      await _av?.pause();
    }
    if (error == null && _prepared) {
      phase = PlayerPhase.paused;
      notifyListeners();
    }
  }

  Future<void> togglePlay() => isPlaying ? pause() : play();

  Future<void> seek(Duration target) async {
    var clamped = target;
    if (clamped < Duration.zero) clamped = Duration.zero;
    if (duration > Duration.zero && clamped > duration) clamped = duration;
    position = clamped;
    notifyListeners();
    if (kernel == PlayKernel.mpv) {
      await _mpv?.seek(clamped);
    } else {
      await _av?.seek(clamped);
    }
  }

  Future<void> seekBy(Duration delta) => seek(position + delta);

  /// 刷新：重走 prepare + open 当前集，保留位置与当前内核。
  Future<void> refresh() async {
    if (!active || _opening) return;
    final pos = position;
    AppLogger.instance.info(
        '[stage=refresh] kernel=${kernel.label} pos=${pos.inSeconds}s',
        screen: '播放',
        operation: 'playback');
    _failedFired = false;
    await _open(
        forcePrepare: true, startAtOverride: pos, kernelOverride: kernel);
  }

  /// 手动切换内核并从当前位置续播（不改默认内核偏好）。
  /// 切换后若新内核失败，仍按「自动切换内核」设置回切一次。
  Future<void> switchKernel(PlayKernel target) async {
    if (!active || target == kernel || _opening || _switchingKernel) return;
    AppLogger.instance.info(
        '[stage=kernel-manual-switch] ${kernel.label} → ${target.label}',
        screen: '播放',
        operation: 'kernel-switch');
    _failedFired = false;
    await _open(startAtOverride: position, kernelOverride: target);
  }

  /// 切换到集数上下文的第 pos 集。解析失败（resolver 已 toast）
  /// 时保持当前集继续播，不停播、不进错误态。
  Future<void> switchEpisode(int pos) async {
    final ctx = episodeContext;
    if (!active || ctx == null || _switchingEpisode) return;
    if (pos < 0 || pos >= ctx.episodes.length || pos == currentEpisodePos) {
      return;
    }
    _switchingEpisode = true;
    final gen = _gen;
    try {
      _toast('正在打开 ${ctx.episodes[pos].name}…');
      final result = await ctx.resolve(pos);
      if (gen != _gen || !active) return;
      if (result == null || result.url.isEmpty) {
        AppLogger.instance.warn(
            '[stage=episode-switch-failed] pos=$pos name=${ctx.episodes[pos].name}',
            screen: '播放',
            operation: 'episode');
        return;
      }
      // 作废上一集尚在途的打开（其 await 返回后按 gen 丢弃），
      // 本次 _open 若被 _opening 排队也会在旧打开收尾后执行。
      _gen++;
      _line = result;
      sessionKey = ctx.sessionKeyFor(pos);
      episodeName = ctx.episodes[pos].name;
      currentEpisodePos = pos;
      _preparedPlay = null;
      _failedFired = false;
      position = Duration.zero;
      duration = Duration.zero;
      buffered = Duration.zero;
      videoWidth = null;
      videoHeight = null;
      videoCodec = null;
      audioCodec = null;
      notifyListeners();
      await _open(applyIntroSkip: true);
    } finally {
      _switchingEpisode = false;
    }
  }

  Future<void> setRate(double value) async {
    rate = value;
    notifyListeners();
    if (kernel == PlayKernel.mpv) {
      await _mpv?.setRate(value);
    } else {
      await _av?.setPlaybackSpeed(value);
    }
  }

  /// 硬解开关（仅 MPV）：持久化 + 立即下发 hwdec 属性。
  /// 返回属性是否下发成功，UI 据此提示（失败时下次打开仍会按
  /// 持久化值下发，见 MediaKitController.open）。
  Future<bool> setHwdec(bool value) async {
    await PlaySettings.instance.setHwdec(value);
    if (kernel != PlayKernel.mpv || _mpv == null) return false;
    return MpvProps.set(_mpv!.player, 'hwdec', value ? 'auto' : 'no');
  }

  /// 画面调节（仅 MPV）：立即下发属性，持久化由调用方松手时
  /// 经 PlaySettings.setPicture 落盘。
  Future<void> setPictureProperty(String name, int value) async {
    if (kernel != PlayKernel.mpv || _mpv == null) return;
    await MpvProps.set(_mpv!.player, name, value.toString());
  }

  /// 信息面板的真实流属性（仅 MPV 能取到编码/码率；AVPlayer
  /// 返回空 map，面板只显示分辨率/时长/内核/缓冲，不编造）。
  Future<Map<String, String>> streamProperties() async {
    if (kernel != PlayKernel.mpv || _mpv == null) {
      return const <String, String>{};
    }
    return MpvProps.getAll(_mpv!.player, const <String>[
      'video-codec',
      'audio-codec',
      'video-bitrate',
      'audio-bitrate',
      'hwdec-current',
    ]);
  }

  /// 截图（仅 MPV）：存应用沙盒 Documents，返回文件名；
  /// AVPlayer/无帧/写失败返回 null，UI 如实提示。
  /// 相册保存需额外插件，本轮不做（见 R43 说明）。
  Future<String?> screenshotToSandbox() async {
    if (kernel != PlayKernel.mpv || _mpv == null) return null;
    final bytes = await _mpv!.screenshot();
    if (bytes == null || bytes.isEmpty) return null;
    try {
      final dir = await getApplicationDocumentsDirectory();
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final name =
          'catflix_${now.year}${two(now.month)}${two(now.day)}_'
          '${two(now.hour)}${two(now.minute)}${two(now.second)}.jpg';
      await File('${dir.path}/$name').writeAsBytes(bytes);
      AppLogger.instance.info('[stage=screenshot] saved=$name',
          screen: '播放', operation: 'playback');
      return name;
    } catch (e) {
      AppLogger.instance.warn('[stage=screenshot-failed] $e',
          screen: '播放', operation: 'playback');
      return null;
    }
  }

  // ---- 停靠状态机 ----

  /// 即将 push 全屏视图：先让停靠窗卸载同一 GlobalKey 表面。
  void beginFullscreen() {
    fullscreenMounted = true;
    dockState = DockState.fullscreen;
    notifyListeners();
  }

  /// 全屏视图已卸载（pop 完成）。若不是停靠/收起状态，说明是
  /// 返回手势/关闭退出——真停止会话，防音频泄漏；停靠/收起则
  /// 通知详情页挂载停靠窗（同一 GlobalKey 表面此时才安全）。
  void fullscreenClosed() {
    fullscreenMounted = false;
    if (!active) return;
    if (dockState == DockState.docked || dockState == DockState.hidden) {
      notifyListeners();
    } else {
      stop();
    }
  }

  /// 全屏 → 停靠小窗（调用方随后 pop 全屏路由，会话不停）。
  void dock() {
    if (!active || !canDock) return;
    dockState = DockState.docked;
    AppLogger.instance.info('[stage=dock] 进入小窗停靠',
        screen: '播放', operation: 'dock');
    notifyListeners();
  }

  /// 上滑收起小窗：隐藏窗口，会话继续（音频继续）。
  void hideDock() {
    if (!active || dockState != DockState.docked) return;
    dockState = DockState.hidden;
    AppLogger.instance.info('[stage=dock-hide] 收起小窗，会话继续',
        screen: '播放', operation: 'dock');
    notifyListeners();
  }

  /// 下拉恢复停靠窗。
  void showDock() {
    if (!active || dockState != DockState.hidden) return;
    dockState = DockState.docked;
    AppLogger.instance.info('[stage=dock-show] 下拉恢复小窗',
        screen: '播放', operation: 'dock');
    notifyListeners();
  }

  /// 真停止会话并释放内核。最终失败态停止时经 onPlaybackFailed
  /// 回传详情页（microtask 保证 pop 已完成、详情页上下文可用；
  /// 成功播放后停止 error 为 null，不触发——与旧版 dispose 语义一致）。
  void stop() {
    if (!active) return;
    _gen++;
    active = false;
    // 退出时补一次最终进度（节流窗口内没写到的部分）。
    if (_lastPositionSeconds > 0) {
      unawaited(
          UserLibrary.instance.updatePosition(_libraryKey, _lastPositionSeconds));
    }
    final err = error;
    final onFailed = _onPlaybackFailed;
    if (err != null && onFailed != null && !_failedFired) {
      _failedFired = true;
      Future.microtask(() => onFailed(err));
    }
    _pendingOpen = null;
    _cacheSpeedTimer?.cancel();
    _cacheSpeedTimer = null;
    for (final sub in _subs) {
      sub.cancel();
    }
    _subs.clear();
    _safety?.dispose();
    _safety = null;
    _mpv?.dispose();
    _mpv = null;
    _av?.dispose();
    _av = null;
    videoController = null;
    _prepared = false;
    phase = PlayerPhase.idle;
    dockState = DockState.closed;
    fullscreenMounted = false;
    notifyListeners();
  }
}
