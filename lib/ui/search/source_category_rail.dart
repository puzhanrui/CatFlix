import 'package:flutter/material.dart';

import '../../core/models/site.dart';

/// 左侧站点分类栏（S04/S05）：「全部」置顶 + 按源分组带命中数字徽标；
/// 站点名带「「直」「盘」「采」「荐」」分类前缀，132pt 宽 + 不截断。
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
    return SizedBox(
      width: 132,
      child: ListView.builder(
        itemCount: sites.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return _tile('全部', '', countsByKey.values.fold(0, (a, b) => a + b),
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
          color: selected ? Colors.pink.withOpacity(0.14) : Colors.transparent,
          border: Border(
            left: BorderSide(
              color: selected ? Colors.pink : Colors.transparent,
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
                  color: selected ? Colors.pink : null,
                ),
              ),
            ),
            if (count > 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.grey.withOpacity(0.25),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text('$count', style: const TextStyle(fontSize: 10)),
              ),
          ],
        ),
      ),
    );
  }
}
