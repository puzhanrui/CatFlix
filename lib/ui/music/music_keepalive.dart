import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../core/logging/app_logger.dart';
import '../../widgets/music_waveform.dart';
import '../../widgets/theme.dart';

/// R81：源内网页站（type=7，如 Apple Music / Audio Book）保活。
///
/// 背景（用户原话）：「播放歌曲的时候点击左上角返回，就退出了
/// 播放」。审计结论：R80 平台表点网页站是 push 一个 ConfigPage
/// 路由，ConfigPage 每次新建 WebViewController，pop 路由即销毁
/// WebViewWidget/平台视图，网页音频随之停——返回即停播是旧结构
/// 的必然，不是网页本身的问题。
///
/// 设计：单例保活层常驻挂在 MainShell 的 Stack 里（见
/// main_shell.dart），WebViewWidget 从打开起永不离树：
/// - 打开 = 全屏覆盖层呈现（自带顶栏：返回/标题/刷新/停止）；
/// - 点左上角返回 = 只隐藏覆盖层（全尺寸 Opacity 0 +
///   IgnorePointer，元素位置/类型不变，平台视图不重建），
///   网页与音频继续，媒体页（及其余 Tab）底部出现迷你条；
/// - 点迷你条 = 重新呈现同一 WebView（不重载、播放不断）；
/// - 点迷你条/顶栏的停止 = 加载 about:blank 后移除
///   WebViewWidget，真正销毁，这才停播；
/// - 同一站再次点开（同 URL，或同源同 siteKey）复用现有
///   WebView 只重新呈现；打开另一个网页站则停旧开新（单例
///   只保活一个，两个网页同时出声没有意义）。
/// - R85：切猫源不停播。网页音乐已独立成资源（见
///   music_resources.dart），保活页与当前猫源解耦；只有点
///   粉色条关闭钮、删掉正在播的音乐资源、或打开另一个
///   音乐页才停。本地相对 homeUrl 的页换源后刷新可能失效
///   （旧源动态端口已变），正在播的音频不受影响。
/// - R86：后台续播。真机日志证明后台时 iOS 会杀
///   WKWebView 内容进程（webContentProcessTerminated），
///   歌曲播完页面 JS 不在、下一首接不上。播放中启动
///   原生静音音频循环 + AVAudioSession playback
///   （CatPlayerControlsPlugin 的 musicKeepAlive 通道）
///   撑住 App 与 WebView 进程；锁屏显示探针真实歌名/
///   歌手/封面，锁屏播放/暂停/下一首转发回页面；
///   暂停/停止/关闭即停静音。诚实边界：静音保活费电，
///   极端内存压力下系统仍可能杀进程；内容进程真被杀
///   时回前台自动 reload 恢复（进度按网页自身语义）。
///
/// 诚实边界：这仍是源自己的网页在 WKWebView 里播放，App
/// 没有把它变成原生播放器。R84 起注入只读探针脚本读
/// navigator.mediaSession.metadata（歌名/歌手/封面）与页面
/// audio 元素状态，迷你条据此显示真实曲目（读不到就回退
/// 站名+「网页保活中」，不编造）；暂停/播放直接控制 audio
/// 元素，下一首尝试点页面自身的下一首按钮，找不到就不画
/// 该钮。切到 App 后台/锁屏后网页音频能否持续，取决于
/// iOS 系统与该网页自身的音频会话/MediaSession 实现
/// （Info.plist 已有 UIBackgroundModes audio，但 WKWebView
/// 网页音频的后台持续性以系统为准），App 只能保证返回
/// 媒体页、切 Tab 时不销毁 WebView。冷启动不恢复保活页
/// （进程已死，网页状态无从恢复），需重新点开。
class MusicKeepAlive extends ChangeNotifier
    with WidgetsBindingObserver {
  MusicKeepAlive._() {
    WidgetsBinding.instance.addObserver(this);
    _nativeChannel.setMethodCallHandler(_onNativeCall);
  }

  /// R86：原生保活/锁屏通道（CatPlayerControlsPlugin 注册
  /// 的第二条通道）：Dart->原生 start/stopSilent/stop/
  /// updateNowPlaying，原生->Dart
  /// remoteCommand{action: play|pause|toggle|next}。
  static const MethodChannel _nativeChannel =
      MethodChannel('com.catflix.catflix/musicKeepAlive');

  /// 内容进程被系统杀后待回前台 reload 恢复（R86）。
  bool _needsReload = false;

  /// 上次同步给原生的状态签名，避免每轮探针重复发通道。
  String _nativeSyncKey = '';

  static final MusicKeepAlive instance = MusicKeepAlive._();

  WebViewController? _controller;
  String _title = '';
  String _siteKey = '';
  String _sourceId = '';
  String _url = '';
  bool _visible = false;

  /// R113：原生音乐页是否呈现（覆盖层内全屏页，网页
  /// WebView 留在树里退后台继续解析地址/切歌，不销毁）。
  /// 与 _visible（网页全屏）互斥：开原生页关网页呈现，
  /// 打开网页关原生页；两者都关时只剩迷你条（有会话时）。
  bool _nativePageVisible = false;

  /// R113：原生页对应的入口（平台表 Apple Music 行或
  /// 迷你条当前会话）。尚未打开过网页/无当前曲目时靠它
  /// 经「打开网页」去选歌；与当前会话不匹配时原生页
  /// 显示诚实空状态，不拿其他会话的曲目冒充。
  String _nativePageEntryTitle = '';
  String _nativePageEntryUrl = '';
  String _nativePageEntrySiteKey = '';
  String _nativePageEntrySourceId = '';

  /// R114：原生页直达自动加载。点平台表 Apple Music
  /// 进原生页时无会话/无曲目，后台隐藏加载该音乐源
  /// 网页（不露面），探针就绪后自动续播/点播放，
  /// 原生页显示真实加载状态；失败诚实显示并保留
  /// 「打开网页」。不造假曲目/进度。
  bool _nativePageAutoLoading = false;
  bool _nativePageAutoLoadFailed = false;
  Timer? _nativePageAutoLoadTimer;
  DateTime? _nativePageAutoLoadStartedAt;
  DateTime? _nativePageAutoPlayLastAt;
  int _nativePageAutoPlayAttempts = 0;
  bool _loading = false;
  String? _error;

  /// R87：加载指示兜底计时。真机日志（2026-12-13）证明
  /// 豆儿音乐页是 SPA 长连接，onPageFinished 整场从未触发，
  /// 页面早已渲染播放、我们的粉色转圈层却一直不清。清除
  /// 条件改为任一满足：onPageFinished / onProgress>=90 /
  /// 探针读到页面 DOM / 打开或刷新后 8 秒超时。
  Timer? _loadingTimer;

  // R84：页面真实曲目（mediaSession 探针读回，读不到为空，
  // 迷你条回退站名文案，不编造）。
  String _trackTitle = '';
  String _trackArtist = '';
  String _artworkUrl = '';
  bool _isPlaying = false;
  bool _hasNext = false;
  bool _hasPrev = false;
  Timer? _pollTimer;
  bool _polling = false;

  /// R88 自停自愈：真机视频（2026-12-13）切歌后播约
  /// 1-2 秒、页面弹「无损暂不可用·已切换高品质」后
  /// 自己暂停。原生侧已改会话只激活一次+延迟停静音
  /// （见 CatPlayerControlsPlugin）；Dart 侧再兜底：
  /// playing 由 true 跃迁 false、且最近 3 秒没有用户
  /// toggle/遥控意图、且不是用户主动暂停闩锁、且曲目
  /// 未 ended 时，自动 audio.play() 恢复，最多连续
  /// 3 次、间隔 2 秒；稳定播放 10 秒后计数清零。
  /// R89：上限 2→3（免手势后仍自停的兜底），主动
  /// 暂停闩锁不变。
  /// 后台同样允许（后台续播诉求），上限不变。
  DateTime? _lastToggleAt;
  bool _userPaused = false;
  int _autoResumeAttempts = 0;
  DateTime? _lastAutoResumeAt;
  Timer? _autoResumeTimer;

  /// R90 前台不介入：用户 R88 日志（2026-12-13 17:22-
  /// 17:35）证明 auto-resume 的 play() 实际成功（约
  /// 44ms 后 playing false→true），但播 2-4 秒又停、
  /// ct 在 0-4 秒间跳——手势策略不是主因（R89 免
  /// 手势保留，后台需要）。主嫌疑变为原生静音保活/
  /// NowPlaying 与 WKWebView 网页音频互相打断。故
  /// 前台（含迷你条保活中）原生侧完全不介入：不启
  /// 静音、不写 NowPlaying；进后台才启动静音保活+
  /// 写一次锁屏信息，回前台延迟 2 秒停静音并清
  /// NowPlaying 交还网页。锁屏遥控在后台仍可用。
  bool _appInBackground = false;
  Timer? _foregroundReleaseTimer;

  /// R91：进后台时刻与后台专用恢复。R90 前台零介入后
  /// 静音保活改到进后台才启动，启动瞬间可能打断网页
  /// 音频（真机：切后台就暂停），且后台探针/自愈可能
  /// 被系统节流。进后台后 1 秒、3 秒各探针检查一次，
  /// 被打断暂停且非用户闩锁则立即恢复，单独计数
  /// 最多 2 次，不占前台自愈上限。_bgEntryAt 同时让
  /// 进后台头 5 秒的暂停只走本通道，不与前台自愈
  /// 双重恢复。
  DateTime? _bgEntryAt;
  final List<Timer> _bgCheckTimers = <Timer>[];
  int _bgResumeAttempts = 0;

  /// R92：bg-check 双通道去重（原生 DispatchWorkItem 定时
  /// + Dart Timer 备份，后台 Dart Timer 可能被节流不跑，
  /// 原生定时在音频后台模式下可触发经通道叫回 Dart）。
  /// 800ms 内重复触发只执行一次，日志 source 区分来源，
  /// 真机能证明 bg-resume 到底有没有执行。
  DateTime? _lastBgCheckAt;

  /// R93：后台自动下一首。用户 R92 反馈：退后台后歌曲
  /// 播完不能自动切下一首，同一网页包进其他 App 也
  /// 一样——网页 JS 在后台被系统冻结，ended 后页面
  /// 自己的切歌逻辑不跑。App 侧补位：后台周期检查
  /// （原生定时为主、Dart Timer 备份，约每 5 秒）探针
  /// 判定 ended / 播到尾暂停，且非用户主动暂停闩锁，
  /// 主动触发下一首：探针钩住页面注册的 mediaSession
  /// nexttrack handler 时优先调用它，否则点页面自身
  /// 的下一首按钮；触发后探针确认新曲在播，失败
  /// 重试上限 2 次。前台不干预（网页自己切），主动
  /// 暂停不切，无下一首入口诚实不动作。进程被系统
  /// 杀则无能为力，bg-next-track 日志能定位卡点。
  int _lastDuration = 0;
  bool _lastEnded = false;
  bool _lastPaused = false;
  bool _hasMsNext = false;
  bool _hasMsPrev = false;
  // R102：探针选中元素的 src 类型与页面媒体元素总数，
  // bg-check 带回证明选的是真音乐元素（脱敏）。
  String _lastSrcKind = '';
  int _lastElCount = 0;
  // R102：bg-keepalive-state 上次记录的状态签名，
  // 只在变化时记，不再每轮刷。
  String _lastKeepaliveStateKey = '';
  int _bgNextAttempts = 0;
  bool _bgNextInFlight = false;
  // R106：bg-check 日志节流改按次数/状态变化（检查本身
  // 双通道约每 5 秒，旧 30 秒日志节流让真机日志看不出
  // 检查到底跑没跑、采样凑没凑齐）。
  int _bgCheckCount = 0;
  String _lastBgCheckStateKey = '';
  // R106：换歌后首次采样标记（见 _bgStuckCheck）。
  bool _firstSampleAfterTrackChange = false;
  // R106：metadata 为空连续检查计数（锁屏信息消失恢复）。
  int _emptyMetaChecks = 0;
  // R107：后台切歌即时唤醒。真机（R106 17:10）后台切
  // 下一首后新歌 canplay/playing 但 ct 冻结在 0，必须
  // 外力 play() 才推进；等卡住采样凑齐太慢，用户回
  // 前台前恢复还没触发。换歌时武装一次性 3 秒定时，
  // 到时 ct 仍不推进立即 play() 重试（见
  // _scheduleBgTrackWake），之后仍卡走既有卡住恢复。
  Timer? _bgTrackWakeTimer;
  bool _bgTrackWakeArmed = false;
  // R108：后台卡住升级阶梯。真机（R107 17:36）切歌后
  // ct=0 冻结 60 秒，唤醒 play() 每约 6 秒重复无效，
  // bg-stuck-sample 每次 first-after-track-change
  // stuckChecks=1 被反复重置、更强恢复永不触发。根源：
  // src 变空（emptied/error 重载）后恢复非空被探针当
  // 换歌，title 变空同理，计数/预算清零并重武装唤醒。
  // 改：只有非空 src 哈希真变化或非空 title 真变化才
  // 算换歌清零；同一首内 stuckChecks 单调累积，阶梯
  // step1 play 唤醒→step2 load+play→step3 seek0.5+play
  // →step4 下一首→耗尽，每首只走一遍不循环刷。
  int _bgEscalateStep = 0;
  bool _bgEscalateExhausted = false;
  bool _bgEscalateExhaustedLogged = false;
  int _stuckChecksAtRecover = 0;
  String _lastSrcHash = '';
  DateTime? _lastTrackChangeAt;

  /// R103：后台卡住恢复。真机日志（2026-12-14 21:44-
  /// 21:46）切后台后页面已切到下一首，但新歌连续
  /// error（ns=3、ct=0/dur=0），再次换源到 playing
  /// 后 ct 仍卡 0 不推进；bg-check 只看 playing=true
  /// 就不介入，无人恢复。改：后台检查采样 ct（精确
  /// 到 0.1 秒），ct 连续两次检查增量 <0.5 秒判定
  /// 卡住，先对选中元素 play() 重试（error 时先
  /// load()），下一轮仍卡则触发下一首；同一首最多
  /// 恢复 3 次，换歌（title/src 变化）或 ct 恢复
  /// 推进时重置。userPaused 闩锁下绝不恢复/切歌。
  /// R105：真机日志（2026-12-14 23:21）新歌 dur=13、
  /// ct 卡 7 不推进且不发 ended，R103 的 dur>20 门槛
  /// 使恢复未触发。去掉 dur 门槛：选中元素非 data:
  /// 源、非 muted/volume=0 时不论 dur（含 13/0）都
  /// 判定；换歌后首次采样只记录不计数，ct 从 0 起
  /// 且 readyState<3 时再多等一轮防加载误判；ct 距
  /// dur 不足 1 秒直接下一首不等 ended。
  double _lastCtF = 0;
  int _lastErrCode = 0;
  int _lastRs = -1;
  int _lastNs = -1;
  double? _bgSampleCt;
  DateTime? _bgSampleAt;
  int _stuckChecks = 0;
  int _errorChecks = 0;
  int _stuckAttempts = 0;
  bool _bgStuckInFlight = false;
  // R105：选中元素 muted/volume=0（静音保活特征）时
  // 不做卡住判定；_stuckGraceUsed 为换歌后 ct 从 0
  // 加载宽限（每首只宽限一轮）。
  bool _lastMuted = false;
  bool _stuckGraceUsed = false;
  // R125：后台 error 卡死兜底计时。真机日志
  // （2026-12-17 19:01-19:14）一首歌音源地址失效，
  // 原生 stall 回退网页后元素 err=4/ct=0/dur=0，
  // loading-grace 反复挡住卡住恢复约 13 分钟没切
  // 下一首。err>0 且 ct<0.5 持续 45 秒（给页面自己
  // 换源自救留足时间）仍不推进，直接触发下一首；
  // 该计时不被 src/title 抖动重置，健康/暂停/回
  // 前台/原生接管时清零。
  DateTime? _bgErrorStuckSince;

  /// R109：原生 AVPlayer 接管播放（dong 已确认方向）。
  /// WebView <audio> 后台切歌 ct 冻结，R103-R108 补丁
  /// 均未解决；改原生持有播放、网页只选歌/解析 URL：
  /// 探针检测到 audio src（http/https）且页面在播，
  /// 把 src+元数据交原生 AVPlayer，网页元素 pause+
  /// muted 防双声；原生播完通知触发页面下一首，页面
  /// 换 src 后原生自动接新 URL；原生失败（格式/请求
  /// 头/FLAC 等）回退网页播放。URL 只在内存传递，
  /// 日志只记 host。
  ///
  /// R110：真机切歌时页面 src 几秒内反复变化，R109
  /// 对每个中间 URL 立即交接，其中间态/短时效 URL
  /// 原生报 NSURLErrorDomain -1100 后回退网页、后台
  /// ct 卡 0 老问题复现，且失败 URL 被永久拉黑。改：
  /// src 稳定 1.5 秒才交接（防抖期间页面元素只
  /// muted 不 pause，不影响页面解析）；失败先重探
  /// 页面当前 src，不同则交新 URL，相同等 1 秒带
  /// 完整请求头重试一次，仍失败才回退网页并只拉黑
  /// 该 URL 哈希 10 分钟（过期自动解除，页面 src
  /// 再变化重新走防抖交接）。
  bool _nativeActive = false;
  bool _nativePlaying = false;

  /// R135：外部曲目模式（洛雪 LX 音源直链）。无网页会话
  /// （_controller 为空），原生 AVPlayer 直接持有播放，
  /// 曲目信息/进度复用既有状态字段（_trackTitle 等 +
  /// _nativeCt/_nativeDur），迷你条/原生页/锁屏同一呈现；
  /// 探针轮询、后台 bg-check、网页自愈全部不参与（每处
  /// 入口先判本标记，网页路径行为不变）。播完/失败/锁屏
  /// 上下首经回调交回 LX 页（队列在 LX 页）。
  bool _externalActive = false;
  String _externalEntryId = '';
  void Function()? _externalOnEnded;
  void Function()? _externalOnNext;
  void Function()? _externalOnPrev;
  void Function(String reason)? _externalOnFailed;
  String _nativeSrcHash = '';
  String _nativeSrcUrl = '';
  double _nativeCt = 0;
  double _nativeDur = 0;
  bool _nativeHandoffInFlight = false;
  // R115：同一 src 哈希最近交接时刻，10 秒内只交接一次
  // （探针 src 抖动/自动播放重复点击防重复交接循环）。
  final Map<String, DateTime> _nativeHandoffAtByHash =
      <String, DateTime>{};
  bool _bgLadderSuppressedLogged = false;
  final Map<String, DateTime> _nativeFailedUntil =
      <String, DateTime>{};
  DateTime? _nativeHandoffAt;
  DateTime? _lastPageCtSyncAt;
  Timer? _nativeNextRetryTimer;
  bool _nativeEndedAwaitingNext = false;
  // R110 防抖待交接候选（URL/cookie 只在内存，日志
  // 只记 host）。
  String _pendingNativeHash = '';
  DateTime? _pendingNativeSince;
  Timer? _pendingNativeTimer;
  String _pendingMutedHash = '';
  // R110 最近一轮探针的 src/元数据/cookie，失败重探
  // 时与失败 URL 对比。
  String _lastProbeSrcUrl = '';
  String _lastProbeSrcHash = '';
  String _lastProbeTitle = '';
  String _lastProbeArtist = '';
  String _lastProbeArt = '';
  double _lastProbeCt = 0;
  String _lastPageCookie = '';
  // R110 失败处理/重试状态：同一 URL 只重试一次，
  // 进度推进超过重试位置 5 秒后才清重试标记。
  bool _nativeFailureHandling = false;
  Timer? _nativeRetryTimer;
  String _nativeRetryHash = '';
  double _nativeRetryCt = 0;
  // R111：页面播放按钮/mediaSession 状态（playing/
  // paused/空）与页面标题。原生接管后页面元素被我们
  // pause，页面 UI 多显示播放态，用户点播放使元素
  // play 不能再误判为暂停意图（见 _maybeNativeHandoff
  // 以原生状态+点击前 UI 状态判定）；页面标题作
  // NowPlaying metadata 为空时的兜底（只内存）。
  String _lastPageUiState = '';
  String _lastPageDocTitle = '';
  // R111：我们 pause-mute 页面元素后，页面 UI 可能随
  // pause 事件翻到暂停态；此窗口内的 UI 跃迁是我们
  // 所为，不判用户暂停意图。
  DateTime? _expectPagePauseUntil;

  /// R90：ct 回跳（切歌/切音质重载）时刻与上次 ct，
  /// 自愈计数按新一轮重置、visible-ct 护栏判定用。
  int _lastCt = 0;
  DateTime? _lastCtJumpAt;

  /// 会话代次：stop/换站后旧 controller 的导航回调按代次丢弃，
  /// 不让已销毁页面的 loaded/error 污染新会话状态。
  int _generation = 0;

  /// R141：统一播放页打开回调（MainShell 注册，push
  /// R137 大封面播放页）。迷你条/网页顶栏音符钮都走
  /// 这里，与音乐区入口同一页；未注册时回退旧原生页。
  void Function()? onOpenUnifiedPlayer;

  void openUnifiedPlayer() {
    final cb = onOpenUnifiedPlayer;
    if (cb != null) {
      cb();
    } else {
      openNativePageForCurrent();
    }
  }

  bool get hasSession => _controller != null;
  bool get visible => _visible;
  bool get loading => _loading;
  String? get error => _error;
  String get title => _title;
  String get url => _url;
  String get siteKey => _siteKey;
  String get sourceId => _sourceId;
  int get generation => _generation;
  WebViewController? get controller => _controller;
  String get trackTitle => _trackTitle;
  String get trackArtist => _trackArtist;
  String get artworkUrl => _artworkUrl;
  bool get isPlaying => _isPlaying;
  bool get hasNext => _hasNext;
  bool get hasPrev => _hasPrev;
  bool get hasMetadata => _trackTitle.isNotEmpty;

  /// R113：原生音乐页状态（与迷你条/锁屏同一状态源，
  /// 不另起播放状态；进度原生事件每秒、探针原生页
  /// 期间每秒刷新）。
  bool get nativePageVisible => _nativePageVisible;

  /// R114：原生页后台自动加载音源中 / 已失败（诚实
  /// 状态，失败保留「打开网页」与重试入口）。
  bool get nativePageAutoLoading => _nativePageAutoLoading;
  bool get nativePageAutoLoadFailed =>
      _nativePageAutoLoadFailed;
  bool get nativeActive => _nativeActive;

  /// R135：外部曲目（LX 直链）播放中/暂停中。
  bool get externalActive => _externalActive;
  String get externalEntryId => _externalEntryId;
  String get nativePageEntryTitle => _nativePageEntryTitle;

  /// 原生页入口是否正是当前保活会话（同 URL，或同
  /// siteKey 且 sourceId 不冲突；二维码先开的会话
  /// siteKey 为空时靠 URL 判）。
  bool get nativePageMatchesSession {
    if (_controller == null) return false;
    if (_nativePageEntryUrl.isNotEmpty &&
        _url == _nativePageEntryUrl) {
      return true;
    }
    return _nativePageEntrySiteKey.isNotEmpty &&
        _siteKey == _nativePageEntrySiteKey &&
        (_nativePageEntrySourceId.isEmpty ||
            _sourceId.isEmpty ||
            _sourceId == _nativePageEntrySourceId);
  }

  /// 原生页是否有可显示/可控制的当前曲目：入口匹配
  /// 当前会话且探针读到真实曲目，或原生已接管（切歌
  /// 瞬间元数据短暂为空时控制钮不闪没）。
  bool get nativePageHasTrack =>
      (_externalActive && hasMetadata) ||
      (nativePageMatchesSession && (hasMetadata || _nativeActive));

  /// 有会话但不是原生页入口的会话（正在播其他音乐页）。
  bool get nativePageHasOtherSession =>
      _controller != null && !nativePageMatchesSession;

  /// 原生页「打开网页」是否可用：有入口地址，或已有
  /// 匹配会话可直接呈现。
  bool get nativePageCanOpenWeb =>
      !_externalActive &&
      (_nativePageEntryUrl.isNotEmpty || nativePageMatchesSession);

  /// 当前进度秒：原生接管以原生事件为准，网页播放
  /// 以探针 ct 为准。
  double get positionSeconds =>
      _nativeActive ? _nativeCt : _lastCtF;

  /// 当前时长秒：原生 dur 优先，探针 dur 兜底；
  /// 0 = 未知（原生页不画进度条，不编造）。
  double get durationSeconds =>
      (_nativeActive && _nativeDur > 0)
          ? _nativeDur
          : _lastDuration.toDouble();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // R135：外部曲目无网页会话，原生播放自带后台续播与
    // 锁屏信息；这里只记前后台标记并在切后台时补发一次
    // NowPlaying，绝不走静音保活/foregroundRelease/
    // bg-check（那是给网页音频的，会误清锁屏信息）。
    if (_externalActive) {
      if (state == AppLifecycleState.inactive ||
          state == AppLifecycleState.paused ||
          state == AppLifecycleState.hidden) {
        _publishNativeNowPlaying('external-background');
      }
      if (state == AppLifecycleState.paused ||
          state == AppLifecycleState.hidden) {
        _appInBackground = true;
      } else if (state == AppLifecycleState.resumed) {
        _appInBackground = false;
      }
      return;
    }
    if (_controller == null) return;
    // R91：inactive 是切后台前兆（上滑回桌面/切 App 先
    // 经过它），在此预启动静音保活，把会话激活/静音
    // 启动的打断点提前到网页音频还被系统当作前台的
    // 时刻；下拉通知中心/控制中心也会触发 inactive，
    // 故只预启动静音、不写 NowPlaying，回 resumed 且
    // 未真进后台时由下方既有 2 秒防抖 foregroundRelease
    // 释放，误启误停不打断（原生已 mixWithOthers）。
    // 用户已主动暂停时不预启动。
    if (state == AppLifecycleState.inactive) {
      // R111：下拉控制中心/通知中心触发 inactive，原生
      // 接管中立即补发 NowPlaying，第一次下拉也有播放
      // 界面（不等探针/进度观察者下一轮）。
      if (_nativeActive) _publishNativeNowPlaying('inactive');
      if (_appInBackground || !_isPlaying || _userPaused) return;
      _log('[stage=music-keepalive] bg-prestart');
      unawaited(() async {
        try {
          final state =
              await _nativeChannel.invokeMethod('start');
          _logKeepaliveState('prestart', state);
        } catch (e) {
          _log('[stage=music-keepalive] native-sync-failed $e');
        }
      }());
      return;
    }
    // R90：进后台才允许原生介入（静音保活+NowPlaying
    // 用最近探针元数据写一次）；inactive 瞬态只预启动
    // 静音（R91），NowPlaying 仍只在真进后台写。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (_appInBackground) return;
      _appInBackground = true;
      _bgEntryAt = DateTime.now();
      _bgResumeAttempts = 0;
      _bgNextAttempts = 0;
      // R103：进后台重置卡住采样，以后台首查为基线。
      _bgSampleCt = null;
      _bgSampleAt = null;
      _stuckChecks = 0;
      _errorChecks = 0;
      _bgEscalateStep = 0;
      _bgEscalateExhausted = false;
      _bgEscalateExhaustedLogged = false;
      _stuckChecksAtRecover = 0;
      _bgCheckCount = 0;
      _lastBgCheckStateKey = '';
      _emptyMetaChecks = 0;
      _foregroundReleaseTimer?.cancel();
      _foregroundReleaseTimer = null;
      _log('[stage=music-keepalive] app-background '
          'playing=$_isPlaying');
      _nativeSyncKey = '';
      _syncNative();
      // R111：切后台再补发一次 NowPlaying（原生接管时
      // 标题/封面/rate 以原生状态为准）。
      if (_nativeActive) _publishNativeNowPlaying('background');
      _scheduleBgChecks(_generation, _isPlaying && !_userPaused);
      return;
    }
    if (state != AppLifecycleState.resumed) return;
    _appInBackground = false;
    _bgErrorStuckSince = null;
    _bgEntryAt = null;
    for (final timer in _bgCheckTimers) {
      timer.cancel();
    }
    _bgCheckTimers.clear();
    _bgTrackWakeTimer?.cancel();
    _bgTrackWakeArmed = false;
    _log('[stage=music-keepalive] app-resumed '
        'needsReload=$_needsReload playing=$_isPlaying');
    if (_needsReload) {
      _needsReload = false;
      reload();
    }
    // R90：回前台延迟 2 秒防抖后停静音+清 NowPlaying
    // 交还网页；期间又进后台则取消（见上方分支）。
    _foregroundReleaseTimer?.cancel();
    final generation = _generation;
    _foregroundReleaseTimer =
        Timer(const Duration(seconds: 2), () {
      if (generation != _generation || _appInBackground) return;
      _nativeSyncKey = '';
      unawaited(() async {
        try {
          await _nativeChannel.invokeMethod('foregroundRelease');
        } catch (e) {
          _log('[stage=music-keepalive] native-sync-failed $e');
        }
      }());
    });
    // R109：回前台立即把原生进度回写页面，歌词/进度
    // 跟上；原生播放不中断。
    if (_nativeActive) {
      _lastPageCtSyncAt = DateTime.now();
      unawaited(_runPageAudioControl('sync-ct', ct: _nativeCt));
    }
    unawaited(_pollMetadata());
  }

  /// 锁屏/耳机远程命令转发：复用迷你条同一套页面控制。
  Future<void> _onNativeCall(MethodCall call) async {
    // R92：原生定时 bg-check（见 _scheduleBgChecks）。
    if (call.method == 'bgCheck') {
      final delay =
          (call.arguments as Map?)?['delay'];
      await _bgCheckOnce(_generation, 'native delay=$delay');
      return;
    }
    if (call.method == 'nativeEvent') {
      _onNativeEvent(call.arguments as Map?);
      return;
    }
    if (call.method != 'remoteCommand') return;
    final action =
        (call.arguments as Map?)?['action'] as String? ?? '';
    _log('[stage=music-keepalive] remote-command action=$action');
    switch (action) {
      case 'play':
        if (!_isPlaying) togglePlay();
        break;
      case 'pause':
        if (_isPlaying) togglePlay();
        break;
      case 'toggle':
        togglePlay();
        break;
      case 'next':
        playNext();
        break;
      case 'prev':
        playPrev();
        break;
    }
  }

  /// R111：请原生立即发布 NowPlaying（handoff/ready
  /// 由 Swift 侧发布，切后台/inactive 由此处补发）。
  /// title 只传真实曲目名（可空），页面标题单独传作
  /// 兜底，Swift 侧按曲目名→缓存→页面标题取舍；
  /// 日志由 Swift 经 nativeEvent 回传 nowplaying-publish
  /// （只记 hasTitle/hasArtwork/rate，不记内容）。
  void _publishNativeNowPlaying(String reason) {
    unawaited(() async {
      try {
        await _nativeChannel.invokeMethod('publishNowPlaying', {
          'reason': reason,
          'title': _trackTitle,
          'artist': _trackArtist,
          'artworkUrl': _artworkUrl,
          'pageTitle': _lastPageDocTitle.isNotEmpty
              ? _lastPageDocTitle
              : _title,
          'playing': _nativePlaying,
          'elapsed': _nativeCt,
          'duration': _nativeDur,
        });
      } catch (_) {}
    }());
  }

  /// R90：前台只缓存元数据（探针字段本身即缓存），
  /// 不下发原生——不启静音、不写 NowPlaying、不因
  /// playing 跃迁启停任何原生音频，避免与网页音频
  /// 互相打断（自停主嫌疑）。进后台后才同步：播放中
  /// 启动静音保活并写锁屏信息；暂停停静音（R88 延迟
  /// 停保留，后台生效，锁屏信息保留可恢复）；无会话
  /// 全停并清锁屏信息（前台关闭也要清，故不设门）。
  void _syncNative() {
    // R135：外部曲目不走网页静音保活同步（has=false 分支
    // 会下发 stop 误清原生锁屏信息）。
    if (_externalActive) return;
    final has = _controller != null;
    if (has && !_appInBackground) return;
    final key = '$has|$_isPlaying|$_trackTitle|$_trackArtist|'
        '$_artworkUrl|$_title|$_appInBackground|$_bgEscalateStep';
    if (key == _nativeSyncKey) return;
    _nativeSyncKey = key;
    unawaited(() async {
      try {
        if (!has) {
          await _nativeChannel.invokeMethod('stop');
          return;
        }
        if (_isPlaying) {
          var state =
              await _nativeChannel.invokeMethod('start');
          _logKeepaliveState('sync', state);
          // R92：会话没激活/静音没播（inactive 预启动时
          // setActive 可能失败），进后台立刻重试一次。
          final map = state as Map?;
          if (_appInBackground &&
              (map?['sessionActive'] != true ||
                  map?['silentPlaying'] != true)) {
            state =
                await _nativeChannel.invokeMethod('start');
            _logKeepaliveState('sync-retry', state);
          }
        } else {
          await _nativeChannel.invokeMethod('stopSilent');
        }
        // R108：切歌后 ct=0 冻结、阶梯恢复期间也保持
        // playing=true/elapsed=ct 下发，原生侧 rate=1、
        // 不清空，锁屏不显示「未在播放」；用户暂停
        // 闩锁下仍如实 rate=0。
        await _nativeChannel.invokeMethod('updateNowPlaying', {
          'title': hasMetadata ? _trackTitle : _title,
          'artist': _trackArtist,
          'artworkUrl': _artworkUrl,
          'playing': _isPlaying ||
              (_appInBackground &&
                  !_userPaused &&
                  _bgEscalateStep > 0),
          'elapsed': _lastCtF,
          'duration': _lastDuration.toDouble(),
        });
      } catch (e) {
        _log('[stage=music-keepalive] native-sync-failed $e');
      }
    }());
  }

  /// R91：进后台后 1 秒、3 秒各探针检查一次。进后台
  /// 时在播、检查时已暂停、且非用户主动暂停闩锁，
  /// 判定为启动保活/系统打断，立即恢复播放（后台
  /// 专用计数最多 2 次）。进后台时本就暂停（用户
  /// 主动暂停）不恢复。探针在后台可能被节流，故
  /// 检查前先主动探针一次拿最新状态。
  void _scheduleBgChecks(int generation, bool wasPlaying) {
    for (final timer in _bgCheckTimers) {
      timer.cancel();
    }
    _bgCheckTimers.clear();
    _bgTrackWakeTimer?.cancel();
    _bgTrackWakeArmed = false;
    if (!wasPlaying) return;
    // R92：原生定时为主（后台 Dart Timer 可能不跑），
    // Dart Timer 1/3/8 秒备份，_bgCheckOnce 内去重。
    unawaited(() async {
      try {
        await _nativeChannel.invokeMethod('scheduleBgChecks');
      } catch (e) {
        _log('[stage=music-keepalive] native-sync-failed $e');
      }
    }());
    for (final seconds in const <int>[1, 3, 8]) {
      _bgCheckTimers.add(Timer(Duration(seconds: seconds), () {
        unawaited(_bgCheckOnce(generation, 'dart delay=$seconds'));
      }));
    }
    // R93：后台周期检查（约每 5 秒）备份原生定时，
    // 歌曲播完（ended）靠它及时发现并触发下一首；
    // 回前台/stop 时随 _bgCheckTimers 一并取消。
    _bgCheckTimers.add(Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_bgCheckOnce(generation, 'dart periodic')),
    ));
  }

  /// R92：单次后台检查。探针拿最新状态；进后台时在播、
  /// 检查时已暂停、非用户闩锁 → 判定被打断立即恢复
  /// （后台专用计数最多 3 次）。每次执行都记 bg-check
  /// 日志（source/playing/attempts），真机能证明检查
  /// 有没有跑、恢复有没有触发；play 结果经探针
  /// auto-resume-result 带回（后台被拒时记错误名）。
  Future<void> _bgCheckOnce(int generation, String source) async {
    if (generation != _generation ||
        _controller == null ||
        !_appInBackground) {
      return;
    }
    final now = DateTime.now();
    final last = _lastBgCheckAt;
    if (last != null &&
        now.difference(last) <
            const Duration(milliseconds: 800)) {
      return;
    }
    _lastBgCheckAt = now;
    await _pollMetadata();
    _bgCheckCount++;
    if (generation != _generation ||
        _controller == null ||
        !_appInBackground) {
      return;
    }
    // R106：userPaused 闩锁绝不恢复，但把被挡原因记进
    // 日志（旧版静默 return，真机分不清没跑还是被挡）。
    if (_userPaused) {
      _bgErrorStuckSince = null;
      if (_logBgCheck(source)) {
        _log('[stage=music-keepalive] bg-stuck-blocked '
            'reason=user-paused ct=$_lastCt dur=$_lastDuration');
      }
      return;
    }
    // R109：原生接管中后台检查只探针确认页面状态，
    // 不走网页卡住/切歌阶梯（播放由 AVPlayer 持有，
    // 播完靠原生 ended 事件触发页面下一首）。
    if (_nativeActive) {
      _bgErrorStuckSince = null;
      if (_bgCheckCount % 6 == 0) {
        _log('[stage=music-keepalive] bg-check '
            'source=$source n=$_bgCheckCount native=true '
            'nativePlaying=$_nativePlaying '
            'ct=${_nativeCt.round()} dur=${_nativeDur.round()}');
      }
      return;
    }
    // R115：自动加载/交接/失败处理中不跑网页阶梯。
    if (_bgLadderSuppressed) {
      if (!_bgLadderSuppressedLogged) {
        _bgLadderSuppressedLogged = true;
        _log('[stage=music-keepalive] bg-ladder-suppressed '
            'autoLoad=$_nativePageAutoLoading '
            'handoff=$_nativeHandoffInFlight '
            'failure=$_nativeFailureHandling');
      }
      return;
    }
    _bgLadderSuppressedLogged = false;
    // R125：error 卡死兜底（见 _bgErrorStuckSince）。
    // 放在 playing/暂停分支之前，两种形态都覆盖；
    // 触发后计时重置为冷却，下一首也坏时再等 45 秒
    // 才再跳，不连环跳歌。无下一首入口时
    // _bgNextTrack 诚实记 no-entry，冷却防刷屏。
    if (_lastErrCode > 0 && _lastCtF < 0.5) {
      final since = _bgErrorStuckSince ??= DateTime.now();
      if (DateTime.now().difference(since) >=
          const Duration(seconds: 45)) {
        _bgErrorStuckSince = DateTime.now();
        _log('[stage=music-keepalive] bg-error-stuck-skip '
            'err=$_lastErrCode ct=$_lastCt dur=$_lastDuration '
            'rs=$_lastRs ns=$_lastNs srcKind=$_lastSrcKind '
            'source=$source');
        await _bgNextTrack(generation, source, force: true);
        return;
      }
    } else {
      _bgErrorStuckSince = null;
    }
    // R106：metadata 为空连续计数（锁屏播完切歌后歌曲
    // 消失、锁屏信息为空的真机症状）。playing 但
    // metadata 空持续两次：先重发 NowPlaying（用站点名
    // 保底不让锁屏空白）；ct 同时卡住（<1 秒或已有卡住
    // 采样）再走卡住恢复，ct 正常推进时只重发不切歌。
    if (_isPlaying && !hasMetadata) {
      _emptyMetaChecks++;
    } else {
      _emptyMetaChecks = 0;
    }
    // R103：playing=true 不再直接放行——新歌加载失败/
    // 卡住时元素仍报 playing（ct 卡 0、error 连续），
    // 须采样 ct 判定是否真在推进（见 _bgStuckCheck）。
    if (_isPlaying) {
      await _bgStuckCheck(generation, source);
      _logBgCheck(source);
      if (_emptyMetaChecks >= 2 &&
          generation == _generation &&
          _appInBackground &&
          !_userPaused) {
        _emptyMetaChecks = 0;
        _republishNowPlaying('meta-empty');
        if (_lastCtF < 1 || _stuckChecks > 0) {
          await _bgStuckRecover(generation, source, 'meta-empty');
        }
      }
      return;
    }
    _logBgCheck(source);
    // R93：播完判定优先于打断恢复——ended，或已播到
    // 尾（ct>=dur-1.5）且转暂停，触发下一首；其余
    // 暂停走既有 bg-resume 恢复本曲。
    // R102：ct 差 dur <2 秒且 ct>10 判播到尾（探针
    // 选对真音乐元素后 ct/dur 才可信，见 cfPickAudio）。
    // R105：放宽为 dur>0 且 ct 距 dur 不足 1 秒（短
    // dur 真歌卡尾不发 ended 时同样切下一首）。
    final nearEnd = _lastDuration > 0 &&
        _lastDuration - _lastCtF < 1;
    if (_lastEnded || nearEnd) {
      await _bgNextTrack(generation, source);
      return;
    }
    // R103：暂停态但元素带 error（新歌加载失败后页面
    // 停住），普通 bg-resume 的 play() 救不回坏源，
    // 直接走卡住恢复（load+play 重试→下一首）。
    if (_lastErrCode > 0) {
      await _bgStuckRecover(generation, source, 'error-paused');
      return;
    }
    if (_bgResumeAttempts >= 3) return;
    _bgResumeAttempts++;
    _log('[stage=music-keepalive] bg-resume '
        'attempt=$_bgResumeAttempts source=$source');
    await _runPlayAudio();
    await _pollMetadata();
  }

  /// R106：bg-check 日志。检查双通道约每 5 秒（原生
  /// scheduleBgCheckTick + Dart periodic，见
  /// _scheduleBgChecks），日志只在状态变化或每 6 次记
  /// 一条防刷屏；muted/srcKind/stuckChecks/eligible/
  /// metaHas 全带上，真机能看清采样与门槛判定。
  bool _logBgCheck(String source) {
    final eligible = _lastSrcKind != 'data' && !_lastMuted;
    final key = '$_isPlaying|$_userPaused|$_lastEnded|'
        '$_lastPaused|$_lastErrCode|$_lastRs|$_lastSrcKind|'
        '$_lastMuted|$hasMetadata|$_stuckChecks|$_errorChecks';
    if (key == _lastBgCheckStateKey && _bgCheckCount % 6 != 0) {
      return false;
    }
    _lastBgCheckStateKey = key;
    _log('[stage=music-keepalive] bg-check source=$source '
        'n=$_bgCheckCount '
        'playing=$_isPlaying userPaused=$_userPaused '
        'ended=$_lastEnded paused=$_lastPaused '
        'ct=$_lastCt dur=$_lastDuration '
        'err=$_lastErrCode rs=$_lastRs ns=$_lastNs '
        'srcKind=$_lastSrcKind els=$_lastElCount '
        'muted=$_lastMuted eligible=$eligible '
        'metaHas=$hasMetadata emptyMeta=$_emptyMetaChecks '
        'stuckChecks=$_stuckChecks errorChecks=$_errorChecks '
        'attempts=$_bgResumeAttempts '
        'stuckAttempts=$_stuckAttempts');
    return true;
  }

  /// R106：重新发布 NowPlaying（清同步键强制重发，
  /// metadata 空时 _syncNative 用站点名保底），避免
  /// 锁屏播放信息空白。仅后台调用（_syncNative 自带门）。
  void _republishNowPlaying(String reason) {
    _log('[stage=music-keepalive] nowplaying-republish '
        'reason=$reason metaHas=$hasMetadata '
        'playing=$_isPlaying ct=$_lastCt');
    _nativeSyncKey = '';
    _syncNative();
  }

  /// R107：后台换歌后 3 秒即时唤醒定时。探针检测到
  /// src/title 变化且在后台、非用户暂停时武装；到时
  /// 主动探针一次，新歌已 canplay（rs>=3）但 ct 仍
  /// <0.5 秒未推进，立即对选中元素 play() 重试并记
  /// bg-trackchange-wake；ct 已推进则静默解除。play
  /// 后仍卡由既有卡住采样恢复（load 重载→下一首）
  /// 接管，本唤醒每首只做一次不占恢复预算。
  /// R115：原生接管/自动加载/失败处理期间禁用网页
  /// wake/escalate 阶梯，避免与原生交接互相打架刷屏。
  bool get _bgLadderSuppressed =>
      _nativeActive || _nativePageAutoLoading ||
      _nativeHandoffInFlight || _nativeFailureHandling;

  void _scheduleBgTrackWake(int generation) {
    if (_bgLadderSuppressed) return;
    _bgTrackWakeTimer?.cancel();
    _bgTrackWakeArmed = true;
    _bgTrackWakeTimer = Timer(const Duration(seconds: 3), () {
      unawaited(_bgTrackWake(generation));
    });
  }

  Future<void> _bgTrackWake(int generation) async {
    if (_bgLadderSuppressed) { _bgTrackWakeArmed = false; return; }
    if (!_bgTrackWakeArmed ||
        generation != _generation ||
        _controller == null ||
        !_appInBackground ||
        _userPaused) {
      return;
    }
    await _pollMetadata();
    if (!_bgTrackWakeArmed ||
        generation != _generation ||
        _controller == null ||
        !_appInBackground ||
        _userPaused) {
      return;
    }
    // ct 已推进：新歌自己播起来了，解除武装不介入。
    if (_lastCtF >= 0.5 && _lastErrCode == 0) {
      _bgTrackWakeArmed = false;
      return;
    }
    final eligible = _lastSrcKind != 'data' && !_lastMuted;
    if (!eligible || _lastRs < 3) {
      // 还在加载或选中的是保活元素：再等一轮 3 秒，
      // 仍不满足就交给卡住采样，不无限武装。
      _bgTrackWakeTimer = Timer(const Duration(seconds: 3), () {
        unawaited(_bgTrackWakeRetry(generation));
      });
      return;
    }
    _bgTrackWakeArmed = false;
    if (_bgEscalateStep >= 1) return;
    _bgEscalateStep = 1;
    _log('[stage=music-keepalive] bg-escalate step=1 '
        'action=play result=started ct=$_lastCt '
        'dur=$_lastDuration err=$_lastErrCode rs=$_lastRs');
    _log('[stage=music-keepalive] bg-trackchange-wake '
        'ct=$_lastCt dur=$_lastDuration err=$_lastErrCode '
        'rs=$_lastRs ns=$_lastNs srcKind=$_lastSrcKind');
    _republishNowPlaying('trackchange-wake');
    await _runPlayAudio(force: true);
    await Future<void>.delayed(
        const Duration(milliseconds: 1500));
    if (generation != _generation ||
        _controller == null ||
        !_appInBackground) {
      return;
    }
    await _pollMetadata();
    _log('[stage=music-keepalive] bg-trackchange-wake '
        'result=play-retried playing=$_isPlaying '
        'ct=$_lastCt dur=$_lastDuration err=$_lastErrCode');
    _log('[stage=music-keepalive] bg-escalate step=1 '
        'action=play result=${_lastCtF >= 0.5 ? 'ct-advanced' : 'ct-stuck'} '
        'ct=$_lastCt stuckChecks=$_stuckChecks');
    // R108：play 后 ct 仍冻结只累积采样、绝不把已有
    // 计数清回 1；下一次后台检查仍不推进即升级 step2。
    if (_lastCtF < 0.5) {
      if (_stuckChecks < 1) _stuckChecks = 1;
      _bgSampleCt = _lastCtF;
      _bgSampleAt = DateTime.now();
    }
  }

  Future<void> _bgTrackWakeRetry(int generation) async {
    if (_bgLadderSuppressed) { _bgTrackWakeArmed = false; return; }
    if (!_bgTrackWakeArmed ||
        generation != _generation ||
        _controller == null ||
        !_appInBackground ||
        _userPaused) {
      return;
    }
    await _pollMetadata();
    if (generation != _generation ||
        _controller == null ||
        !_appInBackground ||
        _userPaused) {
      return;
    }
    final eligible = _lastSrcKind != 'data' && !_lastMuted;
    _bgTrackWakeArmed = false;
    if (_lastCtF >= 0.5 || !eligible || _lastRs < 3) return;
    if (_bgEscalateStep >= 1) return;
    _bgEscalateStep = 1;
    _log('[stage=music-keepalive] bg-escalate step=1 '
        'action=play result=started retry=1 ct=$_lastCt '
        'dur=$_lastDuration err=$_lastErrCode rs=$_lastRs');
    _log('[stage=music-keepalive] bg-trackchange-wake '
        'retry=1 ct=$_lastCt dur=$_lastDuration '
        'err=$_lastErrCode rs=$_lastRs ns=$_lastNs '
        'srcKind=$_lastSrcKind');
    _republishNowPlaying('trackchange-wake');
    await _runPlayAudio(force: true);
    if (_stuckChecks < 1) _stuckChecks = 1;
    _bgSampleCt = _lastCtF;
    _bgSampleAt = DateTime.now();
  }

  /// R103：后台 playing 态卡住判定。采样 ct 与时刻，
  /// 与上次后台检查对比：ct 增量 >=0.5 秒为真推进，
  /// 清卡住/error 计数；ct 连续两次检查不增长（或
  /// error 态持续两次检查），触发恢复。采样间隔太近
  /// （<3 秒，双通道备份触发）不计数，避免误判加载
  /// 中的新歌。R105：去掉 dur>20 门槛，选中元素非
  /// data: 源、非 muted/volume=0 即可判定（含
  /// dur=13/0）；换歌后首次采样只记录（采样在换歌
  /// 时已清），ct 从 0 起且 readyState<3 多等一轮；
  /// ct 距 dur 不足 1 秒直接下一首不等 ended。
  Future<void> _bgStuckCheck(int generation, String source) async {
    if (_bgLadderSuppressed) return;
    final now = DateTime.now();
    final sampleCt = _bgSampleCt;
    final sampleAt = _bgSampleAt;
    _bgSampleCt = _lastCtF;
    _bgSampleAt = now;
    if (_lastEnded) {
      // ended 由 bg-check 暂停路径切下一首；此处不清
      // 阶梯/计数，防同一首内反复重置（R108）。
      return;
    }
    final errorState = _lastErrCode > 0 || _lastDuration == 0;
    final eligible = _lastSrcKind != 'data' && !_lastMuted;
    // R106：换歌后首次采样不再只记录——真机（R105
    // 09:44）新歌 ct=0/dur=13 不推进，首采样被清零
    // 规则吞掉、下一采样用户已回前台，永远凑不齐两次。
    // 改：换歌后 ct=0、playing（调用方已保证）、
    // rs>=3、eligible 时首采样即算第 1 次卡住采样，
    // 下一次 ct 仍不推进即判定卡住触发恢复；条件不
    // 满足记 bg-stuck-blocked 原因，不静默。
    if (sampleCt == null || sampleAt == null) {
      if (_firstSampleAfterTrackChange) {
        _firstSampleAfterTrackChange = false;
        if (_lastCtF < 0.5 && _lastRs >= 3 && eligible) {
          _stuckChecks++;
          if (errorState) _errorChecks++;
          _log('[stage=music-keepalive] bg-stuck-sample '
              'first-after-track-change stuckChecks=$_stuckChecks '
              'ct=$_lastCt dur=$_lastDuration rs=$_lastRs '
              'srcKind=$_lastSrcKind muted=$_lastMuted');
        }
        // R107：first-sample 是正常推进路径（ct 已动或
        // 还在加载），不再记 blocked 刷屏；真正卡住由
        // bg-stuck-sample/recover 记录。
      }
      return;
    }
    if (now.difference(sampleAt) < const Duration(seconds: 3)) {
      // R107：sample-interval 是双通道正常去重，不记
      // blocked；已有卡住采样时才记，证明恢复在攒。
      if (_stuckChecks > 0 || _errorChecks > 0) {
        _log('[stage=music-keepalive] bg-stuck-blocked '
            'reason=sample-interval ct=$_lastCt '
            'stuckChecks=$_stuckChecks');
      }
      return;
    }
    // R105：ct 已接近 dur 且 dur>0，源卡住不发 ended
    // 时直接下一首，不等卡住计数攒满。
    if (_lastDuration > 0 &&
        _lastDuration - _lastCtF < 1 &&
        _lastSrcKind != 'data' &&
        !_lastMuted) {
      _bgSampleCt = _lastCtF;
      _bgSampleAt = DateTime.now();
      await _bgStuckRecover(generation, source, 'near-end');
      return;
    }
    final advanced = _lastCtF - sampleCt >= 0.5;
    if (advanced && _lastErrCode == 0) {
      _stuckChecks = 0;
      _errorChecks = 0;
      _stuckChecksAtRecover = 0;
      _bgEscalateStep = 0;
      _bgEscalateExhausted = false;
      _bgEscalateExhaustedLogged = false;
      _stuckGraceUsed = false;
      return;
    }
    // R105：选中元素是 data: 源或 muted/volume=0
    // （静音保活元素）时不判定，避免误伤；真歌
    // dur<=20 时 srcKind 记入恢复日志证明选对元素。
    // R106：被门槛挡住记 bg-stuck-blocked 原因。
    if (!eligible) {
      _log('[stage=music-keepalive] bg-stuck-blocked '
          'reason=not-eligible srcKind=$_lastSrcKind '
          'muted=$_lastMuted ct=$_lastCt dur=$_lastDuration');
      return;
    }
    // R105：刚切歌加载宽限——ct 还在 0 附近且
    // readyState<3 时多等一轮，每首只宽限一次。
    // R125：err>0 是加载失败不是加载中，不给宽限，
    // 直接计 error 卡住走阶梯（真机 err=4 时宽限
    // 反复触发、阶梯永不升级）。
    if (!advanced &&
        _lastErrCode == 0 &&
        _lastCtF < 0.5 &&
        _lastRs >= 0 &&
        _lastRs < 3 &&
        !_stuckGraceUsed) {
      _stuckGraceUsed = true;
      _log('[stage=music-keepalive] bg-stuck-blocked '
          'reason=loading-grace ct=$_lastCt rs=$_lastRs '
          'stuckChecks=$_stuckChecks');
      return;
    }
    if (!advanced && errorState) {
      _errorChecks++;
    } else {
      _errorChecks = 0;
    }
    if (!advanced) {
      _stuckChecks++;
    } else {
      _stuckChecks = 0;
    }
    if ((_stuckChecks >= 2 &&
            _stuckChecks - _stuckChecksAtRecover >=
                (_bgEscalateStep == 0 ? 2 : 1)) ||
        _errorChecks >= 2) {
      _stuckChecksAtRecover = _stuckChecks;
      _errorChecks = 0;
      // 恢复后以当前 ct 为新基线；stuckChecks 同一首内
      // 单调累积不清零，阶梯靠 _bgEscalateStep 升级。
      _bgSampleCt = _lastCtF;
      _bgSampleAt = DateTime.now();
      await _bgStuckRecover(
        generation,
        source,
        _lastErrCode > 0
            ? 'error'
            : (_lastDuration == 0 ? 'dur0' : 'ct-stuck'),
      );
    }
  }

  /// R108：卡住升级阶梯（后台、非用户暂停）。同一首
  /// 只走一遍：step1 play 唤醒（_bgTrackWake 已执行时
  /// 从 step2 起）→step2 元素 load() 重载后 play()→
  /// step3 seek 到 0.5 秒再 play()→step4 页面下一首
  /// handler/按钮→仍无效记 bg-escalate-exhausted 停
  /// 手不循环刷。near-end 直接 step4。ct 真推进或非空
  /// src/title 真换歌才重置阶梯。userPaused 再守一道。
  Future<void> _bgStuckRecover(
      int generation, String source, String reason) async {
    if (_bgLadderSuppressed) return;
    if (_bgStuckInFlight || _userPaused) {
      _log('[stage=music-keepalive] bg-stuck-blocked '
          'reason=${_userPaused ? 'user-paused' : 'in-flight'} '
          'recover=$reason ct=$_lastCt');
      return;
    }
    if (_bgEscalateExhausted) {
      if (!_bgEscalateExhaustedLogged) {
        _bgEscalateExhaustedLogged = true;
        _log('[stage=music-keepalive] bg-stuck-blocked '
            'reason=escalate-exhausted recover=$reason '
            'ct=$_lastCt stuckChecks=$_stuckChecks');
      }
      return;
    }
    final step = reason == 'near-end' ? 4 : _bgEscalateStep + 1;
    if (step > 4) {
      _bgEscalateExhausted = true;
      _log('[stage=music-keepalive] bg-escalate-exhausted '
          'reason=$reason ct=$_lastCt dur=$_lastDuration '
          'err=$_lastErrCode rs=$_lastRs ns=$_lastNs '
          'srcKind=$_lastSrcKind stuckChecks=$_stuckChecks');
      _republishNowPlaying('escalate-exhausted');
      return;
    }
    _bgEscalateStep = step;
    _bgStuckInFlight = true;
    _stuckAttempts++;
    final attempt = _stuckAttempts;
    final action = switch (step) {
      1 => 'play',
      2 => 'load-play',
      3 => 'seek-play',
      _ => 'next-track',
    };
    _log('[stage=music-keepalive] bg-escalate step=$step '
        'action=$action result=started reason=$reason '
        'ct=$_lastCt dur=$_lastDuration err=$_lastErrCode '
        'rs=$_lastRs ns=$_lastNs srcKind=$_lastSrcKind '
        'stuckChecks=$_stuckChecks source=$source');
    _log('[stage=music-keepalive] bg-stuck-recover '
        'attempt=$attempt action=$action reason=$reason '
        'ct=$_lastCt dur=$_lastDuration err=$_lastErrCode '
        'rs=$_lastRs ns=$_lastNs srcKind=$_lastSrcKind '
        'source=$source');
    _republishNowPlaying(reason);
    try {
      if (step == 4) {
        await _bgNextTrack(generation, source, force: true);
      } else if (step == 1) {
        await _runPlayAudio(force: true);
      } else {
        await _runEscalateAudio(step);
      }
      await Future<void>.delayed(
          const Duration(milliseconds: 1500));
      if (generation != _generation ||
          _controller == null ||
          !_appInBackground) {
        return;
      }
      await _pollMetadata();
      _log('[stage=music-keepalive] bg-escalate step=$step '
          'action=$action '
          'result=${_lastCtF >= 0.5 ? 'ct-advanced' : 'ct-stuck'} '
          'playing=$_isPlaying ct=$_lastCt '
          'dur=$_lastDuration err=$_lastErrCode '
          'stuckChecks=$_stuckChecks');
      _log('[stage=music-keepalive] bg-stuck-recover '
          'attempt=$attempt result=$action-done '
          'playing=$_isPlaying ct=$_lastCt '
          'dur=$_lastDuration err=$_lastErrCode');
    } finally {
      _bgStuckInFlight = false;
    }
  }

  /// R108：阶梯 step2/3 的元素级动作。step2 load()
  /// 重载当前 src 后延迟 play()；step3 seek 到 0.5 秒
  /// 再 play()。play Promise 结果经探针 pr 带回记
  /// auto-resume-result。只动探针选中的真音乐元素。
  Future<void> _runEscalateAudio(int step) async {
    final controller = _controller;
    if (controller == null) return;
    try {
      await controller.runJavaScript('''
(function(){
  $_pickAudioJs
  var a=cfPickAudio();
  if(!a||a.ended){return;}
  function cfPlay(){
    try{
      var p=a.play();
      if(p&&p.then){
        p.then(function(){window.__cfPlayResult='ok';},
               function(e){window.__cfPlayResult=(e&&e.name)||'error';});
      }else{window.__cfPlayResult='ok';}
    }catch(e){window.__cfPlayResult=(e&&e.name)||'error';}
  }
  try{
    if($step===2){
      a.load();
      setTimeout(cfPlay,800);
    }else{
      try{a.currentTime=0.5;}catch(e1){}
      cfPlay();
    }
  }catch(e2){window.__cfPlayResult=(e2&&e2.name)||'error';}
})()
''');
    } catch (_) {}
  }

  /// R93：后台触发下一首（判定口径见字段注释）。
  /// 优先调用探针钩到的 mediaSession nexttrack
  /// handler，否则点页面下一首按钮；两者都没有
  /// 诚实不动作并记日志。触发后等 1.5 秒探针确认
  /// 新曲在播；新曲已载入但暂停则补 play()；仍
  /// 未播且未超上限（2 次）由下一次周期检查重试。
  Future<void> _bgNextTrack(int generation, String source,
      {bool force = false}) async {
    // R103：force 为卡住恢复专用，绕过本计数 2 次上限，
    // 由 _stuckAttempts（每首最多 3 次）约束防死循环。
    if (_bgNextInFlight || (!force && _bgNextAttempts >= 2)) {
      return;
    }
    if (!_hasMsNext && !_hasNext) {
      _log('[stage=music-keepalive] bg-next-track '
          'result=no-entry source=$source');
      return;
    }
    _bgNextInFlight = true;
    _bgNextAttempts++;
    final attempt = _bgNextAttempts;
    _log('[stage=music-keepalive] bg-next-track '
        'attempt=$attempt via=${_hasMsNext ? 'handler' : 'button'} '
        'source=$source');
    try {
      final controller = _controller;
      if (controller == null) return;
      await controller.runJavaScript('''
(function(){
  try{
    if(window.__cfMsNext){
      window.__cfMsNext({action:'nexttrack'});
      return;
    }
  }catch(e){}
  $_findNextJs
  var b=cfFindNext();
  if(b){b.click();}
})()
''');
      await Future<void>.delayed(
          const Duration(milliseconds: 1500));
      if (generation != _generation ||
          _controller == null ||
          !_appInBackground) {
        return;
      }
      await _pollMetadata();
      if (!_isPlaying && !_lastEnded && !_userPaused) {
        // 新曲已载入但没自动播（后台 play 被页面
        // 冻结挡住时常见），补一次 play()。
        await _runPlayAudio();
        await Future<void>.delayed(
            const Duration(milliseconds: 800));
        await _pollMetadata();
      }
      _log('[stage=music-keepalive] bg-next-track '
          'attempt=$attempt '
          'result=${_isPlaying ? 'playing' : 'not-playing'} '
          'ended=$_lastEnded ct=$_lastCt');
    } catch (e) {
      _log('[stage=music-keepalive] bg-next-track '
          'attempt=$attempt result=error');
    } finally {
      _bgNextInFlight = false;
    }
  }

  /// 对页面 audio 元素执行 play() 并捕获 Promise 结果
  /// 写回 window.__cfPlayResult，下次探针带回记
  /// auto-resume-result（R89）。前台自愈与后台恢复
  /// 共用。R103：force 时元素未暂停也重试（卡住态
  /// playing=true 但 ct 不推进），带 error 先 load()
  /// 让页面换源重载再 play()。
  Future<void> _runPlayAudio({bool force = false}) async {
    final controller = _controller;
    if (controller == null) return;
    try {
      await controller.runJavaScript('''
(function(){
  $_pickAudioJs
  var a=cfPickAudio();
  if(a&&!a.ended&&(${force ? 'true' : 'false'}||a.paused)){
    try{
      if(a.error){try{a.load();}catch(e0){}}
      var p=a.play();
      if(p&&p.then){
        p.then(function(){window.__cfPlayResult='ok';},
               function(e){window.__cfPlayResult=(e&&e.name)||'error';});
      }else{
        window.__cfPlayResult='ok';
      }
    }catch(e){
      window.__cfPlayResult=(e&&e.name)||'error';
    }
  }
})()
''');
    } catch (_) {}
  }

  /// R87：开始显示加载层并挂 8 秒兜底清除（代次守卫，
  /// 旧会话计时不误清新会话）。
  void _beginLoading(int generation) {
    _loading = true;
    _loadingTimer?.cancel();
    _loadingTimer = Timer(const Duration(seconds: 8), () {
      if (generation != _generation) return;
      _clearLoading('timeout');
    });
  }

  void _clearLoading(String reason) {
    _loadingTimer?.cancel();
    _loadingTimer = null;
    if (!_loading) return;
    _loading = false;
    _log('[stage=music-keepalive] loading-cleared reason=$reason');
    notifyListeners();
  }

  /// R102：bg-keepalive-state 只在状态变化时记。
  /// 原生 start 每轮探针同步都回状态，逐条记会每 2 秒
  /// 刷一条淹没关键日志；签名不变不记。
  void _logKeepaliveState(String at, Object? state) {
    // R107：原生回的状态 Map 键序不稳定，排序后作签名，
    // 否则同一状态换个键序就误判变化刷屏。
    final key = state is Map
        ? (state.keys.map((k) => '$k=${state[k]}').toList()
              ..sort())
            .join('|')
        : '$state';
    if (key == _lastKeepaliveStateKey) return;
    _lastKeepaliveStateKey = key;
    _log('[stage=music-keepalive] bg-keepalive-state '
        'at=$at $state');
  }

  void _log(String message) => AppLogger.instance.info(
        message,
        screen: '媒体',
        operation: 'music-keepalive',
      );

  /// 日志用地址形态：只记 host:port/path，不记 query（可能
  /// 带凭据），与 config_page/config_qr_page 同口径。
  static String _logAddr(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return '(unparsed)';
    return '${uri.host}:${uri.port}${uri.path}';
  }

  /// 打开（或复用）保活网页并全屏呈现。
  ///
  /// [siteKey] 平台表路径传站点 key，独立音乐资源传
  /// 'music:<entryId>'，二维码卡片路径无站点身份传空串
  /// （此时只按 URL 判同一页）。[sourceId] 为打开时的当前
  /// 源 id（仅标识来源，R85 起换源不停播）。
  void open({
    required String title,
    required String url,
    required String siteKey,
    required String sourceId,

    /// R114：false = 后台隐藏加载（原生页直达自动
    /// 加载），网页不露面、原生页保持呈现；true 为
    /// 既有全屏呈现语义。
    bool showWebPage = true,
  }) {
    // R135：打开网页音乐即停外部曲目（单例只出一个声）。
    if (_externalActive) _stopExternal('replace-web');
    if (showWebPage) _cancelNativePageAutoLoad('open-web');
    final samePage = _controller != null &&
        (_url == url ||
            (siteKey.isNotEmpty &&
                _siteKey == siteKey &&
                _sourceId == sourceId));
    if (samePage) {
      // R113：打开网页与原生页互斥；R114 隐藏加载
      // 不动原生页呈现。
      if (showWebPage) _nativePageVisible = false;
      // 同一站重开：只重新呈现，绝不重载——重载会打断播放，
      // 正是本轮要修的问题。标题以最新站名为准。
      if (title.isNotEmpty) _title = title;
      // 身份补全：二维码卡先开（siteKey 空）后平台表重开
      // 同一页时补上站点身份，平台表「保活中」标识与切源
      // 判定才对得上；空值不覆盖已有身份。
      if (siteKey.isNotEmpty) _siteKey = siteKey;
      if (sourceId.isNotEmpty) _sourceId = sourceId;
      _visible = showWebPage;
      _startPolling();
      _log('[stage=music-keepalive] resume reused=true '
          'siteKey=$_siteKey addr=${_logAddr(_url)}');
      notifyListeners();
      return;
    }
    final replaced = _controller;
    if (replaced != null) {
      _log('[stage=music-keepalive] stop reason=replace '
          'siteKey=$_siteKey addr=${_logAddr(_url)}');
      // 旧页先 about:blank 掐断音频，再由代次 key 换掉
      // WebViewWidget 销毁旧平台视图，不与新页同时出声。
      unawaited(replaced.loadRequest(Uri.parse('about:blank')));
      _stopNative('replace');
      _clearNativeFailureState();
    }
    final generation = ++_generation;
    _title = title;
    _siteKey = siteKey;
    _sourceId = sourceId;
    _url = url;
    _visible = showWebPage;
    if (showWebPage) _nativePageVisible = false;
    _error = null;
    _clearMetadata();
    _beginLoading(generation);
    // R89：免手势播放。WKWebView 默认
    // mediaTypesRequiringUserActionForPlayback = .all，
    // 页面切歌/切音质后程序化 audio.play() 无用户手势
    // 被系统以 NotAllowedError 拒绝而暂停（R88 自愈的
    // evaluateJavaScript play() 同样无手势、同样被拒，
    // 故自愈没生效，真机仍播 1-2 秒自停）。音乐页专用
    // WebKit 参数：空集 = 音频+视频均免手势，
    // allowsInlineMediaPlayback=true 允许页内播放。
    // 只改音乐保活 WebView，配置页/HTML 源不动。
    final PlatformWebViewControllerCreationParams params =
        WebViewPlatform.instance is WebKitWebViewPlatform
            ? WebKitWebViewControllerCreationParams(
                allowsInlineMediaPlayback: true,
                mediaTypesRequiringUserAction:
                    const <PlaybackMediaTypes>{},
              )
            : const PlatformWebViewControllerCreationParams();
    final controller =
        WebViewController.fromPlatformCreationParams(params)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (progress) {
            if (generation != _generation) return;
            if (progress >= 90) _clearLoading('progress$progress');
          },
          onPageFinished: (_) {
            if (generation != _generation) return;
            _log('[stage=music-keepalive] loaded siteKey=$_siteKey '
                'addr=${_logAddr(_url)}');
            _error = null;
            _clearLoading('finished');
            notifyListeners();
          },
          onWebResourceError: (error) {
            // 只把主框架失败呈现为错误态，子资源失败不遮整页
            // （与 config_page/html_home_page 同口径）。
            if (error.isForMainFrame != true) return;
            if (generation != _generation) return;
            AppLogger.instance.warn(
              '[stage=music-keepalive] error siteKey=$_siteKey '
              'addr=${_logAddr(_url)} code=${error.errorCode} '
              'type=${error.errorType}',
              screen: '媒体',
              operation: 'music-keepalive',
            );
            _loadingTimer?.cancel();
            _loadingTimer = null;
            _loading = false;
            if (error.errorType ==
                WebResourceErrorType.webContentProcessTerminated) {
              // R86：内容进程被系统杀——不呈现错误态，标记
              // 待恢复：可见立刻 reload，后台等回前台自动
              // reload（didChangeAppLifecycleState）。
              _needsReload = true;
              _log('[stage=music-keepalive] content-terminated '
                  'visible=$_visible');
              if (_visible) {
                _needsReload = false;
                reload();
              }
              notifyListeners();
              return;
            }
            _error = '页面加载失败（错误码 ${error.errorCode}），请重试';
            // R114：自动加载期间主框架失败 = 直达失败，
            // 原生页诚实显示并保留「打开网页」。
            if (_nativePageAutoLoading) {
              _failNativePageAutoLoad(
                  'web-error-${error.errorCode}');
            }
            notifyListeners();
          },
        ),
      )
      ..loadRequest(Uri.parse(url));
    _controller = controller;
    _startPolling();
    _log('[stage=music-keepalive] open siteKey=$siteKey '
        'addr=${_logAddr(url)}');
    notifyListeners();
  }

  /// 左上角返回：只隐藏覆盖层，WebView 留在树里继续播，
  /// 迷你条随之出现。绝不在此销毁/重载。
  void hide({String reason = 'back'}) {
    if (_controller == null || !_visible) return;
    _visible = false;
    _log('[stage=music-keepalive] hide reason=$reason '
        'siteKey=$_siteKey addr=${_logAddr(_url)}');
    notifyListeners();
  }

  /// 重新呈现同一 WebView（不重载）。R113 起迷你条
  /// 点按改进原生页，本方法供原生页「打开网页」与
  /// 网页呈现路径用；与原生页互斥。
  void show() {
    if (_controller == null) return;
    _cancelNativePageAutoLoad('open-web');
    _nativePageVisible = false;
    if (_visible) {
      notifyListeners();
      return;
    }
    _visible = true;
    _startPolling();
    _log('[stage=music-keepalive] resume reused=true '
        'siteKey=$_siteKey addr=${_logAddr(_url)}');
    notifyListeners();
  }

  /// R113：打开原生音乐页（平台表 Apple Music 行）。
  /// R114 直达：无会话/无曲目时自动后台隐藏加载该
  /// 音乐源网页并自动续播/点播放（探针判定，见
  /// _maybeNativePageAutoPlay），不用先开网页选歌；
  /// 已有匹配会话且在播/有曲目时直接呈现不重载。
  /// 正在播其他音乐页时点此入口即切换到该源（原
  /// 播放停止，与 open 换页语义一致）。
  void openNativePage({
    required String title,
    required String url,
    required String siteKey,
    required String sourceId,
  }) {
    // R135：进网页音乐原生页即停外部曲目（同 open 口径）。
    if (_externalActive) _stopExternal('replace-native-page');
    _nativePageEntryTitle = title;
    _nativePageEntryUrl = url;
    _nativePageEntrySiteKey = siteKey;
    _nativePageEntrySourceId = sourceId;
    _visible = false;
    _nativePageVisible = true;
    final alreadyPlaying = nativePageMatchesSession &&
        (nativePageHasTrack || _isPlaying);
    final needsLoad = url.isNotEmpty && !alreadyPlaying;
    if (needsLoad) {
      _nativePageAutoLoading = true;
      _nativePageAutoLoadFailed = false;
      _nativePageAutoPlayAttempts = 0;
      _nativePageAutoPlayLastAt = null;
      _nativePageAutoLoadStartedAt = DateTime.now();
      _userPaused = false;
      _log('[stage=music-keepalive] native-page autoload '
          'start hasSession=${_controller != null} '
          'matches=$nativePageMatchesSession '
          'host=${Uri.tryParse(url)?.host ?? '-'}');
      open(
        title: title,
        url: url,
        siteKey: siteKey,
        sourceId: sourceId,
        showWebPage: false,
      );
      // open 隐藏加载不动呈现，这里再确认一次。
      _visible = false;
      _nativePageVisible = true;
      _armNativePageAutoLoadTimeout();
    } else if (_controller != null) {
      _startPolling();
    }
    _log('[stage=music-keepalive] native-page open '
        'hasSession=${_controller != null} '
        'matches=$nativePageMatchesSession '
        'hasTrack=$nativePageHasTrack '
        'autoLoad=$needsLoad '
        'host=${Uri.tryParse(url)?.host ?? '-'}');
    notifyListeners();
  }

  /// R114：自动加载 30 秒未出曲目播放判失败（页面
  /// 可能要登录/手动选歌），原生页诚实显示失败并
  /// 保留「打开网页」/重试，会话保留不销毁。
  void _armNativePageAutoLoadTimeout() {
    _nativePageAutoLoadTimer?.cancel();
    _nativePageAutoLoadTimer =
        Timer(const Duration(seconds: 30), () {
      if (!_nativePageAutoLoading) return;
      if (_isPlaying || _nativeActive) {
        _finishNativePageAutoLoad('playing');
        return;
      }
      _failNativePageAutoLoad('timeout');
      notifyListeners();
    });
  }

  void _finishNativePageAutoLoad(String reason) {
    if (!_nativePageAutoLoading) return;
    _nativePageAutoLoading = false;
    _nativePageAutoLoadFailed = false;
    _nativePageAutoLoadTimer?.cancel();
    _nativePageAutoLoadTimer = null;
    _log('[stage=music-keepalive] native-page autoload '
        'success reason=$reason '
        'attempts=$_nativePageAutoPlayAttempts');
  }

  void _failNativePageAutoLoad(String reason) {
    if (!_nativePageAutoLoading &&
        !_nativePageAutoLoadFailed) {
      // 非自动加载期间的网页错误不污染原生页状态。
      if (!_nativePageVisible) return;
    }
    _nativePageAutoLoading = false;
    _nativePageAutoLoadFailed = true;
    _nativePageAutoLoadTimer?.cancel();
    _nativePageAutoLoadTimer = null;
    _log('[stage=music-keepalive] native-page autoload '
        'failed reason=$reason '
        'attempts=$_nativePageAutoPlayAttempts');
  }

  void _cancelNativePageAutoLoad(String reason) {
    if (!_nativePageAutoLoading &&
        !_nativePageAutoLoadFailed) {
      return;
    }
    _nativePageAutoLoading = false;
    _nativePageAutoLoadFailed = false;
    _nativePageAutoLoadTimer?.cancel();
    _nativePageAutoLoadTimer = null;
    _log('[stage=music-keepalive] native-page autoload '
        'cancel reason=$reason');
  }

  /// R114：原生页失败态重试直达（同入口重新自动
  /// 加载；会话已在则复用同一 WebView 不重载，
  /// 只重新走自动播放判定）。
  void retryNativePageAutoLoad() {
    if (_nativePageEntryUrl.isEmpty) return;
    _log('[stage=music-keepalive] native-page autoload '
        'retry');
    openNativePage(
      title: _nativePageEntryTitle,
      url: _nativePageEntryUrl,
      siteKey: _nativePageEntrySiteKey,
      sourceId: _nativePageEntrySourceId,
    );
  }

  /// R114：自动加载期间每轮探针判定。页面自带续播
  /// 已在播 = 成功；页面就绪（有 audio 元素/UI 状态/
  /// 曲目元数据）但未播，先等 2 秒给页面自身续播，
  /// 之后每 2.5 秒尝试一次自动播放（mediaSession
  /// play handler → audio.play() → 页面播放钮，
  /// 探针/JS 真实判定，不造假），最多 8 次；用户
  /// 主动暂停闩锁中不尝试。成功后曲目/封面/进度
  /// 经既有探针与原生交接自然出现。
  void _maybeNativePageAutoPlay({
    required int generation,
    required bool pagePlaying,
    required String title,
  }) {
    if (!_nativePageAutoLoading) return;
    if (generation != _generation || _controller == null) {
      return;
    }
    if (pagePlaying || (_nativeActive && _nativePlaying)) {
      _finishNativePageAutoLoad(
          _nativeActive ? 'native-playing' : 'page-playing');
      notifyListeners();
      return;
    }
    // R115：交接/失败处理中不重复点播放钮；原生已
    // 交接（等出声/stall 判定）也不再点击。
    if (_nativeHandoffInFlight || _nativeFailureHandling ||
        _pendingNativeHash.isNotEmpty) {
      return;
    }
    if (_userPaused) {
      _cancelNativePageAutoLoad('user-paused');
      notifyListeners();
      return;
    }
    final started = _nativePageAutoLoadStartedAt;
    if (started == null) return;
    final elapsed = DateTime.now().difference(started);
    if (elapsed < const Duration(seconds: 2)) return;
    final ready = _lastElCount > 0 ||
        _lastPageUiState.isNotEmpty ||
        title.isNotEmpty ||
        !_loading;
    if (!ready) return;
    final last = _nativePageAutoPlayLastAt;
    if (last != null &&
        DateTime.now().difference(last) <
            const Duration(milliseconds: 2500)) {
      return;
    }
    if (_nativePageAutoPlayAttempts >= 8) return;
    _nativePageAutoPlayAttempts++;
    _nativePageAutoPlayLastAt = DateTime.now();
    final attempt = _nativePageAutoPlayAttempts;
    unawaited(() async {
      var action = 'none';
      try {
        final raw = await _controller
            ?.runJavaScriptReturningResult(
                _autoPlayJs);
        action = '$raw'.replaceAll('"', '').trim();
      } catch (_) {
        action = 'error';
      }
      _log('[stage=music-keepalive] native-page autoplay '
          'attempt=$attempt action=$action '
          'hasTrack=${title.isNotEmpty} els=$_lastElCount');
      await _pollMetadata();
    }());
  }

  /// R114：自动播放 JS。优先页面注册的 mediaSession
  /// play handler（页面自带续播入口），其次已有 src
  /// 的 audio 元素 play()，最后点页面播放钮（排除
  /// 上一首/下一首/播放列表类按钮防误点）。返回实际
  /// 动作名供日志判定，不记地址/曲目。
  static const String _autoPlayJs = '''
(function(){
  try{
    if(window.__cfMsPlay){
      window.__cfMsPlay({action:'play'});
      return 'ms-play';
    }
  }catch(e){}
  $_pickAudioJs
  var a=cfPickAudio();
  if(a&&(a.currentSrc||a.src)&&a.paused&&!a.ended){
    try{
      var p=a.play();
      if(p&&p.catch){p.catch(function(){});}
      return 'audio-play';
    }catch(e2){}
  }
  var els=document.querySelectorAll('button,[role="button"]');
  for(var i=0;i<els.length;i++){
    var e=els[i];
    var s=((e.getAttribute('aria-label')||'')+' '+
      (e.title||'')+' '+(e.textContent||''))
      .toLowerCase().trim();
    if(!s||s.length>40){continue;}
    if(s.indexOf('下一首')>=0||s.indexOf('上一首')>=0||
       s.indexOf('next')>=0||s.indexOf('prev')>=0||
       s.indexOf('播放列表')>=0||s.indexOf('playlist')>=0||
       s.indexOf('暂停')>=0||s.indexOf('pause')>=0){
      continue;
    }
    if(s.indexOf('播放')>=0||s==='play'||
       s.indexOf('play ')===0||s.indexOf(' play')>=0){
      e.click();
      return 'button-click';
    }
  }
  return 'none';
})()
''';

  /// R113：迷你条点按/上滑进原生页（入口即当前会话，
  /// 替代原来直接进网页；网页入口保留在原生页内）。
  void openNativePageForCurrent() {
    // R135：外部曲目迷你条点按进原生播放页（无网页，
    // 曲目/进度/控制走既有状态与外部回调）。
    if (_externalActive) {
      _nativePageEntryTitle = _title;
      _nativePageEntryUrl = '';
      _nativePageEntrySiteKey = '';
      _nativePageEntrySourceId = '';
      _nativePageVisible = true;
      notifyListeners();
      return;
    }
    if (_controller == null) return;
    openNativePage(
      title: _title,
      url: _url,
      siteKey: _siteKey,
      sourceId: _sourceId,
    );
  }

  /// R113：收起原生页回迷你条（无会话时整页关闭）。
  /// 播放不断，WebView 不销毁。
  void closeNativePage({String reason = 'dismiss'}) {
    if (!_nativePageVisible) return;
    _nativePageVisible = false;
    if (_controller != null) _startPolling();
    _log('[stage=music-keepalive] native-page close '
        'reason=$reason hasSession=${_controller != null}');
    notifyListeners();
  }

  /// R113：原生页「打开网页」：匹配会话直接呈现同一
  /// WebView 选歌/搜索（不重载）；无会话或入口是
  /// 另一个音乐页时按入口打开（换页语义同 open）。
  /// 选完经网页顶栏音符钮或迷你条回原生页。
  void openWebPageFromNativePage() {
    if (nativePageMatchesSession) {
      _log('[stage=music-keepalive] native-page open-web '
          'reused=true');
      show();
      return;
    }
    if (_nativePageEntryUrl.isEmpty) return;
    _log('[stage=music-keepalive] native-page open-web '
        'reused=false '
        'host=${Uri.tryParse(_nativePageEntryUrl)?.host ?? '-'}');
    open(
      title: _nativePageEntryTitle.isEmpty
          ? '网页音乐'
          : _nativePageEntryTitle,
      url: _nativePageEntryUrl,
      siteKey: _nativePageEntrySiteKey,
      sourceId: _nativePageEntrySourceId,
    );
  }

  /// R113：原生页进度条拖动 seek。原生接管走既有
  /// nativeSeek 通道并同步页面 ct（防页面 seek 判定
  /// 把旧页面进度当用户 seek 拉回）；网页播放直接
  /// 写页面 audio currentTime。暂停闩锁不变。
  void seekTo(double seconds) {
    // R135：外部曲目直接 nativeSeek，不碰页面。
    if (_externalActive) {
      var target = seconds < 0 ? 0.0 : seconds;
      final dur = durationSeconds;
      if (dur > 0 && target > dur) target = dur;
      _nativeCt = target;
      _lastCtF = target;
      _lastCt = target.round();
      notifyListeners();
      unawaited(() async {
        try {
          await _nativeChannel
              .invokeMethod('nativeSeek', {'position': target});
        } catch (_) {}
      }());
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    var target = seconds < 0 ? 0.0 : seconds;
    final dur = durationSeconds;
    if (dur > 0 && target > dur) target = dur;
    _log('[stage=music-keepalive] native-page seek '
        'to=${target.round()} native=$_nativeActive');
    if (_nativeActive) {
      _nativeCt = target;
      _lastCtF = target;
      _lastCt = target.round();
      _lastPageCtSyncAt = DateTime.now();
      notifyListeners();
      unawaited(() async {
        try {
          await _nativeChannel
              .invokeMethod('nativeSeek', {'position': target});
        } catch (_) {}
        await _runPageAudioControl('sync-ct', ct: target);
      }());
      return;
    }
    _lastCtF = target;
    _lastCt = target.round();
    notifyListeners();
    unawaited(() async {
      try {
        await controller.runJavaScript('''
(function(){
  $_pickAudioJs
  var a=cfPickAudio();
  if(a){try{a.currentTime=$target;}catch(e){}}
})()
''');
      } catch (_) {}
      await _pollMetadata();
    }());
  }

  /// 刷新当前页（顶栏刷新钮/错误态重试）：同一 controller
  /// reload，页面状态按网页自身刷新语义走。
  void reload() {
    final controller = _controller;
    if (controller == null) return;
    _error = null;
    _beginLoading(_generation);
    _log('[stage=music-keepalive] reload siteKey=$_siteKey '
        'addr=${_logAddr(_url)}');
    _stopNative('reload');
    notifyListeners();
    unawaited(controller.reload());
  }

  /// 停止并销毁：先 about:blank 掐断音频，再移除
  /// WebViewWidget（controller 置空后覆盖层不再挂它）。
  /// [reason]：user（迷你条/顶栏停止）/ resource-deleted
  /// （删掉正在播的音乐资源）/ replace 已在 open 内单独记
  /// 日志不走这里。
  void stop({String reason = 'user'}) {
    // R135：只有外部曲目（无网页会话）时走外部停止。
    if (_externalActive && _controller == null) {
      _stopExternal(reason);
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    _log('[stage=music-keepalive] stop reason=$reason '
        'siteKey=$_siteKey addr=${_logAddr(_url)}');
    _generation++;
    _loadingTimer?.cancel();
    _loadingTimer = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    // R88：关会话清自愈状态，旧计时不误恢复新会话。
    _autoResumeTimer?.cancel();
    _autoResumeTimer = null;
    _autoResumeAttempts = 0;
    _userPaused = false;
    // R90：关会话清前台/后台与 ct 诊断状态。
    _foregroundReleaseTimer?.cancel();
    _foregroundReleaseTimer = null;
    _appInBackground = false;
    // R91：关会话清后台检查计时与计数。
    for (final timer in _bgCheckTimers) {
      timer.cancel();
    }
    _bgCheckTimers.clear();
    _bgTrackWakeTimer?.cancel();
    _bgTrackWakeArmed = false;
    _bgEntryAt = null;
    _bgResumeAttempts = 0;
    _bgNextAttempts = 0;
    _bgNextInFlight = false;
    _lastDuration = 0;
    _lastEnded = false;
    _lastPaused = false;
    _hasMsNext = false;
    _hasMsPrev = false;
    _lastSrcKind = '';
    _lastElCount = 0;
    _lastKeepaliveStateKey = '';
    _lastCt = 0;
    _lastCtJumpAt = null;
    // R103：关会话清卡住恢复状态。
    _lastCtF = 0;
    _lastErrCode = 0;
    _lastRs = -1;
    _lastNs = -1;
    _bgSampleCt = null;
    _bgSampleAt = null;
    _stuckChecks = 0;
    _errorChecks = 0;
    _stuckAttempts = 0;
    _bgStuckInFlight = false;
    _lastMuted = false;
    _stuckGraceUsed = false;
    _bgErrorStuckSince = null;
    _bgCheckCount = 0;
    _lastBgCheckStateKey = '';
    _firstSampleAfterTrackChange = false;
    _emptyMetaChecks = 0;
    _bgEscalateStep = 0;
    _bgEscalateExhausted = false;
    _bgEscalateExhaustedLogged = false;
    _stuckChecksAtRecover = 0;
    _lastSrcHash = '';
    _stopNative('stop');
    _clearNativeFailureState();
    _clearMetadata();
    _controller = null;
    _visible = false;
    _nativePageVisible = false;
    _nativePageAutoLoading = false;
    _nativePageAutoLoadFailed = false;
    _nativePageAutoLoadTimer?.cancel();
    _nativePageAutoLoadTimer = null;
    _nativePageEntryTitle = '';
    _nativePageEntryUrl = '';
    _nativePageEntrySiteKey = '';
    _nativePageEntrySourceId = '';
    _loading = false;
    _error = null;
    _title = '';
    _siteKey = '';
    _sourceId = '';
    _url = '';
    unawaited(controller.loadRequest(Uri.parse('about:blank')));
    _needsReload = false;
    _syncNative();
    notifyListeners();
  }

  void _clearMetadata() {
    _trackTitle = '';
    _trackArtist = '';
    _artworkUrl = '';
    _isPlaying = false;
    _hasNext = false;
    _hasPrev = false;
  }

  /// R84：每 2 秒探针读一次页面曲目/播放状态（全屏与
  /// 迷你条期间都读，迷你条才跟得上切歌）。探针只读
  /// mediaSession 与 audio 元素，不改页面状态。
  /// R113：原生页呈现期间改每 1 秒（网页播放时进度
  /// 每秒更新；原生接管进度另有原生事件每秒）。
  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      Duration(seconds: _nativePageVisible ? 1 : 2),
      (_) => unawaited(_pollMetadata()),
    );
    unawaited(_pollMetadata());
  }

  /// 页面里找「下一首」按钮的共用 JS 片段（探针判有无、
  /// 控制时点击）：按 aria-label/title/文本匹配中英文，
  /// 只认按钮类元素，不误点普通链接。
  static const String _findNextJs = '''
function cfFindNext(){
  var els=document.querySelectorAll('button,[role="button"]');
  for(var i=0;i<els.length;i++){
    var e=els[i];
    var s=((e.getAttribute('aria-label')||'')+' '+(e.title||'')+' '+(e.textContent||'')).toLowerCase();
    if(s.indexOf('下一首')>=0||s.indexOf('next')>=0||s.indexOf('skip')>=0){return e;}
  }
  return null;
}
''';

  /// R102：页面里找「上一首」按钮（与 cfFindNext 同口径）。
  static const String _findPrevJs = '''
function cfFindPrev(){
  var els=document.querySelectorAll('button,[role="button"]');
  for(var i=0;i<els.length;i++){
    var e=els[i];
    var s=((e.getAttribute('aria-label')||'')+' '+(e.title||'')+' '+(e.textContent||'')).toLowerCase();
    if(s.indexOf('上一首')>=0||s.indexOf('previous')>=0||s.indexOf('prev')>=0){return e;}
  }
  return null;
}
''';

  /// R102：选真正在播音乐的媒体元素。真机日志证明页面
  /// 第一个 audio 元素是 dur=13、ct 恒 0 的静音保活/
  /// 预览元素，旧探针 querySelector 只取第一个，
  /// ended 永不触发、后台自动下一首从不执行。改枚举
  /// 全部 audio/video 打分选最高：长时长、未暂停、
  /// 已结束（播完待切歌）加分；data: 源、短时长、
  /// muted/volume=0 大幅扣分（静音保活特征）。
  static const String _pickAudioJs = '''
function cfSrcKind(src){
  if(!src){return 'none';}
  if(src.indexOf('data:')===0){return 'data';}
  if(src.indexOf('blob:')===0){return 'blob';}
  try{return new URL(src).host;}catch(e){return 'other';}
}
function cfPickAudio(){
  var els=document.querySelectorAll('audio,video');
  var best=null,bestScore=-100000;
  for(var i=0;i<els.length;i++){
    var e=els[i];
    var src=e.currentSrc||e.src||'';
    var dur=isFinite(e.duration)?e.duration:0;
    var score=0;
    if(dur>60){score+=100;}
    else if(dur>20){score+=40;}
    else if(dur>0){score-=60;}
    if(!e.paused&&!e.ended){score+=50;}
    if(e.ended&&dur>20){score+=45;}
    if(e.currentTime>10){score+=20;}
    if(e.__cfNative){score+=200;}
    if(src.indexOf('data:')===0){score-=100;}
    if(e.muted||e.volume===0){score-=80;}
    if(!src){score-=30;}
    if(score>bestScore){bestScore=score;best=e;}
  }
  return best;
}
''';

  static const String _probeJs = '''
(function(){
  try{
    $_findNextJs
    $_findPrevJs
    $_pickAudioJs
    // R93：钩住页面之后注册的 mediaSession nexttrack
    // handler（mediaSession 本身不暴露已注册 handler，
    // 只能捕获注册动作；页面若在探针首次运行前已注册
    // 则钩不到，退回点下一首按钮）。只记录引用，
    // 原注册照常转发，不改页面行为。
    try{
      if(navigator.mediaSession&&!window.__cfMsHooked){
        window.__cfMsHooked=true;
        var orig=navigator.mediaSession.setActionHandler.bind(navigator.mediaSession);
        navigator.mediaSession.setActionHandler=function(action,handler){
          if(action==='play'){window.__cfMsPlay=handler;}
          if(action==='nexttrack'){window.__cfMsNext=handler;}
          if(action==='previoustrack'){window.__cfMsPrev=handler;}
          return orig(action,handler);
        };
      }
    }catch(e3){}
    var m=(navigator.mediaSession&&navigator.mediaSession.metadata)||null;
    var a=cfPickAudio();
    // R90 诊断（只读）：给 audio 元素挂一次性事件监听，
    // 记录最近事件序列（名@相对秒），探针带回后清空；
    // 区分页面自停（emptied/error/stalled 后 pause）与
    // 外部打断（无先兆 pause）。不改页面状态。
    var ev='';
    var srcCh=false;
    var srcHost='';
    var srcH='';
    if(a){
      if(!a.__cfHooked){
        a.__cfHooked=true;
        window.__cfEv=[];
        window.__cfEvT0=Date.now();
        var names=['play','playing','pause','error','stalled','waiting','emptied','loadstart','canplay'];
        for(var i=0;i<names.length;i++){
          (function(n){
            a.addEventListener(n,function(){
              var rel=Math.round((Date.now()-window.__cfEvT0)/100)/10;
              window.__cfEv.push(n+'@'+rel);
              if(window.__cfEv.length>12){window.__cfEv.shift();}
            });
          })(names[i]);
        }
      }
      if(window.__cfEv&&window.__cfEv.length){
        ev=window.__cfEv.join(',');
        window.__cfEv=[];
      }
      var src=a.currentSrc||a.src||'';
      // R108：src 变空（emptied/error 重载）不更新
      // __cfSrc，恢复非空不再误报换歌反复重置卡住
      // 计数；srcH 为不可逆哈希只判真变化不记 URL。
      if(src){
        var h=5381;
        for(var j=0;j<src.length;j++){
          h=((h<<5)+h+src.charCodeAt(j))>>>0;
        }
        srcH=h.toString(16);
        if(window.__cfSrc&&window.__cfSrc!==src){
          srcCh=true;
        }
        window.__cfSrc=src;
      }
      try{srcHost=src?new URL(src).host:'';}catch(e2){srcHost='';}
    }
    // R89：带回上次自愈 play() 的 Promise 结果并清掉，
    // 只读扩展，不改页面状态。
    var pr=window.__cfPlayResult||'';
    window.__cfPlayResult='';
    var art='';
    if(m&&m.artwork&&m.artwork.length){
      art=m.artwork[m.artwork.length-1].src||'';
    }
    // R111：页面播放 UI 状态。按钮 aria-label/title/
    // 文本出现「暂停/pause」=UI 显示播放中，出现
    // 「播放/play」=UI 显示已暂停；两者都有（隐藏按钮
    // 并存）判不了留空，再退 mediaSession
    // playbackState。只读不改页面。
    var msState='';
    try{
      msState=(navigator.mediaSession&&
        navigator.mediaSession.playbackState)||'';
    }catch(e4){}
    var btnState='';
    try{
      var bels=document.querySelectorAll('button,[role="button"]');
      var hasPauseBtn=false,hasPlayBtn=false;
      for(var bi=0;bi<bels.length;bi++){
        var be=bels[bi];
        var bl=((be.getAttribute('aria-label')||'')+' '+
          (be.title||'')+' '+(be.textContent||''))
          .toLowerCase().trim();
        if(!bl||bl.length>40){continue;}
        if(bl.indexOf('暂停')>=0||bl==='pause'||
           bl.indexOf('pause ')===0||
           bl.indexOf(' pause')>=0){hasPauseBtn=true;}
        if(bl.indexOf('播放')>=0||bl==='play'||
           bl.indexOf('play ')===0||
           bl.indexOf(' play')>=0){hasPlayBtn=true;}
      }
      if(hasPauseBtn&&!hasPlayBtn){btnState='playing';}
      else if(hasPlayBtn&&!hasPauseBtn){btnState='paused';}
    }catch(e5){}
    var uiState=btnState||
      ((msState==='playing'||msState==='paused')?msState:'');
    return JSON.stringify({
      t:m?(m.title||''):'',
      ar:m?(m.artist||''):'',
      art:art,
      playing:a?(!a.paused&&!a.ended):false,
      ended:a?!!a.ended:false,
      paused:a?!!a.paused:false,
      dur:(a&&isFinite(a.duration))?Math.round(a.duration):0,
      msNext:!!window.__cfMsNext,
      msPrev:!!window.__cfMsPrev,
      srcKind:a?cfSrcKind(a.currentSrc||a.src||''):'',
      els:document.querySelectorAll('audio,video').length,
      ct:a?Math.round(a.currentTime||0):0,
      ctf:a?Math.round((a.currentTime||0)*10)/10:0,
      err:(a&&a.error)?(a.error.code||0):0,
      pr:pr,
      ev:ev,
      srcCh:srcCh,
      srcH:srcH,
      srcHost:srcHost,
      srcUrl:(function(){var u=a?(a.currentSrc||a.src||''):'';return (u.indexOf('http://')===0||u.indexOf('https://')===0)?u:'';})(),
      cookie:(function(){try{return document.cookie||'';}catch(e4){return '';}})(),
      muted:a?!!(a.muted||a.volume===0):false,
      rs:a?a.readyState:-1,
      ns:a?a.networkState:-1,
      ui:uiState,
      ms:msState,
      docT:document.title||'',
      next:!!cfFindNext(),
      prev:!!cfFindPrev()||!!window.__cfMsPrev
    });
  }catch(e){
    return JSON.stringify({t:'',ar:'',art:'',playing:false,ended:false,paused:false,dur:0,msNext:false,msPrev:false,srcKind:'',els:0,ct:0,ctf:0,err:0,pr:'',ev:'',srcCh:false,srcH:'',srcHost:'',srcUrl:'',cookie:'',muted:false,rs:-1,ns:-1,ui:'',ms:'',docT:'',next:false,prev:false});
  }
})()
''';

  Future<void> _pollMetadata() async {
    final controller = _controller;
    if (controller == null || _polling) return;
    _polling = true;
    final generation = _generation;
    try {
      final raw =
          await controller.runJavaScriptReturningResult(_probeJs);
      if (generation != _generation || _controller == null) return;
      final map = _decodeProbe(raw);
      if (map == null) return;
      // R87：探针能读到 DOM 即页面已渲染，加载层立即清，
      // 不等可能永不来的 onPageFinished。
      if (_loading) _clearLoading('probe');
      // R89：自愈 play() 结果回传日志（ok 或错误名，
      // 如 NotAllowedError），判定手势策略是否仍拦截。
      final playResult = (map['pr'] as String? ?? '').trim();
      if (playResult.isNotEmpty) {
        _log('[stage=music-keepalive] auto-resume-result '
            '${playResult == 'ok' ? 'ok' : 'err=$playResult'}');
      }
      final title = (map['t'] as String? ?? '').trim();
      final artist = (map['ar'] as String? ?? '').trim();
      final art = (map['art'] as String? ?? '').trim();
      final playing = map['playing'] == true;
      // R111：页面 UI 状态与页面标题（判定口径见探针）。
      final pageUiState = (map['ui'] as String? ?? '').trim();
      final docTitle = (map['docT'] as String? ?? '').trim();
      if (docTitle.isNotEmpty) _lastPageDocTitle = docTitle;
      final next = map['next'] == true;
      final prev = map['prev'] == true;
      final ctNow = (map['ct'] as num?)?.toInt() ?? 0;
      // R93：后台切歌判定字段先落状态（下方相等早退
      // 不得吞掉 ended/dur 变化）。
      _lastDuration = (map['dur'] as num?)?.toInt() ?? 0;
      _lastEnded = map['ended'] == true;
      _lastPaused = map['paused'] == true;
      _hasMsNext = map['msNext'] == true;
      _hasMsPrev = map['msPrev'] == true;
      _lastSrcKind = (map['srcKind'] as String? ?? '').trim();
      _lastElCount = (map['els'] as num?)?.toInt() ?? 0;
      // R103：卡住判定字段（精确 ct/error code/rs/ns）。
      _lastCtF = (map['ctf'] as num?)?.toDouble() ??
          ctNow.toDouble();
      _lastErrCode = (map['err'] as num?)?.toInt() ?? 0;
      _lastMuted = map['muted'] == true;
      _lastRs = (map['rs'] as num?)?.toInt() ?? -1;
      _lastNs = (map['ns'] as num?)?.toInt() ?? -1;
      if (playing) {
        // 新曲在播：后台恢复/切歌计数重置，下一首
        // 播完时重新有预算。
        _bgResumeAttempts = 0;
        _bgNextAttempts = 0;
      }
      // R90：audio 事件序列诊断（只记事件名/相对秒/
      // readyState/networkState/src 是否变化+host，
      // 不记完整 URL/歌名）。
      final audioEvents = (map['ev'] as String? ?? '').trim();
      final srcChanged = map['srcCh'] == true;
      if (audioEvents.isNotEmpty || srcChanged) {
        _log('[stage=music-keepalive] audio-events=$audioEvents '
            'rs=${map['rs']} ns=${map['ns']} '
            'srcChanged=$srcChanged '
            'srcHost=${map['srcHost'] ?? ''} ct=$ctNow');
      }
      // R90：ct 明显回跳或换歌 = 新一轮（切歌/切音质
      // 重载），自愈计数重置，giveup 后新一轮可再救。
      if (ctNow < _lastCt - 2 ||
          (title.isNotEmpty && title != _trackTitle)) {
        _lastCtJumpAt = DateTime.now();
        _autoResumeAttempts = 0;
      }
      // R108：只有非空 src 哈希真变化、或非空 title
      // 真变化才算换歌清零。src/title 变空再恢复
      // （emptied/error 重载、metadata 抖动）是同一首，
      // 不得重置 stuckChecks/阶梯、不得重武装唤醒——
      // R107 真机正是被此反复清回 stuckChecks=1、
      // play 唤醒每约 6 秒重复、更强恢复永不触发。
      final srcHash = (map['srcH'] as String? ?? '').trim();
      final trueSrcChange = srcHash.isNotEmpty &&
          _lastSrcHash.isNotEmpty &&
          srcHash != _lastSrcHash;
      if (srcHash.isNotEmpty) _lastSrcHash = srcHash;
      final trueTitleChange = title.isNotEmpty &&
          _trackTitle.isNotEmpty &&
          title != _trackTitle;
      final lastChange = _lastTrackChangeAt;
      final sameTransition = lastChange != null &&
          DateTime.now().difference(lastChange) <
              const Duration(seconds: 4);
      // R125：error 态（err>0）下的 src/title 变化多
      // 是页面对同一首坏歌换源重试，不算真换歌，不
      // 重置卡住计数/阶梯/宽限；新歌真播起来 err 清
      // 零且 ct 推进时由 advanced 路径统一重置。
      if ((trueSrcChange || trueTitleChange) &&
          !sameTransition &&
          _lastErrCode == 0) {
        _lastTrackChangeAt = DateTime.now();
        _stuckAttempts = 0;
        _stuckChecks = 0;
        _errorChecks = 0;
        _stuckChecksAtRecover = 0;
        _bgEscalateStep = 0;
        _bgEscalateExhausted = false;
        _bgEscalateExhaustedLogged = false;
        _stuckGraceUsed = false;
        _bgSampleCt = null;
        _bgSampleAt = null;
        _firstSampleAfterTrackChange = true;
        _emptyMetaChecks = 0;
        if (_appInBackground && !_userPaused) {
          _scheduleBgTrackWake(generation);
        }
      } else if (((srcChanged ||
                  (title.isEmpty && _trackTitle.isNotEmpty)) ||
              ((trueSrcChange || trueTitleChange) &&
                  _lastErrCode > 0)) &&
          (_stuckChecks > 0 || _bgEscalateStep > 0)) {
        _log('[stage=music-keepalive] bg-trackchange-ignored '
            'srcChanged=$srcChanged titleEmpty=${title.isEmpty} '
            'err=$_lastErrCode '
            'stuckChecks=$_stuckChecks '
            'escalateStep=$_bgEscalateStep ct=$ctNow');
      }
      _lastCt = ctNow;
      // R109：原生交接判定（src 变化/首次播放）与页面
      // 同步（用户页面暂停/seek/进度回写）。交接后网页
      // 元素被 pause+muted，探针 playing=false 是预期
      // 状态，下方跃迁/自愈逻辑在原生接管时整体跳过，
      // _isPlaying 以原生状态为准（迷你条/同步签名）。
      unawaited(_maybeNativeHandoff(
        generation: generation,
        srcUrl: (map['srcUrl'] as String? ?? '').trim(),
        srcHash: srcHash,
        pagePlaying: playing,
        pageCt: _lastCtF,
        title: title,
        artist: artist,
        art: art,
        cookie: (map['cookie'] as String? ?? '').trim(),
        pageUiState: pageUiState,
        prevPageUiState: _lastPageUiState,
      ));
      // R111：本轮 UI 状态留作下一轮的「点击前状态」。
      if (pageUiState.isNotEmpty) {
        _lastPageUiState = pageUiState;
      }
      // R114：原生页直达自动加载判定（成功/自动播放
      // 尝试），在原生接管早退之前，保证交接后也能
      // 判成功收尾。
      _maybeNativePageAutoPlay(
        generation: generation,
        pagePlaying: playing,
        title: title,
      );
      if (_nativeActive) {
        if (_isPlaying != _nativePlaying) {
          _isPlaying = _nativePlaying;
          notifyListeners();
        }
        // 元数据仍跟页面走（切歌后标题/封面更新）。
        if (title != _trackTitle ||
            artist != _trackArtist ||
            art != _artworkUrl ||
            next != _hasNext ||
            prev != _hasPrev) {
          _trackTitle = title;
          _trackArtist = artist;
          _artworkUrl = art;
          _hasNext = next;
          _hasPrev = prev;
          _syncNative();
          notifyListeners();
        } else if (_nativePageVisible) {
          // R113：原生页进度/状态每轮刷新。
          notifyListeners();
        }
        return;
      }
      // R88：playing 跃迁单独记录+自愈判定（ct 只记秒数，
      // 不记歌名）。跃迁发生在下面相等早退之前判定，
      // playing 变化本身已使相等不成立，不会被早退吞掉。
      if (playing != _isPlaying) {
        final ct = (map['ct'] as num?)?.toInt() ?? 0;
        _log('[stage=music-keepalive] playing-change '
            'from=$_isPlaying to=$playing ct=$ct');
        if (playing) {
          _userPaused = false;
          final lastResume = _lastAutoResumeAt;
          if (lastResume == null ||
              DateTime.now().difference(lastResume).inSeconds >= 10) {
            _autoResumeAttempts = 0;
          }
        } else if (map['ended'] != true) {
          // R91：页面内主动暂停上闩。真机 R90 前台连播
          // 正常，但用户在网页里点暂停后被自愈拉起
          // （「点击暂停，歌曲暂停不了」）——探针读不到
          // 页面内点按意图，只能从 audio 事件形态判：
          // 页面可见、前台、readyState>=3（数据够播）、
          // ct>3、src 未变、且 pause 前无紧邻的
          // error/stalled/emptied/loadstart（切歌/切
          // 音质重载通常伴随这些），判定为用户主动
          // 暂停，与迷你条/锁屏 toggle 同闩，自愈禁止
          // 直到观察到再次播放。visible-ct>10 护栏
          // 保留作第二道（_maybeAutoResume 内）。
          final rs = (map['rs'] as num?)?.toInt() ?? -1;
          // R110：原生失败处理期间页面元素是我们
          // pause+mute 的，其 pause 不是用户意图，
          // 不上闩、不自愈，等重探/重试/回退决定。
          if (!_nativeFailureHandling &&
              _visible &&
              !_appInBackground &&
              rs >= 3 &&
              ct > 3 &&
              !srcChanged &&
              _isCleanPause(audioEvents)) {
            _userPaused = true;
            _autoResumeTimer?.cancel();
            _autoResumeTimer = null;
            _log('[stage=music-keepalive] user-pause-latch '
                'reason=inpage ct=$ct rs=$rs');
          }
          // R91：进后台头 5 秒的暂停只走后台专用恢复
          // （_scheduleBgChecks），不与前台自愈双重
          // 恢复；之后后台自停仍走既有自愈。
          final bgEntry = _bgEntryAt;
          final inBgEntryWindow = _appInBackground &&
              bgEntry != null &&
              DateTime.now().difference(bgEntry).inSeconds < 5;
          if (!inBgEntryWindow && !_nativeFailureHandling) {
            _maybeAutoResume(generation, ct);
          }
        }
      }
      final hadMeta = hasMetadata;
      if (title == _trackTitle &&
          artist == _trackArtist &&
          art == _artworkUrl &&
          playing == _isPlaying &&
          next == _hasNext &&
          prev == _hasPrev) {
        // R113：曲目没变但原生页进度要每秒走。
        if (_nativePageVisible) notifyListeners();
        return;
      }
      _trackTitle = title;
      _trackArtist = artist;
      _artworkUrl = art;
      _isPlaying = playing;
      _hasNext = next;
      _hasPrev = prev;
      if (hadMeta != hasMetadata) {
        // 只记有无元数据，不记歌名/封面地址。
        _log('[stage=music-keepalive] metadata '
            'has=${hasMetadata} playing=$_isPlaying next=$_hasNext');
      }
      // R86：播放/暂停/切歌即同步原生保活与锁屏信息；
      // 探针轮询在静音保活下后台继续跑，锁屏跟得上切歌。
      _syncNative();
      notifyListeners();
    } catch (_) {
      // 页面未就绪/已销毁时探针抛错属正常，下一轮再读。
    } finally {
      _polling = false;
    }
  }

  /// runJavaScriptReturningResult 回值形态各平台不一：
  /// 可能是 JSON 字符串、被再包一层引号的字符串，或已解
  /// 的 Map；逐层尝试，解不出返回 null 不猜。
  Map<String, dynamic>? _decodeProbe(Object? raw) {
    Object? value = raw;
    for (var i = 0; i < 3; i++) {
      if (value is Map) {
        return value.map((k, v) => MapEntry(k.toString(), v));
      }
      if (value is String && value.isNotEmpty) {
        try {
          value = jsonDecode(value);
          continue;
        } catch (_) {
          return null;
        }
      }
      return null;
    }
    return null;
  }

  /// R91：探针事件序列（名@相对秒，逗号分隔）里最后
  /// 一个 pause 是否为「干净暂停」：其前没有紧邻的
  /// error/stalled/emptied/loadstart。切歌/切音质重载
  /// 的 pause 通常伴随这些事件或 src 变化，不算用户
  /// 主动暂停；无先兆的干净 pause 在页面可见时判为
  /// 用户在网页内点的暂停。无 pause 事件返回 false。
  bool _isCleanPause(String audioEvents) {
    if (audioEvents.isEmpty) return false;
    final names = audioEvents
        .split(',')
        .map((e) => e.split('@').first.trim())
        .toList();
    final pauseIndex = names.lastIndexOf('pause');
    if (pauseIndex < 0) return false;
    const bad = <String>{'error', 'stalled', 'emptied', 'loadstart'};
    for (var i = 0; i < pauseIndex; i++) {
      if (bad.contains(names[i])) return false;
    }
    return true;
  }

  /// R88：自停自愈（判定口径见字段注释）。用户主动
  /// 暂停闩锁中、或 3 秒内刚有 toggle/遥控意图（遥控
  /// 经 togglePlay 转发，同样记时）、或连续已恢复
  /// 3 次，都不再恢复，避免与用户/页面打架。
  void _maybeAutoResume(int generation, int ct) {
    if (_userPaused) return;
    // 页面可见且已播过 10 秒、且最近 5 秒无切歌/ct
    // 回跳的暂停，多半是用户在网页内自己点的暂停
    // （探针读不到该意图），不与用户打架；刚切歌/
    // 切音质（ct 回跳）后的自停即使 ct>10 也在自愈
    // 范围内（R90 收窄护栏，避免误判）。
    final lastJump = _lastCtJumpAt;
    final recentJump = lastJump != null &&
        DateTime.now().difference(lastJump).inSeconds < 5;
    if (_visible && ct > 10 && !recentJump) {
      _log('[stage=music-keepalive] auto-resume-skip '
          'reason=visible-ct ct=$ct');
      return;
    }
    final lastToggle = _lastToggleAt;
    if (lastToggle != null &&
        DateTime.now().difference(lastToggle).inSeconds < 3) {
      return;
    }
    // 距上次自愈超过 60 秒视为新一轮，连续计数清零。
    final lastResume = _lastAutoResumeAt;
    if (lastResume != null &&
        DateTime.now().difference(lastResume).inSeconds >= 60) {
      _autoResumeAttempts = 0;
    }
    if (_autoResumeAttempts >= 3) {
      _log('[stage=music-keepalive] auto-resume-giveup '
          'attempts=$_autoResumeAttempts');
      return;
    }
    _autoResumeTimer?.cancel();
    _autoResumeTimer = Timer(const Duration(seconds: 2), () {
      if (generation != _generation || _controller == null) return;
      if (_isPlaying || _userPaused) return;
      _autoResumeAttempts++;
      _lastAutoResumeAt = DateTime.now();
      _log('[stage=music-keepalive] auto-resume '
          'attempt=$_autoResumeAttempts');
      unawaited(() async {
        await _runPlayAudio();
        await _pollMetadata();
      }());
    });
  }

  /// R109/R110：原生交接判定。每轮探针调用：
  /// - 候选 src（未接管时页面在播 / 已接管时 src
  ///   哈希真变化）先防抖：稳定 1.5 秒才交原生，
  ///   中间态 URL 不交、不拉黑；防抖期间页面元素
  ///   只 muted 防双声、不 pause，不影响页面解析。
  /// - R111 已接管且同 src 页面元素自己播起来（交接
  ///   3 秒后）：以原生状态为准判定——原生已暂停=
  ///   用户点播放→恢复原生；原生播放中且点击前页面
  ///   UI 显示播放态=用户点的是暂停钮（页面因元素被
  ///   我们 pause 而误调 play）→暂停原生；其余（UI
  ///   显示暂停态/判不了）默认元素 play=要播放，原生
  ///   本就在播则保持播放、只重新 pause 页面防双声。
  ///   旧版一律判暂停，真机页面点播放反而把原生
  ///   暂停、反复 native-page-toggle action=pause。
  ///   页面 UI 由播放态跃迁暂停态（元素未播、非我们
  ///   pause-mute 所为、页面可见）同样判暂停意图。
  /// - 已接管同 src 页面进度与原生差 >8 秒：判定
  ///   用户在页面 seek → 原生跳到页面进度。
  /// - 其余：每 5 秒把原生进度回写页面
  ///   currentTime，页面歌词/进度条尽量跟上。
  Future<void> _maybeNativeHandoff({
    required int generation,
    required String srcUrl,
    required String srcHash,
    required bool pagePlaying,
    required double pageCt,
    required String title,
    required String artist,
    required String art,
    required String cookie,
    required String pageUiState,
    required String prevPageUiState,
  }) async {
    if (generation != _generation || _controller == null) return;
    if (cookie.isNotEmpty) _lastPageCookie = cookie;
    if (srcUrl.isNotEmpty && srcHash.isNotEmpty) {
      _lastProbeSrcUrl = srcUrl;
      _lastProbeSrcHash = srcHash;
      _lastProbeTitle = title;
      _lastProbeArtist = artist;
      _lastProbeArt = art;
      _lastProbeCt = pageCt;
    }
    if (_nativeHandoffInFlight || _nativeFailureHandling) return;
    if (srcUrl.isEmpty || srcHash.isEmpty) return;
    final host = Uri.tryParse(srcUrl)?.host ?? '';
    if (!_nativeActive) {
      if (!pagePlaying || _userPaused) {
        await _cancelNativeDebounce(restorePage: true);
        return;
      }
      if (_nativeHashBlocked(srcHash)) {
        // 临时拉黑期内网页播放；防抖时 muted 过的
        // 元素恢复出声，不被静音卡住。
        await _cancelNativeDebounce(restorePage: true);
        return;
      }
      await _debounceNativeHandoff(
        generation: generation,
        srcUrl: srcUrl,
        srcHash: srcHash,
        host: host,
        position: pageCt,
        title: title,
        artist: artist,
        art: art,
      );
      return;
    }
    if (srcHash != _nativeSrcHash) {
      if (_nativeHashBlocked(srcHash)) {
        // 新 src 在 10 分钟临时拉黑期内：回退网页
        // 播新曲，不延长拉黑、不拉黑旧曲。
        await _cancelNativeDebounce(restorePage: false);
        await _nativeFallback('new-src-blocked-temp',
            blockCurrent: false);
        return;
      }
      _nativeEndedAwaitingNext = false;
      _nativeNextRetryTimer?.cancel();
      await _debounceNativeHandoff(
        generation: generation,
        srcUrl: srcUrl,
        srcHash: srcHash,
        host: host,
        position: pageCt < 3 ? pageCt : 0,
        title: title,
        artist: artist,
        art: art,
      );
      return;
    }
    // 页面 src 回到原生当前曲：中间态候选作废。
    if (_pendingNativeHash.isNotEmpty &&
        _pendingNativeHash != srcHash) {
      await _cancelNativeDebounce(restorePage: false);
    }
    // 单曲循环：原生播完后页面重播同一 src，重新交接。
    if (_nativeEndedAwaitingNext && pagePlaying) {
      _nativeEndedAwaitingNext = false;
      _nativeNextRetryTimer?.cancel();
      await _debounceNativeHandoff(
        generation: generation,
        srcUrl: srcUrl,
        srcHash: srcHash,
        host: host,
        position: pageCt < 3 ? pageCt : 0,
        title: title,
        artist: artist,
        art: art,
      );
      return;
    }
    final handoffAt = _nativeHandoffAt;
    final sinceHandoffOk = handoffAt != null &&
        DateTime.now().difference(handoffAt).inSeconds >= 3 &&
        !_nativeEndedAwaitingNext;
    if (sinceHandoffOk && pagePlaying) {
      // R111：判定口径见上方注释。无论哪种结论都重新
      // pause+mute 页面元素防双声，并记 expect 窗口，
      // 页面 UI 随 pause 翻态不被误判为用户暂停。
      _expectPagePauseUntil =
          DateTime.now().add(const Duration(seconds: 5));
      _lastToggleAt = DateTime.now();
      if (!_nativePlaying) {
        _log('[stage=music-keepalive] native-page-toggle '
            'action=play reason=native-paused '
            'ui=$pageUiState prevUi=$prevPageUiState '
            'ct=${_nativeCt.round()}');
        _userPaused = false;
        try {
          await _nativeChannel.invokeMethod('nativeResume');
          _nativePlaying = true;
          _isPlaying = true;
          notifyListeners();
        } catch (_) {}
      } else if (prevPageUiState == 'playing' &&
          _visible &&
          !_appInBackground) {
        _log('[stage=music-keepalive] native-page-toggle '
            'action=pause reason=ui-playing '
            'ui=$pageUiState prevUi=$prevPageUiState '
            'ct=${_nativeCt.round()}');
        _userPaused = true;
        try {
          await _nativeChannel.invokeMethod('nativePause');
          _nativePlaying = false;
          _isPlaying = false;
          notifyListeners();
        } catch (_) {}
      } else {
        _log('[stage=music-keepalive] native-page-toggle '
            'action=keep-playing reason=element-play '
            'ui=$pageUiState prevUi=$prevPageUiState '
            'ct=${_nativeCt.round()}');
        _userPaused = false;
      }
      await _runPageAudioControl('pause-mute');
      return;
    }
    if (sinceHandoffOk &&
        !pagePlaying &&
        _nativePlaying &&
        _visible &&
        !_appInBackground &&
        prevPageUiState == 'playing' &&
        pageUiState == 'paused' &&
        (_expectPagePauseUntil == null ||
            DateTime.now().isAfter(_expectPagePauseUntil!))) {
      // R111：用户点页面暂停钮，页面对已 pause 的元素
      // 调 pause 无事件，只剩 UI 跃迁可判；我们
      // pause-mute 引起的翻态在 expect 窗口内已排除。
      _log('[stage=music-keepalive] native-page-toggle '
          'action=pause reason=ui-transition '
          'ct=${_nativeCt.round()}');
      _userPaused = true;
      _lastToggleAt = DateTime.now();
      try {
        await _nativeChannel.invokeMethod('nativePause');
        _nativePlaying = false;
        _isPlaying = false;
        notifyListeners();
      } catch (_) {}
      return;
    }
    final lastSync = _lastPageCtSyncAt;
    final justSynced = lastSync != null &&
        DateTime.now().difference(lastSync).inSeconds < 2;
    if (!justSynced &&
        _nativePlaying &&
        (pageCt - _nativeCt).abs() > 8 &&
        pageCt > 0) {
      _log('[stage=music-keepalive] native-page-seek '
          'from=${_nativeCt.round()} to=${pageCt.round()}');
      try {
        await _nativeChannel
            .invokeMethod('nativeSeek', {'position': pageCt});
      } catch (_) {}
      _lastPageCtSyncAt = DateTime.now();
      return;
    }
    if (lastSync == null ||
        DateTime.now().difference(lastSync).inSeconds >= 5) {
      _lastPageCtSyncAt = DateTime.now();
      await _runPageAudioControl('sync-ct', ct: _nativeCt);
    }
  }

  /// R110：handoff 防抖。同一 src 连续稳定满 1.5
  /// 秒才真正交接；期间 src 再变化则换候选重新
  /// 计时，中间态 URL 不交、不拉黑。防抖期间页面
  /// 元素只 muted 防双声、不 pause（mute-only），
  /// 页面解析/加载不受影响。到期主动探针确认
  /// src 仍是候选才交接，不交过期 URL。
  Future<void> _debounceNativeHandoff({
    required int generation,
    required String srcUrl,
    required String srcHash,
    required String host,
    required double position,
    required String title,
    required String artist,
    required String art,
  }) async {
    final since = _pendingNativeSince;
    if (_pendingNativeHash == srcHash && since != null) {
      if (DateTime.now().difference(since) >=
          const Duration(milliseconds: 1500)) {
        _pendingNativeHash = '';
        _pendingNativeSince = null;
        _pendingNativeTimer?.cancel();
        _pendingNativeTimer = null;
        _pendingMutedHash = '';
        await _nativeHandoff(
          generation: generation,
          srcUrl: srcUrl,
          srcHash: srcHash,
          host: host,
          position: position,
          title: title,
          artist: artist,
          art: art,
        );
      }
      return;
    }
    _pendingNativeHash = srcHash;
    _pendingNativeSince = DateTime.now();
    _log('[stage=music-keepalive] native-handoff-debounce '
        'host=$host bg=$_appInBackground');
    if (_pendingMutedHash != srcHash) {
      _pendingMutedHash = srcHash;
      await _runPageAudioControl('mute-only');
    }
    _pendingNativeTimer?.cancel();
    _pendingNativeTimer =
        Timer(const Duration(milliseconds: 1550), () {
      if (generation != _generation || _controller == null) {
        return;
      }
      if (_polling) {
        // 探针正忙：稍后再探，不错过防抖到期。
        _pendingNativeTimer =
            Timer(const Duration(milliseconds: 400), () {
          if (generation == _generation &&
              _controller != null) {
            unawaited(_pollMetadata());
          }
        });
        return;
      }
      unawaited(_pollMetadata());
    });
  }

  /// R110：取消防抖候选。restorePage=true 时把
  /// mute-only 过的页面元素恢复出声（不 play，
  /// 页面自身播放状态不变）。
  Future<void> _cancelNativeDebounce(
      {required bool restorePage}) async {
    final hadPending = _pendingNativeHash.isNotEmpty;
    _pendingNativeHash = '';
    _pendingNativeSince = null;
    _pendingNativeTimer?.cancel();
    _pendingNativeTimer = null;
    if (restorePage && _pendingMutedHash.isNotEmpty) {
      _pendingMutedHash = '';
      await _runPageAudioControl('restore');
    } else if (!hadPending) {
      _pendingMutedHash = '';
    }
  }

  /// R110：URL 哈希是否在 10 分钟临时拉黑期内；
  /// 过期自动解除。
  bool _nativeHashBlocked(String srcHash) {
    final until = _nativeFailedUntil[srcHash];
    if (until == null) return false;
    if (DateTime.now().isAfter(until)) {
      _nativeFailedUntil.remove(srcHash);
      return false;
    }
    return true;
  }

  void _blockNativeHash(String srcHash) {
    if (srcHash.isEmpty) return;
    _nativeFailedUntil[srcHash] =
        DateTime.now().add(const Duration(minutes: 10));
  }

  /// R110：换站/关会话时清失败与防抖/重试状态。
  void _clearNativeFailureState() {
    _nativeFailedUntil.clear();
    _nativeHandoffAtByHash.clear();
    _pendingNativeHash = '';
    _pendingNativeSince = null;
    _pendingNativeTimer?.cancel();
    _pendingNativeTimer = null;
    _pendingMutedHash = '';
    _nativeRetryTimer?.cancel();
    _nativeRetryTimer = null;
    _nativeRetryHash = '';
    _nativeFailureHandling = false;
    _lastPageUiState = '';
    _expectPagePauseUntil = null;
    _lastProbeSrcUrl = '';
    _lastProbeSrcHash = '';
    _lastPageCookie = '';
  }

  Future<void> _nativeHandoff({
    required int generation,
    required String srcUrl,
    required String srcHash,
    required String host,
    required double position,
    required String title,
    required String artist,
    required String art,
    bool isRetry = false,
  }) async {
    // R115：同一 src 哈希 10 秒内只交接一次（既有
    // 失败重试 isRetry 除外，只重试一次后诚实失败）。
    final lastHandoff = _nativeHandoffAtByHash[srcHash];
    if (!isRetry && lastHandoff != null &&
        DateTime.now().difference(lastHandoff) <
            const Duration(seconds: 10)) {
      _log('[stage=music-keepalive] native-handoff-deduped '
          'host=$host bg=$_appInBackground');
      return;
    }
    _nativeHandoffAtByHash[srcHash] = DateTime.now();
    _nativeHandoffInFlight = true;
    // R111：交接 pause-mute 页面元素引起的 UI 翻态
    // 不判用户暂停（见 _maybeNativeHandoff）。
    _expectPagePauseUntil =
        DateTime.now().add(const Duration(seconds: 5));
    // 失败重探/重试需要失败 URL 本体（只内存）。
    _nativeSrcUrl = srcUrl;
    _nativeSrcHash = srcHash;
    try {
      await _runPageAudioControl('pause-mute');
      // R110：Referer/Origin 用音乐页 origin，cookie
      // 为探针读到的 document.cookie 非 HttpOnly
      // 部分；全部只内存传递、不落日志。
      final pageUri = Uri.tryParse(_url);
      final origin = (pageUri != null &&
              (pageUri.scheme == 'http' ||
                  pageUri.scheme == 'https'))
          ? pageUri.origin
          : '';
      final ok = await _nativeChannel.invokeMethod('nativePlay', {
        'url': srcUrl,
        'title': title.isNotEmpty ? title : _title,
        'artist': artist,
        'artworkUrl': art,
        'pageTitle': _lastPageDocTitle.isNotEmpty
            ? _lastPageDocTitle
            : _title,
        'position': position,
        'referer': origin.isNotEmpty ? '$origin/' : _url,
        'origin': origin,
        'cookie': _lastPageCookie,
      });
      if (generation != _generation) return;
      if (ok == true) {
        _nativeActive = true;
        _nativePlaying = true;
        _isPlaying = true;
        _nativeCt = position;
        _nativeHandoffAt = DateTime.now();
        _lastPageCtSyncAt = DateTime.now();
        if (isRetry) {
          _nativeRetryHash = srcHash;
          _nativeRetryCt = position;
        } else if (_nativeRetryHash != srcHash) {
          _nativeRetryHash = '';
        }
        _log('[stage=music-keepalive] native-handoff '
            'host=$host pos=${position.round()} '
            'retry=$isRetry bg=$_appInBackground');
        notifyListeners();
      } else {
        await _handleNativeFailure(
          generation: generation,
          reason: 'handoff-rejected',
          failedHash: srcHash,
          failedUrl: srcUrl,
          position: position,
          title: title,
          artist: artist,
          art: art,
          alreadyRetried: isRetry,
        );
      }
    } catch (e) {
      await _handleNativeFailure(
        generation: generation,
        reason: 'channel-error',
        failedHash: srcHash,
        failedUrl: srcUrl,
        position: position,
        title: title,
        artist: artist,
        art: art,
        alreadyRetried: isRetry,
      );
    } finally {
      _nativeHandoffInFlight = false;
    }
  }

  /// R110：原生失败不直接永久拉黑。先重探页面当前
  /// src：与失败 URL 不同（中间态已过去）→ 对新
  /// URL 重新走防抖交接；相同 → 等 1 秒带完整
  /// 请求头重试原生一次（R113 由 3 秒缩短，首次
  /// -1100 重试才成功的残留少等 2 秒）；重试仍
  /// 失败 → 回退网页
  /// 并只拉黑该 URL 哈希 10 分钟。等待期间页面
  /// 元素保持 mute 不出双声；用户暂停则取消重试、
  /// 恢复页面且不拉黑。
  Future<void> _handleNativeFailure({
    required int generation,
    required String reason,
    required String failedHash,
    required String failedUrl,
    required double position,
    required String title,
    required String artist,
    required String art,
    required bool alreadyRetried,
  }) async {
    if (_nativeFailureHandling) return;
    _nativeFailureHandling = true;
    _nativeActive = false;
    _nativePlaying = false;
    final host = Uri.tryParse(failedUrl)?.host ?? '';
    _log('[stage=music-keepalive] native-failed '
        'reason=$reason host=$host '
        'retried=$alreadyRetried ct=${position.round()}');
    try {
      await _nativeChannel.invokeMethod('nativeStop');
    } catch (_) {}
    if (generation != _generation || _controller == null) {
      _nativeFailureHandling = false;
      return;
    }
    if (_userPaused) {
      _nativeFailureHandling = false;
      await _runPageAudioControl('restore');
      return;
    }
    // 重探页面当前 src（探针结果落 _lastProbe*）。
    await _pollMetadata();
    if (generation != _generation || _controller == null) {
      _nativeFailureHandling = false;
      return;
    }
    if (_lastProbeSrcHash.isNotEmpty &&
        _lastProbeSrcHash != failedHash &&
        _lastProbeSrcUrl.isNotEmpty) {
      _nativeFailureHandling = false;
      _log('[stage=music-keepalive] native-failed-resrc '
          'action=debounce-new-src');
      await _maybeNativeHandoff(
        generation: generation,
        srcUrl: _lastProbeSrcUrl,
        srcHash: _lastProbeSrcHash,
        pagePlaying: !_userPaused,
        pageCt: _lastProbeCt,
        title: _lastProbeTitle,
        artist: _lastProbeArtist,
        art: _lastProbeArt,
        cookie: _lastPageCookie,
        pageUiState: _lastPageUiState,
        prevPageUiState: _lastPageUiState,
      );
      return;
    }
    if (!alreadyRetried && failedUrl.isNotEmpty) {
      _log('[stage=music-keepalive] native-failed-retry '
          'in=1s host=$host');
      _nativeRetryTimer?.cancel();
      _nativeRetryTimer =
          Timer(const Duration(seconds: 1), () {
        _nativeFailureHandling = false;
        if (generation != _generation ||
            _controller == null) {
          return;
        }
        if (_userPaused) {
          unawaited(_runPageAudioControl('restore'));
          return;
        }
        // 等待期间页面已换 src：交新 URL 不重试旧的。
        if (_lastProbeSrcHash.isNotEmpty &&
            _lastProbeSrcHash != failedHash &&
            _lastProbeSrcUrl.isNotEmpty) {
          unawaited(_maybeNativeHandoff(
            generation: generation,
            srcUrl: _lastProbeSrcUrl,
            srcHash: _lastProbeSrcHash,
            pagePlaying: true,
            pageCt: _lastProbeCt,
            title: _lastProbeTitle,
            artist: _lastProbeArtist,
            art: _lastProbeArt,
            cookie: _lastPageCookie,
        pageUiState: _lastPageUiState,
        prevPageUiState: _lastPageUiState,
          ));
          return;
        }
        unawaited(_nativeHandoff(
          generation: generation,
          srcUrl: failedUrl,
          srcHash: failedHash,
          host: host,
          position: position,
          title: title,
          artist: artist,
          art: art,
          isRetry: true,
        ));
      });
      return;
    }
    // 重试仍失败：临时拉黑 10 分钟。R115 自动加载
    // 期间不回退网页 wake 阶梯，诚实停在原生页失败
    // 态（保留打开网页/重试）；其余回退网页播放。
    _blockNativeHash(failedHash);
    _nativeFailureHandling = false;
    if (_nativePageAutoLoading) {
      await _runPageAudioControl('restore');
      _failNativePageAutoLoad('native-handoff-$reason');
      notifyListeners();
      return;
    }
    await _nativeFallback(reason, blockCurrent: false);
  }

  /// R109/R110：原生失败回退网页播放：停原生、恢复
  /// 页面元素 muted/volume 并 play（用户暂停闩锁下
  /// 只恢复不 play）。blockCurrent=true 时把当前
  /// src 哈希临时拉黑 10 分钟；回退后页面 src 再
  /// 变化会重新走防抖交接，不被旧拉黑挡住（拉黑
  /// 按 URL 哈希+过期判定）。
  Future<void> _nativeFallback(String reason,
      {bool blockCurrent = true}) async {
    if (_nativePageAutoLoading) {
      if (blockCurrent) _blockNativeHash(_nativeSrcHash);
      _nativeActive = false;
      _nativePlaying = false;
      try {
        await _nativeChannel.invokeMethod('nativeStop');
      } catch (_) {}
      await _runPageAudioControl('restore');
      _failNativePageAutoLoad('native-fallback-$reason');
      notifyListeners();
      return;
    }
    if (blockCurrent) _blockNativeHash(_nativeSrcHash);
    _log('[stage=music-keepalive] native-fallback '
        'reason=$reason ct=${_nativeCt.round()} '
        'userPaused=$_userPaused');
    _nativeActive = false;
    _nativePlaying = false;
    _nativeEndedAwaitingNext = false;
    _nativeNextRetryTimer?.cancel();
    try {
      await _nativeChannel.invokeMethod('nativeStop');
    } catch (_) {}
    await _runPageAudioControl(
        _userPaused ? 'restore' : 'restore-play');
    unawaited(_pollMetadata());
  }

  /// R109：页面 audio 元素控制。pause-mute 交接防双声
  /// （记原 muted/volume 并标记 __cfNative 让探针仍
  /// 选中它）；restore/restore-play 回退恢复；
  /// sync-ct 只写 currentTime 不改播放状态。
  Future<void> _runPageAudioControl(String action,
      {double ct = 0}) async {
    final controller = _controller;
    if (controller == null) return;
    try {
      await controller.runJavaScript('''
(function(){
  $_pickAudioJs
  var a=cfPickAudio();
  if(!a){return;}
  var act='$action';
  if(act==='mute-only'){
    // R110 防抖期：只 muted 防双声、不 pause，
    // 页面解析/加载不受影响；标记让探针仍选中它。
    if(!a.__cfNative){
      a.__cfPrevMuted=a.muted;
      a.__cfPrevVolume=a.volume;
    }
    a.__cfNative=true;
    a.muted=true;
  }else if(act==='pause-mute'){
    if(!a.__cfNative){
      a.__cfPrevMuted=a.muted;
      a.__cfPrevVolume=a.volume;
    }
    a.__cfNative=true;
    try{a.pause();}catch(e){}
    a.muted=true;
  }else if(act==='restore'||act==='restore-play'){
    a.__cfNative=false;
    a.muted=!!a.__cfPrevMuted;
    if(typeof a.__cfPrevVolume==='number'&&a.__cfPrevVolume>0){
      a.volume=a.__cfPrevVolume;
    }
    if(act==='restore-play'&&!a.ended){
      try{
        var p=a.play();
        if(p&&p.then){
          p.then(function(){window.__cfPlayResult='ok';},
                 function(e){window.__cfPlayResult=(e&&e.name)||'error';});
        }
      }catch(e2){window.__cfPlayResult=(e2&&e2.name)||'error';}
    }
  }else if(act==='sync-ct'){
    try{
      if(Math.abs((a.currentTime||0)-$ct)>2){
        a.currentTime=$ct;
      }
    }catch(e3){}
  }
})()
''');
    } catch (_) {}
  }

  /// R109：原生事件（progress 每秒/playing/paused/
  /// ended/failed/ready）。ended 触发页面下一首；
  /// failed 回退网页；remote 暂停/播放同步闩锁。
  void _onNativeEvent(Map? args) {
    if (args == null) return;
    final type = args['type'] as String? ?? '';
    final reason = args['reason'] as String? ?? '';
    final ct = (args['ct'] as num?)?.toDouble() ?? 0;
    final dur = (args['dur'] as num?)?.toDouble() ?? 0;
    if (!_nativeActive &&
        type != 'failed' &&
        type != 'nowplaying') {
      return;
    }
    switch (type) {
      case 'nowplaying':
        // R111：Swift 发布 NowPlaying 回执，只记有无
        // 标题/封面与 rate，不记内容。
        _log('[stage=music-keepalive] nowplaying-publish '
            'reason=$reason '
            'hasTitle=${args['hasTitle'] == true} '
            'hasArtwork=${args['hasArtwork'] == true} '
            'rate=${(args['rate'] as num?)?.toDouble() ?? 0} '
            'session=${args['sessionCategory']} '
            'mix=${args['mixWithOthers'] == true} '
            'infoNonEmpty=${args['infoNonEmpty'] == true}');
        break;
      case 'progress':
        _nativeCt = ct;
        // R110：重试后进度真推进，清重试标记；
        // 之后再失败可重新走一轮重探/重试。
        if (_nativeRetryHash.isNotEmpty &&
            _nativeRetryHash == _nativeSrcHash &&
            ct > _nativeRetryCt + 5) {
          _nativeRetryHash = '';
        }
        if (dur > 0) _nativeDur = dur;
        _lastCtF = ct;
        _lastCt = ct.round();
        if (dur > 0) _lastDuration = dur.round();
        // R113：原生页呈现时进度每秒刷新（迷你条不
        // 显示进度，不必每秒重建）。R135：外部曲目
        // LX 页进度条同样靠它刷新。
        if (_nativePageVisible || _externalActive) notifyListeners();
        break;
      case 'ready':
        _log('[stage=music-keepalive] native-ready '
            'ct=${ct.round()} dur=${dur.round()}');
        break;
      case 'playing':
        _nativePlaying = true;
        _isPlaying = true;
        if (reason == 'remote') _userPaused = false;
        _log('[stage=music-keepalive] native-playing '
            'reason=$reason ct=${ct.round()}');
        notifyListeners();
        break;
      case 'paused':
        _nativePlaying = false;
        _isPlaying = false;
        if (reason == 'remote') {
          _userPaused = true;
          _lastToggleAt = DateTime.now();
        }
        _log('[stage=music-keepalive] native-paused '
            'reason=$reason ct=${ct.round()}');
        notifyListeners();
        break;
      case 'ended':
        _nativePlaying = false;
        _log('[stage=music-keepalive] native-ended '
            'ct=${ct.round()} dur=${dur.round()} '
            'userPaused=$_userPaused external=$_externalActive');
        if (_externalActive) {
          // R135：播完交回 LX 页队列（自动下一首），
          // 不触发页面下一首逻辑。
          _isPlaying = false;
          notifyListeners();
          if (!_userPaused) _externalOnEnded?.call();
          break;
        }
        if (!_userPaused) {
          _nativeEndedAwaitingNext = true;
          unawaited(_nativeNextTrack(_generation, retry: false));
        }
        break;
      case 'failed':
        // R135：外部曲目失败交回 LX 页（降档/下一首策略
        // 在 LX 页），不走网页重探/拉黑。
        if (_externalActive) {
          _nativePlaying = false;
          _isPlaying = false;
          _log('[stage=music-keepalive] external-failed '
              'reason=$reason');
          notifyListeners();
          _externalOnFailed?.call(reason);
          break;
        }
        // R110：失败走重探/重试/临时拉黑，不直接
        // 永久拉黑回退（-1100 多为中间态 URL）。
        if (_nativeSrcHash.isEmpty ||
            _nativeFailureHandling) {
          break;
        }
        unawaited(_handleNativeFailure(
          generation: _generation,
          reason: reason,
          failedHash: _nativeSrcHash,
          failedUrl: _nativeSrcUrl,
          position: _nativeCt,
          title: _trackTitle,
          artist: _trackArtist,
          art: _artworkUrl,
          alreadyRetried:
              _nativeRetryHash == _nativeSrcHash,
        ));
        break;
    }
  }

  /// R109：原生播完触发页面下一首。优先 mediaSession
  /// nexttrack handler，否则点页面下一首按钮；JS 结果
  /// 记 native-next-js ok/err（后台 JS 可能被冻结）。
  /// 页面 10 秒未换 src 重试一次；换了 src 后探针
  /// 交接自动接新 URL（_maybeNativeHandoff）。
  Future<void> _nativeNextTrack(int generation,
      {required bool retry}) async {
    final controller = _controller;
    if (controller == null || generation != _generation) return;
    final beforeHash = _nativeSrcHash;
    var result = 'err';
    try {
      final raw = await controller
          .runJavaScriptReturningResult('''
(function(){
  try{
    if(window.__cfMsNext){
      window.__cfMsNext({action:'nexttrack'});
      return 'handler';
    }
  }catch(e){return 'err-handler';}
  $_findNextJs
  var b=cfFindNext();
  if(b){b.click();return 'button';}
  return 'none';
})()
''');
      result = '$raw'.replaceAll('"', '');
    } catch (_) {
      result = 'err';
    }
    _log('[stage=music-keepalive] native-next-js '
        '${result.startsWith('err') || result == 'none' ? 'err' : 'ok'} '
        'via=$result retry=$retry bg=$_appInBackground');
    await Future<void>.delayed(
        const Duration(milliseconds: 1200));
    if (generation != _generation || _controller == null) return;
    await _pollMetadata();
    if (retry) return;
    _nativeNextRetryTimer?.cancel();
    _nativeNextRetryTimer =
        Timer(const Duration(seconds: 10), () {
      if (generation != _generation ||
          _controller == null ||
          _userPaused) {
        return;
      }
      if (_nativeEndedAwaitingNext &&
          _nativeSrcHash == beforeHash) {
        _log('[stage=music-keepalive] native-next-js '
            'retry-after-10s');
        unawaited(_nativeNextTrack(generation, retry: true));
      }
    });
  }

  /// R109：停原生播放并清状态（关闭/换站/刷新时）。
  void _stopNative(String reason) {
    // R110：防抖/失败重试待办也要一并取消，哪怕
    // 原生尚未接管。
    _pendingNativeHash = '';
    _pendingNativeSince = null;
    _pendingNativeTimer?.cancel();
    _pendingNativeTimer = null;
    _pendingMutedHash = '';
    _nativeRetryTimer?.cancel();
    _nativeRetryTimer = null;
    _nativeFailureHandling = false;
    if (!_nativeActive && _nativeSrcHash.isEmpty) return;
    _log('[stage=music-keepalive] native-stop reason=$reason');
    _nativeActive = false;
    _nativePlaying = false;
    _nativeSrcHash = '';
    _nativeSrcUrl = '';
    _nativeRetryHash = '';
    _nativeEndedAwaitingNext = false;
    _nativeNextRetryTimer?.cancel();
    unawaited(() async {
      try {
        await _nativeChannel.invokeMethod('nativeStop');
      } catch (_) {}
    }());
  }

  /// R135：播放外部曲目（洛雪 LX 音源取到的直链）。
  /// 复用原生 AVPlayer 通道（nativePlay）与既有曲目状态
  /// 字段，迷你条/原生页/锁屏呈现与网页音乐一致；不建
  /// WebView、不启探针轮询。已有网页会话先停（单例只出
  /// 一个声）；已有外部曲目直接换曲。返回原生是否受理；
  /// 受理后播放/暂停/播完/失败经 nativeEvent 回执与回调
  /// 通知（onEnded/onFailed），锁屏上下首经
  /// remoteCommand → playNext/playPrev → onNext/onPrev。
  Future<bool> playExternalTrack({
    required String url,
    required String title,
    required String artist,
    String artworkUrl = '',
    String entryId = '',
    String sourceLabel = '洛雪音源',
    void Function()? onEnded,
    void Function()? onNext,
    void Function()? onPrev,
    void Function(String reason)? onFailed,
  }) async {
    if (_controller != null) {
      // 网页会话在播：先完整停掉再接外部曲目，避免双声
      // 与探针继续写状态。stop 内含 nativeStop/清状态。
      stop(reason: 'external-replace');
    }
    final generation = ++_generation;
    _pollTimer?.cancel();
    _pollTimer = null;
    _externalActive = true;
    _externalEntryId = entryId;
    _externalOnEnded = onEnded;
    _externalOnNext = onNext;
    _externalOnPrev = onPrev;
    _externalOnFailed = onFailed;
    _title = sourceLabel;
    _siteKey = entryId.isEmpty ? 'lx' : 'lx:$entryId';
    _sourceId = '';
    _url = '';
    _visible = false;
    _trackTitle = title;
    _trackArtist = artist;
    _artworkUrl = artworkUrl;
    _hasNext = onNext != null;
    _hasPrev = onPrev != null;
    _isPlaying = true;
    _userPaused = false;
    _nativeActive = true;
    _nativePlaying = true;
    _nativeSrcUrl = url;
    _nativeSrcHash = '';
    _nativeCt = 0;
    _nativeDur = 0;
    _lastCtF = 0;
    _lastCt = 0;
    _lastDuration = 0;
    _lastEnded = false;
    _error = null;
    _log('[stage=music-keepalive] external-play '
        'host=${Uri.tryParse(url)?.host ?? '-'} '
        'hasNext=$_hasNext hasPrev=$_hasPrev');
    notifyListeners();
    try {
      final ok = await _nativeChannel.invokeMethod('nativePlay', {
        'url': url,
        'title': title,
        'artist': artist,
        'artworkUrl': artworkUrl,
        'pageTitle': sourceLabel,
        'position': 0,
        'referer': '',
        'origin': '',
        'cookie': '',
      });
      if (generation != _generation) return false;
      if (ok == true) {
        _publishNativeNowPlaying('external-play');
        return true;
      }
      _log('[stage=music-keepalive] external-play-rejected');
      _clearExternalState();
      notifyListeners();
      onFailed?.call('native-rejected');
      return false;
    } catch (e) {
      if (generation != _generation) return false;
      _log('[stage=music-keepalive] external-play-failed $e');
      _clearExternalState();
      notifyListeners();
      onFailed?.call('channel-error');
      return false;
    }
  }

  void _clearExternalState() {
    _externalActive = false;
    _externalEntryId = '';
    _externalOnEnded = null;
    _externalOnNext = null;
    _externalOnPrev = null;
    _externalOnFailed = null;
    _nativeActive = false;
    _nativePlaying = false;
    _nativeSrcUrl = '';
    _isPlaying = false;
    _hasNext = false;
    _hasPrev = false;
  }

  /// R135：停止外部曲目（迷你条关闭/删条目/被网页音乐
  /// 替换）。停原生 + 清锁屏信息 + 清曲目状态，迷你条随
  /// externalActive 变 false 消失。
  void _stopExternal(String reason) {
    if (!_externalActive) return;
    _log('[stage=music-keepalive] external-stop reason=$reason');
    _generation++;
    _clearExternalState();
    _clearMetadata();
    _title = '';
    _siteKey = '';
    _nativePageVisible = false;
    _nativePageEntryTitle = '';
    _nativePageEntryUrl = '';
    _nativePageEntrySiteKey = '';
    _nativePageEntrySourceId = '';
    _userPaused = false;
    // 只发一次 stop：原生 stopMusicKeepAlive 内含
    // nativeStop + 清锁屏。分两次发时第二发可能排在
    // 下一首 nativePlay 之后，把新曲误停。
    unawaited(() async {
      try {
        await _nativeChannel.invokeMethod('stop');
      } catch (_) {}
    }());
    notifyListeners();
  }

  /// 迷你条暂停/播放：直接控制页面 audio 元素；没有
  /// audio 元素时尝试点页面自身的播放/暂停按钮。
  void togglePlay() {
    // R135：外部曲目直接控制原生（与原生接管同一通道），
    // 播放态以 nativeEvent playing/paused 回执为准。
    if (_externalActive) {
      _lastToggleAt = DateTime.now();
      _userPaused = _isPlaying;
      _log('[stage=music-keepalive] external-toggle '
          'playing=$_isPlaying');
      unawaited(() async {
        try {
          await _nativeChannel.invokeMethod(
              _isPlaying ? 'nativePause' : 'nativeResume');
        } catch (_) {}
      }());
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    // R88：记用户意图时刻；在播时 toggle = 主动暂停，
    // 上闩锁禁止自愈直到再次播放（探针 playing=true
    // 时解闩）。
    _lastToggleAt = DateTime.now();
    if (_isPlaying) _userPaused = true;
    _log('[stage=music-keepalive] toggle-play playing=$_isPlaying');
    // R109：原生接管时迷你条/锁屏转发直接控制原生，
    // 页面元素保持 pause+muted；恢复播放解闩。
    if (_nativeActive) {
      if (!_isPlaying) _userPaused = false;
      unawaited(() async {
        try {
          await _nativeChannel.invokeMethod(
              _isPlaying ? 'nativePause' : 'nativeResume');
        } catch (_) {}
      }());
      return;
    }
    unawaited(() async {
      try {
        await controller.runJavaScript('''
(function(){
  $_pickAudioJs
  var a=cfPickAudio();
  if(a){ if(a.paused){a.play();}else{a.pause();} return; }
  var els=document.querySelectorAll('button,[role="button"]');
  for(var i=0;i<els.length;i++){
    var e=els[i];
    var s=((e.getAttribute('aria-label')||'')+' '+(e.title||'')).toLowerCase();
    if(s.indexOf('暂停')>=0||s.indexOf('播放')>=0||
       s.indexOf('pause')>=0||s.indexOf('play')>=0){e.click();return;}
  }
})()
''');
      } catch (_) {}
      await _pollMetadata();
    }());
  }

  /// 迷你条下一首：点页面自身的下一首按钮（探针确认
  /// 存在才画钮）；点完稍等再探针刷新曲目。
  void playNext() {
    // R135：外部曲目下一首交回 LX 页队列。
    if (_externalActive) {
      _log('[stage=music-keepalive] external-next');
      _externalOnNext?.call();
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    _log('[stage=music-keepalive] play-next');
    unawaited(() async {
      try {
        await controller.runJavaScript('''
(function(){
  $_findNextJs
  var b=cfFindNext();
  if(b){b.click();}
})()
''');
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await _pollMetadata();
    }());
  }

  /// R102 迷你条上一首：优先调用探针钩到的 mediaSession
  /// previoustrack handler，否则点页面自身的上一首按钮
  /// （探针确认存在才画钮）；点完稍等再探针刷新曲目。
  void playPrev() {
    // R135：外部曲目上一首交回 LX 页队列。
    if (_externalActive) {
      _log('[stage=music-keepalive] external-prev');
      _externalOnPrev?.call();
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    _log('[stage=music-keepalive] play-prev '
        'via=${_hasMsPrev ? 'handler' : 'button'}');
    unawaited(() async {
      try {
        await controller.runJavaScript('''
(function(){
  try{
    if(window.__cfMsPrev){
      window.__cfMsPrev({action:'previoustrack'});
      return;
    }
  }catch(e){}
  $_findPrevJs
  var b=cfFindPrev();
  if(b){b.click();}
})()
''');
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await _pollMetadata();
    }());
  }
}

/// 保活覆盖层：常驻 MainShell Stack 顶层（Positioned.fill）。
///
/// 结构不变量（保活的关键）：有会话期间 WebViewWidget 永远
/// 在同一位置、同一包装（Transform>Padding>IgnorePointer>
/// Opacity>ClipRRect）里，可见/隐藏/拖拽只改 transform、
/// opacity、ignore、圆角与顶部 padding，元素不重建、平台
/// 视图不销毁；背景层/顶栏/迷你条/加载/错误层都是它之后
/// 的兄弟，条件增删不触碰 WebView 元素。无会话时整层
/// IgnorePointer 不挡任何触摸。
///
/// R83 下滑缩小：顶栏（含拖拽把手）区域下滑拖动，整页
/// （顶栏+WebView）跟随手指下移并等比缩小、圆角增大、
/// 黑底渐透露出后面媒体页；松手位移 >120pt 或下甩速度
/// >700pt/s 则滑出缩成迷你条（等同返回隐藏，播放不断），
/// 未达阈值回弹全屏。手势只挂顶栏，WebView 内部滚动
/// 完全不受影响。迷你条上滑（>36pt 或上甩）或点按回
/// 全屏；呈现时整页自下而上滑入。停止钮/切源语义不变。
class MusicKeepAliveOverlay extends StatefulWidget {
  const MusicKeepAliveOverlay({super.key});

  @override
  State<MusicKeepAliveOverlay> createState() =>
      _MusicKeepAliveOverlayState();
}

class _MusicKeepAliveOverlayState extends State<MusicKeepAliveOverlay>
    with SingleTickerProviderStateMixin {
  /// R84：顶部手势区高度（透明层，含拖拽把手与悬浮钮；
  /// R86 覆盖层在 SafeArea 外真全屏，实际高度再加
  /// 状态栏/刘海安全区，按钮与把手下移不压刘海，
  /// 网页本身铺满含状态栏区域。网页内容顶到
  /// 状态栏下，不再有实色黑栏压住浅色页面。
  static const double _headerHeight = 64;

  /// 迷你条距底：MainShell 内容区底部预留 78（胶囊底栏），
  /// 迷你条坐在其上方 8pt，不挡底栏胶囊与搜索钮。
  static const double _miniBottom = 86;

  /// 下滑松手判定：位移阈值 / 下甩速度阈值（pt、pt/s）。
  static const double _dismissDistance = 120;
  static const double _dismissVelocity = 700;

  /// 缩小进度满格位移：下滑 320pt 时 scale 到 0.86、
  /// 圆角 30、黑底近乎全透。
  static const double _shrinkFullDistance = 320;

  /// 整页当前下移量（拖拽/动画驱动，0=全屏）。
  double _dragDy = 0;

  /// 迷你条上滑累计位移（负值向上）。
  double _miniDragDy = 0;

  bool _prevVisible = false;

  late final AnimationController _anim;
  Animation<double>? _dyAnim;
  VoidCallback? _animDone;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(vsync: this)
      ..addListener(() {
        final anim = _dyAnim;
        if (anim != null && mounted) {
          setState(() => _dragDy = anim.value);
        }
      })
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          final done = _animDone;
          _animDone = null;
          done?.call();
        }
      });
    MusicKeepAlive.instance.addListener(_onKeepAliveChanged);
  }

  @override
  void dispose() {
    MusicKeepAlive.instance.removeListener(_onKeepAliveChanged);
    _anim.dispose();
    super.dispose();
  }

  void _onKeepAliveChanged() {
    final keepAlive = MusicKeepAlive.instance;
    if (!keepAlive.hasSession) {
      // 停止/切源：动画与位移清零，下次打开从全屏开始。
      _anim.stop();
      _animDone = null;
      if (_dragDy != 0 && mounted) setState(() => _dragDy = 0);
    } else if (keepAlive.visible && !_prevVisible) {
      // 呈现（打开/迷你条回全屏）：整页自下而上滑入。
      // 下滑缩小的完成回调先 hide 再清零，不走此分支。
      _dragDy = 280;
      _animateTo(0,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic);
    }
    _prevVisible = keepAlive.visible;
  }

  void _animateTo(
    double target, {
    required Duration duration,
    required Curve curve,
    VoidCallback? onDone,
  }) {
    _anim.stop();
    _dyAnim = Tween<double>(begin: _dragDy, end: target).animate(
      CurvedAnimation(parent: _anim, curve: curve),
    );
    _animDone = onDone;
    _anim.duration = duration;
    _anim.forward(from: 0);
  }

  /// 缩小进度 0~1。
  double get _shrinkFactor =>
      (_dragDy / _shrinkFullDistance).clamp(0.0, 1.0);

  /// 整页变换：以屏幕中心为原点等比缩小并下移 _dragDy。
  /// 顶栏/WebView/加载/错误层共用同一变换（均为全屏盒，
  /// 中心一致），拖拽时严丝合缝一起动。
  Widget _pageTransform(Widget child) {
    final scale = 1 - 0.14 * _shrinkFactor;
    return Transform(
      alignment: Alignment.center,
      transform: Matrix4.translationValues(0, _dragDy, 0)
        ..scale(scale, scale),
      child: child,
    );
  }

  void _onHeaderDragStart(DragStartDetails details) {
    _anim.stop();
    _animDone = null;
  }

  void _onHeaderDragUpdate(DragUpdateDetails details) {
    var next = _dragDy + details.delta.dy;
    if (next < 0) next = 0;
    if (next > 900) next = 900;
    setState(() => _dragDy = next);
  }

  void _onHeaderDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (_dragDy > _dismissDistance || velocity > _dismissVelocity) {
      // 达阈值：整页滑出底部后隐藏成迷你条（播放不断，
      // 等同返回）；隐藏后再把位移清零，迷你条不带偏移。
      final height = MediaQuery.of(context).size.height;
      _animateTo(
        height,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeInCubic,
        onDone: () {
          MusicKeepAlive.instance.hide(reason: 'swipe-down');
          if (mounted) setState(() => _dragDy = 0);
        },
      );
    } else {
      _animateTo(0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic);
    }
  }

  @override
  Widget build(BuildContext context) {
    final keepAlive = MusicKeepAlive.instance;
    return AnimatedBuilder(
      animation: keepAlive,
      builder: (context, _) {
        final controller = keepAlive.controller;
        if (controller == null) {
          // R113：无会话但原生页呈现 = 诚实空状态页
          // （平台表 Apple Music 首次点开），经页内
          // 「打开网页」去选歌；否则整层不挡触摸。
          if (keepAlive.nativePageVisible) {
            return const _NativeMusicPage(
              key: ValueKey<String>('native-music-page'),
            );
          }
          // R135：外部曲目（LX 直链）无 WebView，只画
          // 迷你条（点按进原生页，见 openNativePageForCurrent）。
          if (keepAlive.externalActive) {
            return Stack(children: [_buildMiniBar(keepAlive)]);
          }
          return const IgnorePointer(child: SizedBox.expand());
        }
        final visible = keepAlive.visible;
        final factor = _shrinkFactor;
        return Stack(
          children: [
            // 全屏态黑底随下滑渐透，露出后面媒体页；隐藏
            // 时全透。常驻同槽位，只改颜色不增删元素。
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(
                  color: Colors.black
                      .withOpacity(visible ? 1 - 0.9 * factor : 0),
                ),
              ),
            ),
            // WebView 本体：见类注释结构不变量。key 带代次，
            // 换站/stop 后重开才重建，同会话显隐/拖拽不重建。
            Positioned.fill(
              child: _pageTransform(
                Padding(
                  // R84：网页顶到状态栏下（无黑栏占位）；显隐
                  // 都为 0，页面尺寸不变不触发暂停逻辑。
                  padding: EdgeInsets.zero,
                  child: IgnorePointer(
                    ignoring: !visible,
                    child: Opacity(
                      opacity: visible ? 1 : 0,
                      child: ClipRRect(
                        borderRadius:
                            BorderRadius.circular(30 * factor),
                        child: WebViewWidget(
                          key: ValueKey<int>(keepAlive.generation),
                          controller: controller,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (visible)
              Positioned.fill(
                child: _pageTransform(
                  Align(
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                      height: _headerHeight +
                          MediaQuery.paddingOf(context).top,
                      child: _buildHeader(keepAlive),
                    ),
                  ),
                ),
              ),
            if (visible && keepAlive.loading)
              Positioned.fill(
                child: _pageTransform(
                  Opacity(
                    opacity: 1 - factor,
                    child: const Center(
                        child: CircularProgressIndicator()),
                  ),
                ),
              ),
            if (visible && keepAlive.error != null)
              Positioned.fill(
                child: _pageTransform(
                  Padding(
                    padding: EdgeInsets.zero,
                    child: _buildError(keepAlive),
                  ),
                ),
              ),
            // R113：原生页呈现时网页退后台（上方 WebView
            // opacity 0 留在树里继续解析），迷你条不画；
            // 收起原生页才回迷你条。
            if (keepAlive.nativePageVisible)
              const Positioned.fill(
                child: _NativeMusicPage(
                  key: ValueKey<String>('native-music-page'),
                ),
              )
            else if (!visible)
              _buildMiniBar(keepAlive),
          ],
        );
      },
    );
  }

  /// R84 全屏顶部：去掉实色黑栏，改悬浮毛玻璃圆钮
  /// （左返回、右刷新/停止）+ 居中拖拽把手，透明手势层
  /// 整区可下滑缩小（R83）；网页内容顶到状态栏下，按钮
  /// 半透明不遮页面标题。按钮点按与纵向拖拽在手势竞技
  /// 场分流。BackdropFilter 对 WKWebView 平台视图未必真
  /// 模糊，半透明底色保证两种情况下都可读。
  Widget _buildHeader(MusicKeepAlive keepAlive) {
    // R86：真全屏后把手/悬浮钮按安全区下移。
    final topInset = MediaQuery.paddingOf(context).top;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragStart: _onHeaderDragStart,
      onVerticalDragUpdate: _onHeaderDragUpdate,
      onVerticalDragEnd: _onHeaderDragEnd,
      child: Stack(
        children: [
          Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: EdgeInsets.only(top: topInset + 7),
              child: Container(
                width: 38,
                height: 5,
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.28),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
          ),
          Positioned(
            left: 12,
            top: topInset + 16,
            child: _glassCircleButton(
              icon: Icons.arrow_back,
              tooltip: '返回（继续播放）',
              onPressed: keepAlive.hide,
            ),
          ),
          Positioned(
            right: 12,
            top: topInset + 16,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // R113：从原生页进网页选歌后，一键回
                // 原生播放页（仅入口匹配当前会话时画，
                // 其他网页站不加此钮）。
                if (keepAlive.nativePageMatchesSession) ...[
                  _glassCircleButton(
                    icon: Icons.music_note,
                    tooltip: '打开播放页',
                    onPressed: keepAlive.openUnifiedPlayer,
                  ),
                  const SizedBox(width: 10),
                ],
                _glassCircleButton(
                  icon: Icons.refresh,
                  tooltip: '刷新',
                  onPressed: keepAlive.reload,
                ),
                const SizedBox(width: 10),
                _glassCircleButton(
                  icon: Icons.stop_circle_outlined,
                  tooltip: '停止并关闭',
                  onPressed: () => keepAlive.stop(),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _glassCircleButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: ClipOval(
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: Material(
            // R129：音乐页毛玻璃圆钮更透明（原 0.38）。
            color: Colors.black.withOpacity(0.24),
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: onPressed,
              child: SizedBox(
                width: 40,
                height: 40,
                child: Icon(icon, color: Colors.white, size: 20),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 主框架加载失败态（与 ConfigPage 同口径）：重试走同一
  /// controller reload，返回只隐藏（迷你条仍可回来重试）。
  Widget _buildError(MusicKeepAlive keepAlive) {
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline,
                  size: 48, color: Colors.orange),
              const SizedBox(height: 12),
              const Text('页面不可用',
                  style: TextStyle(color: Colors.white)),
              const SizedBox(height: 8),
              Text(
                keepAlive.error!,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: keepAlive.reload,
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// R84 迷你播放条：对标用户图3底部第二排——粉色渐变
  /// 圆角胶囊，左圆形封面，中歌名（粗）+ 歌手（小字），
  /// 右暂停/播放 + 下一首（探针确认页面有该钮才画）+
  /// 小关闭钮（停止保活）。曲目来自 mediaSession 探针
  /// 真实数据；读不到回退站名+「网页保活中 · 点按回到
  /// 页面」、封面粉色音符占位，不编造。整条点按或上滑
  /// 回全屏；按钮单独命中。位置在底栏胶囊上方。
  Widget _buildMiniBar(MusicKeepAlive keepAlive) {
    // R142 B 白玻璃版：浅色改白色毛玻璃+淡粉描边（旧
    // 深粉渐变 dong 说太深），中间加音波；深色保持深色
    // 液态玻璃不粉。跟随 App 外观设置。
    final dark = context.isDark;
    final titleColor = dark ? Colors.white : const Color(0xFF1A1A1E);
    final subtitleColor =
        dark ? Colors.white60 : const Color(0xFF8A8A93);
    final hasMeta = keepAlive.hasMetadata;
    final title = hasMeta
        ? keepAlive.trackTitle
        : (keepAlive.title.isEmpty ? '网页' : keepAlive.title);
    final subtitle = keepAlive.error != null
        ? '加载失败 · 点按查看'
        : hasMeta
            ? (keepAlive.trackArtist.isEmpty
                ? (keepAlive.externalActive
                    ? keepAlive.title
                    : '网页保活中')
                : keepAlive.trackArtist)
            : '网页保活中 · 点按打开播放页';
    return Positioned(
      left: 14,
      right: 14,
      bottom: _miniBottom,
      child: GestureDetector(
        onVerticalDragStart: (_) => _miniDragDy = 0,
        onVerticalDragUpdate: (details) =>
            _miniDragDy += details.delta.dy,
        onVerticalDragEnd: (details) {
          final velocity = details.primaryVelocity ?? 0;
          if (_miniDragDy < -36 || velocity < -350) {
            // R141：上滑进统一播放页（与音乐区同一页）。
            keepAlive.openUnifiedPlayer();
          }
          _miniDragDy = 0;
        },
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(29),
            // R141：点按进统一播放页（与音乐区同一页）。
            onTap: keepAlive.openUnifiedPlayer,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(29),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
              height: 58,
              padding: const EdgeInsets.fromLTRB(8, 0, 4, 0),
              decoration: BoxDecoration(
                color: dark
                    ? const Color(0xFF1C1C22).withValues(alpha: 0.42)
                    : Colors.white.withValues(alpha: 0.78),
                borderRadius: BorderRadius.circular(29),
                border: Border.all(
                  color: dark
                      ? Colors.white.withValues(alpha: 0.14)
                      : AppTheme.pink.withValues(alpha: 0.35),
                  width: 0.8,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: dark ? 0.35 : 0.12),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Row(
                children: [
                  _miniCover(keepAlive),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: titleColor,
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: subtitleColor, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  // R142：中间音波（播放跳动、暂停静止），
                  // 粉橙色与 B 版入口呼应。
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: MusicWaveform(
                      playing: keepAlive.isPlaying,
                      color: dark
                          ? AppTheme.pink
                          : const Color(0xFFFF7BAC),
                      barCount: 9,
                      height: 20,
                      barWidth: 2.6,
                      gap: 2.4,
                    ),
                  ),
                  if (keepAlive.hasPrev)
                    _miniIconButton(
                      icon: Icons.skip_previous,
                      tooltip: '上一首',
                      color: titleColor,
                      onPressed: keepAlive.playPrev,
                    ),
                  _miniIconButton(
                    icon: keepAlive.isPlaying
                        ? Icons.pause
                        : Icons.play_arrow,
                    tooltip: keepAlive.isPlaying ? '暂停' : '播放',
                    color: dark ? AppTheme.pink : titleColor,
                    onPressed: keepAlive.togglePlay,
                  ),
                  if (keepAlive.hasNext)
                    _miniIconButton(
                      icon: Icons.skip_next,
                      tooltip: '下一首',
                      color: titleColor,
                      onPressed: keepAlive.playNext,
                    ),
                  _miniIconButton(
                    icon: Icons.close,
                    tooltip: '停止并关闭',
                    size: 18,
                    color: titleColor,
                    onPressed: () => keepAlive.stop(),
                  ),
                ],
              ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 圆形封面：探针读到的真实 artwork；无封面/加载失败
  /// 用粉色音符占位，不编造图片。
  Widget _miniCover(MusicKeepAlive keepAlive) {
    const placeholder = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFFFFB3CD), Color(0xFFFFC4A3)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Icon(Icons.music_note, color: Colors.white, size: 20),
    );
    return ClipOval(
      child: SizedBox(
        width: 42,
        height: 42,
        child: keepAlive.artworkUrl.isEmpty
            ? placeholder
            : Image.network(
                keepAlive.artworkUrl,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) =>
                    placeholder,
              ),
      ),
    );
  }

  Widget _miniIconButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    double size = 26,
    Color color = const Color(0xFF1A1A1E),
  }) {
    return IconButton(
      icon: Icon(icon, color: color, size: size),
      tooltip: tooltip,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 38, minHeight: 44),
      onPressed: onPressed,
    );
  }
}

/// R113：原生音乐页（Flutter 全屏页，挂在保活覆盖层
/// 内，网页 WebView 留在树里退后台解析地址）。
///
/// 数据诚实口径：歌名/歌手/封面/上一首/下一首有无
/// 全部来自既有探针真实读回，进度/播放态与迷你条、
/// 锁屏同一状态源（MusicKeepAlive）；探针拿不到播放
/// 队列列表，故只显示「当前曲目」卡，不造假队列；
/// 没数据的控件不画（无曲目无控制钮、时长未知无
/// 进度条、无上一首/下一首入口不画对应钮）。
/// 选歌/搜索仍在网页，经右上「打开网页」进入，
/// 选完经网页顶栏音符钮或迷你条回本页。
/// 下拉（或左上收起钮）收起回迷你条，播放不断。
class _NativeMusicPage extends StatefulWidget {
  const _NativeMusicPage({super.key});

  @override
  State<_NativeMusicPage> createState() => _NativeMusicPageState();
}

class _NativeMusicPageState extends State<_NativeMusicPage> {
  /// 下拉收起累计位移（只向下跟手）。
  double _dragDy = 0;

  /// 进度条拖动中的临时值（松手才 seek，避免拖动
  /// 期间每秒进度刷新把滑块拉回）。
  double? _seekDragValue;

  static String _formatTime(double seconds) {
    if (!seconds.isFinite || seconds < 0) return '0:00';
    final total = seconds.round();
    final m = total ~/ 60;
    final sec = total % 60;
    return '$m:${sec.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final keepAlive = MusicKeepAlive.instance;
    return AnimatedBuilder(
      animation: keepAlive,
      builder: (context, _) {
        final dark = context.isDark;
        final hasTrack = keepAlive.nativePageHasTrack;
        final entryTitle = keepAlive.nativePageEntryTitle.isNotEmpty
            ? keepAlive.nativePageEntryTitle
            : (keepAlive.title.isEmpty ? '音乐' : keepAlive.title);
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onVerticalDragUpdate: (details) {
            final next = _dragDy + details.delta.dy;
            setState(() => _dragDy = next < 0 ? 0 : next);
          },
          onVerticalDragEnd: (details) {
            final velocity = details.primaryVelocity ?? 0;
            if (_dragDy > 110 || velocity > 650) {
              keepAlive.closeNativePage(reason: 'swipe-down');
            }
            if (mounted) setState(() => _dragDy = 0);
          },
          child: Transform.translate(
            offset: Offset(0, _dragDy),
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    AppTheme.pink.withValues(alpha: dark ? 0.16 : 0.12),
                    context.pageBg,
                  ],
                  stops: const [0, 0.45],
                ),
              ),
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 38,
                          height: 5,
                          decoration: BoxDecoration(
                            color: context.text3
                                .withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          IconButton(
                            icon: const Icon(
                                Icons.keyboard_arrow_down,
                                size: 30),
                            color: context.text1,
                            tooltip: '收起',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                                minWidth: 40, minHeight: 40),
                            onPressed: () =>
                                keepAlive.closeNativePage(),
                          ),
                          Expanded(
                            child: Text(
                              entryTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: context.text2,
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (keepAlive.nativePageCanOpenWeb)
                            TextButton.icon(
                              onPressed:
                                  keepAlive.openWebPageFromNativePage,
                              icon: const Icon(Icons.language,
                                  size: 17),
                              label: const Text('打开网页'),
                              style: TextButton.styleFrom(
                                foregroundColor: AppTheme.pink,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 4),
                                minimumSize: const Size(0, 40),
                                tapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                              ),
                            )
                          else
                            const SizedBox(width: 40),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Expanded(
                        child: Center(
                          child: _buildCover(context, keepAlive,
                              hasTrack: hasTrack),
                        ),
                      ),
                      const SizedBox(height: 18),
                      if (hasTrack)
                        _buildTrackInfo(context, keepAlive)
                      else
                        _buildEmptyInfo(context, keepAlive),
                      const SizedBox(height: 14),
                      if (hasTrack) ...[
                        _buildProgress(context, keepAlive),
                        const SizedBox(height: 8),
                        _buildControls(context, keepAlive),
                        const SizedBox(height: 16),
                        _buildCurrentCard(context, keepAlive),
                      ],
                      if (keepAlive.hasSession ||
                          keepAlive.externalActive) ...[
                        const SizedBox(height: 6),
                        Center(
                          child: TextButton(
                            onPressed: () => keepAlive.stop(),
                            style: TextButton.styleFrom(
                              foregroundColor: context.text2,
                            ),
                            child: const Text('停止并关闭'),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 大封面：探针真实 artwork，方形圆角卡；无封面/
  /// 加载失败/空状态用粉色渐变音符占位，不编造图片。
  /// 宽度随屏宽收（414pt 上限 340、375pt 约 327），
  /// 高度由 Expanded 约束，不溢出。
  Widget _buildCover(
    BuildContext context,
    MusicKeepAlive keepAlive, {
    required bool hasTrack,
  }) {
    const placeholder = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFFFFB3CD), Color(0xFFFFA26B)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Center(
        child: Icon(Icons.music_note, color: Colors.white, size: 84),
      ),
    );
    final showArt = hasTrack && keepAlive.artworkUrl.isNotEmpty;
    return LayoutBuilder(
      builder: (context, constraints) {
        var size = constraints.maxWidth;
        if (size > 340) size = 340;
        if (constraints.maxHeight.isFinite &&
            size > constraints.maxHeight) {
          size = constraints.maxHeight;
        }
        if (size < 0) size = 0;
        return Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(24),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.30),
                blurRadius: 28,
                offset: const Offset(0, 12),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: showArt
                ? Image.network(
                    keepAlive.artworkUrl,
                    fit: BoxFit.cover,
                    errorBuilder: (context, error, stackTrace) =>
                        placeholder,
                  )
                : placeholder,
          ),
        );
      },
    );
  }

  Widget _buildTrackInfo(
      BuildContext context, MusicKeepAlive keepAlive) {
    final title = keepAlive.trackTitle.isNotEmpty
        ? keepAlive.trackTitle
        : (keepAlive.title.isEmpty ? '正在播放' : keepAlive.title);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: context.text1,
            fontSize: 22,
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          keepAlive.trackArtist.isEmpty
              ? (keepAlive.externalActive ? keepAlive.title : '网页保活中')
              : keepAlive.trackArtist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: AppTheme.pink,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  /// R114：无曲目状态。自动加载中显示「正在加载
  /// 音源…」真实状态（后台隐藏加载网页+自动播放
  /// 中）；失败诚实显示并保留打开网页/重试；其余
  /// 沿 R113 诚实空状态，不造假曲目。
  Widget _buildEmptyInfo(
      BuildContext context, MusicKeepAlive keepAlive) {
    final autoLoading = keepAlive.nativePageAutoLoading;
    final autoFailed = keepAlive.nativePageAutoLoadFailed;
    final other = keepAlive.nativePageHasOtherSession;
    final hasSession = keepAlive.hasSession;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (autoLoading) ...[
          const Center(
            child: SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                color: AppTheme.pink,
              ),
            ),
          ),
          const SizedBox(height: 14),
        ],
        Text(
          autoLoading
              ? '正在加载音源…'
              : autoFailed
                  ? '音源未能自动播放'
                  : other
                      ? '当前正在播放其他音乐页'
                      : (hasSession ? '还没有选歌' : '尚未播放'),
          textAlign:
              autoLoading ? TextAlign.center : TextAlign.start,
          style: TextStyle(
            color: context.text1,
            fontSize: 22,
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          autoLoading
              ? '正在后台打开音乐源并恢复播放'
              : autoFailed
                  ? '可能需要登录或手动选歌，可打开网页处理'
                  : other
                      ? '打开网页将切换到此入口，原播放会停止'
                      : '在网页里选歌后，回到这里控制播放',
          textAlign:
              autoLoading ? TextAlign.center : TextAlign.start,
          style: TextStyle(color: context.text2, fontSize: 14),
        ),
        if (!autoLoading && keepAlive.nativePageCanOpenWeb) ...[
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: keepAlive.openWebPageFromNativePage,
            icon: const Icon(Icons.language, size: 18),
            label: const Text('打开网页选歌'),
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.pink,
              foregroundColor: Colors.white,
              minimumSize: const Size(0, 48),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
              ),
            ),
          ),
          if (autoFailed) ...[
            const SizedBox(height: 8),
            TextButton(
              onPressed: keepAlive.retryNativePageAutoLoad,
              style: TextButton.styleFrom(
                foregroundColor: AppTheme.pink,
              ),
              child: const Text('重试自动播放'),
            ),
          ],
        ],
      ],
    );
  }

  /// 进度条：时长未知不画条（不编造），只显示已播
  /// 时间；可拖动，松手 seek 原生/网页（见 seekTo）。
  Widget _buildProgress(
      BuildContext context, MusicKeepAlive keepAlive) {
    final dur = keepAlive.durationSeconds;
    final pos = keepAlive.positionSeconds;
    if (dur <= 0) {
      return Row(
        children: [
          Text(
            _formatTime(pos),
            style: TextStyle(color: context.text2, fontSize: 12),
          ),
          const SizedBox(width: 8),
          Text(
            '时长未知',
            style: TextStyle(color: context.text3, fontSize: 12),
          ),
        ],
      );
    }
    final value = (_seekDragValue ?? pos).clamp(0.0, dur);
    return Column(
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 4,
            activeTrackColor: AppTheme.pink,
            inactiveTrackColor: context.chip,
            thumbColor: AppTheme.pink,
            overlayColor: AppTheme.pink.withValues(alpha: 0.16),
            thumbShape:
                const RoundSliderThumbShape(enabledThumbRadius: 8),
            overlayShape:
                const RoundSliderOverlayShape(overlayRadius: 16),
          ),
          child: Slider(
            value: value,
            min: 0,
            max: dur,
            onChanged: (v) => setState(() => _seekDragValue = v),
            onChangeEnd: (v) {
              setState(() => _seekDragValue = null);
              keepAlive.seekTo(v);
            },
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              _formatTime(value),
              style: TextStyle(color: context.text2, fontSize: 12),
            ),
            Text(
              '-${_formatTime(dur - value)}',
              style: TextStyle(color: context.text2, fontSize: 12),
            ),
          ],
        ),
      ],
    );
  }

  /// 上一首/播放暂停/下一首：与迷你条同一套方法，
  /// 暂停闩锁不变；探针确认页面有对应钮才画，
  /// 缺钮用等宽占位保持播放钮居中（占位不可点）。
  Widget _buildControls(
      BuildContext context, MusicKeepAlive keepAlive) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (keepAlive.hasPrev)
          IconButton(
            icon: const Icon(Icons.skip_previous, size: 38),
            color: context.text1,
            tooltip: '上一首',
            onPressed: keepAlive.playPrev,
          )
        else
          const SizedBox(width: 48),
        const SizedBox(width: 18),
        Material(
          color: AppTheme.pink,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: keepAlive.togglePlay,
            child: SizedBox(
              width: 68,
              height: 68,
              child: Icon(
                keepAlive.isPlaying
                    ? Icons.pause
                    : Icons.play_arrow,
                color: Colors.white,
                size: 36,
              ),
            ),
          ),
        ),
        const SizedBox(width: 18),
        if (keepAlive.hasNext)
          IconButton(
            icon: const Icon(Icons.skip_next, size: 38),
            color: context.text1,
            tooltip: '下一首',
            onPressed: keepAlive.playNext,
          )
        else
          const SizedBox(width: 48),
      ],
    );
  }

  /// 当前曲目卡：探针拿不到播放队列列表，只诚实
  /// 显示当前曲目，队列在网页中管理，不造假列表。
  Widget _buildCurrentCard(
      BuildContext context, MusicKeepAlive keepAlive) {
    const placeholder = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFFFFB3CD), Color(0xFFFFC4A3)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Icon(Icons.music_note, color: Colors.white, size: 20),
    );
    final title = keepAlive.trackTitle.isNotEmpty
        ? keepAlive.trackTitle
        : (keepAlive.title.isEmpty ? '正在播放' : keepAlive.title);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '当前曲目',
          style: TextStyle(
            color: context.text2,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(
              horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: context.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: context.hairline,
            ),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: 44,
                  height: 44,
                  child: keepAlive.artworkUrl.isEmpty
                      ? placeholder
                      : Image.network(
                          keepAlive.artworkUrl,
                          fit: BoxFit.cover,
                          errorBuilder:
                              (context, error, stackTrace) =>
                                  placeholder,
                        ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: context.text1,
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      keepAlive.trackArtist.isEmpty
                          ? '网页保活中'
                          : keepAlive.trackArtist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: context.text2, fontSize: 12),
                    ),
                  ],
                ),
              ),
              Icon(
                keepAlive.isPlaying
                    ? Icons.graphic_eq
                    : Icons.pause_circle_outline,
                color: AppTheme.pink,
                size: 22,
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Text(
          keepAlive.externalActive ? '播放队列在洛雪音源页' : '播放列表在网页中管理',
          style: TextStyle(color: context.text3, fontSize: 12),
        ),
      ],
    );
  }
}
