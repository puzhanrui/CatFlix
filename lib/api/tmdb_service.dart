import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/models/video_item.dart';
import 'tmdb_config.dart';

/// TMDB 首页数据源（H01/H03）：四栏目（每周趋势/今日趋势/热播剧集/高分电影）。
/// 与 v63 TmdbService 行为对齐；API key 由用户在设置填入（不内置密钥）。
class TmdbService {
  TmdbService({
    http.Client? client,
    this.apiKey = '',
    this.language = 'zh-CN',
    this.region = 'CN',
    String? baseUrl,
    String? imageBase,
  })  : _client = client ?? http.Client(),
        _baseUrl = baseUrl ?? TmdbConfig.defaultBaseUrl,
        _imageBase = imageBase ?? TmdbConfig.defaultImageBase;

  /// R41：从已加载的 TmdbConfig 构造（首页唯一构造入口，见
  /// home_page.dart）。Key/地址/代理/语言/地区全部取自用户设置。
  factory TmdbService.fromConfig(TmdbConfig config, {http.Client? client}) {
    return TmdbService(
      client: client,
      apiKey: config.apiKey,
      language: config.language,
      region: config.region,
      baseUrl: config.effectiveBaseUrl,
      imageBase: config.effectiveImageBase,
    );
  }

  final http.Client _client;
  final String apiKey;
  final String language;

  /// R41 新增：资料地区（TMDB region 参数，影响返回内容的地区排序）。
  final String region;

  /// R41：_base/_img 由 static const 改为实例字段（取自 TmdbConfig，
  /// 含代理改写与 /3、/t/p 归一化）；默认值与旧常量一致。
  final String _baseUrl;
  final String _imageBase;

  static const String sectionWeekly = '每周趋势';
  static const String sectionToday = '今日趋势';
  static const String sectionHotTv = '热播剧集';
  static const String sectionTopMovie = '高分电影';

  /// 按栏目取数据；分类筛选「全部/电影/剧集」作用于 mediaType。
  /// R41：apiKey 为空直接返回空列表（不发必败的请求；也是「Key 为空
  /// 时首页 TMDB 开关无效」在服务层的保证）。
  Future<List<VideoItem>> fetch(String section, {String category = 'all'}) async {
    if (apiKey.isEmpty) return const [];
    String endpoint = '/trending/all/week';
    if (section == sectionToday) {
      endpoint = '/trending/all/day';
    } else if (section == sectionHotTv) {
      endpoint = '/tv/popular';
    } else if (section == sectionTopMovie) {
      endpoint = '/movie/top_rated';
    }
    final uri = Uri.parse('$_baseUrl$endpoint').replace(queryParameters: {
      'api_key': apiKey,
      'language': language,
      'region': region,
      'page': '1',
    });
    try {
      final resp = await _client.get(uri).timeout(AppConfig.detailTimeout);
      if (resp.statusCode != 200) return const [];
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final list = body['results'];
      if (list is! List) return const [];
      return list
          .whereType<Map<String, dynamic>>()
          .map((m) => _toItem(m, section))
          .where((it) => category == 'all' || it.remarks == category)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// R41：保存并测试用——GET {base}/configuration?api_key={key}，轻量
  /// 验 key，不依赖榜单数据。成功返回；失败抛 String（页面直接展示，
  /// 不记日志——错误里不含 Key，但请求本身绝不打印完整 URI）。
  Future<void> testConnection() async {
    if (apiKey.isEmpty) throw '请先填写 API Key';
    final uri = Uri.parse('$_baseUrl/configuration').replace(queryParameters: {
      'api_key': apiKey,
    });
    try {
      final resp = await _client.get(uri).timeout(AppConfig.detailTimeout);
      if (resp.statusCode == 200) return;
      if (resp.statusCode == 401) {
        throw 'Key 无效（401）：请检查 API Key（v3）是否正确';
      }
      throw '连接失败：HTTP ${resp.statusCode}';
    } on TimeoutException {
      throw '连接超时：请检查接口地址 / API 代理是否可达';
    } catch (e) {
      if (e is String) rethrow;
      throw '连接失败：$e';
    }
  }

  VideoItem _toItem(Map<String, dynamic> m, String section) {
    final isMovie = m['media_type'] == 'movie' ||
        m['title'] != null ||
        m['original_title'] != null;
    // R139：片名兜底链——本地化 title/name 为空时回落
    // original_title/original_name，避免轮播只剩年份评分。
    var title = (m['title'] ?? m['name'] ?? '').toString().trim();
    if (title.isEmpty) {
      title =
          (m['original_title'] ?? m['original_name'] ?? '').toString().trim();
    }
    final poster = (m['poster_path'] ?? '').toString();
    // R64：hero 用 backdrop_path（w780 横幅，标题美术字在图内，
    // 对标 biecuile 首帧）；无 backdrop 才回落 poster。pic 仍为
    // 竖版海报 w500，栏目卡片不受影响；hero 图走 heroPic 字段
    // （VideoItem 新增，见该文件 R64 注释）。
    final backdrop = (m['backdrop_path'] ?? '').toString();
    // R129：轮播封面不够清晰（dong 真机反馈）——414pt@3x
    // 屏宽 1242px，w780 横图被放大糊掉，改 w1280；无
    // backdrop 回落竖版海报 w500→w780。栏目卡 pic 不变。
    final heroPic = backdrop.isEmpty
        ? (poster.isEmpty ? '' : '$_imageBase/w780$poster')
        : '$_imageBase/w1280$backdrop';
    // R34 §九.2：TMDB 其实给了日期与评分，之前被丢弃——现在保留，
    // 首页轮播下方显示年份、TMDB 评分芯片；缺失时为空/null，不编造。
    final date = (m['release_date'] ?? m['first_air_date'] ?? '').toString();
    final year = date.length >= 4 ? date.substring(0, 4) : '';
    return VideoItem(
      id: (m['id'] ?? '').toString(),
      title: title,
      // R41：图片根地址取自配置（含图片代理），尺寸段 /w500 在此拼接；
      // 未配代理时 _imageBase 即默认 image.tmdb.org/t/p，与旧常量一致。
      pic: poster.isEmpty ? '' : '$_imageBase/w500$poster',
      heroPic: heroPic,
      remarks: isMovie ? 'movie' : 'tv',
      siteKey: 'tmdb:$section',
      groupKey: title,
      year: year,
      tmdbScore: (m['vote_average'] as num?)?.toDouble(),
    );
  }

  void dispose() => _client.close();
}
