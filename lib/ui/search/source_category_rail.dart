import 'package:flutter/material.dart';

import '../../core/models/site.dart';

/// 左侧站点分类栏（对齐 MiraPlay 帧30/37）：「全部（N/M）」置顶蓝色高亮横条 +
/// 每个源名带橙色数字角标；132pt 宽 + 不截断。
class SourceCategoryRail extends StatelessWidget {
  const SourceCategoryRail({
    super.key,
    required this.sites,
    required this.countsByKey,
    required this.selectedKey,
    required this.onSelect,
  });

  final List<Site> sites;
  final Map<String, int> countsByKey;
  final String selectedKey;
  final void Function(String key) onSelect;

  @override
  Widget build(BuildContext context) {
    // MiraPlay 帧30：N 为「有结果的源个数」（命中源数），非结果条数，保证 N<=M。
    final found = countsByKey.values.where((c) => c > 0).length;
    return SizedBox(
      width: 132,
      child: ListView.builder(
        itemCount: sites.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            // MiraPlay：全部项文字内嵌「已命中/总源数」，不另加角标。
            return _tile('全部（$found/${sites.length}）', '', 0,
                selectedKey == 'all', () => onSelect('all'));
          }
          final site = sites[index - 1];
          return _tile(
            site.displayName,
            site.categoryPrefix,
            countsByKey[site.key] ?? 0,
            selectedKey == site.key,
            () => onSelect(site.key),
          );
        },
      ),
    );
  }

  Widget _tile(String name, String prefix, int count, bool selected, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        decoration: BoxDecoration(
          // MiraPlay：选中项整条蓝色高亮 + 左侧蓝色色条。
          color: selected ? Colors.blue.withOpacity(0.16) : Colors.transparent,
          border: Border(
            left: BorderSide(
              color: selected ? Colors.blue : Colors.transparent,
              width: 3,
            ),
          ),
        ),
        child: Row(
          children: [
            if (prefix.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                margin: const EdgeInsets.only(right: 3),
                decoration: BoxDecoration(
                  color: Colors.orange.withOpacity(0.18),
                  borderRadius: BorderRadius.circular(3),
                ),
                child: Text(prefix, style: const TextStyle(fontSize: 10, color: Colors.orange)),
              ),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                  color: selected ? Colors.blue : null,
                ),
              ),
            ),
            // MiraPlay：命中数字角标橙色。
            if (count > 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.orange.withOpacity(0.18),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text('$count',
                    style: const TextStyle(fontSize: 10, color: Colors.orange)),
              ),
          ],
        ),
      ),
    );
  }
}
