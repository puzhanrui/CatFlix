import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/models/video_item.dart';

/// 豆瓣首页数据源（H01/H02）：与 v63 DoubanHomeViewModel 行为对齐，
/// 抓取豆瓣热门/正在热映/剧集列表。豆瓣态隐藏 TMDB 语义分组（由 UI 控制）。
class DoubanService {
  DoubanService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  static const String _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 15_3 like Mac OS X) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/15.3 Mobile/15E148 Safari/604.1';

  static const String sectionHot = '正在热映';
  static const String sectionTv = '热门剧集';
  static const String sectionTop = '豆瓣高分';

  /// 按栏目取豆瓣条目；category 过滤由调用方二次筛选。
  Future<List<VideoItem>> fetch(String section) async {
    const base = 'https://movie.douban.com/j/search_subjects?sort=recommend&page_limit=20&page_start=0';
    String url = '$base&type=movie&tag=热门';
    if (section == sectionTv) {
      url = '$base&type=tv&tag=热门';
    } else if (section == sectionTop) {
      url = '$base&type=movie&tag=豆瓣高分';
    }
    try {
      final resp = await _client
          .get(
            Uri.parse(url),
            headers: {'user-agent': _ua, 'referer': 'https://movie.douban.com/'},
          )
          .timeout(AppConfig.detailTimeout);
      if (resp.statusCode != 200) return const [];
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final list = body['subjects'];
      if (list is! List) return const [];
      return list
          .whereType<Map<String, dynamic>>()
          .map((m) => VideoItem(
                id: (m['id'] ?? '').toString(),
                title: (m['title'] ?? '').toString(),
                pic: (m['cover'] ?? m['cover_url'] ?? '').toString(),
                remarks: (m['rate'] ?? '').toString(),
                siteKey: 'douban:$section',
              ))
          .where((it) => it.title.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  void dispose() => _client.close();
}
