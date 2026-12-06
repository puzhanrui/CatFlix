import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';

/// 源业务端点探针（照 v63 SourceProbe / SourceConfigView 行为）。
///
/// /config 双重角色：站点清单数据源 + 就绪探针（200 + 合法 JSON + 站点非空）；
/// 它不是配置 UI 页面。配置 UI 由 /website 或 / 提供（WebView 透传）。
class SourceProbe {
  SourceProbe({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  String _configPath = '/website';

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

  /// 单次尝试取 /config 并解析为 JSON 对象；任何失败返回 null（不抛）。
  Future<Map<String, dynamic>?> _tryFetchConfig(int port) async {
    try {
      final resp = await _client
          .get(_uri(port, '/config'))
          .timeout(AppConfig.configProbeTimeout);
      if (resp.statusCode != 200 || !isValidJSON(resp.body)) return null;
      final decoded = jsonDecode(resp.body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static bool _hasSites(Map<String, dynamic> body) {
    final video = body['video'];
    if (video is! Map) return false;
    final sites = video['sites'];
    return sites is List && sites.isNotEmpty;
  }

  /// 换源验活：/config 200 + JSON 合法 + video.sites[] 非空。
  /// 站点 key 集合非空才认为新源可用（PRD G1/G2）。
  ///
  /// R30 修复：旧版只做**单次**尝试、单次超时 3s。真实猫源的 /config
  /// 首调常要现拉远程配置/站点数据，冷启动普遍慢于 3s，单次判死是
  /// 「换源失败」在真机上的主要成因之一。v63 Swift 探针本就是轮询
  /// （200ms 间隔 × 10s 总超时，见 CatFlix/SourceProbe.swift），Flutter
  /// 初版把轮询丢了属回归。现恢复轮询：总预算
  /// [AppConfig.configProbeTotalTimeout] 内按
  /// [AppConfig.configProbeInterval] 重试，判据本身不变。
  Future<bool> configReady(int port) async {
    final deadline =
        DateTime.now().add(AppConfig.configProbeTotalTimeout);
    while (true) {
      final body = await _tryFetchConfig(port);
      if (body != null && _hasSites(body)) return true;
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(AppConfig.configProbeInterval);
    }
  }

  /// 读取 /config 站点清单（换源成功后菜单刷新用）。
  ///
  /// R30 修复：旧版同样是单次 3s，超时即静默返回空清单——换源明明
  /// 成功，Store 却被刷成 0 站点，首页/搜索/资源页全空。现做有限
  /// 重试（最多 4 次，间隔 800ms），拿到第一份非空清单即返回；
  /// 全部尝试后仍为空才返回最后一次解析结果（可能为空，调用方
  /// SourceManager 会据此判定 verify 阶段失败并回滚，不再静默）。
  Future<List<dynamic>> fetchSites(int port) async {
    List<dynamic> last = const [];
    for (var attempt = 0; attempt < 4; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
      final body = await _tryFetchConfig(port);
      if (body == null) continue;
      final video = body['video'];
      if (video is Map && video['sites'] is List) {
        last = (video['sites'] as List)
            .whereType<Map<String, dynamic>>()
            .toList();
        if (last.isNotEmpty) return last;
      }
    }
    return last;
  }

  /// 依次探测 /website、/，取第一个 200 + text/html + body 含 <html/<!doctype；
  /// 都不命中回退 /website（照 v63 SourceConfigView.detectConfigPath）。
  Future<String> detectConfigPath(int port) async {
    for (final path in const ['/website', '/']) {
      try {
        final resp = await _client
            .get(_uri(port, path), headers: {'cache-control': 'no-cache'})
            .timeout(AppConfig.configProbeTimeout);
        if (resp.statusCode != 200) continue;
        final contentType = resp.headers['content-type'] ?? '';
        if (!contentType.toLowerCase().contains('text/html')) continue;
        final head = String.fromCharCodes(resp.bodyBytes.take(4096)).toLowerCase();
        if (head.contains('<!doctype') || head.contains('<html')) {
          _configPath = path;
          return path;
        }
      } catch (_) {
        // 该路径不可用，继续下一个候选。
      }
    }
    _configPath = '/website';
    return _configPath;
  }

  /// 配置页 URL：端口来自 /load 返回值（唯一真相源），绝不硬编码。
  String configUrl(int port) => 'http://${AppConfig.loopbackHost}:$port$_configPath';
}
