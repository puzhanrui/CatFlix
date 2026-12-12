import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/site.dart';
import '../data/subscription_script_cache.dart';
import 'runtime.dart';

/// R54：TVBox 配置子集里的单站 JS 启用尝试（秒看4K/红果短剧类）。
///
/// 形态审计结论（见 R54 说明单列一节）：
/// - 现有 Node cat 引擎（cat_host.js）只认「猫源 bundle」：
///   Worker require(index.js) 后必须导出 start(config)，源自己
///   经 catServerFactory 起 HTTP 服务，/config 返回 video.sites，
///   业务走 POST /spider/{key}/3/{search,detail,play}。
/// - TVBox sites[] 里 api 为 .js 地址的单站，绝大多数是 drpy
///   规则（var rule = {host, 一级, 二级, 搜索, lazy…}），需要
///   drpy 引擎（模板/pdfh 选择器/规则函数宿主）解释，CatFlix
///   没有该引擎，塞进 cat_host 只会报「没有导出 start()」。
/// - 少数单站 JS 本身就是猫源 bundle（导出 start），这类可以
///   逐个部署为额外 Worker 验活启用。
///
/// 本类对每个 JS 站：下载/读本地字节 → 形态嗅探（drpy 标记
/// 直接计数过滤并明示，不假装部署）→ 非 drpy 逐个部署额外
/// Worker → /config 验活 + search 探活 → 成功构造绝对 api 的
/// Site（派发走 NodeCatClient 绝对 api 分支），失败卸载并
/// 记录原因。ext 参数：猫源 bundle 的 start(config) 不吃单站
/// ext，ext 非空只记日志明示未透传（drpy 的 ext 随规则一并
/// 过滤）。尝试数设上限，防大配置几十个 JS 站把换源拖死。
class SubsetJsSite {
  const SubsetJsSite({required this.site, required this.ref});

  /// 原始站点（key/name/searchable/ext 已归一，api 为待解析引用）。
  final Site site;

  /// JS 引用：远程 http(s) 地址，或本地配置的兄弟文件相对路径。
  final String ref;
}

class SubsetJsOutcome {
  const SubsetJsOutcome({
    required this.enabled,
    required this.workerIds,
    required this.drpyCount,
    required this.failedCount,
    required this.skippedCount,
    required this.failures,
  });

  /// 验活成功的站点（api 已改写为本机 Worker 绝对地址）。
  final List<Site> enabled;
  final List<String> workerIds;

  /// drpy 规则形态计数（无 drpy 引擎，过滤明示）。
  final int drpyCount;

  /// 尝试部署/验活失败计数。
  final int failedCount;

  /// 超过尝试上限未尝试计数。
  final int skippedCount;

  /// 失败摘要（站名: 原因），供 toast/日志明示。
  final List<String> failures;
}

/// 单次换源最多尝试部署的 JS 站数（每站下载+启动+探活，
/// 慢站可达数十秒；超限的计数明示，用户可把单站单独加为源）。
const int kSubsetJsMaxAttempts = 6;

Future<SubsetJsOutcome> deploySubsetJsSites({
  required String entryId,
  required List<SubsetJsSite> candidates,
  String? localBaseDir,
}) async {
  final enabled = <Site>[];
  final workerIds = <String>[];
  final failures = <String>[];
  var drpyCount = 0;
  var failedCount = 0;
  var skippedCount = 0;

  if (candidates.isEmpty) {
    return const SubsetJsOutcome(
      enabled: <Site>[],
      workerIds: <String>[],
      drpyCount: 0,
      failedCount: 0,
      skippedCount: 0,
      failures: <String>[],
    );
  }

  // 引擎就绪才谈得上部署；未就绪时全部计失败并明示，不静默丢。
  final tmpDir = await AppRuntime.instance.bootstrap.ensureReady();
  if (tmpDir == null) {
    for (final c in candidates) {
      failures.add('${c.site.name}: Node 引擎未就绪');
    }
    AppLogger.instance.error(
      'JS 子集部署跳过[stage=js-subset] 引擎未就绪 '
      'candidates=${candidates.length}',
      screen: '订阅',
      operation: 'subsetJs',
    );
    return SubsetJsOutcome(
      enabled: enabled,
      workerIds: workerIds,
      drpyCount: 0,
      failedCount: candidates.length,
      skippedCount: 0,
      failures: failures,
    );
  }

  var attempts = 0;
  for (final candidate in candidates) {
    final site = candidate.site;
    if (attempts >= kSubsetJsMaxAttempts) {
      skippedCount++;
      continue;
    }
    attempts++;
    try {
      final bytes = await _fetchJsBytes(candidate.ref,
          localBaseDir: localBaseDir);
      if (bytes.isEmpty) throw 'JS 文件为空';
      final text = utf8.decode(bytes, allowMalformed: true);
      final form = _sniffJsForm(text);
      AppLogger.instance.info(
        'JS 单站形态[stage=js-subset-form] name=${site.name} '
        'key=${site.key} form=$form bytes=${bytes.length} '
        'ext=${site.ext.isEmpty ? '无' : '有(${site.ext.length}字符,猫源形态不透传)'}',
        screen: '订阅',
        operation: 'subsetJs',
      );
      if (form == 'drpy') {
        drpyCount++;
        failures.add('${site.name}: drpy 规则形态，无 drpy 引擎');
        continue;
      }
      final digest =
          SubscriptionScriptCache.md5Hex(bytes).substring(0, 8);
      final workerId = 'subset_${entryId}_${site.key}_$digest'
          .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
      final port =
          await AppRuntime.instance.manager.deployExtraWorker(workerId, bytes);
      if (port <= 0) {
        throw 'Worker 启动失败（详情见 stage=js-subset-load 日志）';
      }
      try {
        final apiPath = await _probeConfig(port, site);
        final absoluteApi = 'http://${AppConfig.loopbackHost}:$port$apiPath';
        await _probeSearch(absoluteApi, site);
        enabled.add(Site(
          key: site.key,
          name: site.name,
          api: absoluteApi,
          searchable: site.searchable ?? 1,
          type: 3,
          ext: site.ext,
          jar: site.jar,
          homeUrl: site.homeUrl,
        ));
        workerIds.add(workerId);
        AppLogger.instance.info(
          'JS 单站已启用[stage=js-subset-ok] name=${site.name} '
          'key=${site.key} port=$port',
          screen: '订阅',
          operation: 'subsetJs',
        );
      } catch (e) {
        await AppRuntime.instance.manager.unloadExtraWorker(workerId);
        rethrow;
      }
    } catch (e) {
      failedCount++;
      failures.add('${site.name}: $e');
      AppLogger.instance.warn(
        'JS 单站启用失败[stage=js-subset-failed] name=${site.name} '
        'key=${site.key} $e',
        screen: '订阅',
        operation: 'subsetJs',
      );
    }
  }

  return SubsetJsOutcome(
    enabled: enabled,
    workerIds: workerIds,
    drpyCount: drpyCount,
    failedCount: failedCount,
    skippedCount: skippedCount,
    failures: failures,
  );
}

Future<Uint8List> _fetchJsBytes(String ref, {String? localBaseDir}) async {
  if (ref.startsWith('http://') || ref.startsWith('https://')) {
    final resp = await http
        .get(Uri.parse(ref))
        .timeout(AppConfig.sourceDownloadTimeout);
    if (resp.statusCode != 200) throw 'JS 下载失败 HTTP ${resp.statusCode}';
    return Uint8List.fromList(resp.bodyBytes);
  }
  if (localBaseDir == null) throw 'JS 相对地址无参照（$ref）';
  var rel = ref.replaceAll('\\', '/');
  while (rel.startsWith('./')) {
    rel = rel.substring(2);
  }
  if (rel.isEmpty ||
      rel.startsWith('/') ||
      rel.split('/').any((s) => s == '..' || s == '.' || s.isEmpty)) {
    throw 'JS 本地路径不安全：$ref';
  }
  final file = File('$localBaseDir/$rel');
  if (!await file.exists()) throw 'JS 本地文件不存在：$rel（导入时未带上）';
  return file.readAsBytes();
}

/// 形态嗅探：drpy 规则强标记 vs 猫源 bundle 标记 vs 未知。
/// 未知形态仍尝试部署（cat_host 无 start 导出会明确报错，
/// 失败原因进计数明示），不凭嗅探一票否决。
String _sniffJsForm(String text) {
  final head = text.length > 65536 ? text.substring(0, 65536) : text;
  final isDrpy = head.contains('var rule') ||
      head.contains('rule = {') ||
      head.contains('rule={') ||
      (head.contains('一级') && head.contains('二级')) ||
      head.contains('hostJs') ||
      head.contains('模板:') ||
      head.contains('模板：');
  if (isDrpy) return 'drpy';
  final isCat = head.contains('catServerFactory') ||
      head.contains('exports.start') ||
      head.contains('start:') ||
      head.contains('async start') ||
      head.contains('start(');
  return isCat ? 'cat' : 'unknown';
}

/// /config 验活：200 + video.sites 非空；返回该站的 api 路径
/// （优先 /config 里同 key 条目的 api，缺省 /spider/{key}/3）。
Future<String> _probeConfig(int port, Site site) async {
  final resp = await http
      .get(Uri.parse('http://${AppConfig.loopbackHost}:$port/config'))
      .timeout(AppConfig.configFetchTimeout);
  if (resp.statusCode != 200) {
    throw '/config 验活失败 HTTP ${resp.statusCode}';
  }
  Object? decoded;
  try {
    decoded = jsonDecode(resp.body);
  } catch (_) {
    throw '/config 验活失败：响应不是 JSON';
  }
  if (decoded is! Map) throw '/config 验活失败：顶层不是对象';
  final video = decoded['video'];
  final sites = video is Map ? video['sites'] : null;
  if (sites is! List || sites.isEmpty) {
    throw '/config 验活失败：video.sites 为空（不是猫源 bundle 形态）';
  }
  for (final item in sites) {
    if (item is! Map) continue;
    if ((item['key'] ?? '').toString() == site.key) {
      final api = (item['api'] ?? '').toString().trim();
      if (api.startsWith('/')) return api;
      break;
    }
  }
  return '/spider/${site.key}/3';
}

/// search 探活：路由须存在且返回 JSON 对象（结果为空也算通，
/// 探的是引擎派发链，不是该站此刻有没有内容）。
Future<void> _probeSearch(String absoluteApi, Site site) async {
  final resp = await http
      .post(
        Uri.parse('$absoluteApi/search'),
        headers: const {'content-type': 'application/json; charset=utf-8'},
        body: jsonEncode(const {'kw': '测试', 'wd': '测试', 'key': '测试'}),
      )
      .timeout(AppConfig.searchTimeout);
  if (resp.statusCode != 200) {
    throw 'search 探活失败 HTTP ${resp.statusCode}';
  }
  Object? decoded;
  try {
    decoded = jsonDecode(resp.body);
  } catch (_) {
    throw 'search 探活失败：响应不是 JSON';
  }
  if (decoded is! Map) throw 'search 探活失败：响应不是对象';
  final list = decoded['list'];
  AppLogger.instance.info(
    'JS 单站探活通过[stage=js-subset-probe] name=${site.name} '
    'searchList=${list is List ? list.length : '无list字段'}',
    screen: '订阅',
    operation: 'subsetJs',
  );
}
