import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/app_toast.dart';
import '../../data/live_registry.dart';
import '../../data/service_registry.dart';
import '../../widgets/theme.dart';

/// R126：独立服务页，版式照 dong 参考截图（搜索服务名称、
/// 全部服务 X/Y 个运行中、列表/网格切换、PY 卡+开关、
/// 远程链接文件名、已停止/运行中状态、说明文案）。
/// 深浅色走 AppColors 语义色，414pt 不溢出。
class ServicesPage extends StatefulWidget {
  const ServicesPage({super.key});

  @override
  State<ServicesPage> createState() => _ServicesPageState();
}

class _ServicesPageState extends State<ServicesPage> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  bool _grid = false;

  ServiceRegistry get _registry => ServiceRegistry.instance;

  @override
  void initState() {
    super.initState();
    _registry.load();
    _registry.addListener(_onChanged);
  }

  @override
  void dispose() {
    _registry.removeListener(_onChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  // R127：走全 App 黑药丸提示（showAppToast），不再用默认
  // SnackBar——深色模式下是通栏白条、挡底部点击（dong 真机反馈）。
  void _toast(String message) {
    if (!mounted) return;
    showAppToast(context, message);
  }

  Future<void> _addMenu() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.folder_open_outlined),
              title: const Text('导入文件'),
              subtitle: const Text('从本地选 .py 服务文件'),
              onTap: () => Navigator.of(sheetContext).pop('file'),
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('远程链接'),
              subtitle: const Text('填 .py 直链下载建服务'),
              onTap: () => Navigator.of(sheetContext).pop('url'),
            ),
            ListTile(
              leading: const Icon(Icons.code),
              title: const Text('直接编写代码'),
              subtitle: const Text('粘贴 py 代码建服务'),
              onTap: () => Navigator.of(sheetContext).pop('code'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    try {
      if (choice == 'file') {
        final entry = await _registry.importFromFile();
        if (entry != null) _toast('服务「${entry.name}」已建好，保持关闭，打开开关启动');
      } else if (choice == 'url') {
        final url = await _promptText(
          title: '远程链接',
          hint: 'https://…/ysp-live.py',
        );
        if (url == null || url.trim().isEmpty) return;
        final entry = await _registry.addFromUrl(url);
        _toast('服务「${entry.name}」已建好，保持关闭，打开开关启动');
      } else if (choice == 'code') {
        final nameController = TextEditingController();
        final codeController = TextEditingController();
        final ok = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('直接编写代码'),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: nameController,
                    decoration: const InputDecoration(
                        hintText: '服务名（如 ysp-live）'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: codeController,
                    maxLines: 10,
                    decoration: const InputDecoration(
                        hintText: '粘贴 py 服务代码'),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('保存'),
              ),
            ],
          ),
        );
        if (ok == true && codeController.text.trim().isNotEmpty) {
          final entry = await _registry.addFromCode(
              nameController.text, codeController.text);
          _toast('服务「${entry.name}」已建好，保持关闭，打开开关启动');
        }
        nameController.dispose();
        codeController.dispose();
      }
    } catch (e) {
      _toast('建服务失败：$e');
    }
  }

  Future<String?> _promptText({
    required String title,
    required String hint,
  }) async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: InputDecoration(hintText: hint),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _editPort(PyServiceEntry service) async {
    final controller =
        TextEditingController(text: '${service.fixedPort}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('固定端口'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                  hintText: '如 49817（1024–65535）'),
            ),
            const SizedBox(height: 8),
            const Text(
              '固定后每次启动都用这个端口，订阅地址不变。'
              '端口被占用时启动会明确报错，不会偷偷换端口。',
              style: TextStyle(fontSize: 13),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final port = int.tryParse(controller.text.trim());
    controller.dispose();
    if (ok != true) return;
    if (port == null || port < 1024 || port > 65535) {
      _toast('端口不对，填 1024–65535 的数字');
      return;
    }
    await _registry.updateSettings(service, fixedPort: port);
    _toast(_registry.isRunning(service)
        ? '固定端口已改 $port，重启服务后生效，订阅地址随之更新'
        : '固定端口已设 $port，启动后订阅地址 '
            'http://127.0.0.1:$port/all.m3u');
  }

  Future<void> _toggle(PyServiceEntry service, bool on) async {
    try {
      final url = await _registry.setRunning(service, on);
      if (on && url.isNotEmpty) {
        _toast('服务已启动，订阅地址 $url');
      } else if (!on) {
        _toast('服务已停止');
      }
    } catch (e) {
      _toast('启动失败：$e');
    }
  }

  Future<void> _serviceActions(PyServiceEntry service) async {
    final running = _registry.isRunning(service);
    final url = _registry.subscriptionUrl(service);
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!grid) ...[
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(Icons.pin_outlined, size: 16, color: context.text3),
              const SizedBox(width: 6),
              Expanded(
                child: Text('固定端口 ${service.fixedPort}',
                    style: TextStyle(
                        fontSize: 13, color: context.text2)),
              ),
              TextButton(
                onPressed: () => _editPort(service),
                child: const Text('修改'),
              ),
            ],
          ),
          Row(
            children: [
              Icon(Icons.play_circle_outline,
                  size: 16, color: context.text3),
              const SizedBox(width: 6),
              Expanded(
                child: Text('打开自动启动',
                    style: TextStyle(
                        fontSize: 13, color: context.text2)),
              ),
              Switch(
                value: service.autoStart,
                onChanged: (v) async {
                  await _registry.updateSettings(service,
                      autoStart: v);
                  _toast(v
                      ? '已开自动启动，下次打开 App 自动启动该服务'
                      : '已关自动启动');
                },
              ),
            ],
          ),
        ],
        if (running && url.isNotEmpty) ...[
              ListTile(
                leading: const Icon(Icons.playlist_add),
                title: const Text('添加到直播订阅列表'),
                subtitle: Text(url),
                onTap: () =>
                    Navigator.of(sheetContext).pop('subscribe'),
              ),
              ListTile(
                leading: const Icon(Icons.copy),
                title: const Text('复制订阅地址'),
                subtitle: Text(url),
                onTap: () => Navigator.of(sheetContext).pop('copy'),
              ),
            ],
            ListTile(
              leading: const Icon(Icons.article_outlined),
              title: const Text('查看服务日志'),
              onTap: () => Navigator.of(sheetContext).pop('log'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline,
                  color: Colors.redAccent),
              title: const Text('删除服务',
                  style: TextStyle(color: Colors.redAccent)),
              onTap: () => Navigator.of(sheetContext).pop('delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    try {
      if (choice == 'subscribe') {
        await _registry.addToLiveSubscriptions(service);
        _toast('已添加到直播订阅列表，去直播页点「${service.name}」看频道');
      } else if (choice == 'copy') {
        await Clipboard.setData(ClipboardData(text: url));
        _toast('订阅地址已复制');
      } else if (choice == 'log') {
        final lines = await _registry.logTail(service);
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text('${service.name} 日志'),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Text(
                  lines.isEmpty
                      ? '暂无日志（服务未运行或还没输出）'
                      : lines.join('\n'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      } else if (choice == 'delete') {
        await _registry.delete(service);
        _toast('服务已删除');
      }
    } catch (e) {
      _toast('操作失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final all = _registry.services;
    final services = _query.trim().isEmpty
        ? all
        : all
            .where((s) => s.name.contains(_query.trim()))
            .toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('服务'),
        actions: [
          IconButton(
            icon: const Icon(Icons.more_horiz),
            tooltip: '添加服务',
            onPressed: _addMenu,
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: TextField(
              controller: _searchController,
              decoration: InputDecoration(
                hintText: '搜索服务名称',
                prefixIcon: const Icon(Icons.search, size: 20),
                filled: true,
                fillColor: context.surface,
                contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '全部服务 ${all.length} / ${_registry.runningCount} 个运行中',
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: context.text2),
                  ),
                ),
                Container(
                  decoration: BoxDecoration(
                    color: context.chip,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _modeButton(Icons.view_list, !_grid,
                          () => setState(() => _grid = false)),
                      _modeButton(Icons.grid_view, _grid,
                          () => setState(() => _grid = true)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: services.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        all.isEmpty
                            ? '还没有服务。点右上角添加，导入 ysp 这类 py 文件建服务，启动后把订阅地址加进直播列表，直播不用冷启动等拉取。'
                            : '没有匹配的服务',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 15, color: context.text2),
                      ),
                    ),
                  )
                : _grid
                    ? GridView.builder(
                        padding: const EdgeInsets.all(16),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 2,
                          crossAxisSpacing: 12,
                          mainAxisSpacing: 12,
                          childAspectRatio: 0.95,
                        ),
                        itemCount: services.length,
                        itemBuilder: (_, i) =>
                            _serviceCard(services[i], grid: true),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        itemCount: services.length,
                        itemBuilder: (_, i) =>
                            _serviceCard(services[i], grid: false),
                      ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
            child: Text(
              '支持导入文件、远程链接或直接编写代码。保存后保持关闭，由你决定何时启动。',
              style: TextStyle(fontSize: 14, color: context.text2),
            ),
          ),
        ],
      ),
    );
  }

  Widget _modeButton(IconData icon, bool selected, VoidCallback onTap) {
    return Material(
      color: selected ? context.surface : Colors.transparent,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding:
              const EdgeInsets.symmetric(horizontal: 18, vertical: 7),
          child: Icon(icon,
              size: 20,
              color: selected ? context.text1 : context.text3),
        ),
      ),
    );
  }

  Widget _serviceCard(PyServiceEntry service, {required bool grid}) {
    final running = _registry.isRunning(service);
    final busy = _registry.busyId == service.id;
    final url = _registry.subscriptionUrl(service);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: const Color(0xFF0A2540),
                borderRadius: BorderRadius.circular(14),
              ),
              alignment: Alignment.center,
              child: const Text('PY',
                  style: TextStyle(
                      color: Color(0xFF4DA3FF),
                      fontSize: 19,
                      fontWeight: FontWeight.bold)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(service.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 18, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 2),
                  Text('Python',
                      style: TextStyle(
                          fontSize: 14, color: context.text2)),
                ],
              ),
            ),
            if (busy)
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Switch(
                value: running,
                onChanged: (v) => _toggle(service, v),
              ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Icon(Icons.link, size: 16, color: context.text3),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                service.remoteUrl.isNotEmpty
                    ? '远程链接 · ${service.fileName}'
                    : '本地文件 · ${service.fileName}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: context.text2),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: running ? Colors.green : context.text3,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                running ? '运行中 · $url' : '已停止',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: context.text2),
              ),
            ),
          ],
        ),
        if (!grid) ...[
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(Icons.pin_outlined, size: 16, color: context.text3),
              const SizedBox(width: 6),
              Expanded(
                child: Text('固定端口 ${service.fixedPort}',
                    style: TextStyle(
                        fontSize: 13, color: context.text2)),
              ),
              TextButton(
                onPressed: () => _editPort(service),
                child: const Text('修改'),
              ),
            ],
          ),
          Row(
            children: [
              Icon(Icons.play_circle_outline,
                  size: 16, color: context.text3),
              const SizedBox(width: 6),
              Expanded(
                child: Text('打开自动启动',
                    style: TextStyle(
                        fontSize: 13, color: context.text2)),
              ),
              Switch(
                value: service.autoStart,
                onChanged: (v) async {
                  await _registry.updateSettings(service,
                      autoStart: v);
                  _toast(v
                      ? '已开自动启动，下次打开 App 自动启动该服务'
                      : '已关自动启动');
                },
              ),
            ],
          ),
        ],
        if (running && url.isNotEmpty) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () async {
                    try {
                      await _registry
                          .addToLiveSubscriptions(service);
                      if (mounted) setState(() {});
                      _toast('已添加到直播订阅列表，去直播页点'
                          '「${service.name}」看频道');
                    } catch (e) {
                      _toast('添加失败：$e');
                    }
                  },
                  child: Text(
                    LiveRegistry.instance.sources.any((s) =>
                            s.origin == 'service' &&
                            s.name == service.name)
                        ? '已在直播订阅列表 ✓'
                        : '添加到直播订阅列表',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                icon: const Icon(Icons.copy, size: 20),
                tooltip: '复制订阅地址',
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: url));
                  _toast('订阅地址已复制');
                },
              ),
            ],
          ),
        ],
      ],
    );
    return Padding(
      padding: EdgeInsets.only(bottom: grid ? 0 : 12),
      child: Material(
        color: context.surface,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          onTap: () => _serviceActions(service),
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: content,
          ),
        ),
      ),
    );
  }
}
