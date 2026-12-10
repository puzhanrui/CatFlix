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

/// R44：一次打开尝试的传输方式。proxy=Swift 本地代理改写，
/// direct=forceDirect 直连真实地址（仅 MPV 梯子步），file=离线文件。
enum _Transport {
  proxy,
  direct,
  file;

  String get label => switch (this) {
        _Transport.proxy => 'proxy',
        _Transport.direct => 'direct',
        _Transport.file => 'file',
      };
}

/// R44：恢复梯子的一步候选。reResolve 步先重新解析当前集拿到新
/// URL（urlGeneration+1）再以 proxy 打开，key 在解析后才确定。
typedef _RecoveryCandidate = ({
  PlayKernel kernel,
  _Transport transport,
  bool reResolve,
  String label,
});

/// R44：打开进行中收到的内核失败（看门狗/错误流），打开返回后
/// 由 _open/梯子循环取走处理，避免与正在执行的打开并发抢状态机。
typedef _PendingFailure = ({
  String reason,
  Duration pos,
  PlayKernel kernel,
  int seq,
});

/// R44：打开已被手动刷新/切内核/换集/stop 作废的内部信号，
/// 调用方静默丢弃，绝不进恢复梯子或错误态。
class _StaleOpen implements Exception {
  const _StaleOpen();
}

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
  /// R44：[silent] 为 true 时是刷新/自动恢复的当前集重新解析，
  /// 失败静默返回 null 不 toast、不记历史，由会话退回旧 URL 或
  /// 继续恢复梯子（签名 URL 可能已过期，旧 URL 只是兜底）。
  final Future<PlayResult?> Function(int pos, {bool silent}) resolve;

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

  /// R54：直播会话。无进度/选集/片头片尾/续播语义：控件层据此
  /// 隐藏进度拖动、±10s、片头/跳过/片尾、倍速；会话层不读
  /// 续播位置、不写进度/历史、不触发片头片尾标记。
  bool isLive = false;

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
  _Transport _preparedTransport = _Transport.proxy;
  bool _opening = false;

  /// 打开进行中又收到刷新/换集时排队的下一次打开参数（只留最新
  /// 一次）。没有它，加载期点下一集会被 _opening 守卫吞掉，
  /// 会话停在新集标题+旧集画面。
  ({bool forcePrepare, Duration? startAt, PlayKernel? kernel, bool intro})?
      _pendingOpen;
  /// 自动恢复/切内核进行中。R44 起所有出口（start/stop/_open/
  /// 梯子 finally/手动操作）都复位，绝不再出现旧版卡死后迟到错误
  /// 被吞、黑屏无限转圈。
  bool _switchingKernel = false;
  bool _switchingEpisode = false;
  bool _prepared = false;
  bool get prepared => _prepared;

  /// 会话内代次：手动刷新/切内核/换集/stop 时递增，作废在途打开
  /// 与在途恢复。_sessionSeq 区分 start/stop 前后的不同会话，
  /// 旧会话的 _open finally 不得动新会话的 _opening/_pendingOpen。
  int _gen = 0;
  int _sessionSeq = 0;
  int _attemptSeq = 0;
  int _armedAttemptSeq = 0;
  bool _failedFired = false;
  bool _outroTriggered = false;
  bool _completedHandled = false;
  bool _userPaused = false;

  // ---- R44 自动恢复梯子状态（有界，见 _runRecovery） ----
  bool _recovering = false;
  int _recoveryGen = 0;
  int _recoveryAttempts = 0;
  DateTime? _recoveryWindowStart;
  Timer? _recoveryDeadlineTimer;

  /// 本恢复窗口已尝试的 (kernel,transport,urlGeneration) key，
  /// 同一组合不重复；手动打开的尝试也记入，失败后梯子直接跳过
  /// 与手动尝试相同的第一步。首帧后推进 >5s 或手动操作清空。
  final Set<String> _recoveryTriedKeys = <String>{};
  final List<String> _recoveryTriedLabels = <String>[];
  bool _reResolveTriedInWindow = false;

  /// 当前集 URL 代次：重新解析/换集成功后递增，签名 URL 换新后
  /// 同一 (kernel,transport) 组合允许再试一次。
  int _urlGeneration = 0;
  _PendingFailure? _pendingFailure;

  // ---- R44 首帧/停滞追踪 ----
  bool _firstFrameSeenThisOpen = false;
  Duration _progressBaseline = Duration.zero;
  DateTime? _kernelOpenStartedAt;
  Duration _currentStartAt = Duration.zero;
  DateTime? _lastAdvanceAt;
  Duration _lastAdvancePos = Duration.zero;
  Timer? _stallTimer;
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


  bool get _isFileLine {
    final url = _line?.url ?? '';
    return url.startsWith('file://') || url.startsWith('/');
  }

  String _attemptKey(PlayKernel kernel, _Transport transport) =>
      '${kernel.name}/${transport.name}/g$_urlGeneration';

  String _attemptLabel(PlayKernel kernel, _Transport transport) =>
      '${kernel.label}/${transport.label}/g$_urlGeneration';

  /// R44：有界等待 stop/dispose/seek 等内核操作。超时/异常只记
  /// stage 日志并继续，绝不让挂起的内核阻塞恢复梯子与切集；
  /// 迟到结果由各控制器 generation 隔离。
  Future<void> _bounded(
      String stage, Future<void>? future, Duration timeout) async {
    if (future == null) return;
    try {
      await future.timeout(timeout);
    } on TimeoutException {
      AppLogger.instance.warn(
          '[stage=$stage-timeout] ${timeout.inSeconds}s 未返回，继续不阻塞',
          screen: '播放',
          operation: 'playback');
    } catch (e) {
      AppLogger.instance.warn('[stage=$stage-failed] $e',
          screen: '播放', operation: 'playback');
    }
  }

  /// R44：清空恢复预算（尝试数/窗口/已试组合）。手动 refresh/
  /// 切内核/换集、首帧后真实推进 >5s 时调用。
  void _resetRecoveryBudget(String why, {bool silent = false}) {
    if (!silent &&
        (_recoveryAttempts > 0 || _recoveryTriedKeys.isNotEmpty)) {
      AppLogger.instance.info(
          '[stage=recovery-budget-reset] why=$why '
          'attempts=$_recoveryAttempts tried=${_recoveryTriedLabels.join(',')}',
          screen: '播放',
          operation: 'recovery');
    }
    _recoveryAttempts = 0;
    _recoveryWindowStart = null;
    _recoveryTriedKeys.clear();
    _recoveryTriedLabels.clear();
    _reResolveTriedInWindow = false;
    _recoveryDeadlineTimer?.cancel();
    _recoveryDeadlineTimer = null;
  }

  /// R44：作废在途恢复（手动切内核/换集/refresh/stop/start）。
  /// 梯子循环在每个 await 后按 _recoveryGen/_gen 校验并退出，
  /// 其 finally 只在仍是当前代时才复位标志，不误清新状态。
  void _invalidateRecovery(String why) {
    _recoveryGen++;
    _recovering = false;
    _switchingKernel = false;
    _pendingFailure = null;
    _recoveryDeadlineTimer?.cancel();
    _recoveryDeadlineTimer = null;
    AppLogger.instance.info('[stage=recovery-invalidated] why=$why',
        screen: '播放', operation: 'recovery');
  }

  _PendingFailure? _takePendingFailure(int seq) {
    final pending = _pendingFailure;
    if (pending == null) return null;
    _pendingFailure = null;
    if (pending.seq != seq) {
      AppLogger.instance.info(
          '[stage=recovery-pending-stale] 丢弃旧尝试失败 seq=${pending.seq} '
          'currentSeq=$seq reason=${pending.reason}',
          screen: '播放',
          operation: 'recovery');
      return null;
    }
    return pending;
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
    bool isLive = false,
    void Function(String reason)? onPlaybackFailed,
  }) {
    if (active) stop();
    _sessionSeq++;
    _gen++;
    _invalidateRecovery('start');
    _resetRecoveryBudget('start', silent: true);
    _urlGeneration++;
    _opening = false;
    _switchingEpisode = false;
    _firstFrameSeenThisOpen = false;
    _userPaused = false;
    _preparedTransport = _Transport.proxy;
    active = true;
    _line = line;
    this.sessionKey = sessionKey;
    _store = store;
    this.title = title;
    this.episodeName = episodeName;
    this.episodeContext = episodeContext;
    currentEpisodePos = episodeContext?.currentPos ?? -1;
    this.canDock = canDock;
    this.isLive = isLive;
    _onPlaybackFailed = onPlaybackFailed;
    final parts = sessionKey.split('::');
    ownerKey = parts.length >= 2 ? '${parts[0]}::${parts[1]}' : sessionKey;
    dockState = DockState.fullscreen;
    fullscreenMounted = false;
    surfaceKey = GlobalKey();
    // R46：新会话倍速取设置 → 播放 → 默认倍速（默认 1.0 不变）；
    // _open 两内核分支均在 rate!=1.0 时下发（mpv setRate /
    // AVPlayer setPlaybackSpeed），换集沿用本会话 rate 不重置。
    // R54：直播锁定 1.0 倍速（默认倍速只对点播生效）。
    rate = isLive ? 1.0 : PlaySettings.instance.defaultRate;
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
    _stallTimer?.cancel();
    _stallTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _checkStall());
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
      if (pos > _currentStartAt + const Duration(milliseconds: 500)) {
        _markFirstFrame(PlayKernel.mpv, pos);
      }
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
      // R44：刚进入 buffering 时重置停滞计时，给满一个停滞窗口。
      if (b && !buffering && phase == PlayerPhase.playing) {
        _lastAdvanceAt = DateTime.now();
      }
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
        _markFirstFrame(PlayKernel.avplayer, pos);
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
      if (value.isBuffering &&
          !buffering &&
          phase == PlayerPhase.playing) {
        _lastAdvanceAt = DateTime.now();
      }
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
      _checkAvCompleted();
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

  /// R44：首帧确认（位置相对 startAt 真实推进 >500ms）。
  /// 只认当前已布防尝试的内核事件，旧尝试迟到位置不冒充首帧。
  /// 首帧后以当前位置为推进基线，真实推进 >5s 时在 _onPosition
  /// 清空恢复预算。
  void _markFirstFrame(PlayKernel frameKernel, Duration pos) {
    if (_firstFrameSeenThisOpen || frameKernel != kernel) return;
    if (_armedAttemptSeq != _attemptSeq) return;
    _firstFrameSeenThisOpen = true;
    _progressBaseline = pos;
    _lastAdvancePos = pos;
    _lastAdvanceAt = DateTime.now();
    final elapsed = _kernelOpenStartedAt == null
        ? -1
        : DateTime.now().difference(_kernelOpenStartedAt!).inMilliseconds;
    AppLogger.instance.info(
        '[stage=first-frame] kernel=${frameKernel.label} '
        'pos=${pos.inMilliseconds}ms elapsed=${elapsed}ms',
        screen: '播放',
        operation: 'playback');
  }

  /// R44：错误原因脱敏/截断。mpv「Failed to open <完整签名代理
  /// URL>」类文案绝不原样进错误页/日志（真机截图：签名 URL 铺满
  /// 横屏错误层）：URL 替换为 host+路径后缀，保留 stage 标签与
  /// Failed to open 等可诊断词；整体截断到 220 字符。
  String _sanitizeReason(String reason) {
    var out = reason.replaceAllMapped(
      RegExp(r'https?://[^\s\]\)\"\x27]+'),
      (match) {
        final uri = Uri.tryParse(match.group(0)!);
        if (uri == null || uri.host.isEmpty) return '[url]';
        final segments =
            uri.pathSegments.where((seg) => seg.isNotEmpty).toList();
        final tail = segments.isEmpty ? '' : '/${segments.last}';
        final suffix = tail.length > 40
            ? '…${tail.substring(tail.length - 39)}'
            : tail;
        return '[url ${uri.host}$suffix]';
      },
    );
    // 无 scheme 的签名串（token/sign/auth 等查询残片）一并遮掉。
    out = out.replaceAll(
        RegExp(r'(token|sign|auth|key|expires)=[^\s&\]\)]+',
            caseSensitive: false),
        r'$1=***');
    out = out.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (out.length > 220) out = '${out.substring(0, 217)}…';
    return out;
  }

  /// 打开当前集。[forcePrepare] 重新走本地代理准备（刷新/重试）；
  /// [startAtOverride] 给定时从该位置续播（刷新/手动切内核保位），
  /// 否则读 Store 断点；[kernelOverride] 给定时用该内核（刷新保
  /// 当前内核），否则用设置默认内核；[applyIntroSkip] 仅新集打开
  /// 时为 true，刷新/切内核不重复跳片头。
  ///
  /// R44：打开失败不再直接进错误层——先跑有界恢复梯子
  /// （_runRecovery），梯子耗尽才 _finalizeFailure。用户不用点
  /// 重试；竖屏 00:00 黑缓冲的等待上限 = 梯子窗口 90s，每步
  /// stage 日志可查。打开进行中又收到刷新/换集时排队最新一次
  /// （_pendingOpen），在途尝试按 _gen 作废。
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
      AppLogger.instance.info('[stage=open-queued] 打开进行中，排队下一次打开',
          screen: '播放', operation: 'playback');
      return;
    }
    _opening = true;
    // R44：_open 入口复位切换标志，旧版卡死的 _switchingKernel
    // 不再吞掉后续失败（手动操作已先作废在途恢复）。
    _switchingKernel = false;
    final session = _sessionSeq;
    final gen = _gen;
    _outroTriggered = false;
    try {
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
      // R54：直播不读续播位置（重连/刷新回到直播边缘）。
      final resume = isLive
          ? Duration.zero
          : startAtOverride ??
              Duration(
                  seconds: (_store?.resumePosition(sessionKey) ?? 0).toInt());
      final targetKernel = kernelOverride ?? PlaySettings.instance.kernel;
      final transport = _isFileLine ? _Transport.file : _Transport.proxy;
      try {
        final seq = await _attemptOpen(
          target: targetKernel,
          startAt: resume,
          transport: transport,
          forcePrepare: forcePrepare,
          session: session,
          gen: gen,
        );
        if (session != _sessionSeq || gen != _gen || !active) return;
        if (error != null) return;
        final pending = _takePendingFailure(seq);
        if (pending != null) {
          await _runRecovery(
              reason: pending.reason, pos: pending.pos, failed: pending.kernel);
          return;
        }
      } on _StaleOpen {
        AppLogger.instance.info('[stage=open-stale] 打开已被新操作作废',
            screen: '播放', operation: 'playback');
        return;
      } catch (e) {
        if (session != _sessionSeq || gen != _gen || !active) return;
        if (error != null) return;
        await _runRecovery(
            reason: e.toString(), pos: resume, failed: targetKernel);
        return;
      }
      if (session != _sessionSeq || gen != _gen || !active || error != null) {
        return;
      }
      // R43 片头自动跳过：断点在片头结束点之前才跳；已看过片头
      // （断点在标记之后）不回跳。只在新集打开时执行一次。
      if (applyIntroSkip && !isLive) {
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
      // 旧会话的 _open 收尾不得动新会话的标志/队列。
      if (session == _sessionSeq) {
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
  }

  /// R44：一次打开尝试（手动打开与恢复梯子共用）：有界停双内核 →
  /// 按 transport 准备（proxy/direct/file）→ 内核打开并布防看门狗。
  /// 尝试的 (kernel,transport,urlGeneration) 记入已试集合，梯子
  /// 据此去重。失败抛错（原因已带 stage），被新操作作废抛
  /// _StaleOpen。返回尝试序号 seq。
  Future<int> _attemptOpen({
    required PlayKernel target,
    required Duration startAt,
    required _Transport transport,
    required bool forcePrepare,
    required int session,
    required int gen,
  }) async {
    final seq = ++_attemptSeq;
    final mpv = _mpv;
    final av = _av;
    final safety = _safety;
    if (mpv == null || av == null || safety == null) {
      throw '[stage=open] 内核未初始化';
    }
    bool stale() => session != _sessionSeq || gen != _gen || !active;
    _recoveryTriedKeys.add(_attemptKey(target, transport));
    _completedHandled = false;
    _firstFrameSeenThisOpen = false;
    _progressBaseline = startAt;
    _lastAdvancePos = startAt;
    _lastAdvanceAt = DateTime.now();
    _userPaused = false;
    _prepared = false;
    phase = PlayerPhase.loading;
    notifyListeners();
    // 换集/刷新/恢复时旧内核可能还在出声，打开前有界停掉两边，
    // 杜绝双路音频叠播；任一 stop 挂起最多等 2s 不阻塞梯子。
    safety.dispose();
    await Future.wait(<Future<void>>[
      _bounded('mpv-stop', mpv.stop(), AppConfig.playKernelStopTimeout),
      _bounded('avplayer-stop', av.stop(), AppConfig.playKernelStopTimeout),
    ]);
    if (stale()) throw const _StaleOpen();
    final line = _line;
    if (line == null || line.url.isEmpty) {
      throw '[stage=prepare-empty] 播放地址为空';
    }
    // P03 安全链：proxy 把 m3u8/分片/KEY 改写为本地 http；
    // direct（forceDirect）跳过代理改写、直连真实地址（梯子第
    // 3 步，代理层本身坏掉时的逃生口）；file 离线文件不走代理。
    if (forcePrepare ||
        _preparedPlay == null ||
        _preparedTransport != transport) {
      try {
        if (transport == _Transport.file) {
          _preparedPlay = PreparedPlay(url: line.url);
        } else {
          _preparedPlay = await CatBridge.instance
              .prepare(line.url, line.headers,
                  forceDirect: transport == _Transport.direct)
              .timeout(const Duration(seconds: 10));
        }
      } catch (e) {
        throw '[stage=prepare] 播放地址准备失败 '
            'transport=${transport.label}：${_sanitizeReason(e.toString())}';
      }
      _preparedTransport = transport;
      // 代理不可用时 prepare 降级直连：proxy 与 direct 实际同路，
      // 把 direct 组合也记为已试，梯子不白跑一遍相同尝试。
      final preparedNow = _preparedPlay!;
      if (transport == _Transport.proxy &&
          !preparedNow.proxied &&
          preparedNow.url == line.url) {
        _recoveryTriedKeys.add(_attemptKey(target, _Transport.direct));
      }
      if (transport == _Transport.direct && preparedNow.proxied) {
        AppLogger.instance.warn(
            '[stage=prepare-direct-ignored] forceDirect 仍返回代理地址',
            screen: '播放',
            operation: 'playback');
      }
    }
    if (stale()) throw const _StaleOpen();
    final prepared = _preparedPlay!;
    final preparedUri = Uri.tryParse(prepared.url);
    AppLogger.instance.info(
        '[stage=prepared] transport=${transport.label} '
        'actualTransport=${prepared.transport} reason=${prepared.reason} '
        'proxied=${prepared.proxied} host=${preparedUri?.host ?? '?'} '
        'headerKeys=${prepared.headers.keys.join(',')}',
        screen: '播放',
        operation: 'playback');
    await _openWithKernel(
      target,
      startAt,
      seq: seq,
      mpv: mpv,
      av: av,
      safety: safety,
      session: session,
      gen: gen,
    );
    return seq;
  }

  /// 用指定内核打开（失败时抛错，由 _open / 恢复梯子接住）。
  /// R44：看门狗在真正 open 之前布防，截止以 kernel-open 时刻
  /// 为基准；open 本身的超时按基础预算剩余时间算，不再叠加。
  Future<void> _openWithKernel(
    PlayKernel targetKernel,
    Duration startAt, {
    required int seq,
    required MediaKitController mpv,
    required AvPlayerController av,
    required NativeHlsSafety safety,
    required int session,
    required int gen,
  }) async {
    kernel = targetKernel;
    _currentStartAt = startAt;
    position = startAt;
    final prepared = _preparedPlay;
    if (prepared == null) throw '[stage=prepare] 播放地址尚未准备好';
    final openStartedAt = DateTime.now();
    _kernelOpenStartedAt = openStartedAt;
    _armedAttemptSeq = seq;
    AppLogger.instance.info(
        '[stage=kernel-open] kernel=${targetKernel.label} '
        'startAt=${startAt.inSeconds}s transport=${_preparedTransport.label} '
        'proxied=${prepared.proxied} attemptSeq=$seq '
        'plannedBase=${AppConfig.playFirstFrameTimeout.inSeconds}s '
        'plannedExtended=${(AppConfig.playFirstFrameTimeout + AppConfig.playFirstFrameActivityExtension).inSeconds}s',
        screen: '播放',
        operation: 'playback');
    notifyListeners();
    bool stale() => session != _sessionSeq || gen != _gen || !active;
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
      // 看门狗先于 open 布防：open 挂起也能按预算报失败进梯子。
      safety.watch(
        startAt: startAt,
        startedAt: openStartedAt,
        onFirstFrame: () {
          if (seq == _attemptSeq) {
            _markFirstFrame(PlayKernel.mpv, mpv.lastPosition);
          }
        },
        onFailure: (reason, pos) {
          if (seq != _attemptSeq) {
            AppLogger.instance.info(
                '[stage=kernel-stale-error] 忽略旧尝试 MPV 失败 seq=$seq：'
                '${_sanitizeReason(reason)}',
                screen: '播放',
                operation: 'recovery');
            return;
          }
          unawaited(_handleKernelFailure(reason, pos,
              failedKernel: PlayKernel.mpv));
        },
      );
      final remaining = openStartedAt
          .add(AppConfig.playFirstFrameTimeout)
          .difference(DateTime.now());
      await mpv
          .open(prepared, startAt: startAt)
          .timeout(remaining.isNegative ? Duration.zero : remaining,
              onTimeout: () {
        throw TimeoutException(
            '[stage=mpv-open-timeout] '
            'planned=${AppConfig.playFirstFrameTimeout.inSeconds}s '
            'elapsed=${DateTime.now().difference(openStartedAt).inMilliseconds}ms '
            '未完成 open');
      });
      if (stale()) {
        await _bounded(
            'mpv-stop', mpv.stop(), AppConfig.playKernelStopTimeout);
        throw const _StaleOpen();
      }
      if (error != null) {
        await _bounded(
            'mpv-stop', mpv.stop(), AppConfig.playKernelStopTimeout);
        return;
      }
      _prepared = true;
      phase = PlayerPhase.playing;
      notifyListeners();
      if (rate != 1.0) {
        await _bounded(
            'mpv-rate', mpv.setRate(rate), AppConfig.playKernelStopTimeout);
      }
      unawaited(_fetchCodecs());
    } else {
      // AVPlayer 看门狗在控制器内部 open 入口布防（先于释放旧
      // controller），预算基准同样传 kernel-open 时刻。
      await av.open(prepared, startAt: startAt, openStartedAt: openStartedAt);
      if (stale()) {
        await _bounded(
            'avplayer-stop', av.stop(), AppConfig.playKernelStopTimeout);
        throw const _StaleOpen();
      }
      if (error != null) {
        await _bounded(
            'avplayer-stop', av.stop(), AppConfig.playKernelStopTimeout);
        return;
      }
      _prepared = true;
      phase = PlayerPhase.playing;
      notifyListeners();
      AppLogger.instance.info(
          '[stage=kernel-open-ok] kernel=${targetKernel.label} initialize 已返回，等待首帧 '
          'elapsed=${DateTime.now().difference(openStartedAt).inMilliseconds}ms',
          screen: '播放',
          operation: 'playback');
      if (rate != 1.0) {
        await _bounded('avplayer-rate', av.setPlaybackSpeed(rate),
            AppConfig.playKernelStopTimeout);
      }
    }
  }

  /// 梯子耗尽/无可用步时的最终失败：错误层只展示脱敏截断后的
  /// reason（保留 stage 与 Failed to open，不铺签名 URL），日志
  /// 带 tried 列表与窗口耗时。有界停双内核，防错误层后迟到出声。
  void _finalizeFailure(PlayKernel failedKernel, String reason) {
    if (!active || error != null) return;
    final clean = _sanitizeReason(reason);
    final elapsedMs = _recoveryWindowStart == null
        ? -1
        : DateTime.now().difference(_recoveryWindowStart!).inMilliseconds;
    AppLogger.instance.warn(
        '[stage=playback-failed] kernel=${failedKernel.label} '
        'attempts=$_recoveryAttempts/${AppConfig.playRecoveryMaxAttempts} '
        'windowElapsed=${elapsedMs}ms '
        'tried=[${_recoveryTriedLabels.join(',')}] reason=$clean',
        screen: '播放',
        operation: 'playback');
    _recoveryDeadlineTimer?.cancel();
    _recoveryDeadlineTimer = null;
    _recovering = false;
    _switchingKernel = false;
    _pendingFailure = null;
    _prepared = false;
    error = '播放失败：$clean';
    phase = PlayerPhase.error;
    notifyListeners();
    final mpv = _mpv;
    final av = _av;
    _safety?.dispose();
    unawaited(Future.wait(<Future<void>>[
      _bounded('mpv-stop', mpv?.stop(), AppConfig.playKernelStopTimeout),
      _bounded(
          'avplayer-stop', av?.stop(), AppConfig.playKernelStopTimeout),
    ]));
  }

  /// 内核失败事件入口（看门狗/错误流/早期 EOF/停滞）。
  /// 打开或恢复进行中收到的失败先挂起（_pendingFailure），由
  /// 正在执行的打开/梯子循环取走，避免并发抢状态机；旧内核
  /// 迟到错误按 failedKernel 识别忽略。最终都进有界恢复梯子，
  /// 错误层只在梯子耗尽后出现，用户不用点重试。
  Future<void> _handleKernelFailure(String reason, Duration pos,
      {PlayKernel? failedKernel}) async {
    if (!active || error != null) return;
    final failed = failedKernel ?? kernel;
    if (failed != kernel) {
      AppLogger.instance.info(
          '[stage=kernel-stale-error] 忽略非当前内核 ${failed.label} 错误：'
          '${_sanitizeReason(reason)}',
          screen: '播放',
          operation: 'recovery');
      return;
    }
    if (_recovering || _opening) {
      // 新尝试尚未布防（stop/prepare 阶段）时到达的错误属于旧
      // 尝试，忽略之，否则新打开成功后会被误触发一轮恢复。
      if (_armedAttemptSeq != _attemptSeq) {
        AppLogger.instance.info(
            '[stage=kernel-stale-error] 忽略未布防阶段的旧尝试错误：'
            '${_sanitizeReason(reason)}',
            screen: '播放',
            operation: 'recovery');
        return;
      }
      _pendingFailure =
          (reason: reason, pos: pos, kernel: failed, seq: _attemptSeq);
      AppLogger.instance.info(
          '[stage=recovery-pending] 打开/恢复进行中，挂起失败待处理：'
          '${_sanitizeReason(reason)}',
          screen: '播放',
          operation: 'recovery');
      return;
    }
    await _runRecovery(reason: reason, pos: pos, failed: failed);
  }

  /// R44 有界自动恢复梯子。每集一个恢复窗口：自动尝试
  /// ≤[AppConfig.playRecoveryMaxAttempts]、总时长
  /// ≤[AppConfig.playRecoveryTotalTimeout]、退避首步 0.8s 其后
  /// 2s、同一 (kernel,transport,urlGeneration) 不重复。顺序：
  /// 1 当前内核代理重试 → 2 重新解析当前集+当前内核代理 →
  /// 3 MPV 直连（forceDirect，仅 MPV；当前非 MPV 时受自动切
  /// 内核设置约束）→ 4 另一内核代理（尊重 autoSwitchKernel；
  /// AVPlayer 只在格式可判定适合或无法判定时尝试，日志说明）。
  /// file:// 只同内核重开一次，不走代理/直连。尝试 open 成功
  /// 后返回等待首帧：首帧后推进 >5s 清预算；再失败（看门狗/
  /// 错误/停滞/早期 EOF）重新进入本函数续跑同一窗口。手动
  /// refresh/切内核/换集/stop 作废在途恢复。
  Future<void> _runRecovery({
    required String reason,
    required Duration pos,
    required PlayKernel failed,
  }) async {
    if (!active || error != null) return;
    if (_recovering) {
      AppLogger.instance.info(
          '[stage=recovery-busy] 恢复进行中，忽略并发失败：'
          '${_sanitizeReason(reason)}',
          screen: '播放',
          operation: 'recovery');
      return;
    }
    final session = _sessionSeq;
    final gen = _gen;
    final rGen = ++_recoveryGen;
    bool stale() =>
        session != _sessionSeq || gen != _gen || rGen != _recoveryGen || !active;
    _recovering = true;
    _switchingKernel = true;
    var resumePos = pos > Duration.zero ? pos : position;
    if (resumePos < Duration.zero) resumePos = Duration.zero;
    var lastReason = reason;
    var failedKernel = failed;
    try {
      _ensureRecoveryWindow(session, gen);
      if (_recoveryAttempts == 0) _toast('播放中断，正在自动恢复…');
      while (true) {
        if (stale() || error != null) return;
        final windowElapsed = _recoveryWindowStart == null
            ? Duration.zero
            : DateTime.now().difference(_recoveryWindowStart!);
        if (_recoveryAttempts >= AppConfig.playRecoveryMaxAttempts ||
            windowElapsed >= AppConfig.playRecoveryTotalTimeout) {
          _finalizeFailure(
              failedKernel,
              '$lastReason（自动恢复已达上限 '
              'attempts=$_recoveryAttempts '
              'elapsed=${windowElapsed.inSeconds}s）');
          return;
        }
        final candidate = _nextRecoveryCandidate();
        if (candidate == null) {
          _finalizeFailure(failedKernel, lastReason);
          return;
        }
        if (candidate.reResolve) _reResolveTriedInWindow = true;
        final backoff = _recoveryAttempts == 0
            ? AppConfig.playRecoveryFirstBackoff
            : AppConfig.playRecoveryBackoff;
        _recoveryAttempts++;
        _recoveryTriedLabels.add(candidate.label);
        AppLogger.instance.warn(
            '[stage=recovery-attempt] '
            'attempt=$_recoveryAttempts/${AppConfig.playRecoveryMaxAttempts} '
            'step=${candidate.label} backoff=${backoff.inMilliseconds}ms '
            'windowElapsed=${windowElapsed.inMilliseconds}ms '
            'resumePos=${resumePos.inSeconds}s '
            'reason=${_sanitizeReason(lastReason)}',
            screen: '播放',
            operation: 'recovery');
        if (candidate.kernel != kernel) {
          _toast('${kernel.label} 播放失败，正在切换到 '
              '${candidate.kernel.label}…');
        }
        _prepared = false;
        phase = PlayerPhase.loading;
        notifyListeners();
        await Future<void>.delayed(backoff);
        if (stale() || error != null) return;
        try {
          if (candidate.reResolve) {
            final ok = await _reResolveCurrent('recovery');
            if (stale() || error != null) return;
            if (!ok) throw '[stage=re-resolve] 重新解析当前集失败';
          }
          final seq = await _attemptOpen(
            target: candidate.kernel,
            startAt: resumePos,
            transport: candidate.transport,
            forcePrepare: true,
            session: session,
            gen: gen,
          );
          if (stale() || error != null) return;
          final pending = _takePendingFailure(seq);
          if (pending != null) {
            lastReason = pending.reason;
            failedKernel = pending.kernel;
            if (pending.pos > Duration.zero) resumePos = pending.pos;
            continue;
          }
          AppLogger.instance.info(
              '[stage=recovery-open-ok] attempt=$_recoveryAttempts '
              'step=${candidate.label}，等待首帧',
              screen: '播放',
              operation: 'recovery');
          return;
        } on _StaleOpen {
          return;
        } catch (e) {
          if (stale() || error != null) return;
          lastReason = e.toString();
          failedKernel = candidate.kernel;
          AppLogger.instance.warn(
              '[stage=recovery-attempt-failed] '
              'attempt=$_recoveryAttempts step=${candidate.label} '
              'reason=${_sanitizeReason(lastReason)}',
              screen: '播放',
              operation: 'recovery');
          continue;
        }
      }
    } finally {
      if (rGen == _recoveryGen) {
        _recovering = false;
        _switchingKernel = false;
      }
    }
  }

  /// 恢复窗口计时：首次失败时开窗，90s 到期仍未恢复（loading/
  /// buffering/无首帧）则 finalize，黑缓冲等待有明确上限；
  /// 已在正常播放（playing 且不 buffering 且有首帧）不误杀，
  /// 预算靠推进 >5s 清空。手动操作递增 _gen 使旧计时失效。
  void _ensureRecoveryWindow(int session, int gen) {
    if (_recoveryWindowStart != null) return;
    _recoveryWindowStart = DateTime.now();
    AppLogger.instance.info(
        '[stage=recovery-window-start] '
        'maxAttempts=${AppConfig.playRecoveryMaxAttempts} '
        'totalBudget=${AppConfig.playRecoveryTotalTimeout.inSeconds}s',
        screen: '播放',
        operation: 'recovery');
    _recoveryDeadlineTimer?.cancel();
    _recoveryDeadlineTimer = Timer(AppConfig.playRecoveryTotalTimeout, () {
      if (session != _sessionSeq || gen != _gen || !active) return;
      if (error != null) return;
      if (phase == PlayerPhase.playing &&
          !buffering &&
          _firstFrameSeenThisOpen) {
        AppLogger.instance.info(
            '[stage=recovery-deadline-passed] 已恢复播放，不 finalize',
            screen: '播放',
            operation: 'recovery');
        return;
      }
      AppLogger.instance.warn(
          '[stage=recovery-deadline] 自动恢复超过 '
          '${AppConfig.playRecoveryTotalTimeout.inSeconds}s，'
          'attempts=$_recoveryAttempts phase=$phase buffering=$buffering',
          screen: '播放',
          operation: 'recovery');
      _finalizeFailure(kernel,
          '[stage=recovery-deadline] 自动恢复超时（${AppConfig.playRecoveryTotalTimeout.inSeconds}s）');
    });
  }

  /// 按梯子顺序取下一个未试候选；无可用步返回 null（finalize）。
  _RecoveryCandidate? _nextRecoveryCandidate() {
    final current = kernel;
    if (_isFileLine) {
      // 离线文件：只同内核重开一次，不走代理/直连重复尝试。
      if (_recoveryTriedKeys.contains(_attemptKey(current, _Transport.file))) {
        return null;
      }
      return (
        kernel: current,
        transport: _Transport.file,
        reResolve: false,
        label: _attemptLabel(current, _Transport.file),
      );
    }
    final autoSwitch = PlaySettings.instance.autoSwitchKernel;
    final candidates = <_RecoveryCandidate>[
      (
        kernel: current,
        transport: _Transport.proxy,
        reResolve: false,
        label: _attemptLabel(current, _Transport.proxy),
      ),
      if (episodeContext != null &&
          currentEpisodePos >= 0 &&
          !_reResolveTriedInWindow)
        (
          kernel: current,
          transport: _Transport.proxy,
          reResolve: true,
          label: '${current.label}/proxy/re-resolve',
        ),
      if (current == PlayKernel.mpv || autoSwitch)
        (
          kernel: PlayKernel.mpv,
          transport: _Transport.direct,
          reResolve: false,
          label: _attemptLabel(PlayKernel.mpv, _Transport.direct),
        ),
      if (autoSwitch && _avSuitabilityAllows(current.other))
        (
          kernel: current.other,
          transport: _Transport.proxy,
          reResolve: false,
          label: _attemptLabel(current.other, _Transport.proxy),
        ),
    ];
    for (final candidate in candidates) {
      if (candidate.reResolve) return candidate;
      if (!_recoveryTriedKeys
          .contains(_attemptKey(candidate.kernel, candidate.transport))) {
        return candidate;
      }
    }
    return null;
  }

  /// 另一内核为 AVPlayer 时的格式判定：m3u8/mp4/mov 等可判定
  /// 适合才试；mkv/avi/flv 等可判定不适合则跳过并日志；无后缀
  /// 无法判断时允许尝试并日志说明。另一内核为 MPV 恒允许。
  bool _avSuitabilityAllows(PlayKernel other) {
    if (other != PlayKernel.avplayer) return true;
    final url = (_line?.url ?? '').toLowerCase();
    final path = Uri.tryParse(url)?.path ?? url;
    const suitable = <String>[
      '.m3u8',
      '.mp4',
      '.mov',
      '.m4v',
      '.mp3',
      '.aac',
      '.m4a',
    ];
    const unsuitable = <String>[
      '.mkv',
      '.avi',
      '.flv',
      '.wmv',
      '.rmvb',
      '.ts',
      '.mpg',
      '.mpeg',
      '.webm',
      '.ogv',
    ];
    if (suitable.any(path.endsWith) || url.contains('.m3u8')) return true;
    if (unsuitable.any(path.endsWith)) {
      AppLogger.instance.info(
          '[stage=recovery-skip-avplayer] 格式不适合 AVPlayer，跳过切内核步',
          screen: '播放',
          operation: 'recovery');
      return false;
    }
    AppLogger.instance.info(
        '[stage=recovery-avplayer-unknown-format] 无法判断格式，尝试 AVPlayer',
        screen: '播放',
        operation: 'recovery');
    return true;
  }

  /// R44：重新解析当前集（refresh/梯子第 2 步共用）。静默解析，
  /// 成功更新 _line/sessionKey/episodeName 并递增 urlGeneration；
  /// 失败/无上下文/离线文件返回 false，调用方退回旧 URL。
  /// 日志只记 host，不记签名 URL。
  Future<bool> _reResolveCurrent(String why) async {
    final ctx = episodeContext;
    final pos = currentEpisodePos;
    if (_isFileLine) {
      AppLogger.instance.info(
          '[stage=re-resolve] skip why=$why reason=file',
          screen: '播放',
          operation: 'recovery');
      return false;
    }
    if (ctx == null || pos < 0 || pos >= ctx.episodes.length) {
      AppLogger.instance.info(
          '[stage=re-resolve] skip why=$why reason=no-context pos=$pos',
          screen: '播放',
          operation: 'recovery');
      return false;
    }
    final session = _sessionSeq;
    final gen = _gen;
    try {
      final result = await ctx
          .resolve(pos, silent: true)
          .timeout(AppConfig.detailRetryTimeout);
      if (session != _sessionSeq || gen != _gen || !active) {
        AppLogger.instance.info(
            '[stage=re-resolve] stale why=$why pos=$pos',
            screen: '播放',
            operation: 'recovery');
        return false;
      }
      if (result == null || result.url.isEmpty) {
        AppLogger.instance.warn(
            '[stage=re-resolve] fail why=$why pos=$pos，退回旧 URL',
            screen: '播放',
            operation: 'recovery');
        return false;
      }
      _line = result;
      _urlGeneration++;
      sessionKey = ctx.sessionKeyFor(pos);
      episodeName = ctx.episodes[pos].name;
      _preparedPlay = null;
      AppLogger.instance.info(
          '[stage=re-resolve] ok why=$why pos=$pos '
          'host=${Uri.tryParse(result.url)?.host ?? '?'} '
          'urlGeneration=$_urlGeneration',
          screen: '播放',
          operation: 'recovery');
      notifyListeners();
      return true;
    } catch (e) {
      AppLogger.instance.warn(
          '[stage=re-resolve] fail why=$why pos=$pos '
          'error=${_sanitizeReason(e.toString())}，退回旧 URL',
          screen: '播放',
          operation: 'recovery');
      return false;
    }
  }

  /// R44 中途停滞：首帧后 playing 且 buffering、位置连续
  /// [AppConfig.playStallTimeout] 不推进 → 走恢复梯子从当前
  /// 位置续播。暂停/拖动（seek 重置计时）/loading/错误/恢复中
  /// 不触发；离线文件不触发。触发后重置计时防连环。
  void _checkStall() {
    if (!active || error != null || _recovering || _opening) return;
    if (!_prepared || !_firstFrameSeenThisOpen || _userPaused) return;
    if (phase != PlayerPhase.playing || !buffering || _isFileLine) return;
    final last = _lastAdvanceAt;
    if (last == null) return;
    if (DateTime.now().difference(last) < AppConfig.playStallTimeout) return;
    _lastAdvanceAt = DateTime.now();
    AppLogger.instance.warn(
        '[stage=stall-recover] kernel=${kernel.label} '
        'pos=${position.inSeconds}s duration=${duration.inSeconds}s '
        'buffered=${buffered.inSeconds}s buffering=$buffering '
        'stall=${AppConfig.playStallTimeout.inSeconds}s',
        screen: '播放',
        operation: 'recovery');
    unawaited(_handleKernelFailure(
        '[stage=stall] 位置 ${AppConfig.playStallTimeout.inSeconds}s 不推进',
        position,
        failedKernel: kernel));
  }

  /// 续播记忆（P02）：进度统一写 Store；同一进度节流回写
  /// UserLibrary（我的·历史的断点），每 10 秒一次；无历史条目时
  /// updatePosition 不新建条目。
  void _onPosition(Duration pos) {
    if (!active) return;
    position = pos;
    // R44：位置真实推进追踪（停滞判定）+ 首帧后推进 >5s 清空
    // 恢复预算（本集已证明能播，后续故障重新给满梯子）。
    if (pos > _lastAdvancePos + const Duration(milliseconds: 300)) {
      _lastAdvancePos = pos;
      _lastAdvanceAt = DateTime.now();
    }
    if (_firstFrameSeenThisOpen &&
        pos > _progressBaseline + const Duration(seconds: 5) &&
        (_recoveryAttempts > 0 || _recoveryTriedKeys.isNotEmpty)) {
      AppLogger.instance.info(
          '[stage=recovery-budget-clear] 首帧后推进 '
          '${(pos - _progressBaseline).inSeconds}s，清预算',
          screen: '播放',
          operation: 'recovery');
      _resetRecoveryBudget('progress', silent: true);
    }
    // R54：直播不写续播进度/历史断点（无集数语义）。
    if (!isLive) {
      _store?.updateProgress(sessionKey, pos.inSeconds.toDouble());
    }
    _lastPositionSeconds = pos.inSeconds.toDouble();
    final now = DateTime.now();
    if (!isLive &&
        (_lastLibrarySync == null ||
            now.difference(_lastLibrarySync!).inSeconds >= 10)) {
      _lastLibrarySync = now;
      unawaited(
          UserLibrary.instance.updatePosition(_libraryKey, _lastPositionSeconds));
    }
    // R43 片尾自动下一集：到达标记点且标记确实在时长之内才触发
    // （标记超出本集时长时交给 completed 处理）；每集只触发一次。
    if (!isLive && !_outroTriggered && error == null) {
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
    if (duration <= Duration.zero || _completedHandled || error != null) {
      return;
    }
    if (!_prepared || kernel != PlayKernel.avplayer) return;
    final c = _av?.controller;
    if (c == null) return;
    final value = c.value;
    if (value.isPlaying || _userPaused || _recovering || _opening) return;
    if (position <= _currentStartAt + const Duration(seconds: 1)) return;
    if (position >= duration - const Duration(milliseconds: 500)) {
      _onCompleted();
    } else if (_firstFrameSeenThisOpen &&
        !value.isBuffering &&
        position < duration - AppConfig.playEarlyCompletedMargin) {
      // R44：AVPlayer 无 completed 事件，isPlaying 自行落下且距
      // 结尾尚远 = 流提前结束（EOF），交给 _onCompleted 走恢复。
      _onCompleted();
    }
  }

  void _onCompleted() {
    if (!active || _completedHandled || error != null) return;
    _completedHandled = true;
    // R44 早期 EOF：时长已知且位置距结尾超过余量、且非片尾标记
    // 触发时，是流被截断（签名过期/代理断流），不切下一集，
    // 走自动恢复从 pos-2s 续播；接近结尾才正常下一集。
    final early = duration > Duration.zero &&
        position < duration - AppConfig.playEarlyCompletedMargin &&
        !_outroTriggered;
    if (early) {
      AppLogger.instance.warn(
          '[stage=early-completed] kernel=${kernel.label} '
          'pos=${position.inSeconds}s duration=${duration.inSeconds}s '
          'buffered=${buffered.inSeconds}s hasNext=$hasNext',
          screen: '播放',
          operation: 'recovery');
      final resume = position > const Duration(seconds: 2)
          ? position - const Duration(seconds: 2)
          : Duration.zero;
      unawaited(_handleKernelFailure(
          '[stage=early-completed] 流提前结束', resume,
          failedKernel: kernel));
      return;
    }
    AppLogger.instance.info(
        '[stage=completed] kernel=${kernel.label} '
        'pos=${position.inSeconds}s duration=${duration.inSeconds}s '
        'hasNext=$hasNext',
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
    Map<String, String> props;
    try {
      props = await MpvProps.getAll(
              _mpv!.player, const <String>['video-codec', 'audio-codec'])
          .timeout(const Duration(seconds: 5));
    } on TimeoutException {
      return;
    }
    if (!active) return;
    videoCodec = props['video-codec'];
    audioCodec = props['audio-codec'];
    if (videoCodec != null || audioCodec != null) notifyListeners();
  }

  Future<void> _pollCacheSpeed() async {
    if (!active || kernel != PlayKernel.mpv || _mpv == null) return;
    if (!buffering && phase != PlayerPhase.loading) return;
    String? raw;
    try {
      raw = await MpvProps.get(_mpv!.player, 'cache-speed')
          .timeout(const Duration(seconds: 2));
    } on TimeoutException {
      return;
    }
    final value = raw == null ? null : double.tryParse(raw);
    final next = (value != null && value > 0) ? value : null;
    if (next != cacheSpeedBytesPerSec) {
      cacheSpeedBytesPerSec = next;
      notifyListeners();
    }
  }

  // ---- 控件层操作 ----

  Future<void> play() async {
    _userPaused = false;
    _lastAdvanceAt = DateTime.now();
    if (kernel == PlayKernel.mpv) {
      await _bounded('mpv-play', _mpv?.play(), AppConfig.playKernelStopTimeout);
    } else {
      await _bounded(
          'avplayer-play', _av?.play(), AppConfig.playKernelStopTimeout);
    }
  }

  Future<void> pause() async {
    _userPaused = true;
    if (kernel == PlayKernel.mpv) {
      await _bounded(
          'mpv-pause', _mpv?.pause(), AppConfig.playKernelStopTimeout);
    } else {
      await _bounded(
          'avplayer-pause', _av?.pause(), AppConfig.playKernelStopTimeout);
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
    // R44：拖动重置停滞计时与推进基线，seek 本身有界等待。
    _lastAdvanceAt = DateTime.now();
    _lastAdvancePos = clamped;
    _progressBaseline = clamped;
    notifyListeners();
    if (kernel == PlayKernel.mpv) {
      await _bounded('mpv-seek', _mpv?.seek(clamped), AppConfig.playSeekTimeout);
    } else {
      await _bounded(
          'avplayer-seek', _av?.seek(clamped), AppConfig.playSeekTimeout);
    }
  }

  Future<void> seekBy(Duration delta) => seek(position + delta);

  /// 刷新：先重新解析当前集（签名 URL 可能已过期，旧版只重走
  /// prepare 仍拿旧 URL，点重试继续黑屏），成功用新 URL、失败
  /// 退回旧 URL；再重走 prepare + open，保留位置与当前内核。
  /// R44：手动 refresh 作废在途恢复并重置恢复预算；单集/无
  /// 上下文/离线文件直接用旧 URL。恢复进行中也可点，梯子按
  /// _gen 作废后本刷新接管。
  Future<void> refresh() async {
    if (!active) return;
    final pos = position;
    final targetKernel = kernel;
    _gen++;
    _invalidateRecovery('refresh');
    _resetRecoveryBudget('refresh');
    AppLogger.instance.info(
        '[stage=refresh] kernel=${targetKernel.label} pos=${pos.inSeconds}s',
        screen: '播放',
        operation: 'playback');
    _failedFired = false;
    await _reResolveCurrent('refresh');
    if (!active) return;
    await _open(
        forcePrepare: true,
        startAtOverride: pos,
        kernelOverride: targetKernel);
  }

  /// 手动切换内核并从当前位置续播（不改默认内核偏好）。
  /// R44：作废在途恢复并重置预算；打开进行中时排队执行，
  /// 不再被 _opening/_switchingKernel 守卫吞掉。
  Future<void> switchKernel(PlayKernel target) async {
    if (!active || target == kernel) return;
    _gen++;
    _invalidateRecovery('manual-kernel-switch');
    _resetRecoveryBudget('manual-kernel-switch');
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
    // R44：换集作废在途恢复（旧集梯子不得在解析新集期间重开旧集）。
    _invalidateRecovery('switch-episode');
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
      _resetRecoveryBudget('switch-episode');
      _urlGeneration++;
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
      await _bounded(
          'mpv-rate', _mpv?.setRate(value), AppConfig.playKernelStopTimeout);
    } else {
      await _bounded('avplayer-rate', _av?.setPlaybackSpeed(value),
          AppConfig.playKernelStopTimeout);
    }
  }

  /// 硬解开关（仅 MPV）：持久化 + 立即下发 hwdec 属性。
  /// 返回属性是否下发成功，UI 据此提示（失败时下次打开仍会按
  /// 持久化值下发，见 MediaKitController.open）。
  Future<bool> setHwdec(bool value) async {
    await PlaySettings.instance.setHwdec(value);
    if (kernel != PlayKernel.mpv || _mpv == null) return false;
    try {
      return await MpvProps.set(_mpv!.player, 'hwdec', value ? 'auto' : 'no')
          .timeout(AppConfig.playKernelStopTimeout);
    } on TimeoutException {
      return false;
    }
  }

  /// 画面调节（仅 MPV）：立即下发属性，持久化由调用方松手时
  /// 经 PlaySettings.setPicture 落盘。
  Future<void> setPictureProperty(String name, int value) async {
    if (kernel != PlayKernel.mpv || _mpv == null) return;
    try {
      await MpvProps.set(_mpv!.player, name, value.toString())
          .timeout(AppConfig.playKernelStopTimeout);
    } on TimeoutException {
      AppLogger.instance.warn('[stage=mpv-prop-set-timeout] $name',
          screen: '播放', operation: 'mpv');
    }
  }

  /// 信息面板的真实流属性（仅 MPV 能取到编码/码率；AVPlayer
  /// 返回空 map，面板只显示分辨率/时长/内核/缓冲，不编造）。
  Future<Map<String, String>> streamProperties() async {
    if (kernel != PlayKernel.mpv || _mpv == null) {
      return const <String, String>{};
    }
    try {
      return await MpvProps.getAll(_mpv!.player, const <String>[
        'video-codec',
        'audio-codec',
        'video-bitrate',
        'audio-bitrate',
        'hwdec-current',
      ]).timeout(const Duration(seconds: 5));
    } on TimeoutException {
      return const <String, String>{};
    }
  }

  /// 截图（仅 MPV）：存应用沙盒 Documents，返回文件名；
  /// AVPlayer/无帧/写失败返回 null，UI 如实提示。
  /// 相册保存需额外插件，本轮不做（见 R43 说明）。
  Future<String?> screenshotToSandbox() async {
    if (kernel != PlayKernel.mpv || _mpv == null) return null;
    final bytes = await _mpv!
        .screenshot()
        .timeout(const Duration(seconds: 5), onTimeout: () => null);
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
    _sessionSeq++;
    _gen++;
    // R44：stop 作废在途恢复并复位全部状态机标志，旧会话迟到
    // 结果按 session/gen 丢弃，不污染下一会话。
    _invalidateRecovery('stop');
    _resetRecoveryBudget('stop', silent: true);
    _opening = false;
    _switchingEpisode = false;
    active = false;
    // 退出时补一次最终进度（节流窗口内没写到的部分）；直播不写。
    if (!isLive && _lastPositionSeconds > 0) {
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
    _stallTimer?.cancel();
    _stallTimer = null;
    for (final sub in _subs) {
      sub.cancel();
    }
    _subs.clear();
    // dispose 有界：控制器内部对原生 dispose 做 2s 超时竞速，
    // 这里再防同步抛错，任一步失败不阻塞会话关闭。
    try {
      _safety?.dispose();
    } catch (e) {
      AppLogger.instance.warn('[stage=safety-dispose-failed] $e',
          screen: '播放', operation: 'playback');
    }
    _safety = null;
    try {
      _mpv?.dispose();
    } catch (e) {
      AppLogger.instance.warn('[stage=mpv-dispose-failed] $e',
          screen: '播放', operation: 'playback');
    }
    _mpv = null;
    try {
      _av?.dispose();
    } catch (e) {
      AppLogger.instance.warn('[stage=avplayer-dispose-failed] $e',
          screen: '播放', operation: 'playback');
    }
    _av = null;
    videoController = null;
    _prepared = false;
    phase = PlayerPhase.idle;
    dockState = DockState.closed;
    fullscreenMounted = false;
    notifyListeners();
  }
}
