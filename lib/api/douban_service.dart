import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/video_item.dart';

/// 豆瓣首页数据源（H01/H02）：与 v63 DoubanHomeViewModel 行为对齐，
/// 抓取豆瓣热门/正在热映/剧集列表。豆瓣态隐藏 TMDB 语义分组（由 UI 控制）。
class DoubanService {
  DoubanService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  /// 首页海报/轮播图片请求共用的浏览器 UA（R38 F1/F2：图片请求只带
  /// Referer 时，Dart HttpClient 会发默认 `User-Agent: Dart/<ver>`，
  /// img*.doubanio.com 疑似因此拒/挂图床请求；与 feed 抓取用同一串
  /// iPhone Safari UA，该串已被证实能拿到豆瓣数据）。
  /// home_page.picHeadersFor 与 carousel._picHeaders 共用此常量，
  /// 不再各留一份（两文件互 import 会成环，api 层无此问题）。
  static const String userAgent =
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
            headers: {'user-agent': userAgent, 'referer': 'https://movie.douban.com/'},
          )
          .timeout(AppConfig.detailTimeout);
      if (resp.statusCode != 200) {
        AppLogger.instance.error(
          '[douban-feed] $section 非 200：HTTP ${resp.statusCode}',
          screen: '首页',
          operation: 'douban-feed',
        );
        return const [];
      }
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      final list = body['subjects'];
      if (list is! List) return const [];
      final maps = list.whereType<Map<String, dynamic>>().toList();
      // R38 F4：诊断——首条 key 集 + 空 pic 计数（一次真机运行即可区分
      // 「接口没给 cover」与「图床拒了图片请求」；不含任何 URL/凭证）。
      if (maps.isNotEmpty) {
        final emptyPics = maps.where((m) => _coverOf(m).isEmpty).length;
        AppLogger.instance.info(
          '[douban-feed] $section：${maps.length} 条，首条 keys=${maps.first.keys.join(',')}，空 pic $emptyPics 条',
          screen: '首页',
          operation: 'douban-feed',
        );
      }
      return maps
          .map((m) => VideoItem(
                id: (m['id'] ?? '').toString(),
                title: (m['title'] ?? '').toString(),
                pic: _coverOf(m),
                remarks: (m['rate'] ?? '').toString(),
                siteKey: 'douban:$section',
              ))
          .where((it) => it.title.isNotEmpty)
          .toList();
    } catch (e) {
      AppLogger.instance.error(
        '[douban-feed] $section 异常：$e',
        screen: '首页',
        operation: 'douban-feed',
      );
      return const [];
    }
  }

  /// R38 F3：海报地址兜底——cover/cover_url 为空时再试 images.large/
  /// medium/pic。只加回退键，不改 URL、headers 与超时。
  static String _coverOf(Map<String, dynamic> m) {
    final images = m['images'];
    return (m['cover'] ??
            m['cover_url'] ??
            (images is Map ? images['large'] : null) ??
            (images is Map ? images['medium'] : null) ??
            m['pic'] ??
            '')
        .toString();
  }

  void dispose() => _client.close();
}
