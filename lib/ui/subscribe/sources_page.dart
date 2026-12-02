import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging/app_logger.dart';
import '../../core/logging/log_reporter.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../data/subscription_script_cache.dart';
import '../../engine/runtime.dart';
import '../../engine/source_restore.dart';
import '../config/config_page.dart';
import '../log/log_center_page.dart';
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
  bool _logUploadEnabled = true;

  @override
  void initState() {
    super.initState();
    _cache = SubscriptionScriptCache();
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      final uploadEnabled = prefs.getBool(kLogUploadEnabledPrefKey) ?? true;
      LogReporter.instance.setEnabled(uploadEnabled, persist: false);
      setState(() {
        _subscriptions = SubscriptionManager(prefs);
        _logUploadEnabled = uploadEnabled;
      });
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
  Future<void> _swapTo(SubscriptionEntry entry) async {
    // B5：换源进行中忽略重复点击，避免并发事务；真正串行由 SourceManager 保证。
    if (_swapping || AppRuntime.instance.manager.isSwapping) return;
    setState(() => _swapping = true);
    try {
      // 手动换源总是回源拉最新字节；下载/md5 校验/落盘与冷启动恢复共用同一套逻辑。
      final bytes =
          await SourceRestore.instance.downloadAndCache(entry, _cache);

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
        const SnackBar(content: Text('换源失败，已保持当前源')),
      );
    } finally {
      if (mounted) setState(() => _swapping = false);
    }
  }

  void _rename(SubscriptionEntry entry) {
    final controller = TextEditingController(text: entry.name);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名'),
        content: TextField(controller: controller),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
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
          IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: _refreshCacheSize,
              tooltip: '刷新缓存'),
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
                    _buildLogTile(),
                    _buildLogUploadTile(),
                    const Divider(),
                    for (final entry in subs.entries) _buildEntry(entry),
                    if (subs.entries.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(32),
                        child: Center(child: Text('还没有订阅，点右下角添加')),
                      ),
                  ],
                ),
                if (_swapping) const Center(child: CircularProgressIndicator()),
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

  /// 日志中心入口：直接 push LogCenterPage，避免依赖命名路由注册时机。
  Widget _buildLogTile() {
    return ListTile(
      leading: const Icon(Icons.article_outlined),
      title: const Text('日志'),
      subtitle: const Text('查看运行日志并复制 / 分享导出'),
      onTap: () {
        if (!mounted) return;
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const LogCenterPage()),
        );
      },
    );
  }

  /// 日志自动上报开关：默认开，只上报脱敏后的 error / warn。
  /// 持久化 key 与 LogReporter 内部一致（`log.upload.enabled`）。
  Widget _buildLogUploadTile() {
    return SwitchListTile(
      secondary: const Icon(Icons.cloud_upload_outlined),
      title: const Text('日志自动上报'),
      subtitle: const Text('仅上传脱敏后的错误与警告，关闭后不再收集'),
      value: _logUploadEnabled,
      onChanged: (value) {
        if (!mounted) return;
        setState(() => _logUploadEnabled = value);
        LogReporter.instance.setEnabled(value);
      },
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
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已删除')));
      },
      child: ListTile(
        leading: Icon(
            active ? Icons.check_circle : Icons.radio_button_unchecked,
            color: active ? Colors.pink : null),
        title: Text(entry.name),
        subtitle:
            Text(entry.address, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
                icon: const Icon(Icons.edit), onPressed: () => _rename(entry)),
            TextButton(
                onPressed: _swapping ? null : () => _swapTo(entry),
                child: const Text('换源')),
          ],
        ),
        onTap: _swapping ? null : () => _swapTo(entry),
      ),
    );
  }
}
