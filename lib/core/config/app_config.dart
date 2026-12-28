/// 全局常量：控制端口、token、超时、路径。
///
/// 红线：动态端口绝不放这里。源业务端口唯一真相源是 SourceManager.activePort，
/// 本文件只定义「宿主控制端点」的 127.0.0.1 固定端口与各类超时。
class AppConfig {
  AppConfig._();

  /// 宿主 cat_host.js 控制端点端口（仅 /ping /load /unload）。
  static const int controlPort = 19790;

  /// 控制端点主机：cat_host.js 绑 127.0.0.1。
  static const String loopbackHost = '127.0.0.1';

  static String get controlBaseUrl => 'http://$loopbackHost:$controlPort';

  /// x-token 头名，与 cat_host.js:77 一致。
  static const String tokenHeader = 'x-token';

  /// 本地 token 文件名（内容随机生成，进程内保持，用于校验控制端点）。
  static const String tokenFileName = 'cat_host.token';

  /// /ping 轮询：间隔 1s，总 10s（架构 §5.4）。
  static const Duration pingInterval = Duration(seconds: 1);
  static const Duration pingTotalTimeout = Duration(seconds: 10);

  /// /load 启动超时：cat_host.js 内部 60s，Dart 侧留 65s 余量。
  static const Duration loadTimeout = Duration(seconds: 65);

  /// /unload /ping 短超时。
  static const Duration controlTimeout = Duration(seconds: 5);

  /// 源业务端点 /config 探活超时（单次尝试）。
  ///
  /// R35：3s → 10s。/config 首调常要现读本地库/拉远程配置，3s 会把
  /// 一次本可成功的慢首调截断——每次尝试都在同一位置超时，轮询
  /// 12s 也等不到一次完整响应。10s 让慢首调有机会在第一次尝试内
  /// 返回；死服务器仍立即连接被拒，不受此值拖累。
  /// 注意：detectConfigPath 不复用此值（见 source_probe.dart 内
  /// 的局部常量），避免换源成功后的配置页路径嗅探被拖慢。
  static const Duration configProbeTimeout = Duration(seconds: 10);

  /// R30：/config 验活轮询基础预算与间隔。v63 Swift 探针即为轮询
  /// （200ms × 10s，见 CatFlix/SourceProbe.swift）；Flutter 初版单次
  /// 3s 判死是真机换源失败的主要成因之一（源 /config 首调常现拉
  /// 远程配置，普遍慢于 3s）。现基础预算 12s、间隔 500ms 轮询重试。
  ///
  /// R35：基础预算 12s 不变，新增自适应上限 [configProbeMaxTotalTimeout]。
  /// 12s 到时若尝试全程无任何回音（连接被拒）即停，不空耗；若持续
  /// 收到回音（HTTP 响应，或已建立连接后响应超时），说明源服务器
  /// 活着但尚未就绪，预算自适应延至 30s（与 sourceDownloadTimeout
  /// 同量级）；形状类硬失败（非 JSON / video.sites 类型错误 /
  /// 站点全被过滤）立即停，不等预算耗尽。见 SourceProbe.configReady。
  static const Duration configProbeTotalTimeout = Duration(seconds: 12);
  static const Duration configProbeMaxTotalTimeout = Duration(seconds: 30);
  static const Duration configProbeInterval = Duration(milliseconds: 500);

  /// R35：验活成功后重读站点清单的单次超时。此时服务器已被证实
  /// 就绪，重读只是取同一份 /config，5s 足够；沿用 10s 会把一次
  /// 偶发卡顿放大成 4 次 × 10s 的等待。
  static const Duration configFetchTimeout = Duration(seconds: 5);

  /// R38 O6：伴生 index.config.js 的下载超时。config 只是 start(config)
  /// 的可选入参、无它也能换源（fail-soft），此前复用 30s 下载超时，
  /// 一个挂起的 config 地址会把换源拖后最多 30s；6s 足够区分「有
  /// config」与「无/挂起」。只由 SourceSwapper._tryFetchSourceConfig 用。
  static const Duration configCompanionTimeout = Duration(seconds: 6);

  /// R38 追加（缓存短路取远程 .md5 的超时）：.md5 文件只有 32 字节，
  /// 无响应即认为取不到——js/md5 订阅都退回按地址读自证缓存
  /// （R124）；绝不拿 30s 下载超时去等一个 32 字节文件，否则缓存
  /// 探针本身就把换源拖慢。只由 SourceSwapper._tryCachedSwap 用。
  /// R79：6s → 3s。真机日志点选到缓存命中约 3s，这段几乎全是
  /// 等远程 .md5；且 R79 起本地缓存读取与远程探针并行，探针
  /// 超时只决定「用缓存还是走完整链」，3s 足够区分。
  static const Duration cacheProbeTimeout = Duration(seconds: 3);

  /// R140：有本地缓存时探针只短等这么久（dong 反馈换源
  /// 慢，批准提速）。真机日志 cache-probe 常见 0.5–2.2s，
  /// 全是等远程 .md5；短等内探针回来且服务端换了新版仍
  /// 走完整链下新版，短等超时先用缓存切过去，探针在后台
  /// 继续、发现新版下载落缓存供下次（源更新晚一轮）。
  /// 无缓存仍等满 [cacheProbeTimeout] 走完整链。
  static const Duration cacheProbeFastWait = Duration(milliseconds: 700);

  /// R30：源脚本 / 配置 / PY 文件的下载超时。index.js 常达数 MB、
  /// 源站多为慢速 CDN/家用服务器，详情页的 detailTimeout(8s) 预算
  /// 此前被误用于整个换源下载链，慢源必然超时。统一放宽到 30s。
  static const Duration sourceDownloadTimeout = Duration(seconds: 30);

  /// R167：有本地自证缓存时完整链下载只短等 8s。路也真机
  /// 2026-12-28 11:16 服务端已更新走完整链，JS 下载等满
  /// 30s 超时才退回缓存，整链 36.8s。短等超时退缓存先切，
  /// 新版由后台查更新落缓存供下次；无缓存仍等满 30s。
  static const Duration sourceDownloadFastTimeout = Duration(seconds: 8);

  /// R31：资源页卡片测速的单次超时。测速只等响应头到达即停表，
  /// 6s 足够区分快慢；超时记为测速失败（卡片红色「超时」），
  /// 不复用下载/详情超时，避免语义混杂。
  static const Duration latencyProbeTimeout = Duration(seconds: 6);

  /// 搜索单源独立超时 12s；通用 detail/config 8s（PRD S07）。
  /// R42：详情页 detail 请求单独走 [detailSiteTimeout]/[detailRetryTimeout]，
  /// 不再被这里的 8s 截断（真机日志：瓜子 detail 成功总耗时 8.5s/9.6s，
  /// 一次恰在 8.0s 被判超时、集数全空）。
  static const Duration searchTimeout = Duration(seconds: 12);
  static const Duration detailTimeout = Duration(seconds: 8);

  /// play 解析超时：网盘/慢蜘蛛现取下载链接常超过 8s，R42 放宽到 15s。
  /// 详情页预解析在后台跑、不阻塞集数展示；用户点播时有转圈反馈。
  static const Duration playTimeout = Duration(seconds: 15);

  /// 详情后台预解析单线超时：只为一键播放直链探路，不阻塞集数，
  /// 也不应与用户点播长时间抢同一蜘蛛/网盘会话。
  static const Duration detailPreparseTimeout = Duration(seconds: 8);

  /// 播放首帧看门狗：本地 HLS 代理要先整段下载清单/KEY/分片才回包，
  /// 加密/慢 CDN 5s 常不够（真机日志 MPV 5s 无首帧后切 AVPlayer 仍黑屏）。
  /// R42 放宽到 12s，并给 AVPlayer initialize 同等上限，避免无限转圈。
  static const Duration playFirstFrameTimeout = Duration(seconds: 12);

  /// R44：首帧看门狗活动延长。基础预算 [playFirstFrameTimeout] 内只要
  /// 有活动信号（duration/buffering/playing），总截止延长到基础+本值
  /// （12+8=20s）；MPV 与 AVPlayer 统一此预算，截止点以 kernel-open
  /// 时刻为基准（不是 open/initialize 返回之后）。
  static const Duration playFirstFrameActivityExtension =
      Duration(seconds: 8);

  /// R123：本机引擎流（播放地址 host 为 127.0.0.1/localhost，
  /// 源引擎在本机转流）首帧预算。真机日志：代理 206 但首字节
  /// 15.5s、261KB 后 AVPlayer 被 12s 首帧超时杀掉——本机流
  /// 上游是源引擎现拉现转，首字节慢是常态，字节在流动就不该
  /// 杀。基础 45s + 活动延长 30s，只对 loopback 流生效，
  /// 普通远程流预算不变。
  static const Duration loopbackPlayFirstFrameTimeout =
      Duration(seconds: 45);
  static const Duration loopbackPlayFirstFrameActivityExtension =
      Duration(seconds: 30);

  /// R44：停内核/释放控制器的等待上限。stop/dispose 挂起绝不阻塞
  /// 恢复梯子与切集：超时记 stage 日志后继续，迟到结果按 generation
  /// 丢弃。
  static const Duration playKernelStopTimeout = Duration(seconds: 2);

  /// R44：seek 等待上限（拖动/片头跳过/续播定位）。超时记日志后
  /// 继续，不把控件操作挂死在内核上。
  static const Duration playSeekTimeout = Duration(seconds: 5);

  /// R44：自动恢复梯子边界——每集（同一恢复窗口）自动尝试上限、
  /// 窗口总时长上限。手动 refresh/切内核/换集重置窗口；首帧后真实
  /// 推进超过 5s 清空预算。退避：首个自动尝试前 0.8s，其后 2s。
  static const int playRecoveryMaxAttempts = 4;
  static const Duration playRecoveryTotalTimeout = Duration(seconds: 90);
  static const Duration playRecoveryFirstBackoff =
      Duration(milliseconds: 800);
  static const Duration playRecoveryBackoff = Duration(seconds: 2);

  /// R44：中途停滞判定——首帧后 playing 且 buffering、位置连续
  /// 本时长不推进，触发自动恢复（暂停/拖动/loading/错误不触发）。
  static const Duration playStallTimeout = Duration(seconds: 20);

  /// R44：早期 EOF 判定余量——completed 时位置距结尾超过本值视为
  /// 流被截断（签名过期/代理断流），走自动恢复续播，不切下一集。
  static const Duration playEarlyCompletedMargin = Duration(seconds: 15);

  /// 匹配页（点影片→选线路）探测策略。
  /// 修前：93 源 × 8s 串行 = 最坏 744s 干转圈（真机 14s 无线路）。
  /// 修后：并发 8、每源硬上限 12s、整页 10s 软截止先给已收线路、
  /// 凑够 8 条线路提前收工、每源最多展示 4 条线路。
  static const int matchConcurrency = 8;
  static const int matchTargetLines = 8;
  static const int matchLinesPerSite = 4;
  static const Duration matchSiteTimeout = Duration(seconds: 12);
  static const Duration matchTotalTimeout = Duration(seconds: 10);

  /// R14 详情页探测策略：
  /// 真机并发风暴实测（24 并发 × 93 源）触发上游反爬（request was banned /
  /// socket hang up / TLS 断开），单请求 detail 却 100% 200 且 27 源有线路。
  /// 故详情页只对「搜索已命中的同源条目」逐个 detail→play，不再全源重复 search；
  /// 并发降到 4、单源 9s、整页 8s 软截止，命中源优先，凑够 6 条线路即收工。
  static const int detailConcurrency = 4;
  static const int detailTargetLines = 6;

  /// R42：详情 detail 请求分步超时。首试 15s；超时/5xx/空结果自动重试
  /// 一次、放宽到 20s（蜘蛛侧慢/偶发 500 时给第二次机会）。旧版内层
  /// post 8s + 外层 9s + 整页 8s 软截止三重打架：成功总耗时 9.6s 的
  /// 详情在 8s 时先被软截止翻成「暂无可用资源」假空态，42s 才出集数
  /// （视频实证）。R42 取消整页软截止，detail 一回来先展示集数，
  /// 预解析直链转后台。
  static const Duration detailSiteTimeout = Duration(seconds: 15);
  static const Duration detailRetryTimeout = Duration(seconds: 20);

  /// 搜索结果上限（软降权全展示，PRD S03/v60 keywordDefaultLimit=2000）。
  static const int searchDefaultLimit = 2000;
  static const int searchPerSourceLimit = 60;

  /// 源启动目录根名（在 tmpDir 下）：<tmpDir>/sources/<md5>/index.js。
  static const String sourcesDirName = 'sources';

  /// MethodChannel 命名空间（Bundle ID 前缀）。
  static const String channelPrefix = 'com.catflix.catflix';
}
