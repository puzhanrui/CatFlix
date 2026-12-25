import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../danmu/danmu_client.dart';
import '../../danmu/danmu_store.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';

/// R73：弹幕源页（设置 → 播放 → 弹幕源），照 biecuile 弹幕
/// 视频逐项实现：
/// - 顶部标题「弹幕源」，右上「测速」+「+」；
/// - 每条源一张卡：名称、地址、开关；拖动右侧手柄排序，
///   长按删除（确认框）；
/// - 说明文案与视频一致（匹配顺序 / 长按删除 / 测速方式）；
/// - 点卡片进「编辑弹幕源」：名称 + 地址，保存前试探一次，
///   失败明确报错不保存；
/// - 点「+」先选类型（LogVar 弹幕服务器 / 弹弹play 开放平台，
///   同一套 API 形态）；biecuile 的「本机弹幕插件（JS）」
///   CatFlix 无对应引擎，诚实省略并在弹层里写明；
/// - 测速：逐个源用《凡人修仙传》第 1 集跑完整链路
///   （匹配 + 取整集弹幕），卡片显示「X.X 秒 · N 条弹幕」或
///   「测速失败：原因」，完成后按耗时重排（失败排最后）并
///   toast「测速完成，已按速度排序（N 个可用）」。
class DanmuSourcesPage extends StatefulWidget {
  const DanmuSourcesPage({super.key});

  @override
  State<DanmuSourcesPage> createState() => _DanmuSourcesPageState();
}

class _DanmuSourcesPageState extends State<DanmuSourcesPage> {
  /// 测速状态（key = 源 id）：'测速中…' / 结果 / 失败原因。
  /// 只活在本页内存，离开页面即弃（顺序已落盘）。
  final Map<String, String> _speedStatus = <String, String>{};
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    DanmuStore.instance.addListener(_onChanged);
  }

  @override
  void dispose() {
    DanmuStore.instance.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// 测速：逐个源顺序跑（与视频一致，卡片逐个出结果），
  /// 全部完成后按耗时升序重排、失败排最后（同组保持原相对
  /// 顺序），新顺序落盘即新的匹配顺序。
  Future<void> _runSpeedTest() async {
    final store = DanmuStore.instance;
    if (_testing || store.sources.isEmpty) return;
    setState(() {
      _testing = true;
      _speedStatus.clear();
    });
    final elapsedById = <String, Duration>{};
    var okCount = 0;
    // 快照一份列表测速，期间用户拖动/删除不影响本轮结果落位
    // （重排时按 id 对回当前列表，删掉的自然不在）。
    final snapshot = List<DanmuSource>.of(store.sources);
    for (final source in snapshot) {
      if (!mounted) return;
      setState(() => _speedStatus[source.id] = '测速中…');
      try {
        final result = await DanmuClient.instance.fetchFromSource(
          source,
          title: DanmuClient.speedTestTitle,
          episode: DanmuClient.speedTestEpisode,
        );
        elapsedById[source.id] = result.elapsed;
        okCount++;
        if (!mounted) return;
        final seconds =
            (result.elapsed.inMilliseconds / 1000).toStringAsFixed(1);
        setState(() => _speedStatus[source.id] =
            '$seconds 秒 · ${result.comments.length} 条弹幕');
      } on DanmuException catch (e) {
        if (!mounted) return;
        setState(() => _speedStatus[source.id] = '测速失败：${e.message}');
      }
    }
    if (!mounted) return;
    final current = List<DanmuSource>.of(store.sources);
    final originalIndex = <String, int>{
      for (var i = 0; i < current.length; i++) current[i].id: i,
    };
    current.sort((a, b) {
      final ea = elapsedById[a.id];
      final eb = elapsedById[b.id];
      if (ea != null && eb != null) {
        final byElapsed = ea.compareTo(eb);
        if (byElapsed != 0) return byElapsed;
      } else if (ea != null) {
        return -1;
      } else if (eb != null) {
        return 1;
      }
      return (originalIndex[a.id] ?? 0).compareTo(originalIndex[b.id] ?? 0);
    });
    await store.replaceOrder(current);
    if (!mounted) return;
    setState(() => _testing = false);
    showAppToast(context, '测速完成，已按速度排序（$okCount 个可用）');
  }

  Future<void> _confirmDelete(DanmuSource source) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除弹幕源'),
        content: Text('确定删除「${source.name}」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除',
                style: TextStyle(color: Color(0xFFFF6B6B))),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      _speedStatus.remove(source.id);
      await DanmuStore.instance.remove(source);
    }
  }

  /// 添加：先选类型弹层（照视频），再进编辑弹层填名称/地址。
  Future<void> _addSource() async {
    final type = await showModalBottomSheet<DanmuSourceType>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _sheetShell(
        ctx,
        title: '添加弹幕源',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              decoration: BoxDecoration(
                // R87：sheet 内卡浅色用 chip 面与白底拉开层次。
                color: context.isDark ? context.surface : context.chip,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                children: [
                  for (var i = 0; i < DanmuSourceType.values.length; i++) ...[
                    if (i > 0)
                      const Divider(height: 1, indent: 16, endIndent: 0),
                    ListTile(
                      title: Text(DanmuSourceType.values[i].label),
                      onTap: () =>
                          Navigator.of(ctx).pop(DanmuSourceType.values[i]),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '「本机弹幕插件（JS）」CatFlix 暂无对应引擎，未提供入口；'
              '以上两类走同一套弹弹play 兼容接口。',
              style: TextStyle(fontSize: 13, color: context.text2),
            ),
          ],
        ),
      ),
    );
    if (type == null || !mounted) return;
    await _editSource(type: type);
  }

  /// 编辑/添加弹层（照视频：名称 + 地址两个输入框、说明、
  /// 粉色保存按钮）。保存前试探一次搜索接口，失败报错不保存。
  Future<void> _editSource({DanmuSource? source, DanmuSourceType? type}) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _DanmuSourceEditSheet(
        source: source,
        type: type ?? source?.type ?? DanmuSourceType.logvar,
        shellBuilder: _sheetShell,
        fieldColor: context.isDark ? context.surface : context.chip,
      ),
    );
  }

  /// 底部弹层外壳（毛玻璃/浅色实心，对齐 play_settings_page
  /// 的 sheet 写法）：标题行 + 右上关闭钮 + 内容。
  Widget _sheetShell(
    BuildContext ctx, {
    required String title,
    required Widget child,
  }) {
    final content = SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
            16, 8, 16, 16 + MediaQuery.viewInsetsOf(ctx).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: context.isDark
                      ? Colors.grey.shade600
                      : Colors.black.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: Text(title,
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.bold)),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
            const SizedBox(height: 6),
            child,
          ],
        ),
      ),
    );
    if (!ctx.isDark) {
      return Container(
        decoration: BoxDecoration(
          color: ctx.surface,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        child: content,
      );
    }
    return GlassSurface(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      tintOpacity: 0.42,
      child: content,
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = DanmuStore.instance;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('弹幕源'),
        actions: [
          TextButton(
            onPressed: _testing || store.sources.isEmpty
                ? null
                : () => _runSpeedTest(),
            child: Text(
              '测速',
              style: TextStyle(
                color: _testing || store.sources.isEmpty
                    ? context.text2
                    : AppTheme.pink,
                fontSize: 16,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.add, color: AppTheme.pink),
            tooltip: '添加弹幕源',
            onPressed: _addSource,
          ),
        ],
      ),
      body: AmbientPage(topInset: true, child: store.sources.isEmpty
          ? ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                const SizedBox(height: 48),
                Icon(Icons.chat_bubble_outline,
                    size: 44, color: context.text2),
                const SizedBox(height: 12),
                const Text(
                  '暂无弹幕源',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                Text(
                  '点右上角「+」添加。CatFlix 不内置任何弹幕源，'
                  '地址只保存在本机。',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: context.text2),
                ),
                const SizedBox(height: 24),
                _buildNote(),
              ],
            )
          : ReorderableListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              buildDefaultDragHandles: false,
              itemCount: store.sources.length,
              onReorder: (oldIndex, newIndex) =>
                  store.reorder(oldIndex, newIndex),
              proxyDecorator: (child, index, animation) =>
                  Material(color: Colors.transparent, child: child),
              footer: Padding(
                padding: const EdgeInsets.only(top: 12),
                child: _buildNote(),
              ),
              itemBuilder: (context, index) {
                final source = store.sources[index];
                return Padding(
                  key: ValueKey<String>(source.id),
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _buildCard(source, index),
                );
              },
            )),
    );
  }

  Widget _buildNote() {
    return Text(
      '按从上到下的顺序依次匹配，匹配到即停止。长按可删除，'
      '拖动右侧手柄可排序。右上角「测速」会用《凡人修仙传》第1集'
      '模拟一次完整的弹幕获取（匹配+取整集弹幕），按耗时从快到慢'
      '重新排序，失败的排到最后。',
      style: TextStyle(fontSize: 13, color: context.text2, height: 1.45),
    );
  }

  Widget _buildCard(DanmuSource source, int index) {
    final status = _speedStatus[source.id];
    final statusIsError = status != null && status.startsWith('测速失败');
    return Material(
      color: context.surface,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _editSource(source: source),
        onLongPress: () => _confirmDelete(source),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: const BoxDecoration(
                  color: Color(0xFF8FD8F8),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.chat_bubble,
                    size: 19, color: Colors.white),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      source.name.isEmpty ? source.host : source.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      source.root,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          TextStyle(fontSize: 13, color: context.text2),
                    ),
                    if (status != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        status,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: statusIsError
                              ? const Color(0xFFFF8FA3)
                              : context.text2,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Switch(
                value: source.enabled,
                activeColor: AppTheme.pink,
                onChanged: (v) => DanmuStore.instance.setEnabled(source, v),
              ),
              ReorderableDragStartListener(
                index: index,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                  child: Icon(Icons.drag_handle, color: context.text3, size: 22),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 编辑/添加弹幕源弹层。保存流程：规范化地址 → 试探搜索
/// 接口 → 成功才落盘关闭；失败在弹层内红字报错、不保存。
class _DanmuSourceEditSheet extends StatefulWidget {
  const _DanmuSourceEditSheet({
    required this.source,
    required this.type,
    required this.shellBuilder,
    required this.fieldColor,
  });

  final DanmuSource? source;
  final DanmuSourceType type;
  final Widget Function(BuildContext,
      {required String title, required Widget child}) shellBuilder;
  final Color fieldColor;

  @override
  State<_DanmuSourceEditSheet> createState() => _DanmuSourceEditSheetState();
}

class _DanmuSourceEditSheetState extends State<_DanmuSourceEditSheet> {
  late final TextEditingController _nameController;
  late final TextEditingController _rootController;
  bool _probing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.source?.name ?? '');
    _rootController = TextEditingController(text: widget.source?.root ?? '');
  }

  @override
  void dispose() {
    _nameController.dispose();
    _rootController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_probing) return;
    final root = DanmuStore.normalizeRoot(_rootController.text);
    if (root == null) {
      setState(() => _error = '地址格式不对，请填写到 token 为止的根地址');
      return;
    }
    setState(() {
      _probing = true;
      _error = null;
    });
    final probeError = await DanmuClient.instance.probe(root);
    if (!mounted) return;
    if (probeError != null) {
      setState(() {
        _probing = false;
        _error = '试探失败：$probeError，未保存';
      });
      return;
    }
    var name = _nameController.text.trim();
    if (name.isEmpty) {
      name = Uri.tryParse(root)?.host ?? '弹幕源';
    }
    final store = DanmuStore.instance;
    final existing = widget.source;
    if (existing != null) {
      await store.update(existing, name: name, root: root, type: widget.type);
    } else {
      await store.add(name: name, root: root, type: widget.type);
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    showAppToast(context, '弹幕源已保存');
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.source != null;
    return widget.shellBuilder(
      context,
      title: isEdit ? '编辑弹幕源' : '添加弹幕源',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _nameController,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              hintText: '名称（留空用域名）',
              prefixIcon: const Icon(Icons.label_outline, size: 20),
              filled: true,
              fillColor: widget.fieldColor,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _rootController,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _save(),
            decoration: InputDecoration(
              hintText: '地址（到 token 为止）',
              prefixIcon: const Icon(Icons.link, size: 20),
              filled: true,
              fillColor: widget.fieldColor,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '填写到 token 为止的根地址，不要带 /api/v2，保存前会试探一次确认可用。',
            style: TextStyle(fontSize: 13, color: context.text2),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style:
                  const TextStyle(fontSize: 13, color: Color(0xFFFF8FA3)),
            ),
          ],
          const SizedBox(height: 14),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.pink,
              foregroundColor: Colors.white,
              minimumSize: const Size.fromHeight(50),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            onPressed: _probing ? null : _save,
            child: _probing
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.white),
                  )
                : const Text('保存',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }
}
