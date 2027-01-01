import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../core/channels/cat_bridge.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/play_result.dart';
import '../core/root_messenger.dart';
import '../data/store.dart';
import '../engine/python_service_source.dart';
import '../data/user_library.dart';
import 'avplayer_controller.dart';
import 'media_kit_controller.dart';
import 'mpv_props.dart';
import 'native_hls_safety.dart';
import 'play_settings.dart';
import 'play_url_guard.dart';
import 'player_controls_channel.dart';
import 'short_preload.dart';
import 'proxy_segment_monitor.dart';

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

/// R56：直播序列的一步（线路下标 + 内核 + 传输）。
/// stepLabel 明示顺序：mpv-direct →（多线路逐条直连）→
/// mpv-proxy → avplayer，日志 stage=live-transport 可查。
typedef _LiveStep = ({
  int lineIndex,
  PlayKernel kernel,
  _Transport transport,
  String stepLabel,
});

/// R77：本地（loopback）直播清单预热结果。ok=清单 200 且
/// 有可用分片/变体；hint=可读失败归类（503 暂无数据/清单
/// 格式/连不上本地服务），序列全失败时进错误层文案。
typedef _LiveProbeOutcome = ({
  bool ok,
  String? hint,
  Duration elapsed,
});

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
class PlayerSession extends ChangeNotifier with WidgetsBindingObserver {
  PlayerSession._() {
    // R70：分片 404 熔断：代理连续 5 次 bad_target 即停恢复梯子
    // （见 _onProxySegmentBreaker；计数枢纽见 proxy_segment_monitor）。
    ProxySegmentMonitor.onThresholdReached = _onProxySegmentBreaker;
  }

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

  /// R97：本地服务直播 503 等待文案（频道拉取中…已等待 X 秒）；
  /// 非等待期为 null，播放页 loading 层优先显示它。
  String? liveWaitText;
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

  /// R123：本机引擎流预热去重键（同一 URL 本会话只预热一次，
  /// 恢复梯子重试不重复预热浪费首字节等待）。
  String _prewarmedLoopbackUrl = '';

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

  // ---- R56 直播序列状态（仅 isLive；点播梯子完全不读） ----
  /// 同名多线路的全部线路（live_page 合并后传入）；单线路时
  /// 只有一条。播放自动依次试，见 _runLiveSequence。
  List<PlayResult> _liveLines = const <PlayResult>[];

  /// 当前/最近成功线路下标，恢复序列从它开始直连遍。
  int _liveLineIndex = 0;

  /// 直播序列驱动代次：refresh/stop/start/手动切内核经
  /// _invalidateRecovery 递增作废在途序列，旧序列 finally
  /// 按 token 校验不误清新序列标志。
  int _liveDriveGen = 0;
  bool _liveDriving = false;

  /// 首帧后很快又失败的连续次数（防「首帧→立刻断→重连」
  /// 无限空转）：稳定播放 >30s 后失败清零，连续 >3 次直接
  /// 给可读失败结论；手动刷新/重新点播清零。
  int _liveFlapCount = 0;
  DateTime? _liveFirstFrameAt;

  /// R77：本地清单预热给出的可读失败归类（如 503 暂无
  /// 数据+上游错误摘要）。序列全失败时 _finalizeFailure
  /// 优先用它，而不是 mpv 笼统的 Failed to open；序列
  /// 开始/成功/新会话时清空。
  String? _liveFailureHint;

  /// R77：本序列预热已确认清单正常（200+分片）的线路
  /// URL。此后步失败若是 Failed to open，归类为分片
  /// 拉取失败，与清单 503/格式问题区分。
  final Set<String> _liveProbeOkUrls = <String>{};

  // ---- R73 续轮：优先字幕 / 短剧预载状态 ----
  /// 本次打开是否已按「优先字幕」选过轨（每集/每次打开重置，
  /// 手动改选后轨道表再变也不覆盖）。
  bool _subtitlePrefApplied = false;

  /// 短剧预载：已预解析的下一集（pos + 地址 + 时刻）。切到
  /// 该集且未过期（10 分钟）时复用，省一次 play 解析。
  int _preloadedPos = -1;
  PlayResult? _preloadedResult;
  DateTime? _preloadedAt;
  bool _preloading = false;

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

  /// R77 修复（R76 真机日志定性）：旧实现把
  /// rootMessengerKey.currentContext 传给 showAppToast，
  /// 内部 ScaffoldMessenger.of(ctx) 必抛错——该 context
  /// 是 ScaffoldMessenger 元素本身，不在其
  /// _ScaffoldMessengerScope 之下（scope 是它的后代），
  /// of() 只向上找祖先。直播序列在 mpv-direct 失败日志
  /// 后紧接着 _toast('正在换传输方式…')，抛错穿透
  /// _runLiveSequence，mpv-proxy/avplayer 步永不执行，
  /// phase 卡 loading 直到用户退出（CCTV-1 失败后 4.2s、
  /// CCTV-6 失败后 9.2s 均无下一步日志，与此吻合）。
  /// 改为经 currentState 直接 showSnackBar（药丸形态与
  /// app_toast 一致：透明外层+居中深色圆角），且全程
  /// try/catch：提示失败只记 stage 日志，绝不杀播放序列。
  void _toast(String message, {bool isError = false}) {
    try {
      final messenger = rootMessengerKey.currentState;
      if (messenger == null) return;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                constraints: const BoxConstraints(maxWidth: 520),
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: const Color(0xE61C1C1E),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: isError
                        ? const Color(0x73FF6B6B)
                        : const Color(0x14FFFFFF),
                  ),
                ),
                child: Text(
                  message,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    height: 1.3,
                  ),
                ),
              ),
            ],
          ),
          backgroundColor: Colors.transparent,
          elevation: 0,
          padding: EdgeInsets.zero,
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(24, 0, 24, 92),
          duration: Duration(seconds: isError ? 3 : 2),
        ),
      );
    } catch (e) {
      AppLogger.instance.warn(
          '[stage=toast-failed] 提示显示失败（不影响播放序列）：'
          '${e.runtimeType}',
          screen: '播放',
          operation: 'playback');
    }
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
    // R56：手动操作同时作废在途直播序列（其 poll 按 token 退出）。
    _liveDriveGen++;
    _liveDriving = false;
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
    bool startDocked = false,
    bool isLive = false,
    List<PlayResult> liveLines = const <PlayResult>[],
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
    // R56：直播多线路全量保存（首条即 line）；点播恒空。
    _liveLines = isLive
        ? (liveLines.isNotEmpty ? liveLines : <PlayResult>[line])
        : const <PlayResult>[];
    _liveLineIndex = 0;
    _liveFlapCount = 0;
    _liveFirstFrameAt = null;
    _liveFailureHint = null;
    _liveProbeOkUrls.clear();
    _subtitlePrefApplied = false;
    _preloadedPos = -1;
    _preloadedResult = null;
    _preloadedAt = null;
    _preloading = false;
    // R73 续轮后台播放：开时先把音频会话设为 .playback
    // （切后台/锁屏继续出声）；关时不动作，切后台暂停由
    // didChangeAppLifecycleState 做。观察者 start 注册、
    // stop 注销（重复 addObserver 同一对象无副作用）。
    WidgetsBinding.instance.removeObserver(this);
    WidgetsBinding.instance.addObserver(this);
    if (PlaySettings.instance.backgroundPlayback) {
      unawaited(PlayerControlsChannel.setBackgroundPlayback(true));
    }
    _onPlaybackFailed = onPlaybackFailed;
    final parts = sessionKey.split('::');
    ownerKey = parts.length >= 2 ? '${parts[0]}::${parts[1]}' : sessionKey;
    // R73 续轮详情页点选集「小窗播放」：会话直接以停靠态
    // 启动，详情页顶部小窗即宿主，不 push 全屏页。
    dockState = startDocked && canDock
        ? DockState.docked
        : DockState.fullscreen;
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
    // R73 续轮优先字幕：轨道表到达/变化时尝试自动选轨
    // （每集只选一次，见 _applySubtitlePreference）。
    _subs.add(mpv.tracksStream.listen((_) {
      if (kernel != PlayKernel.mpv) return;
      _applySubtitlePreference();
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
    // R70：首帧已到，分片 404 计数清零（本集已能播，旧计数作废）。
    ProxySegmentMonitor.reset();
    if (isLive) _liveFirstFrameAt = DateTime.now();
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
      // R56：直播走专用序列（MPV 直连优先→代理→AVPlayer，
      // 多线路依次试，总预算 ~30s），不进点播 90s 恢复梯子；
      // kernelOverride 仅手动切内核时有值，表示首步优先该内核。
      if (isLive) {
        await _runLiveSequence(why: 'open', preferredKernel: kernelOverride);
        if (session != _sessionSeq || gen != _gen || !active) return;
        // 序列成功收尾与本函数 finally 之间到达的失败会挂起
        // 为 pending（_opening 仍 true），取走续跑恢复序列，
        // 不让它无人处理。
        if (error == null) {
          final pending = _takePendingFailure(_attemptSeq);
          if (pending != null) {
            await _runRecovery(
                reason: pending.reason,
                pos: pending.pos,
                failed: pending.kernel);
          }
        }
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

  /// R73 续轮：有效请求头 = 蜘蛛 headers + 浏览器 UA 设置
  /// 覆盖（设置非空时 User-Agent 一律用设置值，大小写变体
  /// 先清掉防双头）。代理 prepare 与短剧预读共用；直连时
  /// prepared.headers 即此表，MPV/AVPlayer 两路都带上。
  Map<String, String> _effectiveHeaders(PlayResult line) {
    final ua = PlaySettings.instance.browserUa;
    if (ua.isEmpty) return line.headers;
    final headers = Map<String, String>.from(line.headers)
      ..removeWhere((key, _) => key.toLowerCase() == 'user-agent');
    headers['User-Agent'] = ua;
    return headers;
  }

  /// R73 续轮优先字幕：MPV 轨道表到达后按设置自动选一次。
  /// 跟随片源不动作；关闭字幕直接选 no；中/英文优先按
  /// language/title 关键词匹配，无匹配轨保留片源默认并日志。
  /// AVPlayer 无轨道选择 API，本函数只在 MPV 内核被调。
  void _applySubtitlePreference() {
    // 未 prepared 时轨道表可能是上一集残留/空表，等打开后
    // 的轨道事件再选，避免选轨被 open 重置吞掉。
    if (_subtitlePrefApplied || isLive || !_prepared) return;
    final pref = PlaySettings.instance.preferredSubtitle;
    if (pref == 'source') return;
    final mpv = _mpv;
    if (mpv == null || kernel != PlayKernel.mpv) return;
    if (pref == 'off') {
      _subtitlePrefApplied = true;
      unawaited(mpv.setSubtitleTrack(SubtitleTrack.no()));
      AppLogger.instance.info('[stage=subtitle-pref] pref=off 已关闭字幕',
          screen: '播放', operation: 'subtitle');
      return;
    }
    final tracks = mpv.tracks.subtitle;
    if (tracks.isEmpty) return; // 轨道表未到，等下一次事件
    _subtitlePrefApplied = true;
    final keywords = pref == 'zh'
        ? const <String>['zh', 'chi', 'chinese', '中文', '简体', '繁体', '简中', '繁中']
        : const <String>['en', 'eng', 'english', '英文', '英语'];
    for (final track in tracks) {
      final label =
          '${track.language ?? ''} ${track.title ?? ''}'.toLowerCase();
      if (keywords.any(label.contains)) {
        unawaited(mpv.setSubtitleTrack(track));
        AppLogger.instance.info(
            '[stage=subtitle-pref] pref=$pref 已选字幕轨 id=${track.id}',
            screen: '播放',
            operation: 'subtitle');
        return;
      }
    }
    AppLogger.instance.info(
        '[stage=subtitle-pref] pref=$pref 无匹配字幕轨 '
        'tracks=${tracks.length}，保留片源默认',
        screen: '播放',
        operation: 'subtitle');
  }

  /// R73 续轮短剧预载：当前集不长于上限且临近结尾（剩余
  /// ≤90s 或已过半）时，静默解析下一集并预读清单+首分片
  /// 片段。下一集清单总时长超上限则丢弃预解析结果（当前集
  /// 和下一集都需短于上限，与设置行副文案一致）；非 m3u8
  /// 无法校验时长，只保留预解析地址。失败只日志，不影响
  /// 当前播放；默认关。
  void _maybeShortPreload(Duration pos) {
    final settings = PlaySettings.instance;
    if (!settings.shortPreload || isLive || _preloading) return;
    if (!hasNext || error != null || _switchingEpisode) return;
    final limit = Duration(minutes: settings.shortPreloadLimitMinutes);
    if (duration <= Duration.zero || duration > limit) return;
    final remaining = duration - pos;
    if (remaining > const Duration(seconds: 90) &&
        pos < duration ~/ 2) {
      return;
    }
    final ctx = episodeContext;
    if (ctx == null) return;
    final nextPos = currentEpisodePos + 1;
    if (_preloadedPos == nextPos && _preloadedResult != null) return;
    _preloading = true;
    final session = _sessionSeq;
    unawaited(() async {
      try {
        final result = await ctx.resolve(nextPos, silent: true);
        if (session != _sessionSeq || !active) return;
        if (result == null || result.url.isEmpty) {
          AppLogger.instance.info(
              '[stage=short-preload] nextPos=$nextPos 预解析无地址，放弃',
              screen: '播放',
              operation: 'preload');
          return;
        }
        final prefetched = await ShortPreload.prefetch(
            result, _effectiveHeaders(result));
        if (session != _sessionSeq || !active) return;
        final playlistSeconds = prefetched.playlistSeconds;
        if (playlistSeconds != null &&
            playlistSeconds > limit.inSeconds) {
          AppLogger.instance.info(
              '[stage=short-preload] nextPos=$nextPos 下一集 '
              '${playlistSeconds.round()}s 超上限 '
              '${limit.inSeconds}s，丢弃预载',
              screen: '播放',
              operation: 'preload');
          return;
        }
        _preloadedPos = nextPos;
        _preloadedResult = result;
        _preloadedAt = DateTime.now();
        AppLogger.instance.info(
            '[stage=short-preload] ready nextPos=$nextPos '
            'bytes=${prefetched.bytesWritten} '
            'playlistSeconds=${playlistSeconds?.round() ?? -1}',
            screen: '播放',
            operation: 'preload');
      } catch (e) {
        AppLogger.instance.warn(
            '[stage=short-preload-failed] nextPos=$nextPos '
            'error=${e.runtimeType}',
            screen: '播放',
            operation: 'preload');
      } finally {
        _preloading = false;
      }
    }());
  }

  /// R73 续轮后台播放：切后台/锁屏时，开 = 不暂停（音频
  /// 会话 .playback + UIBackgroundModes audio 保活）；关 =
  /// 立即暂停（不自动恢复，回前台手动点播放）。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!active) return;
    if (state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden) {
      return;
    }
    if (PlaySettings.instance.backgroundPlayback) {
      AppLogger.instance.info(
          '[stage=background-keep] 后台播放开，切后台不暂停 '
          'kernel=${kernel.label}',
          screen: '播放',
          operation: 'playback');
      return;
    }
    if (isPlaying) {
      AppLogger.instance.info(
          '[stage=background-pause] 后台播放关，切后台暂停',
          screen: '播放',
          operation: 'playback');
      unawaited(pause());
    }
  }

  /// R123：是否本机引擎流（host 为 loopback 的 http(s) 点播
  /// 地址）。源引擎在本机现拉现转，首字节慢（真机 15.5s）、
  /// MPV 直连易 Failed to open；按此特征走慢流策略（预热+
  /// 放宽首帧预算+梯子跳过直连步），不按站名写死，全类受益。
  bool _isLoopbackStream(PlayResult line) {
    if (isLive) return false;
    final uri = Uri.tryParse(line.url);
    if (uri == null) return false;
    if (uri.scheme != 'http' && uri.scheme != 'https') return false;
    const loopback = <String>{'127.0.0.1', 'localhost', '::1'};
    return loopback.contains(uri.host.toLowerCase());
  }

  /// R123：本机引擎流预热——进内核前先 Range 拉首段（256KB
  /// 封顶），把源引擎上游首拉/转流的等待吸收在预热里，内核
  /// 随后打开命中引擎缓存/已建立的上游连接，首字节明显变快。
  /// 预热失败不阻塞打开（慢流预算兜底）；只记状态/首字节
  /// 耗时/字节数，不记带参 URL。
  Future<void> _prewarmLoopbackStream(PlayResult line) async {
    if (_prewarmedLoopbackUrl == line.url) return;
    _prewarmedLoopbackUrl = line.url;
    final started = DateTime.now();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    var status = -1;
    var bytes = 0;
    var ttfbMs = -1;
    try {
      final req = await client
          .getUrl(Uri.parse(line.url))
          .timeout(const Duration(seconds: 35));
      _effectiveHeaders(line).forEach((k, v) {
        if (k.toLowerCase() != 'range') req.headers.set(k, v);
      });
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-262143');
      final resp = await req.close().timeout(const Duration(seconds: 35));
      status = resp.statusCode;
      ttfbMs = DateTime.now().difference(started).inMilliseconds;
      await for (final chunk
          in resp.timeout(const Duration(seconds: 20))) {
        bytes += chunk.length;
        if (bytes >= 262144) break;
      }
    } catch (e) {
      AppLogger.instance.warn(
          '[stage=loopback-stream-prewarm] status=$status '
          'ttfbMs=$ttfbMs bytes=$bytes '
          'elapsed=${DateTime.now().difference(started).inMilliseconds}ms '
          'error=${e.runtimeType}，继续打开走慢流预算',
          screen: '播放',
          operation: 'playback');
      client.close(force: true);
      return;
    }
    client.close(force: true);
    AppLogger.instance.info(
        '[stage=loopback-stream-prewarm] status=$status '
        'ttfbMs=$ttfbMs bytes=$bytes '
        'elapsed=${DateTime.now().difference(started).inMilliseconds}ms',
        screen: '播放',
        operation: 'playback');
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
    int? attemptSeq,
  }) async {
    // R56：直播序列预分配 seq（等待首帧/挂起失败都按它对齐，
    // 步超时放弃本尝试后，迟到结果按 seq 被取代识别丢弃）；
    // 点播不传，行为不变。
    final seq = attemptSeq ?? ++_attemptSeq;
    // R70：新尝试清零分片 404 计数（上一集的计数不带到下一集；
    // 首帧时 _markFirstFrame 也清零）。
    ProxySegmentMonitor.reset();
    final mpv = _mpv;
    final av = _av;
    final safety = _safety;
    if (mpv == null || av == null || safety == null) {
      throw '[stage=open] 内核未初始化';
    }
    bool stale() => session != _sessionSeq || gen != _gen || !active;
    // R73 续轮：每次打开重置优先字幕选轨（换集/刷新/切内核
    // 后新流轨道表到达时重新按偏好选一次）。
    _subtitlePrefApplied = false;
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
    // R56：seq 被取代 = 直播序列已放弃本步进入下一步，静默丢弃
    // （点播尝试串行执行，seq 恒为当前，不受影响）。
    if (stale() || seq != _attemptSeq) throw const _StaleOpen();
    final line = _line;
    if (line == null || line.url.isEmpty) {
      throw '[stage=prepare-empty] 播放地址为空';
    }
    // R59：进内核前统一校验 scheme/host（全播放入口的最后
    // 一道闸，含恢复重解析/换集产生的新 URL）。push:// 与
    // 非法 scheme/缺 host 立即给可读错误并停恢复阶梯——旧版
    // 非法目标喂给代理/MPV 后被高频重试（R58 日志 proxy
    // bad_target 404 + mpv-error 数百行刷屏）。push 的正路
    // 是入口处转网盘解析（push_play_sheet），到这里说明
    // 某入口漏转，错误层明示而不是黑屏转圈。
    final urlCheck = checkPlayUrl(line.url);
    if (!urlCheck.ok || line.isWebParseOnly) {
      final reason = !urlCheck.ok
          ? urlCheck.reason
          : '该线路需要网页嗅探解析，暂不支持直接播放，请换一条线路';
      AppLogger.instance.warn(
        '[stage=play-url-rejected] scheme=${urlCheck.scheme} '
        'host=${urlCheck.host} push=${urlCheck.isPush} '
        'webParse=${line.isWebParseOnly}，已停恢复阶梯',
        screen: '播放',
        operation: 'playback',
      );
      _invalidateRecovery('play-url-rejected');
      _finalizeFailure(target, reason);
      throw const _StaleOpen();
    }
    // R123：本机引擎流先预热首字节再进内核（见
    // _prewarmLoopbackStream）；预热耗时不计入首帧预算
    // （kernel-open 时刻在 _openWithKernel 内重新起算）。
    if (_isLoopbackStream(line)) {
      await _prewarmLoopbackStream(line);
      if (stale() || seq != _attemptSeq) throw const _StaleOpen();
    }
    // P03 安全链：proxy 把 m3u8/分片/KEY 改写为本地 http；
    // direct（forceDirect）跳过代理改写、直连真实地址（梯子第
    // 3 步，代理层本身坏掉时的逃生口）；file 离线文件不走代理。
    if (forcePrepare ||
        _preparedPlay == null ||
        _preparedTransport != transport) {
      try {
        final PreparedPlay result;
        if (transport == _Transport.file) {
          result = PreparedPlay(url: line.url);
        } else {
          result = await CatBridge.instance
              .prepare(line.url, _effectiveHeaders(line),
                  // R174：本机引擎流直连跳代理（见 Swift prepare
                  // loopbackDirect 注释），两内核一致。
                  forceDirect: transport == _Transport.direct ||
                      _isLoopbackStream(line),
                  // R73 续轮去 m3u8 插播广告：仅点播经代理时
                  // 过滤；直播清单不改（实时片段组不可删）。
                  stripAds: !isLive &&
                      PlaySettings.instance.stripM3u8Ads)
              // R56：直播 prepare 上限 5s（计入单步预算，防一步
              // 准备就吃掉大半总预算）；点播保持 10s。
              .timeout(Duration(seconds: isLive ? 5 : 10));
        }
        // R56：被取代的迟到 prepare 不得覆盖下一步的
        // _preparedPlay（下一步打开读的是它）。
        if (stale() || seq != _attemptSeq) throw const _StaleOpen();
        _preparedPlay = result;
      } on _StaleOpen {
        rethrow;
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
    if (stale() || seq != _attemptSeq) throw const _StaleOpen();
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
    // R56：已被直播序列下一步取代的尝试不再打开内核。
    if (seq != _attemptSeq) throw const _StaleOpen();
    kernel = targetKernel;
    _currentStartAt = startAt;
    position = startAt;
    final prepared = _preparedPlay;
    if (prepared == null) throw '[stage=prepare] 播放地址尚未准备好';
    final openStartedAt = DateTime.now();
    _kernelOpenStartedAt = openStartedAt;
    // R123：本机引擎慢流首帧预算放宽（45+30s），普通流不变。
    final slowStream = _line != null && _isLoopbackStream(_line!);
    final firstFrameBase = slowStream
        ? AppConfig.loopbackPlayFirstFrameTimeout
        : AppConfig.playFirstFrameTimeout;
    final firstFrameExtension = slowStream
        ? AppConfig.loopbackPlayFirstFrameActivityExtension
        : AppConfig.playFirstFrameActivityExtension;
    _armedAttemptSeq = seq;
    AppLogger.instance.info(
        '[stage=kernel-open] kernel=${targetKernel.label} '
        'startAt=${startAt.inSeconds}s transport=${_preparedTransport.label} '
        'proxied=${prepared.proxied} attemptSeq=$seq '
        'slowStream=$slowStream '
        'plannedBase=${firstFrameBase.inSeconds}s '
        'plannedExtended=${(firstFrameBase + firstFrameExtension).inSeconds}s',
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
        baseBudget: firstFrameBase,
        activityExtension: firstFrameExtension,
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
      final remaining =
          openStartedAt.add(firstFrameBase).difference(DateTime.now());
      await mpv
          .open(prepared, startAt: startAt)
          .timeout(remaining.isNegative ? Duration.zero : remaining,
              onTimeout: () {
        throw TimeoutException(
            '[stage=mpv-open-timeout] '
            'planned=${firstFrameBase.inSeconds}s '
            'elapsed=${DateTime.now().difference(openStartedAt).inMilliseconds}ms '
            '未完成 open');
      });
      // R56：本步已被直播序列放弃（seq 被取代）：下一步已接管
      // 内核，迟到 open 只静默返回，绝不停内核/改状态——停的
      // 会是下一步正在播的流。控制器自身 generation 亦已隔离。
      if (seq != _attemptSeq) return;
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
      await av.open(prepared,
          startAt: startAt,
          openStartedAt: openStartedAt,
          slowStream: slowStream);
      // R56：同 MPV 分支，被取代的迟到 initialize 静默返回。
      if (seq != _attemptSeq) return;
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
    // R56：直播错误层给可读归类 + 换频道/线路提示（原文
    // stage/诊断词仍在上方日志；归类不了时 _classifyLiveError
    // 带脱敏原文）。点播文案不变。
    // R77 回放增补：回放按点播进会话（isLive=false），靠
    // sessionKey 前缀 catchup::/catchup-spider:: 识别，失败
    // 文案区分「回放可能已过期/源不支持该日期」与普通点播失败。
    final isCatchup = !isLive &&
        (sessionKey.startsWith('catchup::') ||
            sessionKey.startsWith('catchup-spider::'));
    error = isLive
        ? '直播播放失败：${_liveFailureHint ?? _classifyLiveError(clean)}。'
            '换个频道/线路试试，或点重试。'
        : isCatchup
            ? '回放播放失败：回放可能已过期，或源不支持该日期。'
                '换个日期/频道试试，或点重试。（$clean）'
            : '播放失败：$clean';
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

  /// R70：分片 404 熔断（ProxySegmentMonitor 连续 5 次 bad_target
  /// 时回调）。只在当前打开尚未首帧时生效（加载/缓冲期分片拉不
  /// 到 = 本集播不出，继续重试只会空转 90s）；已首帧正常播放时
  /// 不误杀（中途零星分片失败走既有看门狗/恢复梯子）；直播不
  /// 走本熔断（直播序列另有总预算与换线逻辑）。
  /// 与 mpv-format-error 同款终端路径：停恢复梯子 + 可读失败，
  /// 不进 _runRecovery。
  void _onProxySegmentBreaker() {
    if (!active || isLive || error != null || _firstFrameSeenThisOpen) {
      return;
    }
    if (phase != PlayerPhase.loading && phase != PlayerPhase.playing) {
      return;
    }
    AppLogger.instance.warn(
        '[stage=proxy-segment-breaker] consecutiveBadTarget='
        '${ProxySegmentMonitor.consecutiveBadTarget} '
        'attemptSeq=$_attemptSeq，停恢复梯子',
        screen: '播放',
        operation: 'recovery');
    _invalidateRecovery('proxy-segment-breaker');
    _toast('分片拉取失败，请换个结果或重新解析', isError: true);
    _finalizeFailure(kernel, '分片拉取失败，请换个结果或重新解析');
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
    // R64：mpv 格式识别失败是确定性错误（vvee 盘搜实证：代理
    // 只拉回 2732 字节分享页 HTML，mpv 报 Failed to recognize
    // file format）——重试同一份 HTML 永远播不出，不进 90s
    // 恢复窗口无限缓冲，立即 finalize：_invalidateRecovery +
    // _finalizeFailure（内含停看门狗：dispose _safety、停双内核、
    // 取消恢复截止计时），phase 置 error、可读提示。只认这一
    // 类错误；正常卡顿/超时仍走恢复梯子。直播不改（直播序列
    // 另有总预算与换线逻辑）。
    // R134：HLS 线路的格式错误不算确定性——移动云盘实证：
    // 播放列表已拉回、MPV 认不出分片格式，旧逻辑直接放弃，
    // 从没试过直连与 AVPlayer（原生 HLS 大概率能播）。HLS
    // 改走恢复梯子（re-resolve→mpv-direct→另一内核），梯子
    // 耗尽才失败；非 HLS（分享页 HTML 类）保持立即失败。
    final isHlsLine =
        (_line?.url ?? '').toLowerCase().contains('.m3u8');
    if (!isLive &&
        !isHlsLine &&
        reason.toLowerCase().contains('failed to recognize file format')) {
      AppLogger.instance.warn(
          '[stage=mpv-format-error] kernel=${failed.label} '
          'reason=${_sanitizeReason(reason)}，确定性格式错误，'
          '跳过恢复梯子直接失败',
          screen: '播放',
          operation: 'recovery');
      _invalidateRecovery('mpv-format-error');
      _toast('网盘解析出的链接不是可播放文件，请换个结果或重新解析',
          isError: true);
      _finalizeFailure(
          failed, '网盘解析出的链接不是可播放文件，请换个结果或重新解析');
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

  /// R56 直播专用播放序列（点播梯子不走这里）。
  ///
  /// 证据与诊断：R54 虎牙频道经本地 Swift 代理拉 ottiptv.cc
  /// 多次 502 err=-1022/-1200，偶有首帧成功。Info.plist 已
  /// NSAllowsArbitraryLoads=true，ATS 不是病因、改 ATS 修不
  /// 了；-1200 是 TLS/证书类错误、-1022 是安全连接被拒，
  /// 都发生在 URLSession 代理这一跳（代理上游拉流失败回
  /// 502）。故直播优先 MPV 直连：mpv/ffmpeg 自有网络栈绕开
  /// URLSession 代理，频道 headers 经 prepare(forceDirect)
  /// 原样透传到 Media httpHeaders；直连失败再试 MPV 代理
  /// （代理能注入头/改写分片，某些源只认它），最后 AVPlayer
  /// 代理兜底。
  ///
  /// 顺序与预算（总 ~30s 给结论，不空转 90s 梯子）：
  /// - 单线路：mpv-direct → mpv-proxy → avplayer，每步等
  ///   首帧上限 ~10s（stop/prepare/open 耗时都计入）；
  /// - 多线路：先逐条 mpv-direct（每条上限按 18s/条数收，
  ///   3~8s），全失败再对当前/首条线路试 mpv-proxy、
  ///   avplayer——不做线路×传输全组合，避免组合爆炸；
  ///   一次序列最多试 6 条线路，超出日志明示跳过；
  /// - 手动切内核（preferredKernel=avplayer）时 AV 步提前
  ///   到首位，其余顺序不变，失败仍自动续试；
  /// - rtmp/rtsp 只走 MPV 直连（代理/AV 不支持，跳过明示）；
  ///   AV 格式判定不适合时跳过 AV 步（复用点播判定）。
  /// 成功判据是首帧（位置真实推进），不是 open 返回；步
  /// 超时放弃的尝试迟到结果按 seq 隔离丢弃。有限 duration
  /// 的 MV 类频道首帧判据与直播一致，不因时长有限误判。
  Future<void> _runLiveSequence({
    required String why,
    PlayKernel? preferredKernel,
    String? initialReason,
  }) async {
    if (!active || error != null) return;
    if (_liveDriving) {
      AppLogger.instance.info(
          '[stage=live-transport-busy] 直播序列进行中，忽略并发进入 why=$why',
          screen: '播放',
          operation: 'live');
      return;
    }
    final session = _sessionSeq;
    final gen = _gen;
    final token = ++_liveDriveGen;
    bool stale() =>
        token != _liveDriveGen ||
        session != _sessionSeq ||
        gen != _gen ||
        !active;
    _liveDriving = true;
    _recovering = true;
    _switchingKernel = true;
    final sequenceStart = DateTime.now();
    const totalBudget = Duration(seconds: 30);
    // R77：本地清单预热耗时不吃步预算——预热后 deadline
    // 顺延同等时长（总墙钟封顶 75s），步序/单步 cap 不变。
    var deadline = sequenceStart.add(totalBudget);
    _liveFailureHint = null;
    _liveProbeOkUrls.clear();
    final probedUrls = <String>{};
    // 借用恢复记账字段给 _finalizeFailure 日志（attempts/
    // tried/windowElapsed 语义一致），首帧后推进 >5s 由
    // _onPosition 既有逻辑清空。
    _recoveryWindowStart = sequenceStart;
    _recoveryAttempts = 0;
    _recoveryTriedLabels.clear();
    var lastReason = initialReason ?? '[stage=live] 无可用线路';
    var lastKernel = kernel;
    var toasted = false;
    try {
      final allLines = _liveLines.isNotEmpty
          ? _liveLines
          : (_line == null ? const <PlayResult>[] : <PlayResult>[_line!]);
      if (allLines.isEmpty || allLines.every((l) => l.url.isEmpty)) {
        _finalizeFailure(
            PlayKernel.mpv, '[stage=prepare-empty] 播放地址为空');
        return;
      }
      final lines = allLines.take(6).toList();
      if (allLines.length > lines.length) {
        AppLogger.instance.warn(
            '[stage=live-transport] 线路共 ${allLines.length} 条，'
            '本次序列只试前 ${lines.length} 条（总预算 ${totalBudget.inSeconds}s）',
            screen: '播放',
            operation: 'live');
      }
      final steps = _buildLiveSteps(lines, preferredKernel);
      AppLogger.instance.info(
          '[stage=live-transport] why=$why lines=${lines.length} '
          'steps=${steps.map((s) => 'L${s.lineIndex + 1}:${s.stepLabel}').join('>')} '
          'totalBudget=${totalBudget.inSeconds}s',
          screen: '播放',
          operation: 'live');
      for (var stepPos = 0; stepPos < steps.length; stepPos++) {
        if (stale() || error != null) return;
        final step = steps[stepPos];
        final line = lines[step.lineIndex];
        final scheme = Uri.tryParse(line.url)?.scheme.toLowerCase() ?? '';
        final isHttp = scheme == 'http' || scheme == 'https';
        if (!isHttp && step.transport != _Transport.direct) {
          AppLogger.instance.info(
              '[stage=live-transport-skip] step=${step.stepLabel} '
              'line=${step.lineIndex + 1}/${lines.length} scheme=$scheme '
              '非 http(s)，代理/AV 不支持，跳过',
              screen: '播放',
              operation: 'live');
          continue;
        }
        _line = line;
        _liveLineIndex = step.lineIndex;
        if (step.kernel == PlayKernel.avplayer &&
            !_avSuitabilityAllows(PlayKernel.avplayer)) {
          AppLogger.instance.info(
              '[stage=live-transport-skip] step=avplayer '
              'line=${step.lineIndex + 1}/${lines.length} 格式不适合 AVPlayer，跳过',
              screen: '播放',
              operation: 'live');
          continue;
        }
        // R77：本地（loopback）清单先预热再进内核。服务型
        // PY 源首拉在请求线程内同步拉上游，失败回 503
        // 纯文本——mpv 撞 503 直接 Failed to open 且不重试
        // 清单（R76 实证 300~400ms 快速失败，失败 URL host
        // =127.0.0.1 即清单本身，非 CDN 分片）。预热 GET
        // 吸收首拉耗时/503 重试，清单就绪后 mpv 再打开
        // 即命中源内缓存。普通远程直播/m3u 不预热，行为
        // 与旧版完全一致。每条线路每序列只预热一次。
        if (_isLoopbackPlaylist(line) && !probedUrls.contains(line.url)) {
          probedUrls.add(line.url);
          final probe = await _probeLoopbackLivePlaylist(line, stale);
          if (stale() || error != null) return;
          final extended = deadline.add(probe.elapsed);
          final wallCap = sequenceStart.add(const Duration(seconds: 105));
          deadline = extended.isAfter(wallCap) ? wallCap : extended;
          if (probe.ok) {
            _liveProbeOkUrls.add(line.url);
          } else if (probe.hint != null) {
            _liveFailureHint ??= probe.hint;
          }
          if (!probe.ok) {
            // R94：本机服务源清单失败时收源自身日志+/diag，
            // 定位设备注册/上游失败（限频在管理器内）。
            unawaited(PythonServiceSource.instance
                .dumpDiagnostics(reason: 'playlist-probe-failed'));
          }
          AppLogger.instance.info(
              '[stage=live-playlist-probe-done] ok=${probe.ok} '
              'elapsed=${probe.elapsed.inMilliseconds}ms '
              'step=${step.stepLabel} 继续步序',
              screen: '播放',
              operation: 'live');
        }
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          lastReason =
              '[stage=live-deadline] 直播总预算 ${totalBudget.inSeconds}s 已用完';
          break;
        }
        final cap = _liveStepCap(step, lines.length, remaining);
        _recoveryAttempts++;
        _recoveryTriedLabels
            .add('L${step.lineIndex + 1}:${step.stepLabel}');
        AppLogger.instance.info(
            '[stage=live-transport] step=${step.stepLabel} '
            'line=${step.lineIndex + 1}/${lines.length} '
            'kernel=${step.kernel.label} transport=${step.transport.label} '
            'host=${Uri.tryParse(line.url)?.host ?? '?'} '
            'cap=${cap.inMilliseconds}ms '
            'remaining=${remaining.inMilliseconds}ms '
            'headerKeys=${line.headers.keys.join(',')}',
            screen: '播放',
            operation: 'live');
        _preparedPlay = null;
        _urlGeneration++;
        _prepared = false;
        phase = PlayerPhase.loading;
        notifyListeners();
        final seq = ++_attemptSeq;
        final attemptStart = DateTime.now();
        final attemptDeadline = attemptStart.add(cap);
        Object? attemptError;
        var stepDecided = false;
        final attemptFuture = _attemptOpen(
          target: step.kernel,
          startAt: Duration.zero,
          transport: step.transport,
          forcePrepare: true,
          session: session,
          gen: gen,
          attemptSeq: seq,
        );
        // 迟到结果必须有 handler 兜底，否则步超时放弃后
        // open 的迟到抛错会成 unhandled async error。
        unawaited(attemptFuture.then((_) {
          if (stepDecided) {
            AppLogger.instance.info(
                '[stage=live-attempt-late] step=${step.stepLabel} '
                'line=${step.lineIndex + 1} 迟到 open 返回，已丢弃',
                screen: '播放',
                operation: 'live');
          }
        }, onError: (Object e) {
          attemptError = e;
          if (stepDecided) {
            AppLogger.instance.info(
                '[stage=live-attempt-late] step=${step.stepLabel} '
                'line=${step.lineIndex + 1} 迟到 open 失败，已丢弃：'
                '${_sanitizeReason(e.toString())}',
                screen: '播放',
                operation: 'live');
          }
        }));
        String? failure;
        while (true) {
          if (stale() || error != null) return;
          final pending = _takePendingFailure(seq);
          if (pending != null) {
            failure = pending.reason;
            lastKernel = pending.kernel;
            break;
          }
          if (_firstFrameSeenThisOpen && _armedAttemptSeq == seq) {
            break;
          }
          final err = attemptError;
          if (err != null) {
            if (err is _StaleOpen) return;
            failure = err.toString();
            lastKernel = step.kernel;
            break;
          }
          if (!DateTime.now().isBefore(attemptDeadline)) {
            failure = '[stage=live-step-timeout] step=${step.stepLabel} '
                'line=${step.lineIndex + 1} ${cap.inSeconds}s 无首帧 '
                'host=${Uri.tryParse(line.url)?.host ?? '?'}';
            lastKernel = step.kernel;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        stepDecided = true;
        if (failure == null) {
          _liveFailureHint = null;
          // 首帧已确认即视为打开成功：open future 可能迟于
          // 首帧返回（甚至迟到超时抛错），不能让 _prepared/
          // phase 卡在 loading；迟到结果由上方 handler 兜底。
          _prepared = true;
          if (error == null) phase = PlayerPhase.playing;
          notifyListeners();
          AppLogger.instance.info(
              '[stage=live-transport-ok] step=${step.stepLabel} '
              'line=${step.lineIndex + 1}/${lines.length} '
              'elapsed=${DateTime.now().difference(sequenceStart).inMilliseconds}ms '
              'duration=${duration.inMilliseconds}ms',
              screen: '播放',
              operation: 'live');
          return;
        }
        // R77：预热已确认清单正常时，Failed to open 只可能
        // 是分片/流拉取失败，单独归类，不与清单 503 混谈。
        lastReason = (_liveProbeOkUrls.contains(line.url) &&
                failure.toLowerCase().contains('failed to open'))
            ? '[stage=live-segment-failed] 清单已确认正常，'
                '分片拉取失败：$failure'
            : failure;
        AppLogger.instance.warn(
            '[stage=live-transport-failed] step=${step.stepLabel} '
            'line=${step.lineIndex + 1}/${lines.length} '
            'elapsed=${DateTime.now().difference(attemptStart).inMilliseconds}ms '
            'classified=${_classifyLiveError(_sanitizeReason(lastReason))} '
            'reason=${_sanitizeReason(lastReason)}',
            screen: '播放',
            operation: 'live');
        // R77：失败后立即推进下一步（poll 200ms 内已取走
        // pending 失败，不等 watchdog、不被 recovery 挂起
        // 堵住）；advance 日志明示推进，toast 已改永不抛错。
        if (stepPos < steps.length - 1) {
          AppLogger.instance.info(
              '[stage=live-transport-advance] from=${step.stepLabel} '
              'next=${steps[stepPos + 1].stepLabel} 立即推进',
              screen: '播放',
              operation: 'live');
          if (!toasted) {
            toasted = true;
            _toast(lines.length > 1 ? '直播连接失败，正在换线路…' : '直播连接失败，正在换传输方式…');
          }
        }
      }
      if (stale() || error != null) return;
      _finalizeFailure(lastKernel, lastReason);
    } catch (e) {
      // R77：序列内任何未预期抛错（旧版 toast 抛错即此类）
      // 都给可读结论，绝不静默死在 loading 黑屏。
      if (!stale() && error == null) {
        AppLogger.instance.warn(
            '[stage=live-transport-error] 直播序列异常：'
            '${_sanitizeReason(e.toString())}',
            screen: '播放',
            operation: 'live');
        _finalizeFailure(
            kernel, '[stage=live-transport-error] ${_sanitizeReason(e.toString())}');
      }
    } finally {
      if (token == _liveDriveGen) {
        _liveDriving = false;
        _recovering = false;
        _switchingKernel = false;
      }
    }
  }

  /// R56：直播步序构建。直连遍从当前/最近成功线路开始，
  /// 其余线路按原序；代理/AV 只试当前线路（防组合爆炸）。
  List<_LiveStep> _buildLiveSteps(
      List<PlayResult> lines, PlayKernel? preferredKernel) {
    final current = _liveLineIndex.clamp(0, lines.length - 1).toInt();
    final directOrder = <int>[
      current,
      for (var i = 0; i < lines.length; i++)
        if (i != current) i,
    ];
    final directSteps = <_LiveStep>[
      for (final i in directOrder)
        (
          lineIndex: i,
          kernel: PlayKernel.mpv,
          transport: _Transport.direct,
          stepLabel: 'mpv-direct',
        ),
    ];
    final proxyStep = (
      lineIndex: current,
      kernel: PlayKernel.mpv,
      transport: _Transport.proxy,
      stepLabel: 'mpv-proxy',
    );
    final avStep = (
      lineIndex: current,
      kernel: PlayKernel.avplayer,
      transport: _Transport.proxy,
      stepLabel: 'avplayer',
    );
    if (preferredKernel == PlayKernel.avplayer) {
      return <_LiveStep>[avStep, ...directSteps, proxyStep];
    }
    return <_LiveStep>[...directSteps, proxyStep, avStep];
  }

  /// R56：单步等首帧上限。单线路每步 10s；多线路直连每条
  /// 按 18s/条数收（3~8s）给代理/AV 留预算；直连步预留
  /// 10s、代理步预留 5s 给后续步，剩余不足时吃预留也不
  /// 跳步（总截止仍由序列 deadline 兜底）。
  Duration _liveStepCap(_LiveStep step, int lineCount, Duration remaining) {
    final int baseMs;
    if (step.stepLabel == 'mpv-direct' && lineCount > 1) {
      baseMs = (18000 ~/ lineCount).clamp(3000, 8000).toInt();
    } else {
      baseMs = 10000;
    }
    final reserveMs = switch (step.stepLabel) {
      'mpv-direct' => 10000,
      'mpv-proxy' => 5000,
      _ => 0,
    };
    var capMs = baseMs;
    final remainingMs = remaining.inMilliseconds;
    if (capMs > remainingMs - reserveMs) capMs = remainingMs - reserveMs;
    if (capMs < 2500) {
      capMs = baseMs < remainingMs ? baseMs : remainingMs;
    }
    return Duration(milliseconds: capMs);
  }

  /// R77：是否本地服务清单（loopback http(s) + .m3u8/.m3u）。
  /// 只有这类线路走预热——服务型 PY 源的频道清单即此形态；
  /// 远程直播源不预热，避免多一跳请求改变既有行为/时序。
  bool _isLoopbackPlaylist(PlayResult line) {
    final uri = Uri.tryParse(line.url);
    if (uri == null) return false;
    if (uri.scheme != 'http' && uri.scheme != 'https') return false;
    const loopback = <String>{'127.0.0.1', 'localhost', '::1'};
    if (!loopback.contains(uri.host.toLowerCase())) return false;
    final path = uri.path.toLowerCase();
    return path.endsWith('.m3u8') || path.endsWith('.m3u');
  }

  /// R77：本地频道清单预热/诊断（点播进内核前）。
  ///
  /// 源形态（ysp-live.py 静态推断）：GET /<slug>.m3u8 时
  /// ensure_channel 在请求线程内同步首拉上游（JCE POST+
  /// 清单 GET，或 bkliveinfo+清单），成功回 200
  /// application/vnd.apple.mpegurl：滑动窗口清单（最近
  /// 15 片、绝对 CDN 分片 URL、无 #EXT-X-ENDLIST、带
  /// MEDIA-SEQUENCE/PROGRAM-DATE-TIME），后台每 10s 刷新；
  /// 失败回 503 纯文本「频道 X 暂无数据 (上游错误), 请
  /// 稍后重试」，无 Retry-After。并发首拉时后到请求因
  /// _starting 直接吃 503。mpv 撞 503 即 Failed to open
  /// 且不重试清单，故预热在此吸收：单次 GET 上限 20s
  /// （容同步首拉），503/网络错误按 Retry-After（有则
  /// 用，封顶 5s）或 1.5/3/5s 退避重试，总预算 30s，
  /// 期间 toast「频道准备中」。预热成功后源内已有缓存
  /// 分片+刷新线程，mpv 打开即 200。预热全失败仍继续
  /// 步序（proxy/av 不被堵），hint 进最终错误文案。
  /// 诊断日志只记状态码/字节/Content-Type/首行/分片
  /// 形态计数与分片 host，绝不记签名 URL；503 正文的
  /// 上游错误摘要脱敏截断后记 errSnippet（定位上游
  /// 为何拉不到的关键证据）。
  Future<_LiveProbeOutcome> _probeLoopbackLivePlaylist(
      PlayResult line, bool Function() stale) async {
    final started = DateTime.now();
    final uri = Uri.parse(line.url);
    // R97：本地服务 503 等待总计约 60 秒——源换台防抖 10 秒
    // 后才升码率拉高码率（cctv1 约 20 秒成功），旧 4 次约
    // 11 秒放弃会弹错误框打断源后台拉取。间隔 2/2/3/3/5 循环（R100 收紧，更早发现就绪）。
    const maxAttempts = 40;
    final probeDeadline = started.add(const Duration(seconds: 60));
    String? hint;
    var toasted = false;
    var finished = false;
    // 首拉同步阻塞（上游慢）超 3s 先给「频道准备中」，
    // 不让用户对着转圈猜；预热已结束则不弹。
    unawaited(Future<void>.delayed(const Duration(seconds: 3), () {
      if (!finished && !toasted && !stale()) {
        toasted = true;
        _toast('频道准备中，正在等待上游数据…');
      }
    }));
    // R97：等待文案每秒刷新（已等待 X 秒），结束/取消即清。
    final waitTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (finished || stale()) return;
      final waited = DateTime.now().difference(started).inSeconds;
      if (waited >= 1) {
        liveWaitText = '频道拉取中…已等待 $waited 秒';
        phase = PlayerPhase.loading;
        notifyListeners();
      }
    });
    try {
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      if (stale()) break;
      final remaining = probeDeadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      final attemptTimeout = remaining > const Duration(seconds: 20)
          ? const Duration(seconds: 20)
          : remaining;
      final attemptStart = DateTime.now();
      final result =
          await _fetchLivePlaylistOnce(uri, line, attemptTimeout);
      final status = result.status;
      final body = result.body;
      // 清单形态统计（只计数/host，不记完整分片 URL）。
      var firstLine = '';
      var segCount = 0;
      var absCount = 0;
      var relCount = 0;
      var variantCount = 0;
      var hasEndlist = false;
      final segHosts = <String>{};
      for (final raw in body.split('\n')) {
        final text = raw.trim();
        if (text.isEmpty) continue;
        if (firstLine.isEmpty) firstLine = text;
        if (text.startsWith('#EXT-X-STREAM-INF')) variantCount++;
        if (text.startsWith('#EXT-X-ENDLIST')) hasEndlist = true;
        if (text.startsWith('#')) continue;
        segCount++;
        if (text.startsWith('http://') || text.startsWith('https://')) {
          absCount++;
          final host = Uri.tryParse(text)?.host ?? '';
          if (host.isNotEmpty && segHosts.length < 3) segHosts.add(host);
        } else {
          relCount++;
        }
      }
      final isPlaylist = firstLine.startsWith('#EXTM3U');
      final ok = status == 200 &&
          isPlaylist &&
          (segCount > 0 || variantCount > 0);
      // 503 正文上游错误摘要：取括号内内容，脱敏截断。
      var errSnippet = '';
      if (status != 200 && body.isNotEmpty) {
        final match = RegExp(r'\(([^)]*)\)').firstMatch(body);
        errSnippet = _sanitizeReason(match?.group(1) ?? body);
        if (errSnippet.length > 100) {
          errSnippet = '${errSnippet.substring(0, 97)}…';
        }
      }
      AppLogger.instance.info(
          '[stage=live-playlist-probe] attempt=$attempt/$maxAttempts '
          'host=${uri.host} status=${status ?? 'net-error'} '
          'bytes=${body.length} ctype=${result.contentType ?? '-'} '
          'firstLine=${isPlaylist ? '#EXTM3U' : _sanitizeReason(firstLine.length > 40 ? firstLine.substring(0, 40) : firstLine)} '
          'segs=$segCount abs=$absCount rel=$relCount '
          'variants=$variantCount endlist=$hasEndlist '
          'segHosts=${segHosts.join(',')} '
          'elapsed=${DateTime.now().difference(attemptStart).inMilliseconds}ms'
          '${errSnippet.isEmpty ? '' : ' errSnippet=$errSnippet'}'
          '${result.error == null ? '' : ' error=${result.error}'}',
          screen: '播放',
          operation: 'live');
      if (ok) {
        finished = true;
        liveWaitText = null;
        AppLogger.instance.info(
            '[stage=live-wait] result=ok '
            'waited=${DateTime.now().difference(started).inSeconds}s '
            'attempt=$attempt host=${uri.host}',
            screen: '播放',
            operation: 'live');
        return (
          ok: true,
          hint: null,
          elapsed: DateTime.now().difference(started),
        );
      }
      // 失败归类 + 是否重试。
      final bool retryable;
      Duration delay;
      if (status == 503) {
        hint = '频道暂无数据（503，上游拉取中或已失效'
            '${errSnippet.isEmpty ? '' : '：$errSnippet'}）';
        retryable = true;
        final retryAfter = result.retryAfterSeconds;
        delay = retryAfter != null
            ? Duration(seconds: retryAfter.clamp(1, 5).toInt())
            // R127：503 是源在后台拉取，800ms 轮询更早发现就绪
            // （旧 2/2/3/3/5s 退避白等数秒，真机 CCTV-1 等 14s）。
            : const Duration(milliseconds: 800);
      } else if (status == 404) {
        hint = '频道地址不存在（404），本地服务无此频道';
        retryable = false;
        delay = Duration.zero;
      } else if (status == 200) {
        hint = '频道清单格式异常（${isPlaylist ? '无可用分片' : '首行非 #EXTM3U'}），源暂不可播';
        retryable = attempt < 2;
        delay = const Duration(seconds: 2);
      } else if (status == null) {
        hint = '连不上本地频道服务（${result.error ?? '网络错误'}）';
        retryable = true;
        delay = Duration(seconds: const <int>[2, 2, 3, 3, 5][(attempt - 1) % 5]);
      } else {
        hint = '频道清单请求失败（HTTP $status）'
            '${errSnippet.isEmpty ? '' : '：$errSnippet'}';
        retryable = status >= 500;
        delay = const Duration(seconds: 2);
      }
      if (!retryable || attempt >= maxAttempts || stale()) break;
      if (!toasted) {
        toasted = true;
        _toast('频道准备中，正在等待上游数据…');
      }
      AppLogger.instance.info(
          '[stage=live-wait] waiting '
          'waited=${DateTime.now().difference(started).inSeconds}s '
          'status=${status ?? 'net-error'} host=${uri.host}',
          screen: '播放',
          operation: 'live');
      AppLogger.instance.info(
          '[stage=live-playlist-probe-retry] attempt=$attempt '
          'status=${status ?? 'net-error'} '
          'delayMs=${delay.inMilliseconds} 后重试预热',
          screen: '播放',
          operation: 'live');
      final untilDeadline = probeDeadline.difference(DateTime.now());
      if (untilDeadline <= Duration.zero) break;
      // R97：分片等待，返回/换台/关闭（stale）立即停。
      var waitLeft = delay > untilDeadline ? untilDeadline : delay;
      while (waitLeft > Duration.zero && !stale()) {
        final chunk = waitLeft > const Duration(milliseconds: 250)
            ? const Duration(milliseconds: 250)
            : waitLeft;
        await Future<void>.delayed(chunk);
        waitLeft -= chunk;
      }
    }
    } finally {
      waitTimer.cancel();
      liveWaitText = null;
    }
    finished = true;
    AppLogger.instance.info(
        '[stage=live-wait] result=${stale() ? 'cancelled' : 'timeout'} '
        'waited=${DateTime.now().difference(started).inSeconds}s '
        'host=${uri.host}',
        screen: '播放',
        operation: 'live');
    return (
      ok: false,
      hint: hint,
      elapsed: DateTime.now().difference(started),
    );
  }

  /// R77：预热单次 GET（整体超时封顶，响应体封顶 512KB
  /// 防异常大清单；请求头用线路有效头，与内核打开一致）。
  Future<
      ({
        int? status,
        String body,
        String? contentType,
        int? retryAfterSeconds,
        String? error,
      })> _fetchLivePlaylistOnce(
      Uri uri, PlayResult line, Duration timeout) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      return await (() async {
        final request = await client.getUrl(uri);
        _effectiveHeaders(line).forEach((key, value) {
          final lower = key.toLowerCase();
          if (lower == 'host' || lower == 'content-length') return;
          request.headers.set(key, value);
        });
        request.headers.set(HttpHeaders.acceptHeader,
            'application/vnd.apple.mpegurl,*/*');
        final response = await request.close();
        final bytes = <int>[];
        await for (final chunk in response) {
          bytes.addAll(chunk);
          if (bytes.length > 512 * 1024) break;
        }
        final retryAfter =
            int.tryParse(response.headers.value('retry-after') ?? '');
        return (
          status: response.statusCode,
          body: utf8.decode(bytes, allowMalformed: true),
          contentType: response.headers.contentType?.mimeType,
          retryAfterSeconds: retryAfter,
          error: null,
        );
      })()
          .timeout(timeout);
    } on TimeoutException {
      return (
        status: null,
        body: '',
        contentType: null,
        retryAfterSeconds: null,
        error: 'timeout ${timeout.inSeconds}s',
      );
    } catch (e) {
      return (
        status: null,
        body: '',
        contentType: null,
        retryAfterSeconds: null,
        error: '${e.runtimeType}: ${_sanitizeReason(e.toString())}',
      );
    } finally {
      client.close(force: true);
    }
  }

  /// R56：直播失败原因归类为可读中文（输入须已脱敏）。
  /// 归类不了诚实带原文，绝不编造原因。-1022/-1200 见
  /// _runLiveSequence 诊断注释：ATS 已放行，不归因 ATS。
  String _classifyLiveError(String reason) {
    final text = reason.toLowerCase();
    bool has(String pattern) => RegExp(pattern).hasMatch(text);
    if (has(r'\b502\b') || text.contains('bad gateway')) {
      return '源站网关错误（502），这条线路暂时拉不到流';
    }
    if (text.contains('-1200') ||
        text.contains('ssl') ||
        text.contains('certificate') ||
        text.contains('tls')) {
      return '证书/SSL 校验失败，源站安全连接异常';
    }
    if (text.contains('-1022')) {
      return '安全连接被系统拒绝（-1022），源站可能要求 HTTPS 或证书异常';
    }
    if (has(r'\b403\b') || has(r'\b401\b')) {
      return '源站拒绝访问（403/401），可能有防盗链或需要特定请求头';
    }
    if (has(r'\b404\b')) return '流地址不存在（404），频道地址可能已失效';
    // R75：服务型 PY 直播源频道暂无数据回 503（脚本上游
    // 拉取中/失效），与普通 5xx 区分给可读提示；直播序列
    // 已依次试完直连/代理/AV，结论即稍后重试或换频道。
    if (has(r'\b503\b')) {
      return '频道暂无数据（503），上游拉取中或已失效，稍后重试或换个频道';
    }
    if (has(r'\b50[0-9]\b')) return '源站服务器错误（5xx），稍后再试';
    if (text.contains('-1003') ||
        text.contains('dns') ||
        text.contains('host') && text.contains('not found')) {
      return '域名解析失败，源站地址可能已失效';
    }
    if (text.contains('-1009') || text.contains('offline')) {
      return '网络未连接';
    }
    if (text.contains('-1004') ||
        text.contains('-1005') ||
        text.contains('connection refused') ||
        text.contains('connection reset')) {
      return '连不上源站（连接被拒/被重置）';
    }
    if (text.contains('timeout') ||
        text.contains('超时') ||
        text.contains('-1001') ||
        text.contains('无首帧')) {
      return '连接超时，源站无响应或太慢';
    }
    if (text.contains('early-completed') || text.contains('stall')) {
      return '直播流中断';
    }
    // R77：预热确认清单正常后的失败 = 分片层问题，与
    // 清单 503/格式异常分开给文案。
    if (text.contains('live-segment-failed') ||
        text.contains('分片拉取失败')) {
      return '清单正常，但分片拉取失败（CDN 拒绝或地址过期）';
    }
    if (text.contains('清单格式异常') || text.contains('无可用分片')) {
      return '频道清单格式异常（无可用分片），源暂不可播';
    }
    if (text.contains('failed to open')) {
      return '打不开流地址（源站拒绝或地址失效）';
    }
    if (text.contains('prepare')) return '播放地址准备失败';
    return '未能识别的错误：$reason';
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
    // R56：直播失败不进点播 90s 梯子，改跑直播序列
    // （直连优先、多线路依次试、总 ~30s）。首帧后很快又
    // 断的连续抖动有上限，防重连空转；稳定播 >30s 清零。
    if (isLive) {
      final firstFrameAt = _liveFirstFrameAt;
      if (firstFrameAt != null &&
          DateTime.now().difference(firstFrameAt) >
              const Duration(seconds: 30)) {
        _liveFlapCount = 0;
      }
      _liveFlapCount++;
      AppLogger.instance.warn(
          '[stage=live-recovery] flap=$_liveFlapCount/3 '
          'reason=${_sanitizeReason(reason)}',
          screen: '播放',
          operation: 'live');
      if (_liveFlapCount > 3) {
        _finalizeFailure(failed, reason);
        return;
      }
      await _runLiveSequence(why: 'recovery', initialReason: reason);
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
          _finalizeFailure(
              failedKernel,
              lastReason
                      .toLowerCase()
                      .contains('failed to recognize file format')
                  ? '网盘解析出的链接不是可播放文件（已试直连/另一内核），请换个结果或重新解析'
                  : lastReason);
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
      // R123：本机引擎流跳过 MPV 直连步——直连与代理打的是
      // 同一个本机地址，直连缺代理的 Range 转发/头注入易
      // Failed to open，白浪费一轮首字节等待；代理步已覆盖。
      if ((current == PlayKernel.mpv || autoSwitch) &&
          !(_line != null && _isLoopbackStream(_line!)))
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
    // R56：有限 duration 的 MV 类直播频道接近结尾时缓冲
    // 不是停滞故障，不触发恢复（播完走 completed 正常收尾）。
    if (isLive &&
        duration > Duration.zero &&
        position >= duration - AppConfig.playEarlyCompletedMargin) {
      return;
    }
    final last = _lastAdvanceAt;
    if (last == null) return;
    // R56：直播停滞判定缩到 10s（点播保持配置值），随后
    // 进直播序列快速重连，不再 20s+90s 空转。
    final stallTimeout =
        isLive ? const Duration(seconds: 10) : AppConfig.playStallTimeout;
    if (DateTime.now().difference(last) < stallTimeout) return;
    _lastAdvanceAt = DateTime.now();
    AppLogger.instance.warn(
        '[stage=stall-recover] kernel=${kernel.label} '
        'pos=${position.inSeconds}s duration=${duration.inSeconds}s '
        'buffered=${buffered.inSeconds}s buffering=$buffering '
        'stall=${stallTimeout.inSeconds}s',
        screen: '播放',
        operation: 'recovery');
    unawaited(_handleKernelFailure(
        '[stage=stall] 位置 ${stallTimeout.inSeconds}s 不推进',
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
    // R73 续轮短剧预载触发点（内部有全部守卫，默认关时
    // 一行判断即返回）。
    _maybeShortPreload(pos);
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
    // R56：有限 duration 的 MV 类直播频道播到接近结尾是
    // 正常播完（暂停收尾），绝不因时长有限误判失败/进恢复；
    // 只有距结尾尚远的提前结束（下方 early）才算断流重连。
    if (isLive &&
        duration > Duration.zero &&
        position >= duration - AppConfig.playEarlyCompletedMargin) {
      AppLogger.instance.info(
          '[stage=live-completed-finite] kernel=${kernel.label} '
          'pos=${position.inSeconds}s duration=${duration.inSeconds}s '
          '有限时长频道正常播完',
          screen: '播放',
          operation: 'playback');
      phase = PlayerPhase.paused;
      notifyListeners();
      return;
    }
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
    // R56：直播刷新 = 从直连首步重跑序列（不保位、不保
    // 当前内核、无集数可重新解析），抖动计数清零。
    if (isLive) {
      _liveFlapCount = 0;
      await _open(forcePrepare: true);
      return;
    }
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
    // R56：直播手动切内核 = 序列首步优先该内核（AV 步
    // 提前），失败仍自动续试其余步；不保位。
    if (isLive) _liveFlapCount = 0;
    await _open(
        startAtOverride: isLive ? Duration.zero : position,
        kernelOverride: target);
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
      // R73 续轮短剧预载复用：预解析地址未过期（10 分钟）
      // 直接用，省一次 play 解析；用后即清，防签名过期复用。
      PlayResult? result;
      if (_preloadedPos == pos &&
          _preloadedResult != null &&
          _preloadedAt != null &&
          DateTime.now().difference(_preloadedAt!) <
              const Duration(minutes: 10)) {
        result = _preloadedResult;
        AppLogger.instance.info(
            '[stage=short-preload] reuse pos=$pos 复用预解析地址',
            screen: '播放',
            operation: 'preload');
      }
      _preloadedPos = -1;
      _preloadedResult = null;
      _preloadedAt = null;
      result ??= await ctx.resolve(pos);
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
    WidgetsBinding.instance.removeObserver(this);
    _preloadedPos = -1;
    _preloadedResult = null;
    _preloadedAt = null;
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
