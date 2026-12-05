import 'package:flutter/material.dart';

import '../../api/douban_service.dart';
import '../../api/tmdb_service.dart';
import '../../data/cache_store.dart' show CacheStore, MemoryPrefs;
import '../../data/store.dart';
import '../../core/models/video_item.dart';
import 'carousel.dart';
import 'home_model.dart';

/// 诊断版标识：让真机用户从首页标题一眼读出所装包名（v64-R2 = 回退到 416378d 可用基线）。
const String kDiagVersion = 'v64-R27';

/// R27：豆瓣图床（img*.doubanio.com）有防盗链，无 Referer 会 403，
/// 首页海报/轮播此前不带 header 导致整片黑/灰占位（录屏实证）。
/// 仅对 doubanio 域名补 Referer，其余图源不带多余 header。
Map<String, String>? picHeadersFor(String pic) {
  if (pic.contains('doubanio.com')) {
    return const {'Referer': 'https://movie.douban.com/'};
  }
  return null;
}

/// 首页（视频 Tab，H01-H06）。首屏只走 TMDB/豆瓣，零 Node（H05）。
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.store});

  final Store store;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final HomeModel _model;
  late final TmdbService _tmdb;
  late final DoubanService _douban;

  static const List<String> _sections = <String>[
    TmdbService.sectionWeekly,
    TmdbService.sectionToday,
    TmdbService.sectionHotTv,
    TmdbService.sectionTopMovie,
  ];

  @override
  void initState() {
    super.initState();
    _tmdb = TmdbService();
    _douban = DoubanService();
    _model = HomeModel(_emptyCachePlaceholder());
    _model.restoreFromCache(_sections);
    _loadAll();
  }

  /// 首版无 SharedPreferences 实例时用一个空壳 CacheStore 占位；真实实例由 App 注入。
  CacheStore _emptyCachePlaceholder() => CacheStore(MemoryPrefs());

  Future<void> _loadAll() async {
    for (final section in _sections) {
      await _model.refreshSection(section, () => _fetch(section));
    }
  }

  Future<List<VideoItem>> _fetch(String section) {
    if (_model.source == 'douban') {
      return _douban.fetch(
        section == TmdbService.sectionTopMovie
            ? DoubanService.sectionTop
            : section == TmdbService.sectionHotTv
                ? DoubanService.sectionTv
                : DoubanService.sectionHot,
      );
    }
    return _tmdb.fetch(section, category: _model.category);
  }

  void _switchSource(String? value) {
    if (value == null) return;
    setState(() {
      _model.switchContext(newSource: value);
      _model.restoreFromCache(_sections);
    });
    _loadAll();
  }

  void _switchCategory(String? value) {
    if (value == null) return;
    setState(() {
      _model.switchContext(newCategory: value);
      _model.restoreFromCache(_sections);
    });
    _loadAll();
  }

  @override
  void dispose() {
    _tmdb.dispose();
    _douban.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _model,
      builder: (context, _) {
        return Scaffold(
          appBar: AppBar(
            title: const Text('CatFlix $kDiagVersion'),
            actions: [
              _dropdown(
                value: _model.source,
                items: const {
                  'douban': '豆瓣首页',
                  'tmdb': 'TMDB 首页',
                },
                onChanged: _switchSource,
              ),
              const SizedBox(width: 8),
              _dropdown(
                value: _model.category,
                items: const {
                  'all': '全部',
                  'movie': '电影',
                  'tv': '剧集',
                },
                onChanged: _switchCategory,
              ),
            ],
          ),
          body: RefreshIndicator(
            onRefresh: () async => _loadAll(),
            child: _model.hasLoaded ? _content() : _skeleton(),
          ),
        );
      },
    );
  }

  Widget _dropdown({
    required String value,
    required Map<String, String> items,
    required void Function(String?) onChanged,
  }) {
    return DropdownButton<String>(
      value: items.containsKey(value) ? value : items.keys.first,
      dropdownColor: Theme.of(context).cardColor,
      style: TextStyle(color: Theme.of(context).colorScheme.onSurface, fontSize: 13),
      underline: const SizedBox(),
      items: items.entries
          .map((e) => DropdownMenuItem<String>(value: e.key, child: Text(e.value)))
          .toList(),
      onChanged: onChanged,
    );
  }

  Widget _content() {
    final hero = _model.section(_sections[0]);
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        if (hero.isNotEmpty)
          HeroCarousel(
            items: hero.take(6).toList(),
            resetKey: '${_model.source}.${_model.category}',
          ),
        for (final section in _sections) _section(section),
      ],
    );
  }

  Widget _section(String name) {
    final items = _model.section(name);
    if (items.isEmpty) return const SizedBox();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 16, 14, 8),
          child: Row(
            children: [
              Text(name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(width: 8),
              Text('${items.length} 部作品',
                  style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurface.withOpacity(0.5))),
            ],
          ),
        ),
        SizedBox(
          height: 150,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            itemCount: items.length > 12 ? 12 : items.length,
            itemBuilder: (context, i) => _poster(items[i]),
          ),
        ),
      ],
    );
  }

  Widget _poster(VideoItem item) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: SizedBox(
        width: 96,
        child: Column(
          children: [
            Expanded(
              // R27：加载中/失败都给深色占位底 + 图标，避免录屏里出现的
              // 「海报整片黑、只剩标题浮在空中」；豆瓣图补 Referer 防 403。
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  color: const Color(0xFF1C1C22),
                  child: item.pic.isNotEmpty
                      ? Image.network(item.pic, fit: BoxFit.cover,
                          headers: picHeadersFor(item.pic),
                          loadingBuilder: (_, child, progress) => progress == null
                              ? child
                              : const Center(
                                  child: Icon(Icons.movie_rounded,
                                      color: Colors.white24, size: 28)),
                          errorBuilder: (_, __, ___) => const Center(
                              child: Icon(Icons.movie_rounded,
                                  color: Colors.white24, size: 28)))
                      : const Center(
                          child: Icon(Icons.movie_rounded,
                              color: Colors.white24, size: 28)),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11)),
          ],
        ),
      ),
    );
  }

  Widget _skeleton() {
    return const Center(child: CircularProgressIndicator());
  }
}
