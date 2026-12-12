import 'package:flutter/material.dart';

import '../../core/models/site.dart';

/// 左侧站点分类栏（对齐 MiraPlay 帧30/37）：「全部（N/M）」置顶蓝色高亮横条 +
/// 每个源名带橙色数字角标；R27 起 116pt 宽、选中整条实心蓝填充白字。
///
/// R76：改 Stateful 只为初始滚动定位——平台表点站进来时左栏
/// 预选该站，站点可能在清单末尾（如 62 站的最后一个），不滚
/// 过去选中态在屏外，用户看不到自己在哪个站。初始偏移按
/// 选中站下标 × 单行估高（padding 上下 12 + 12pt 字行 ≈38.5）
/// 计算，超出可滚范围时 ListView 自行钳制；选中「全部」或
/// 首站时偏移 0，与旧版一致。后续点选不自动滚动（用户手在
/// 栏上，跳动反而碍事）。
class SourceCategoryRail extends StatefulWidget {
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
  State<SourceCategoryRail> createState() => _SourceCategoryRailState();
}

class _SourceCategoryRailState extends State<SourceCategoryRail> {
  late final ScrollController _controller;

  @override
  void initState() {
    super.initState();
    final index =
        widget.sites.indexWhere((s) => s.key == widget.selectedKey);
    // +1 为置顶「全部」行；选中行尽量落在可视区上部。
    final offset = index <= 0 ? 0.0 : (index + 1) * 38.5 - 76;
    _controller = ScrollController(initialScrollOffset: offset);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sites = widget.sites;
    final countsByKey = widget.countsByKey;
    final selectedKey = widget.selectedKey;
    final onSelect = widget.onSelect;
    // MiraPlay 帧30：N 为「有结果的源个数」（命中源数），非结果条数，保证 N<=M。
    final found = countsByKey.values.where((c) => c > 0).length;
    return SizedBox(
      // R27：132 → 116，接近 MiraPlay 左栏约占屏宽 29% 的比例，
      // 给右侧海报网格让出宽度（录屏对比实证）。
      width: 116,
      child: ListView.builder(
        controller: _controller,
        // R38 问题 1：底部 padding 16（与右侧网格同口径），最大滚动时
        // 末行与 Home Indicator 之间留出可见黑隙；顶部不加（栏顶与网
        // 格顶对齐）。
        padding: const EdgeInsets.only(bottom: 16),
        itemCount: sites.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            // MiraPlay：全部项文字内嵌「已命中/总源数」，不另加角标。
            return _tile('全部（$found/${sites.length}）', '', 0,
                selectedKey == 'all', () => onSelect('all'));
          }
          final site = sites[index - 1];
          // R77：左栏显示源自带全名（「盘」玩偶），不再剥
          // 前缀另画橙色小角标（与 biecuile 站点下拉一致，
          // 也省 116pt 窄栏宽度）。
          return _tile(
            site.fullName,
            '',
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
          // R27：MiraPlay 选中项是整条实心蓝填充（录屏里「全部」与选中源
          // 均为亮蓝整条、白字），旧版 0.16 透明蓝在深底上几乎看不出选中。
          color: selected ? Colors.blue : Colors.transparent,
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
                  // R27：实心蓝底上选中文字改白（旧版蓝字蓝底会糊成一团）。
                  color: selected ? Colors.white : null,
                ),
              ),
            ),
            // MiraPlay：命中数字角标橙色（选中蓝底上用实心橙+白字保证可读）。
            if (count > 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: selected
                      ? Colors.orange
                      : Colors.orange.withOpacity(0.18),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text('$count',
                    style: TextStyle(
                        fontSize: 10,
                        color: selected ? Colors.white : Colors.orange)),
              ),
          ],
        ),
      ),
    );
  }
}
