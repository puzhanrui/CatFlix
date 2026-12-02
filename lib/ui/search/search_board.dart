import 'package:flutter/material.dart';

import '../../core/models/search_entry.dart';
import '../../core/models/video_item.dart';
import '../../widgets/empty_state.dart';

/// 搜索结果板（S02/S05）：逐源进度两段文案 + 双列海报网格 + 来源分组 chip。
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
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: '没有找到匹配资源',
        message: progress.finished ? '试试换一个片名或换源' : '仍在搜索中…',
        actionLabel: progress.finished ? '用原名重试' : null,
        onAction: progress.finished ? onRetry : null,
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

  List<VideoItem> _filtered() {
    if (selectedKey == 'all') return progress.entries;
    return progress.entries.where((it) => it.siteKey == selectedKey).toList();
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
                          errorBuilder: (_, __, ___) => const ColoredBox(color: Colors.grey))
                      : const ColoredBox(color: Colors.grey),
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
}
