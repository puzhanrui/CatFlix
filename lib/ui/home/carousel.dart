import 'package:flutter/material.dart';

import '../../core/models/video_item.dart';

/// R27：豆瓣图床防盗链需 Referer，否则轮播大图 403 只剩灰占位（录屏实证）。
/// 与 home_page.dart 的 picHeadersFor 同规则（两文件互相 import 会成环，故各留一份）。
Map<String, String>? _picHeaders(String pic) {
  if (pic.contains('doubanio.com')) {
    return const {'Referer': 'https://movie.douban.com/'};
  }
  return null;
}

/// 大幅 hero 轮播（H04）：可滑动；resetKey 变化时归位到第 0 页（切分类防越界）。
class HeroCarousel extends StatefulWidget {
  const HeroCarousel({super.key, required this.items, required this.resetKey, this.onTap});

  final List<VideoItem> items;
  /// 分类/源标识，变化时 controller 跳回 0。
  final String resetKey;
  final void Function(VideoItem item)? onTap;

  @override
  State<HeroCarousel> createState() => _HeroCarouselState();
}

class _HeroCarouselState extends State<HeroCarousel> {
  final PageController _controller = PageController(viewportFraction: 0.9);
  int _current = 0;
  String _lastResetKey = '';

  @override
  void didUpdateWidget(covariant HeroCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.resetKey != _lastResetKey) {
      _lastResetKey = widget.resetKey;
      _current = 0;
      if (_controller.hasClients) _controller.jumpToPage(0);
    }
  }

  @override
  void initState() {
    super.initState();
    _lastResetKey = widget.resetKey;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    if (items.isEmpty) return const SizedBox(height: 180);
    return Column(
      children: [
        SizedBox(
          height: 190,
          child: PageView.builder(
            controller: _controller,
            itemCount: items.length,
            onPageChanged: (i) => setState(() => _current = i),
            itemBuilder: (context, i) => _card(items[i]),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var i = 0; i < items.length && i < 8; i++)
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 3),
                width: i == _current ? 16 : 6,
                height: 6,
                decoration: BoxDecoration(
                  color: i == _current
                      ? Theme.of(context).colorScheme.primary
                      : Colors.grey.withOpacity(0.5),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _card(VideoItem item) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: GestureDetector(
        onTap: () => widget.onTap?.call(item),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (item.pic.isNotEmpty)
                Image.network(item.pic, fit: BoxFit.cover,
                    headers: _picHeaders(item.pic),
                    loadingBuilder: (_, child, progress) =>
                        progress == null ? child : _fallback(),
                    errorBuilder: (_, __, ___) => _fallback())
              else
                _fallback(),
              Container(
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Color(0xCC000000)],
                  ),
                ),
              ),
              Positioned(
                left: 14,
                right: 14,
                bottom: 14,
                child: Text(
                  item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _fallback() => Container(
        color: Colors.grey.shade800,
        child: const Icon(Icons.movie_rounded, size: 48, color: Colors.white54),
      );
}
