import 'package:flutter/material.dart';

import '../../data/store.dart';
import '../../data/subscription_script_cache.dart';
import '../config/config_page.dart';
import '../home/home_page.dart' show kDiagVersion;

/// R30：设置 Tab 本页。
///
/// 此前 case 5 把 SourcesPage 挂在「设置」Tab 下（标题却是「订阅与源」），
/// 与 case 4 的误挂叠加，让用户以为资源页从没变过。R30 起：
/// - 资源 Tab = SourcesPage（添加/切换猫源与 PY 源、站点总览）；
/// - 设置 Tab = 本页：全局工具与信息的索引——配置中心、日志中心、
///   脚本缓存、关于；每项都复用既有页面/逻辑，不新造设置项。
/// 与资源页重复出现的入口（配置中心/日志/缓存）是全局工具，两处可达
/// 是有意保留，避免老用户在原位置找不到（见 R30 说明的取舍说明）。
class SettingsTabPage extends StatefulWidget {
  const SettingsTabPage({super.key, required this.store});

  final Store store;

  @override
  State<SettingsTabPage> createState() => _SettingsTabPageState();
}

class _SettingsTabPageState extends State<SettingsTabPage> {
  late final SubscriptionScriptCache _cache;
  String _cacheSize = '—';

  @override
  void initState() {
    super.initState();
    _cache = SubscriptionScriptCache();
    _refreshCacheSize();
  }

  Future<void> _refreshCacheSize() async {
    final size = await _cache.totalSizeBytes();
    if (!mounted) return;
    setState(() => _cacheSize = _cache.formattedSize(size));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.inventory_2_rounded),
            title: const Text('资源（订阅与源）'),
            subtitle: const Text('添加 / 切换猫源与 PY 源、查看当前源站点'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => widget.store.setSelectedTab('resource'),
          ),
          ListTile(
            leading: const Icon(Icons.settings_applications),
            title: const Text('配置中心'),
            subtitle: const Text('打开当前源自带配置页（WebView 透传）'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const ConfigPage()),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.article_outlined),
            title: const Text('日志中心'),
            subtitle: const Text('运行日志 / 引擎诊断 / 崩溃快照，可复制导出'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).pushNamed('/logs'),
          ),
          ListTile(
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
          ),
          const Divider(),
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text('关于 CatFlix'),
            subtitle: Text('CatFlix $kDiagVersion · 部署目标 iOS 15.0'),
          ),
        ],
      ),
    );
  }
}
