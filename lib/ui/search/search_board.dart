import 'package:flutter/material.dart';

import '../../core/models/search_entry.dart';
import '../../core/models/video_item.dart';
import '../../widgets/empty_state.dart';

/// 聚合卡：一部剧一张，承载该片在所有命中源上的条目。
class _AggCard {
  _AggCard({required this.title})
      : pic = '',
        remarks = '',
        sources = <VideoItem>[];

  String title;
  String pic;
  String remarks;
  /// 该片在各源的条目（每条自带 siteKey + 该源 id），作为详情页 allSources。
  final List<VideoItem> sources;

  int get sourceCount => sources.length;

  /// 代表条目：取首个源条目并挂上全组 allSources，点卡片直接进详情页。
  VideoItem toRepresentative() {
    final first = sources.isNotEmpty ? sources.first : null;
    return VideoItem(
      id: first?.id ?? '',
      title: title,
      pic: pic.isNotEmpty ? pic : (first?.pic ?? ''),
      remarks: remarks.isNotEmpty ? remarks : (first?.remarks ?? ''),
      siteKey: first?.siteKey ?? '',
      categoryPrefix: first?.categoryPrefix ?? '',
      groupKey: first?.groupKey ?? title,
      allSources: List<VideoItem>.unmodifiable(sources),
    );
  }
}

/// 搜索结果板（对齐 MiraPlay）：按规范化标题聚合，一部剧一张卡；
/// 搜索进行中渐进显示已到结果 + 骨架，只有 finished 且确实零命中才显示空态。
class SearchBoard extends StatelessWidget {
  const SearchBoard({
    super.key,
    required this.progress,
    this.onTapItem,
    this.onRetry,
  });

  final SearchProgress progress;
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
        ? '已搜完 $total 个源 · 共 ${progress.found} 条'
        : '已匹配 ${progress.searched}/$total 个源 · 已找到 ${progress.found} 条';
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
    final cards = _aggregate(progress.entries);
    if (cards.isEmpty) {
      // MiraPlay：搜索中不再是「仍在搜索中…」误导空态，改骨架渐进；
      // 只有全部完成且确实零命中才给空态。
      if (!progress.finished) return _skeletonGrid();
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: '没有找到匹配资源',
        message: '试试换一个片名',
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
      itemCount: cards.length,
      itemBuilder: (context, i) => _card(cards[i]),
    );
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
          Container(height: 12, width: double.infinity,
              color: Colors.grey.shade800),
          const SizedBox(height: 4),
          Container(height: 9, width: 80, color: Colors.grey.shade800),
        ],
      ),
    );
  }

  /// 按规范化标题聚合：去空白/标点、大小写不敏感；「斗破苍穹年番」与
  /// 「斗破苍穹 年番」归为一张卡。封面取组内首个非空 pic，角标为来源数。
  List<_AggCard> _aggregate(List<VideoItem> entries) {
    final cards = <String, _AggCard>{};
    for (final it in entries) {
      if (it.title.trim().isEmpty) continue;
      final key = _normalizeTitle(it.title);
      final card = cards.putIfAbsent(key, () => _AggCard(title: it.title));
      if (card.pic.isEmpty && it.pic.isNotEmpty) card.pic = it.pic;
      if (card.remarks.isEmpty && it.remarks.isNotEmpty) card.remarks = it.remarks;
      // 自身 + 该条目已携带的同源条目（MatchCollector._withAllSources 注入），
      // 按 siteKey 去重，确保每源只带一个正确 id。
      for (final src in <VideoItem>[it, ...it.allSources]) {
        if (src.siteKey.isEmpty || src.id.isEmpty) continue;
        if (card.sources.any((s) => s.siteKey == src.siteKey)) continue;
        card.sources.add(src);
      }
    }
    return cards.values.toList(growable: false);
  }

  /// 规范化：忽略空白、零宽字符与中英文标点，英文大小写归一。
  static String _normalizeTitle(String s) {
    final buffer = StringBuffer();
    for (final r in s.runes) {
      if (_ignorable(r)) continue;
      buffer.write(String.fromCharCode(r).toLowerCase());
    }
    return buffer.toString();
  }

  static bool _ignorable(int r) {
    if (r == 0x20 || r == 0x09 || r == 0x0A || r == 0x0D) return true; // ASCII 空白
    if (r == 0x3000) return true; // 全角空格
    if (r >= 0x200B && r <= 0x200F) return true; // 零宽/方向符
    if (r == 0xFEFF) return true; // BOM
    // ASCII 标点区间
    if ((r >= 0x21 && r <= 0x2F) ||
        (r >= 0x3A && r <= 0x40) ||
        (r >= 0x5B && r <= 0x60) ||
        (r >= 0x7B && r <= 0x7E)) return true;
    // Latin-1 标点/符号（含中点 · U+00B7）
    if (r >= 0xA0 && r <= 0xBF) return true;
    // 通用标点（连字符/引号/破折号/省略号等）
    if ((r >= 0x2010 && r <= 0x203B) ||
        (r >= 0x2040 && r <= 0x204F) ||
        (r >= 0x207D && r <= 0x207E) ||
        (r >= 0x208D && r <= 0x208E)) return true;
    // CJK 标点与全角标点
    if (r >= 0x3001 && r <= 0x303F) return true;
    if ((r >= 0xFF01 && r <= 0xFF0F) ||
        (r >= 0xFF1A && r <= 0xFF20) ||
        (r >= 0xFF3B && r <= 0xFF40) ||
        (r >= 0xFF5B && r <= 0xFF65)) return true;
    return false;
  }

  Widget _card(_AggCard card) {
    final rep = card.toRepresentative();
    return GestureDetector(
      onTap: () => onTapItem?.call(rep),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: rep.pic.isNotEmpty
                      ? Image.network(rep.pic, fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => _coverPlaceholder())
                      : _coverPlaceholder(),
                ),
                Positioned(
                  right: 4,
                  bottom: 4,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.65),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text('${card.sourceCount}源',
                        style: const TextStyle(fontSize: 10, color: Colors.white)),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(rep.title, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          if (rep.remarks.isNotEmpty)
            Text(rep.remarks, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: Colors.grey.shade500)),
        ],
      ),
    );
  }

  /// 封面失败兜底（真机 CERTIFICATE_VERIFY_FAILED 时不破图）。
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
