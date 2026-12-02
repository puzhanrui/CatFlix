import 'package:flutter/material.dart';

import '../../core/models/play_result.dart';

/// 匹配资源按来源分组（P05）：站点 chip + 该源线路列表。
class MatchGroup {
  final String siteKey;
  final String siteName;
  final List<PlayResult> results;

  MatchGroup({
    required this.siteKey,
    required this.siteName,
    List<PlayResult>? results,
  }) : results = results ?? <PlayResult>[];
}

/// 来源筛选 chip 行 + 空态（P05）。
class MatchFilterChips extends StatelessWidget {
  const MatchFilterChips({
    super.key,
    required this.groups,
    required this.activeKey,
    required this.onSelect,
  });

  final List<MatchGroup> groups;
  final String activeKey;
  final void Function(String key) onSelect;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        children: [
          _chip('全部', activeKey == 'all', () => onSelect('all')),
          for (final g in groups)
            _chip('${g.siteName} (${g.results.length})', activeKey == g.siteKey,
                () => onSelect(g.siteKey)),
        ],
      ),
    );
  }

  Widget _chip(String label, bool active, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: active,
        onSelected: (_) => onTap(),
      ),
    );
  }
}
