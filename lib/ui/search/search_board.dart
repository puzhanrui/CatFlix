import 'package:flutter/material.dart';

import '../../core/models/search_entry.dart';
import '../../core/models/video_item.dart';
import '../../widgets/empty_state.dart';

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
        Expanded(child: _grid()),
      ],
    );
  }

  Widget _progressBar(BuildContext context) {
    final total = progress.total;
    final ratio = total == 0 ? 0.0 : (progress.searched / total).clamp(0.0, 1.0);
    final text = progress.finished
        ? '已搜完 $total 个源 · 共 ${progress.found} 条结果'
        : '已匹配 ${progress.searched} / $total 个源 · 已找到 ${progress.found} 条';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinearProgressIndicator(value: ratio, minHeight: 3),
          const SizedBox(height: 6),
          Text(text, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }

  Widget _grid() {
    final items = _filtered();
    if (items.isEmpty) {
      // R15 保留：搜索中不显示「仍在搜索中…」误导空态，改骨架渐进。
      if (!progress.finished) return _skeletonGrid();
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: '没有找到匹配资源',
        message: '试试换一个片名或换源',
        actionLabel: '用原名重试',
        onAction: onRetry,
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        childAspectRatio: 0.72,
        crossAxisSpacing: 10,
        mainAxisSpacing: 12,
      ),
      itemCount: items.length,
      itemBuilder: (context, i) => _card(items[i]),
    );
  }

  /// R14 原逻辑：按 siteKey 逐条展示，'all' 显示全部。
  List<VideoItem> _filtered() {
    if (selectedKey == 'all') return progress.entries;
    return progress.entries.where((it) => it.siteKey == selectedKey).toList();
  }

  Widget _skeletonGrid() {
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        childAspectRatio: 0.72,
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
                color: Colors.grey.shade800,
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Container(height: 12, width: double.infinity, color: Colors.grey.shade800),
          const SizedBox(height: 4),
          Container(height: 9, width: 80, color: Colors.grey.shade800),
        ],
      ),
    );
  }

  Widget _card(VideoItem item) {
    return GestureDetector(
      onTap: () => onTapItem?.call(item),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: item.pic.isNotEmpty
                      ? Image.network(item.pic, fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => _coverPlaceholder())
                      : _coverPlaceholder(),
                ),
                if (item.categoryPrefix.isNotEmpty)
                  Positioned(
                    left: 4,
                    top: 4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                      color: Colors.orange.withOpacity(0.85),
                      child: Text('「${item.categoryPrefix}」',
                          style: const TextStyle(fontSize: 9, color: Colors.white)),
                    ),
                  ),
                Positioned(
                  right: 4,
                  bottom: 4,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                    color: Colors.black54,
                    child: Text(
                      siteNames[item.siteKey] ?? item.siteKey,
                      maxLines: 1,
                      style: const TextStyle(fontSize: 9, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          if (item.remarks.isNotEmpty)
            Text(item.remarks, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: Colors.grey.shade500)),
        ],
      ),
    );
  }

  /// 封面失败兜底（真机 CERTIFICATE_VERIFY_FAILED 时不破图，R15 保留）。
  Widget _coverPlaceholder() => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade700, Colors.grey.shade900],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: const Center(
          child: Icon(Icons.movie_rounded, color: Colors.white54, size: 40),
        ),
      );
}
