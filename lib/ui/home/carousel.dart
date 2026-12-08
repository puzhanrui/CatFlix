import 'package:flutter/material.dart';

import '../../core/logging/app_logger.dart';
import '../../core/models/video_item.dart';

/// R27：豆瓣图床防盗链需 Referer，否则轮播大图 403 只剩灰占位（录屏实证）。
/// 与 home_page.dart 的 picHeadersFor 同规则（两文件互相 import 会成环，
/// 故各留一份）。
/// R38 F2：只带 Referer 不够（见 home_page.dart 的 R38 F1 注释），
/// doubanio 域名同时带 Referer 与 iPhone Safari UA。
/// R40 P2：R38 的 UA 项已删——NetworkImage 用 headers.add() 追加 UA，
/// 线上会折叠成含 Dart 的双值 UA 被豆瓣 WAF 拒（见 home_page.dart
/// picHeadersFor 的 R40 注释）；默认 UA 已由 main() 的 HttpOverrides
/// 换成 iPhone UA，此处只留 Referer，勿加回 'User-Agent'。
Map<String, String>? _picHeaders(String pic) {
  if (pic.contains('doubanio.com')) {
    return const {
      'Referer': 'https://movie.douban.com/',
    };
  }
  return null;
}

/// R33：全幅 hero 轮播（对标 biecuile 媒体页）——海报全宽顶到上缘，
/// 单张全幅（viewportFraction 1.0，无圆角、无标题字：标题是海报 artwork 自带），
/// 底部渐隐入黑；年/评分/dots 由 home_page 按当前页渲染。
/// resetKey 变化时归位到第 0 页（切分类防越界）。
class HeroCarousel extends StatefulWidget {
  const HeroCarousel({
    super.key,
    required this.items,
    required this.resetKey,
    this.height = 400,
    this.onTap,
    this.onPageChanged,
  });

  final List<VideoItem> items;
  /// 分类/源标识，变化时 controller 跳回 0。
  final String resetKey;
  /// 海报区高度（对标截图：375pt 宽屏上约 400pt）。
  final double height;
  final void Function(VideoItem item)? onTap;
  final void Function(int index)? onPageChanged;

  @override
  State<HeroCarousel> createState() => _HeroCarouselState();
}

class _HeroCarouselState extends State<HeroCarousel> {
  final PageController _controller = PageController(viewportFraction: 1.0);
  String _lastResetKey = '';

  @override
  void didUpdateWidget(covariant HeroCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.resetKey != _lastResetKey) {
      _lastResetKey = widget.resetKey;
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
    if (items.isEmpty) return SizedBox(height: widget.height, child: _fallback());
    return SizedBox(
      height: widget.height,
      child: PageView.builder(
        controller: _controller,
        itemCount: items.length,
        onPageChanged: (i) {
          // jumpToPage(0) 也可能触发本回调（reset 时发生在父 build 期间），
          // 直接 setState 会报 build 期 setState，故统一推迟一帧再通知。
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onPageChanged?.call(i);
          });
        },
        itemBuilder: (context, i) => _card(items[i]),
      ),
    );
  }

  Widget _card(VideoItem item) {
    return GestureDetector(
      onTap: () => widget.onTap?.call(item),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (item.pic.isNotEmpty)
            Image.network(item.pic, fit: BoxFit.cover,
                headers: _picHeaders(item.pic),
                loadingBuilder: (_, child, progress) =>
                    progress == null ? child : _fallback(),
                // R38 F4：失败只记 host + 错误对象（不记完整 URL）；
                // 可见兜底不变，仍是灰色影片图标。
                // R40 P4：显式记 statusCode，见 home_page.dart 同款注释。
                errorBuilder: (_, Object e, __) {
                  final statusCode =
                      e is NetworkImageLoadException ? e.statusCode : null;
                  AppLogger.instance.error(
                    '[douban-poster] Hero 海报加载失败 host=${Uri.tryParse(item.pic)?.host ?? '?'} statusCode=${statusCode ?? '?'} error=$e',
                    screen: '首页',
                    operation: 'poster',
                  );
                  return _fallback();
                })
          else
            _fallback(),
          // 底部渐隐入黑：与海报下方黑底、评分/dots 行自然衔接（对标截图）。
          Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: [0.55, 1.0],
                colors: [Colors.transparent, Colors.black],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _fallback() => Container(
        color: Colors.grey.shade800,
        child: const Icon(Icons.movie_rounded, size: 48, color: Colors.white54),
      );
}
