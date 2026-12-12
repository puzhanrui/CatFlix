import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/live_source.dart';

/// 单次 /config 尝试的判据（R35 诊断用）。
///
/// 「未就绪」与「硬失败」分开：未就绪（timeout / connectionError /
/// httpError / empty）值得继续轮询；硬失败（badJson / badShape /
/// allFiltered）是服务端事实，轮询不会改变，直接停。
enum ConfigProbeOutcome {
  /// 200 + JSON Map + video.sites 含至少一个 Map 条目。
  ready,

  /// 单次超时内无响应。回环上超时意味着 TCP 已建立、源服务器已监听，
  /// 只是 /config 处理器未在预算内返回（慢首调/远端拉取/处理器挂起），
  /// 故计为「有回音」，可触发自适应延期。
  timeout,

  /// 连接层失败（连接被拒/连接中断/其它 socket 异常）。
  /// 其中 ClientException 表示连接曾建立后断开，计为「有回音」；
  /// SocketException（典型为连接被拒）表示上报端口根本无服务监听，
  /// 不计回音——延期无意义。
  connectionError,

  /// 收到 HTTP 响应但状态非 200（404=路由未注册、500=处理器抛错…）。
  httpError,

  /// 200 但 body 不是合法 JSON 对象。
  badJson,

  /// 200 + 合法 JSON，但 video.sites 缺失或为空（蜘蛛尚未就绪、
  /// 或本站点全部落在其它桶、或首跑远端同步未完成）。
  empty,

  /// video.sites 非空，但条目全不是 Map（解析后 0 条）。
  allFiltered,

  /// 200 + 合法 JSON，但形状错误且轮询无法修复
  /// （video 不是对象，或 sites 存在但不是数组）。
  badShape;

  /// 轮询无法修复的硬失败：命中即停，不等预算耗尽。
  bool get isDefinitiveInvalid =>
      this == badJson || this == badShape || this == allFiltered;

  /// 该次尝试是否证明源服务器活着（收到 HTTP 响应 / 已建立连接）。
  bool get sawSignOfLife =>
      this == timeout ||
      this == httpError ||
      this == badJson ||
      this == empty ||
      this == allFiltered ||
      this == badShape;
}

/// R35：一次 /config 验活的完整诊断（替代原来的 bool）。
///
/// 失败时调用方（SourceManager）把 [logDetail] 记入 AppLogger、
/// 把 [shortReason] 放进 SwapResult.error，资源页 SnackBar 由此
/// 透出。不含任何源地址、凭证或完整响应体：[bodyPreview] 只取
/// 前 300 字符并经脱敏（AppLogger.redact + 屏蔽 URL 内嵌凭证）。
class ConfigProbeDiagnosis {
  const ConfigProbeDiagnosis({
    required this.ready,
    required this.outcome,
    required this.attempts,
    required this.elapsed,
    required this.extended,
    this.statusCode,
    this.bodyBytes = 0,
    this.bodyPreview = '',
    this.topLevelKeys = const <String>[],
    this.rawSiteCount = 0,
    this.parsedSiteCount = 0,
    this.sites = const <Map<String, dynamic>>[],
    this.otherBuckets = const <String, int>{},
    this.shapeDetail,
    this.error,
    this.liveExtract = const LiveExtract(),
  });

  final bool ready;
  final ConfigProbeOutcome outcome;
  final int attempts;
  final Duration elapsed;

  /// 是否动用了自适应延期（基础预算 12s 之外继续轮询）。
  final bool extended;

  /// 最后一次尝试的 HTTP 状态；无连接时为 null。
  final int? statusCode;

  /// 最后一次响应体字节数；无响应时为 0。
  final int bodyBytes;

  /// 最后一次响应体脱敏预览（≤300 字符）。
  final String bodyPreview;

  /// 最后一次 JSON 体的顶层 key（如 [video, read, comic, …]）。
  final List<String> topLevelKeys;

  /// video.sites 原始条目数。
  final int rawSiteCount;

  /// 其中 Map 条目数（即能解析为 Site 的条目数）。
  final int parsedSiteCount;

  /// R38 O5：最后一次尝试解析出的 Map 条目本身（ready 时非空）。
  /// SourceManager 直接复用它，不再为同一份 /config 再发一次
  /// fetchSites；未就绪时为空，调用方不得使用。
  final List<Map<String, dynamic>> sites;

  /// 除 video 外各桶的站点数（如 read/comic/music/pan），
  /// 用于判断「本站点是否根本不在 video 桶」。
  final Map<String, int> otherBuckets;

  /// badShape 时的具体形状问题（如 'video.sites 不是数组'）。
  final String? shapeDetail;

  /// 连接/超时类错误的简短描述（已脱敏，不含地址）。
  final String? error;

  /// R54：本次 /config 提取的直播构成（lives/video.lives/直播站）。
  final LiveExtract liveExtract;

  String get _elapsedSecs =>
      (elapsed.inMilliseconds / 1000).toStringAsFixed(1);

  /// 供 SnackBar / SwapResult.error 的一句话摘要（不含敏感信息）。
  String get shortReason {
    switch (outcome) {
      case ConfigProbeOutcome.ready:
        return '/config 已就绪';
      case ConfigProbeOutcome.timeout:
        return '/config 响应超时（$attempts 次尝试，${_elapsedSecs}s）';
      case ConfigProbeOutcome.connectionError:
        return '/config 连接失败（$attempts 次尝试，${_elapsedSecs}s）：上报端口无服务监听';
      case ConfigProbeOutcome.httpError:
        return '/config 返回 HTTP $statusCode（$attempts 次尝试，${_elapsedSecs}s）';
      case ConfigProbeOutcome.badJson:
        return '/config 返回非 JSON（$attempts 次尝试，${_elapsedSecs}s）';
      case ConfigProbeOutcome.empty:
        return '/config 返回 0 站点（$attempts 次尝试，${_elapsedSecs}s）';
      case ConfigProbeOutcome.allFiltered:
        return '/config 返回 0 站点（原始 $rawSiteCount 条，解析后 0 条）';
      case ConfigProbeOutcome.badShape:
        return '/config 形状错误：${shapeDetail ?? '未知'}（$attempts 次尝试）';
    }
  }

  /// 供 AppLogger 的完整诊断行（只含已实际观测到的字段）。
  String get logDetail {
    final parts = <String>[
      '原因=${outcome.name}',
      '尝试 $attempts 次',
      '耗时 ${_elapsedSecs}s',
    ];
    if (extended) parts.add('已自适应延期至 30s 上限');
    if (statusCode != null) {
      parts.add('HTTP 状态 $statusCode');
    } else {
      parts.add('无 HTTP 响应');
    }
    if (bodyBytes > 0) parts.add('响应 $bodyBytes B');
    if (bodyPreview.isNotEmpty) parts.add('预览：$bodyPreview');
    if (topLevelKeys.isNotEmpty) {
      parts.add('顶层 keys：${topLevelKeys.join(',')}');
    }
    parts.add('原始 $rawSiteCount 条/解析后 $parsedSiteCount 条');
    if (otherBuckets.isNotEmpty) {
      parts.add(
        '其它桶：${otherBuckets.entries.map((e) => '${e.key}=${e.value}').join(',')}',
      );
    }
    if (error != null && error!.isNotEmpty) parts.add('错误：$error');
    return parts.join('，');
  }
}

/// R35：fetchSites 的返回（含原始/解析计数，供验活第二分支诊断）。
class FetchSitesResult {
  const FetchSitesResult({
    required this.sites,
    required this.rawCount,
    required this.parsedCount,
    required this.lastOutcome,
    required this.attempts,
    this.liveExtract = const LiveExtract(),
  });

  /// 解析出的 Map 条目（调用方再经 Site.fromJson 转换）。
  final List<Map<String, dynamic>> sites;
  final int rawCount;
  final int parsedCount;
  final ConfigProbeOutcome lastOutcome;
  final int attempts;

  /// R54：本次 /config 提取的直播构成。
  final LiveExtract liveExtract;
}

/// 单次尝试的内部记录（不直接对外，只由 configReady/fetchSites 汇总）。
class _ConfigAttempt {
  const _ConfigAttempt({
    required this.outcome,
    required this.sawSignOfLife,
    this.statusCode,
    this.bodyBytes = 0,
    this.bodyPreview = '',
    this.topLevelKeys = const <String>[],
    this.rawSiteCount = 0,
    this.parsedSiteCount = 0,
    this.parsedSites = const <Map<String, dynamic>>[],
    this.otherBuckets = const <String, int>{},
    this.shapeDetail,
    this.error,
    this.liveExtract = const LiveExtract(),
  });

  final ConfigProbeOutcome outcome;
  final bool sawSignOfLife;
  final int? statusCode;
  final int bodyBytes;
  final String bodyPreview;
  final List<String> topLevelKeys;
  final int rawSiteCount;
  final int parsedSiteCount;
  final List<Map<String, dynamic>> parsedSites;
  final Map<String, int> otherBuckets;
  final String? shapeDetail;
  final String? error;
  final LiveExtract liveExtract;
}

/// video.sites 的形状提取结果（_hasSites 的 R35 替代品：同时给计数）。
class _SitesExtraction {
  const _SitesExtraction({
    required this.kind,
    this.shapeDetail,
    this.raw = 0,
    this.parsed = const <Map<String, dynamic>>[],
    this.otherBuckets = const <String, int>{},
  });

  final ConfigProbeOutcome kind;
  final String? shapeDetail;
  final int raw;
  final List<Map<String, dynamic>> parsed;
  final Map<String, int> otherBuckets;
}

/// R72：一次配置页路径探测的单路径观测（供 ConfigPage 失败文案与
/// stage 日志用）。只记路径、HTTP 状态与失败类别，不记 URL 全文、
/// 不记响应体、不记任何凭据。
class ConfigPathAttempt {
  const ConfigPathAttempt({
    required this.path,
    this.statusCode,
    this.error,
  });

  /// 探测的路径（如 '/website'）。
  final String path;

  /// 收到 HTTP 响应时的状态码；无响应时为 null。
  final int? statusCode;

  /// 无响应或未命中时的短类别：'timeout' | 'connection' |
  /// 'not-html'（200 但不是 HTML 页面）。
  final String? error;

  /// 失败文案用的一行摘要（如 '/website → HTTP 404'）。
  String get summary {
    if (statusCode != null) return '$path → HTTP $statusCode';
    return '$path → ${error ?? '无响应'}';
  }
}

/// R72：配置页路径探测的完整结果。
///
/// R70 的 detectConfigPath 在两路都不命中时静默回退 '/website'，
/// ConfigPage 再无条件加载——404/空响应在无 NavigationDelegate
/// 的 WebView 里就是一张白页，这正是「点配置进去是空的」。
/// 现把「未命中」如实返回：[path] 为 null 时调用方必须出失败态，
/// 不得再拿默认路径去撞 WebView。
class ConfigPathProbe {
  const ConfigPathProbe({required this.path, required this.attempts});

  /// 首个返回 200 + text/html + 含 <html 的路径；未命中为 null。
  final String? path;

  /// 每条候选路径的观测（顺序即探测顺序）。
  final List<ConfigPathAttempt> attempts;

  bool get found => path != null;

  /// 失败文案用：各路径观测以 '；' 连接。
  String get summary => attempts.map((a) => a.summary).join('；');
}

/// 源业务端点探针（照 v63 SourceProbe / SourceConfigView 行为）。
///
/// /config 双重角色：站点清单数据源 + 就绪探针（200 + 合法 JSON + 站点非空）；
/// 它不是配置 UI 页面。配置 UI 由 /website 或 / 提供（WebView 透传）。
class SourceProbe {
  SourceProbe({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  String _configPath = '/website';

  /// R37 诊断意图的延续：最近一次 configReady 轮询的观测摘要。
  /// R35 结构化诊断已取代逐次拼接的 _lastDiag 串；为保留「换源失败
  /// 日志能一眼看到观测」这一意图，这里存最后一次诊断的 logDetail，
  /// 与 R37 的 `diag=[...]` 用法对应（SourceManager 已改用 diagnosis
  /// 本身，本字段只作兼容/排障入口）。
  String _lastDiag = '';
  String get lastDiag => _lastDiag;

  String get configPath => _configPath;
  set configPath(String value) => _configPath = value;

  Uri _uri(int port, String path) =>
      Uri.parse('http://${AppConfig.loopbackHost}:$port$path');

  /// JSON 合法性判定（含 video.sites 结构）。
  bool isValidJSON(String data) {
    try {
      final decoded = jsonDecode(data);
      return decoded is Map<String, dynamic>;
    } catch (_) {
      return false;
    }
  }

  /// 响应体预览脱敏：屏蔽 URL 内嵌凭证（user:pass@host），再走
  /// AppLogger.redact（token/cookie/apikey 等键值），最后单行化并
  /// 截断到 300 字符。预览只用于诊断日志，绝不含完整响应体。
  static String _scrubPreview(String body) {
    var out = body.replaceAllMapped(
      RegExp(r'://[^/"\s]*:[^/"\s@]*@'),
      (_) => '://***@',
    );
    out = AppLogger.redact(out);
    out = out.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (out.length > 300) return '${out.substring(0, 300)}…';
    return out;
  }

  /// 除 video 外各桶的站点数（read/comic/music/pan）。
  /// video.sites 为空时，它能区分「蜘蛛未就绪」（各桶全 0）
  /// 与「本站点根本不在 video 桶」（某桶非 0）。
  static Map<String, int> _otherBuckets(Map<String, dynamic> body) {
    final out = <String, int>{};
    for (final bucket in const ['read', 'comic', 'music', 'pan']) {
      final v = body[bucket];
      if (v is Map && v['sites'] is List) {
        out[bucket] = (v['sites'] as List).length;
      }
    }
    return out;
  }

  /// video.sites 形状提取（R35：替代 _hasSites 的 bool 判据）。
  ///
  /// 唯一合法形状是唐三实测 + v63 解码口共同确认的
  /// `video.sites[]`（见 NodeCatClient.ConfigResponse）：
  /// 顶层 `sites`、`data.sites` 等其它嵌套一律不认——两处参考实现
  /// 都没有这种形状，认了等于把一次「形状错误」误判成「就绪」。
  /// 若某源确实返回其它形状，诊断日志的顶层 keys 与预览会直接
  /// 暴露它，再凭证据加分支，而不是现在凭空猜。
  static _SitesExtraction _extractSites(Map<String, dynamic> body) {
    final other = _otherBuckets(body);
    final video = body['video'];
    if (video == null) {
      return _SitesExtraction(
        kind: ConfigProbeOutcome.empty,
        otherBuckets: other,
      );
    }
    if (video is! Map) {
      return _SitesExtraction(
        kind: ConfigProbeOutcome.badShape,
        shapeDetail: 'video 不是对象',
        otherBuckets: other,
      );
    }
    final sites = video['sites'];
    if (sites == null) {
      return _SitesExtraction(
        kind: ConfigProbeOutcome.empty,
        otherBuckets: other,
      );
    }
    if (sites is! List) {
      return _SitesExtraction(
        kind: ConfigProbeOutcome.badShape,
        shapeDetail: 'video.sites 不是数组',
        otherBuckets: other,
      );
    }
    final raw = sites.length;
    final parsed = sites.whereType<Map<String, dynamic>>().toList();
    if (raw == 0) {
      return _SitesExtraction(
        kind: ConfigProbeOutcome.empty,
        otherBuckets: other,
      );
    }
    if (parsed.isEmpty) {
      return _SitesExtraction(
        kind: ConfigProbeOutcome.allFiltered,
        raw: raw,
        otherBuckets: other,
      );
    }
    return _SitesExtraction(
      kind: ConfigProbeOutcome.ready,
      raw: raw,
      parsed: parsed,
      otherBuckets: other,
    );
  }

  /// 单次尝试取 /config 并分类判据；任何失败都返回一条记录，不抛。
  ///
  /// R35：旧版 _tryFetchConfig 把所有失败吞成 null，调用方无法区分
  /// 「服务器死了」「处理器超时」「500」「空站点」「形状错误」——
  /// 换源失败的根因全靠猜。现每次尝试都记录：HTTP 状态、响应字节数、
  /// 脱敏预览、顶层 keys、原始/解析站点数、其它桶计数。
  Future<_ConfigAttempt> _fetchConfigAttempt(
    int port, {
    required Duration timeout,
  }) async {
    try {
      final resp = await _client
          .get(_uri(port, '/config'))
          .timeout(timeout);
      final bodyBytes = resp.bodyBytes.length;
      final preview = _scrubPreview(resp.body);
      if (resp.statusCode != 200) {
        return _ConfigAttempt(
          outcome: ConfigProbeOutcome.httpError,
          sawSignOfLife: true,
          statusCode: resp.statusCode,
          bodyBytes: bodyBytes,
          bodyPreview: preview,
        );
      }
      Map<String, dynamic>? decoded;
      try {
        final d = jsonDecode(resp.body);
        if (d is Map<String, dynamic>) decoded = d;
      } catch (_) {
        decoded = null;
      }
      if (decoded == null) {
        return _ConfigAttempt(
          outcome: ConfigProbeOutcome.badJson,
          sawSignOfLife: true,
          statusCode: resp.statusCode,
          bodyBytes: bodyBytes,
          bodyPreview: preview,
        );
      }
      final shape = _extractSites(decoded);
      return _ConfigAttempt(
        outcome: shape.kind,
        sawSignOfLife: shape.kind.sawSignOfLife,
        statusCode: resp.statusCode,
        bodyBytes: bodyBytes,
        bodyPreview: preview,
        topLevelKeys: decoded.keys.toList(),
        rawSiteCount: shape.raw,
        parsedSiteCount: shape.parsed.length,
        parsedSites: shape.parsed,
        otherBuckets: shape.otherBuckets,
        shapeDetail: shape.shapeDetail,
        // R54：直播构成与站点清单同源提取（相对列表地址无参照
        // 时丢弃，绝对地址照常登记）。
        liveExtract: extractLiveFromConfig(decoded),
      );
    } on TimeoutException {
      // 回环上超时 = TCP 已建立、源服务器已监听，只是 /config 处理器
      // 未在单次预算内返回（慢首调/远端拉取/处理器挂起）。
      return const _ConfigAttempt(
        outcome: ConfigProbeOutcome.timeout,
        sawSignOfLife: true,
        error: '单次超时内无响应',
      );
    } on http.ClientException catch (e) {
      // 连接曾建立后断开（如处理器崩溃导致连接中断），计为有回音。
      return _ConfigAttempt(
        outcome: ConfigProbeOutcome.connectionError,
        sawSignOfLife: true,
        error: '连接中断：${e.message}',
      );
    } on SocketException catch (e) {
      // 典型为连接被拒：上报端口无服务监听（Worker 已退出/端口不对）。
      return _ConfigAttempt(
        outcome: ConfigProbeOutcome.connectionError,
        sawSignOfLife: false,
        error: '连接失败：${e.message}',
      );
    } catch (e) {
      return _ConfigAttempt(
        outcome: ConfigProbeOutcome.connectionError,
        sawSignOfLife: false,
        error: '$e',
      );
    }
  }

  /// 换源验活：/config 200 + JSON 合法 + video.sites[] 含至少一个 Map 条目。
  /// 站点 key 集合非空才认为新源可用（PRD G1/G2）。
  ///
  /// R30 修复：旧版只做**单次**尝试、单次超时 3s。真实猫源的 /config
  /// 首调常要现拉远程配置/站点数据，冷启动普遍慢于 3s，单次判死是
  /// 「换源失败」在真机上的主要成因之一。v63 Swift 探针本就是轮询
  /// （200ms 间隔 × 10s 总超时，见 CatFlix/SourceProbe.swift），Flutter
  /// 初版把轮询丢了属回归。现恢复轮询：基础预算
  /// [AppConfig.configProbeTotalTimeout] 内按
  /// [AppConfig.configProbeInterval] 重试，判据本身不变。
  ///
  /// R35：轮询改为自适应预算 + 硬失败快停 + 全程诊断（替代 bool）。
  /// - 单次超时 3s → 10s（[AppConfig.configProbeTimeout]）：慢首调
  ///   应在一次尝试内答完，而不是每次都在同一位置被截断。
  /// - 基础预算 12s 不变；12s 到时若尝试全程无任何回音（连接被拒）
  ///   即停，不空耗；若持续收到回音（HTTP 响应 / 已建立连接后超时），
  ///   说明源服务器活着但尚未就绪，预算延至 30s
  ///   （[AppConfig.configProbeMaxTotalTimeout]，与下载超时同量级）。
  /// - 硬失败（非 JSON / video.sites 类型错误 / 站点全被过滤）立即停：
  ///   这些是服务端事实，轮询不会改变。
  /// - _hasSites 的旧 bool 判据收紧为「至少一个 Map 条目」：旧版只看
  ///   List 非空，一份全是非 Map 条目的清单会被判「就绪」，随后
  ///   fetchSites 过滤成空才在第二分支失败——两处判据分叉，诊断
  ///   失真。现两处用同一提取（[_extractSites]）。
  Future<ConfigProbeDiagnosis> configReady(int port) async {
    final startedAt = DateTime.now();
    final baseDeadline =
        startedAt.add(AppConfig.configProbeTotalTimeout);
    final maxDeadline =
        startedAt.add(AppConfig.configProbeMaxTotalTimeout);
    var attempts = 0;
    var sawSignOfLife = false;
    var extended = false;
    _ConfigAttempt? last;
    while (true) {
      attempts++;
      // R79：单次尝试按距硬上限的剩余时间封顶——旧版
      // 在 29s 发起的尝试还能再等满 10s，总等待越过
      // 30s 上限到 ~40s，转圈无明确上限。
      final remaining = maxDeadline.difference(DateTime.now());
      final attemptTimeout = remaining < AppConfig.configProbeTimeout
          ? (remaining > Duration.zero
              ? remaining
              : const Duration(milliseconds: 1))
          : AppConfig.configProbeTimeout;
      last = await _fetchConfigAttempt(
        port,
        timeout: attemptTimeout,
      );
      if (last.outcome == ConfigProbeOutcome.ready) {
        return _diagnosis(
          ready: true,
          last: last,
          attempts: attempts,
          startedAt: startedAt,
          extended: extended,
        );
      }
      if (last.outcome.isDefinitiveInvalid) {
        return _diagnosis(
          ready: false,
          last: last,
          attempts: attempts,
          startedAt: startedAt,
          extended: extended,
        );
      }
      if (last.sawSignOfLife) sawSignOfLife = true;
      final now = DateTime.now();
      if (now.isAfter(baseDeadline) && sawSignOfLife) {
        extended = true;
      }
      final deadline = sawSignOfLife ? maxDeadline : baseDeadline;
      if (now.isAfter(deadline)) {
        return _diagnosis(
          ready: false,
          last: last,
          attempts: attempts,
          startedAt: startedAt,
          extended: extended,
        );
      }
      await Future<void>.delayed(AppConfig.configProbeInterval);
    }
  }

  ConfigProbeDiagnosis _diagnosis({
    required bool ready,
    required _ConfigAttempt last,
    required int attempts,
    required DateTime startedAt,
    required bool extended,
  }) {
    final d = ConfigProbeDiagnosis(
      ready: ready,
      outcome: last.outcome,
      attempts: attempts,
      elapsed: DateTime.now().difference(startedAt),
      extended: extended,
      statusCode: last.statusCode,
      bodyBytes: last.bodyBytes,
      bodyPreview: last.bodyPreview,
      topLevelKeys: last.topLevelKeys,
      rawSiteCount: last.rawSiteCount,
      parsedSiteCount: last.parsedSiteCount,
      sites: last.parsedSites,
      otherBuckets: last.otherBuckets,
      shapeDetail: last.shapeDetail,
      error: last.error,
      liveExtract: last.liveExtract,
    );
    // R37 诊断意图：最近一次观测摘要（供 lastDiag 排障入口）。
    _lastDiag = d.logDetail;
    return d;
  }

  /// 读取 /config 站点清单（换源成功后菜单刷新用）。
  ///
  /// R30 修复：旧版同样是单次 3s，超时即静默返回空清单——换源明明
  /// 成功，Store 却被刷成 0 站点，首页/搜索/资源页全空。现做有限
  /// 重试（最多 4 次，间隔 800ms），拿到第一份非空清单即返回；
  /// 全部尝试后仍为空才返回最后一次解析结果（可能为空，调用方
  /// SourceManager 会据此判定 verify 阶段失败并回滚，不再静默）。
  ///
  /// R35：返回 [FetchSitesResult]（含原始/解析计数与最后判据），
  /// 不再只回一个 List——调用方空清单分支的诊断（原始 N 条，
  /// 解析后 M 条）就靠它。单次超时改用 [AppConfig.configFetchTimeout]
  /// （5s）：此时服务器已被 configReady 证实就绪，重读只是取同一份
  /// /config，不必再给 10s。硬失败（badJson/badShape/allFiltered）
  /// 提前停，不必等满 4 次。
  Future<FetchSitesResult> fetchSites(int port) async {
    var lastRaw = 0;
    var lastParsed = 0;
    var lastOutcome = ConfigProbeOutcome.empty;
    var attempts = 0;
    for (var attempt = 0; attempt < 4; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
      attempts++;
      final a = await _fetchConfigAttempt(
        port,
        timeout: AppConfig.configFetchTimeout,
      );
      lastOutcome = a.outcome;
      lastRaw = a.rawSiteCount;
      lastParsed = a.parsedSiteCount;
      if (a.outcome == ConfigProbeOutcome.ready) {
        return FetchSitesResult(
          sites: a.parsedSites,
          rawCount: a.rawSiteCount,
          parsedCount: a.parsedSiteCount,
          lastOutcome: a.outcome,
          attempts: attempts,
          liveExtract: a.liveExtract,
        );
      }
      if (a.outcome.isDefinitiveInvalid) break;
    }
    return FetchSitesResult(
      sites: const <Map<String, dynamic>>[],
      rawCount: lastRaw,
      parsedCount: lastParsed,
      lastOutcome: lastOutcome,
      attempts: attempts,
    );
  }

  /// R72：依次探测 /website、/，取第一个 200 + text/html + body 含
  /// <html/<!doctype 的路径（照 v63 SourceConfigView.detectConfigPath）。
  /// 与 R70 不同：都不命中时返回 path=null + 逐路径观测，不再静默
  /// 回退 '/website'（回退是白页的根因，见 [ConfigPathProbe]）。
  /// 命中时仍更新 [_configPath]，供 [configUrl] 复用；未命中时
  /// [_configPath] 保持原值（默认 /website），只供失败态里的
  /// 「仍要打开」手动兜底用。
  ///
  /// R35：单次超时固定 3s，不复用 [AppConfig.configProbeTimeout]
  /// （已放宽到 10s）。这里是换源成功后的配置页路径嗅探，任一路径
  /// 10s 不答会把成功快照拖后最多 20s；3s 足够区分「有页面」与「无页面」。
  Future<ConfigPathProbe> detectConfigPath(int port) async {
    const probeTimeout = Duration(seconds: 3);
    final attempts = <ConfigPathAttempt>[];
    for (final path in const ['/website', '/']) {
      try {
        final resp = await _client
            .get(_uri(port, path), headers: {'cache-control': 'no-cache'})
            .timeout(probeTimeout);
        if (resp.statusCode != 200) {
          attempts.add(
            ConfigPathAttempt(path: path, statusCode: resp.statusCode),
          );
          continue;
        }
        final contentType = resp.headers['content-type'] ?? '';
        if (!contentType.toLowerCase().contains('text/html')) {
          attempts.add(
            ConfigPathAttempt(path: path, statusCode: 200, error: 'not-html'),
          );
          continue;
        }
        final head = String.fromCharCodes(resp.bodyBytes.take(4096)).toLowerCase();
        if (head.contains('<!doctype') || head.contains('<html')) {
          _configPath = path;
          return ConfigPathProbe(path: path, attempts: attempts);
        }
        attempts.add(
          ConfigPathAttempt(path: path, statusCode: 200, error: 'not-html'),
        );
      } on TimeoutException {
        attempts.add(ConfigPathAttempt(path: path, error: 'timeout'));
      } catch (_) {
        // 该路径不可用（连接被拒/中断等），记一笔，继续下一个候选。
        attempts.add(ConfigPathAttempt(path: path, error: 'connection'));
      }
    }
    return ConfigPathProbe(path: null, attempts: attempts);
  }

  /// 配置页 URL：端口来自 /load 返回值（唯一真相源），绝不硬编码。
  String configUrl(int port) => 'http://${AppConfig.loopbackHost}:$port$_configPath';
}
