import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../api/python_spider_client.dart';
import '../../core/config/app_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../data/subscription_script_cache.dart';
import '../../engine/python_bridge.dart';
import '../../engine/runtime.dart';
import '../config/config_page.dart';
import 'subscription_page.dart';

/// 源管理页（Y01-Y05）：列表 / 添加 / 重命名 / 删除 / 切换（换源）/ 缓存清除 / 配置入口。
class SourcesPage extends StatefulWidget {
  const SourcesPage({super.key, this.store});

  final Store? store;

  @override
  State<SourcesPage> createState() => _SourcesPageState();
}

class _SourcesPageState extends State<SourcesPage> {
  SubscriptionManager? _subscriptions;
  late final SubscriptionScriptCache _cache;
  bool _swapping = false;
  String _cacheSize = '—';

  @override
  void initState() {
    super.initState();
    _cache = SubscriptionScriptCache();
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      setState(() => _subscriptions = SubscriptionManager(prefs));
    });
    _refreshCacheSize();
  }

  /// initState 不能 await：用 then 延迟构建 manager。实际在 didChangeDependencies 完成。
  Future<void> _refreshCacheSize() async {
    final size = await _cache.totalSizeBytes();
    if (!mounted) return;
    setState(() => _cacheSize = _cache.formattedSize(size));
  }

  Future<void> _openAdd() async {
    final manager = _subscriptions;
    if (manager == null) return;
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => SubscriptionPage(manager: manager),
      ),
    );
    if (changed == true && mounted) setState(() {});
  }

  /// Y05 换源：下载 md5→校验→部署→SourceManager.swap（含最小回滚）。
  ///
  /// R28 重写要点（逐项对应 R28 诊断）：
  /// 1. classify 已修 query/大小写，.md5/.js 不再误落 JSON 分支；
  /// 2. 期望 md5 走 SubscriptionScriptCache.extractMd5 归一化（小写），
  ///    大写 hex 的 .md5 文件不再必然 mismatch；
  /// 3. 用户直给 .md5 地址时，.md5 文件下载失败 = 校验链断裂，直接中止
  ///    （旧版静默跳过校验）；.js 地址的伴随 .md5 仍是尽力校验；
  /// 4. JSON 配置订阅明确报错原因，不再把 JSON 当 JS 脚本部署注定失败；
  /// 5. PY 源走独立登记流程（见 [_swapToPython]），失败原因直达提示。
  Future<void> _swapTo(SubscriptionEntry entry) async {
    // B5：换源进行中忽略重复点击，避免并发事务；真正串行由 SourceManager 保证。
    if (_swapping || AppRuntime.instance.manager.isSwapping) return;
    setState(() => _swapping = true);
    try {
      final descriptor = SubscriptionDescriptor.classify(entry.address);

      if (descriptor.kind == SubscriptionKind.py) {
        await _swapToPython(entry, descriptor);
        return;
      }
      if (descriptor.kind == SubscriptionKind.json) {
        throw 'JSON 配置订阅不能直接换源：当前引擎只部署 JS 猫源脚本。'
            '请改用该配置指向的 .js / .md5 地址添加，或用配置中心打开。';
      }

      final jsUrl = descriptor.jsUrl ?? entry.address;
      final resp = await http.get(Uri.parse(jsUrl)).timeout(AppConfig.detailTimeout);
      if (resp.statusCode != 200) throw 'JS 脚本下载失败 HTTP ${resp.statusCode}';
      final bytes = Uint8List.fromList(resp.bodyBytes);

      String? expectedMd5;
      if (descriptor.md5Url != null) {
        final md5Resp = await http.get(Uri.parse(descriptor.md5Url!)).timeout(AppConfig.detailTimeout);
        if (md5Resp.statusCode == 200) {
          expectedMd5 = SubscriptionScriptCache.extractMd5(
            String.fromCharCodes(md5Resp.bodyBytes),
          );
          if (expectedMd5 == null && descriptor.kind == SubscriptionKind.md5) {
            throw 'MD5 校验文件内容无效（未找到 32 位 md5），已中止换源';
          }
        } else if (descriptor.kind == SubscriptionKind.md5) {
          // 直给 .md5 地址：校验文件拿不到就不能证明脚本完整，失败关闭。
          throw 'MD5 校验文件下载失败 HTTP ${md5Resp.statusCode}，已中止换源';
        }
      }
      // 校验后落盘（Y02：坏数据不落盘）。
      await _cache.store(data: bytes, address: entry.address, expectedMd5: expectedMd5);

      // 首次换源前启动引擎（H05：仅此刻触碰 Node，非启动期）。
      final ready = await AppRuntime.instance.bootstrap.ensureReady();
      if (ready == null) throw '引擎启动失败';

      final manager = AppRuntime.instance.manager;
      final result = await manager.swap(entry.id, bytes);
      if (!mounted) return;
      if (result.ok) {
        _subscriptions?.setActive(entry.id);
        AppRuntime.instance.store.setActiveSource(entry.id);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('换源成功')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('换源失败，已保持当前源：${result.error}')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      AppLogger.instance.error('换源异常: $e', screen: '订阅', operation: 'swap');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('换源失败，已保持当前源：$e')),
      );
    } finally {
      if (mounted) setState(() => _swapping = false);
    }
  }

  /// R28：PY 源登记流程（对齐 biecuile 的 PY 源用法：源文件先落地，
  /// 再由 serious_python 宿主按路径加载）。
  ///
  /// Dart 侧能做的都在这里做完：下载 .py 落地缓存 → ping Python 桥确认
  /// 运行时 → 运行时可用时把该源注册为当前站点清单（单个 PY 站点，
  /// 搜索/详情/播放经 NodeCatClient 自动派发到 Python 桥）。
  /// 运行时启动失败时明确失败并保持当前源，绝不假装换源成功——R29 起
  /// serious_python 已接入（见包内 R29-修改说明.md），失败即解释器未就绪。
  Future<void> _swapToPython(SubscriptionEntry entry, SubscriptionDescriptor descriptor) async {
    final pyUrl = descriptor.pyUrl ?? entry.address;
    final store = PyFileStore();
    try {
      await store.localPathForUrl(pyUrl);
    } finally {
      store.dispose();
    }
    final bridge = PythonBridge.instance;
    final available = await bridge.probe();
    if (!available) {
      throw 'PY 运行时启动失败：.py 源已下载缓存，但 serious_python '
          '解释器未能就绪，暂时无法启用（排查见 R29 说明）';
    }
    final site = Site(
      key: 'py_${SubscriptionScriptCache.md5Hex(utf8.encode(pyUrl)).substring(0, 12)}',
      name: entry.name,
      api: pyUrl,
      searchable: 1,
      type: 3,
    );
    AppRuntime.instance.store.setSites(<Site>[site]);
    _subscriptions?.setActive(entry.id);
    AppRuntime.instance.store.setActiveSource(entry.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('PY 源已启用（Python ${bridge.pythonVersion}）')),
    );
  }

  void _rename(SubscriptionEntry entry) {
    final controller = TextEditingController(text: entry.name);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名'),
        content: TextField(controller: controller),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              _subscriptions?.renameEntry(entry.id, controller.text);
              Navigator.pop(ctx);
              setState(() {});
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final subs = _subscriptions;
    return Scaffold(
      appBar: AppBar(
        title: const Text('订阅与源'),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: _refreshCacheSize, tooltip: '刷新缓存'),
          IconButton(icon: const Icon(Icons.article_outlined), tooltip: '日志中心', onPressed: () => Navigator.of(context).pushNamed('/logs')),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _openAdd,
        child: const Icon(Icons.add),
      ),
      body: subs == null
          ? const Center(child: CircularProgressIndicator())
          : Stack(
        children: [
          ListView(
            padding: const EdgeInsets.only(bottom: 80),
            children: [
              _buildCacheTile(),
              _buildConfigTile(),
              const Divider(),
              for (final entry in subs.entries) _buildEntry(entry),
              if (subs.entries.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: Text('还没有订阅，点右下角添加')),
                ),
            ],
          ),
          if (_swapping)
            const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }

  Widget _buildCacheTile() {
    return ListTile(
      leading: const Icon(Icons.storage),
      title: const Text('脚本缓存'),
      subtitle: Text('当前 $_cacheSize'),
      trailing: TextButton(
        onPressed: () async {
          await _cache.clearCache();
          await _refreshCacheSize();
        },
        child: const Text('清除'),
      ),
    );
  }

  Widget _buildConfigTile() {
    return ListTile(
      leading: const Icon(Icons.settings_applications),
      title: const Text('配置中心'),
      subtitle: const Text('打开当前源自带配置页（WebView 透传）'),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const ConfigPage()),
      ),
    );
  }

  Widget _buildEntry(SubscriptionEntry entry) {
    final active = entry.id == _subscriptions?.activeId;
    return Dismissible(
      key: ValueKey(entry.id),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        color: Colors.red.shade400,
        child: const Icon(Icons.delete, color: Colors.white),
      ),
      onDismissed: (_) {
        _subscriptions?.deleteEntry(entry.id);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已删除')));
      },
      child: ListTile(
        leading: Icon(active ? Icons.check_circle : Icons.radio_button_unchecked,
            color: active ? Colors.pink : null),
        title: Text(entry.name),
        // R28：地址下加类型角标行（MD5/JS/JSON/PY，对齐 biecuile 资源卡的
        // 类型标识）+ 激活项的「当前使用」字样，不再只能靠左侧圆圈分辨。
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(entry.address, maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 4),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: Colors.blueGrey.shade700,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    SubscriptionDescriptor.classify(entry.address).kindLabel,
                    style: const TextStyle(color: Colors.white, fontSize: 10),
                  ),
                ),
                if (active) ...[
                  const SizedBox(width: 8),
                  const Text('当前使用', style: TextStyle(color: Colors.blue, fontSize: 11)),
                ],
              ],
            ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(icon: const Icon(Icons.edit), onPressed: () => _rename(entry)),
            TextButton(onPressed: _swapping ? null : () => _swapTo(entry), child: const Text('换源')),
          ],
        ),
        onTap: _swapping ? null : () => _swapTo(entry),
      ),
    );
  }
}
