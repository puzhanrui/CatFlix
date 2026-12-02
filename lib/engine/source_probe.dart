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

  /// 换源验活：/config 200 + JSON 合法 + video.sites[] 非空。
  /// 站点 key 集合非空才认为新源可用（PRD G1/G2）。
  Future<bool> configReady(int port) async {
    try {
      final resp = await _client
          .get(_uri(port, '/config'))
          .timeout(AppConfig.configProbeTimeout);
      if (resp.statusCode != 200 || !isValidJSON(resp.body)) return false;
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final video = body['video'];
      if (video is! Map) return false;
      final sites = video['sites'];
      return sites is List && sites.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// 读取 /config 站点清单（换源成功后菜单刷新用）。
  Future<List<dynamic>> fetchSites(int port) async {
    try {
      final resp = await _client
          .get(_uri(port, '/config'))
          .timeout(AppConfig.configProbeTimeout);
      if (resp.statusCode != 200) return const [];
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final video = body['video'];
      if (video is Map && video['sites'] is List) {
        return (video['sites'] as List).whereType<Map<String, dynamic>>().toList();
      }
    } catch (_) {}
    return const [];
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
