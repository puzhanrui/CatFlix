import 'package:flutter/material.dart';

import '../../core/models/search_entry.dart';
import '../../core/models/video_item.dart';
import '../../widgets/cached_cover_image.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/theme.dart';

/// 搜索结果板（对齐 MiraPlay 帧30/37）：左侧选中源筛选 + 右侧两列海报网格。
/// 搜索中骨架渐进（R15 保留，非聚合），只有 finished 且确实零命中才显示空态。
class SearchBoard extends StatelessWidget {
  const SearchBoard({
    super.key,
    required this.progress,
    required this.selectedKey,
    required this.siteNames,
    this.onTapItem,
    this.onRetry,
  });

  final SearchProgress progress;
  final String selectedKey;
  final Map<String, String> siteNames;
  final void Function(VideoItem item)? onTapItem;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _progressBar(context),
        Expanded(child: _grid(context)),
      ],
    );
  }

  Widget _progressBar(BuildContext context) {
    // R27：对齐 MiraPlay——进度只体现在左侧栏「全部（命中源/总源）」计数里，
    // 结果区不再单占一行文字+进度条（旧版文字口径 95 与左栏 96 还互相打架，
    // 录屏实证）。搜索中仅保留一条 3pt 细进度线，搜完即消失。
    if (progress.finished) return const SizedBox(height: 4);
    final total = progress.total;
    final ratio = total == 0 ? 0.0 : (progress.searched / total).clamp(0.0, 1.0);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      child: LinearProgressIndicator(value: ratio, minHeight: 3),
    );
  }

  Widget _grid(BuildContext context) {
    final items = _filtered();
    if (items.isEmpty) {
      // R15 保留：搜索中不显示「仍在搜索中…」误导空态，改骨架渐进。
      if (!progress.finished) return _skeletonGrid(context);
      // R115：站内搜索空结果诚实文案，不留空白页。
      final siteName = selectedKey == 'all'
          ? ''
          : (siteNames[selectedKey] ?? '');
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: siteName.isEmpty
            ? '没有找到匹配资源'
            : '$siteName 没有找到匹配资源',
        message: siteName.isEmpty
            ? '试试换一个片名或换源'
            : '该站本次搜索返回为空，试试换一个片名或点左栏「全部」看其他站',
        actionLabel: '用原名重试',
        onAction: onRetry,
      );
    }
    return GridView.builder(
      // R38 问题 1：底部 padding 10 → 16（与 sources_page.dart:689 的
      // bottom: 16 同口径），最大滚动时末行卡片与 Home Indicator 之间
      // 留出可见黑隙；SafeArea 已兜底，16pt 是滚动区自身的余量。
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 16),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        // R27：0.72 时海报被标题/附注挤成近正方形（录屏实证），
        // MiraPlay 海报约为 0.80 宽高比；降到 0.66 给海报让高。
        childAspectRatio: 0.66,
        crossAxisSpacing: 10,
        mainAxisSpacing: 12,
      ),
      itemCount: items.length,
      itemBuilder: (context, i) => _card(context, items[i]),
    );
  }

  /// R14 原逻辑：按 siteKey 逐条展示，'all' 显示全部。
  List<VideoItem> _filtered() {
    if (selectedKey == 'all') return progress.entries;
    return progress.entries.where((it) => it.siteKey == selectedKey).toList();
  }

  Widget _skeletonGrid(BuildContext context) {
    return GridView.builder(
      // R38 问题 1：同上，骨架屏底部 padding 10 → 16。
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 16),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        childAspectRatio: 0.66,
        crossAxisSpacing: 10,
        mainAxisSpacing: 12,
      ),
      itemCount: 6,
      itemBuilder: (_, __) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: context.chip,
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Container(height: 12, width: double.infinity, color: context.chip),
          const SizedBox(height: 4),
          Container(height: 9, width: 80, color: context.chip),
        ],
      ),
    );
  }

  static Map<String, String>? _headersFor(String url) {
    if (url.contains('doubanio.com')) {
      return const {'Referer': 'https://movie.douban.com/'};
    }
    return null;
  }

  Widget _card(BuildContext context, VideoItem item) {
    final dpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
    return RepaintBoundary(
      child: GestureDetector(
        onTap: () => onTapItem?.call(item),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              // 海报独立缓存并按网格实际尺寸解码，减少滚动时重复拉取与大图解码。
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: item.pic.isNotEmpty
                    ? LayoutBuilder(
                        builder: (context, constraints) => CachedCoverImage(
                          url: item.pic,
                          headers: _headersFor(item.pic),
                          fit: BoxFit.cover,
                          cacheWidth: (constraints.maxWidth * dpr)
                              .round().clamp(1, 4096).toInt(),
                          cacheHeight: (constraints.maxHeight * dpr)
                              .round().clamp(1, 4096).toInt(),
                          placeholder: _coverPlaceholder(context),
                          errorBuilder: (_, __) => _coverPlaceholder(context),
                        ),
                      )
                    : _coverPlaceholder(context),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              item.categoryPrefix.isNotEmpty
                  ? '【${item.categoryPrefix}】${item.title}'
                  : item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
            if (item.remarks.isNotEmpty)
              Text(
                item.remarks,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: context.text2),
              ),
          ],
        ),
      ),
    );
  }

  /// 封面失败兜底（真机 CERTIFICATE_VERIFY_FAILED 时不破图，R15 保留）。
  Widget _coverPlaceholder(BuildContext context) => Container(
        // R87：封面占位随主题（深色 chip→surface 渐变，略深于旧 grey 渐变）。
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [context.chip, context.surface],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: Center(
          child: Icon(Icons.movie_rounded, color: context.text3, size: 40),
        ),
      );
}
