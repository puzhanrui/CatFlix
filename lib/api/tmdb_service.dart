import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/models/video_item.dart';

/// TMDB 首页数据源（H01/H03）：四栏目（每周趋势/今日趋势/热播剧集/高分电影）。
/// 与 v63 TmdbService 行为对齐；API key 由用户在设置填入（不内置密钥）。
class TmdbService {
  TmdbService({http.Client? client, this.apiKey = '', this.language = 'zh-CN'})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String apiKey;
  final String language;
  static const String _base = 'https://api.themoviedb.org/3';
  static const String _img = 'https://image.tmdb.org/t/p/w500';

  static const String sectionWeekly = '每周趋势';
  static const String sectionToday = '今日趋势';
  static const String sectionHotTv = '热播剧集';
  static const String sectionTopMovie = '高分电影';

  /// 按栏目取数据；分类筛选「全部/电影/剧集」作用于 mediaType。
  Future<List<VideoItem>> fetch(String section, {String category = 'all'}) async {
    String endpoint = '/trending/all/week';
    if (section == sectionToday) {
      endpoint = '/trending/all/day';
    } else if (section == sectionHotTv) {
      endpoint = '/tv/popular';
    } else if (section == sectionTopMovie) {
      endpoint = '/movie/top_rated';
    }
    final uri = Uri.parse('$_base$endpoint').replace(queryParameters: {
      'api_key': apiKey,
      'language': language,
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

  VideoItem _toItem(Map<String, dynamic> m, String section) {
    final isMovie = m['title'] != null;
    final title = (m['title'] ?? m['name'] ?? '').toString();
    final poster = (m['poster_path'] ?? '').toString();
    // R34 §九.2：TMDB 其实给了日期与评分，之前被丢弃——现在保留，
    // 首页轮播下方显示年份、TMDB 评分芯片；缺失时为空/null，不编造。
    final date = (m['release_date'] ?? m['first_air_date'] ?? '').toString();
    final year = date.length >= 4 ? date.substring(0, 4) : '';
    return VideoItem(
      id: (m['id'] ?? '').toString(),
      title: title,
      pic: poster.isEmpty ? '' : '$_img$poster',
      remarks: isMovie ? 'movie' : 'tv',
      siteKey: 'tmdb:$section',
      groupKey: title,
      year: year,
      tmdbScore: (m['vote_average'] as num?)?.toDouble(),
    );
  }

  void dispose() => _client.close();
}
