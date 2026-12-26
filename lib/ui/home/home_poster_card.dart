import 'package:flutter/material.dart';

import '../../core/logging/app_logger.dart';
import '../../core/models/video_item.dart';
import '../../widgets/cached_cover_image.dart';
import '../../widgets/theme.dart';

/// 首页栏目海报卡。独立成组件后，首页其它状态变化不必重建卡片内部树。
class HomePosterCard extends StatelessWidget {
  const HomePosterCard({
    super.key,
    required this.item,
    required this.onTap,
  });

  final VideoItem item;
  final VoidCallback onTap;

  static Map<String, String>? _headersFor(String url) {
    if (url.contains('doubanio.com')) {
      return const {'Referer': 'https://movie.douban.com/'};
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
    final placeholder = Center(
      child: Icon(Icons.movie_rounded, color: context.text3, size: 28),
    );

    return RepaintBoundary(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: SizedBox(
            width: 124,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 124,
                  height: 186,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: ColoredBox(
                      color: context.surface,
                      child: item.pic.isEmpty
                          ? placeholder
                          : CachedCoverImage(
                              url: item.pic,
                              fit: BoxFit.cover,
                              cacheWidth: (124 * dpr).round(),
                              cacheHeight: (186 * dpr).round(),
                              headers: _headersFor(item.pic),
                              placeholder: placeholder,
                              errorBuilder: (_, error) {
                                AppLogger.instance.error(
                                  '[douban-poster] 首页栏目卡片加载失败 host=${Uri.tryParse(item.pic)?.host ?? '?'} error=$error',
                                  screen: '首页',
                                  operation: 'poster',
                                );
                                return placeholder;
                              },
                            ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: context.text1, fontSize: 14),
                ),
                if (item.year.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      item.year,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: context.text3, fontSize: 13),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
