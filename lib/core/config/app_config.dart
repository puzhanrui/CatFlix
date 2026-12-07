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
  static const Duration configProbeTimeout = Duration(seconds: 3);

  /// R30：/config 验活轮询总预算与间隔。v63 Swift 探针即为轮询
  /// （200ms × 10s，见 CatFlix/SourceProbe.swift）；Flutter 初版单次
  /// 3s 判死是真机换源失败的主要成因之一（源 /config 首调常现拉
  /// 远程配置，普遍慢于 3s）。现总预算 12s、间隔 500ms 轮询重试。
  static const Duration configProbeTotalTimeout = Duration(seconds: 12);
  static const Duration configProbeInterval = Duration(milliseconds: 500);

  /// R30：源脚本 / 配置 / PY 文件的下载超时。index.js 常达数 MB、
  /// 源站多为慢速 CDN/家用服务器，详情页的 detailTimeout(8s) 预算
  /// 此前被误用于整个换源下载链，慢源必然超时。统一放宽到 30s。
  static const Duration sourceDownloadTimeout = Duration(seconds: 30);

  /// R31：资源页卡片测速的单次超时。测速只等响应头到达即停表，
  /// 6s 足够区分快慢；超时记为测速失败（卡片红色「超时」），
  /// 不复用下载/详情超时，避免语义混杂。
  static const Duration latencyProbeTimeout = Duration(seconds: 6);

  /// 搜索单源独立超时 12s；detail/play/config 8s（PRD S07）。
  static const Duration searchTimeout = Duration(seconds: 12);
  static const Duration detailTimeout = Duration(seconds: 8);
  static const Duration playTimeout = Duration(seconds: 8);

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
  static const Duration detailSiteTimeout = Duration(seconds: 9);
  static const Duration detailTotalTimeout = Duration(seconds: 8);

  /// 搜索结果上限（软降权全展示，PRD S03/v60 keywordDefaultLimit=2000）。
  static const int searchDefaultLimit = 2000;
  static const int searchPerSourceLimit = 60;

  /// 源启动目录根名（在 tmpDir 下）：<tmpDir>/sources/<md5>/index.js。
  static const String sourcesDirName = 'sources';

  /// MethodChannel 命名空间（Bundle ID 前缀）。
  static const String channelPrefix = 'com.catflix.catflix';
}
