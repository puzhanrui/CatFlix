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

  /// 源业务端点 /config 探活超时。
  static const Duration configProbeTimeout = Duration(seconds: 3);

  /// 搜索单源独立超时 12s；detail/play/config 8s（PRD S07）。
  static const Duration searchTimeout = Duration(seconds: 12);
  static const Duration detailTimeout = Duration(seconds: 8);
  static const Duration playTimeout = Duration(seconds: 8);

  /// 搜索结果上限（软降权全展示，PRD S03/v60 keywordDefaultLimit=2000）。
  static const int searchDefaultLimit = 2000;
  static const int searchPerSourceLimit = 60;

  /// 源启动目录根名（在 tmpDir 下）：<tmpDir>/sources/<md5>/index.js。
  static const String sourcesDirName = 'sources';

  /// MethodChannel 命名空间（Bundle ID 前缀）。
  static const String channelPrefix = 'com.catflix.catflix';
}
