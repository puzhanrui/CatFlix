import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../api/python_spider_client.dart';
import '../../core/config/app_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../data/match_collector.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../data/subscription_script_cache.dart';
import '../../engine/python_bridge.dart';
import '../../engine/runtime.dart';
import '../config/config_page.dart';
import 'subscription_page.dart';

/// 源管理页（Y01-Y05）：列表 / 添加 / 重命名 / 删除 / 切换（换源）/ 缓存清除 / 配置入口。
///
/// R30：本页即「资源」Tab 本体（此前资源 Tab 误挂 MatchResourcesPage，
/// 见 main_shell.dart 的 R30 说明）。新增当前源站点总览（biecuile
/// 「搜索哪些资源」面板的口径：站点总数 / 可搜索数 + 分组站点列表），
/// 站点数据直接读全局 Store（换源成功后由 sourceChanged 自动刷新）。
class SourcesPage extends StatefulWidget {
  const SourcesPage({super.key, this.store, this.appBarTitle = '资源'});

  final Store? store;

  /// R30：Tab 场景标题。资源 Tab 传默认「资源」；旧的「订阅与源」标题
  /// 与 Tab 名不符正是用户困惑来源之一，不再使用。
  final String appBarTitle;

  @override
  State<SourcesPage> createState() => _SourcesPageState();
}

class _SourcesPageState extends State<SourcesPage> {
  SubscriptionManager? _subscriptions;
  late final SubscriptionScriptCache _cache;
  bool _swapping = false;
  String _cacheSize = '—';

  /// R30：站点总览的数据源。优先用壳层注入的 Store（与 MainShell 同一
  /// 实例）；未注入时回落 AppRuntime 的全局实例（main() 已 inject，
  /// 两者本就是同一个对象）。
  Store? _store;

  @override
  void initState() {
    super.initState();
    _cache = SubscriptionScriptCache();
    _store = widget.store ?? AppRuntime.instance.store;
    _store?.addListener(_onStoreChanged);
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) return;
      setState(() => _subscriptions = SubscriptionManager(prefs));
    });
    _refreshCacheSize();
  }

  @override
  void dispose() {
    _store?.removeListener(_onStoreChanged);
    super.dispose();
  }

  /// 换源成功 → sourceChanged → Store.setSites/notifyListeners → 总览刷新。
  void _onStoreChanged() {
    if (mounted) setState(() {});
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
  /// 4. PY 源走独立登记流程（见 [_swapToPython]），失败原因直达提示。
  ///
  /// R30 追加（真机 R29 仍失败后的深挖，逐项对应 R30 说明）：
  /// 5. 下载超时从 detailTimeout(8s) 改为 sourceDownloadTimeout(30s)：
  ///    index.js 常达数 MB，慢源 8s 必断；
  /// 6. JSON 配置订阅新增 spider 部署路径（见 [_swapToJsonConfig]）：
  ///    配置里的 spider 若指向 JS（可带 ;md5; 校验段），提取后走与
  ///    .js/.md5 完全相同的部署链；无可用 spider 时明确报 config 阶段错误；
  /// 7. 全程阶段标签 stage（download/md5/cache/engine/deploy/load/
  ///    verify/config/python）：失败时 SnackBar 与 AppLogger 都带
  ///    「[stage=…]」，用户回传原文即可定位，不再只有一句笼统失败。
  Future<void> _swapTo(SubscriptionEntry entry) async {
    // B5：换源进行中忽略重复点击，避免并发事务；真正串行由 SourceManager 保证。
    if (_swapping || AppRuntime.instance.manager.isSwapping) return;
    setState(() => _swapping = true);
    var stage = 'classify';
    try {
      final descriptor = SubscriptionDescriptor.classify(entry.address);

      if (descriptor.kind == SubscriptionKind.py) {
        stage = 'python';
        await _swapToPython(entry, descriptor);
        return;
      }
      if (descriptor.kind == SubscriptionKind.json) {
        stage = 'config';
        await _swapToJsonConfig(entry, descriptor, (s) {
          stage = s;
        });
        return;
      }

      stage = 'download';
      final jsUrl = descriptor.jsUrl ?? entry.address;
      final resp = await http.get(Uri.parse(jsUrl)).timeout(AppConfig.sourceDownloadTimeout);
      if (resp.statusCode != 200) throw 'JS 脚本下载失败 HTTP ${resp.statusCode}';
      final bytes = Uint8List.fromList(resp.bodyBytes);

      String? expectedMd5;
      if (descriptor.md5Url != null) {
        stage = 'md5';
        final md5Resp = await http.get(Uri.parse(descriptor.md5Url!)).timeout(AppConfig.sourceDownloadTimeout);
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
      await _finishSwap(entry, bytes, expectedMd5: expectedMd5, setStage: (s) {
        stage = s;
      });
    } catch (e) {
      if (!mounted) return;
      AppLogger.instance.error('换源失败[stage=$stage]: $e', screen: '订阅', operation: 'swap');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('换源失败[$stage]，已保持当前源：$e')),
      );
    } finally {
      if (mounted) setState(() => _swapping = false);
    }
  }

  /// R30：JSON 配置订阅的 spider 部署路径。
  ///
  /// TVBox 形态的配置 JSON 顶层常带 `spider` 字段指向真正的 JS 猫源，
  /// 形态为 `<url>` 或 `<url>;md5;<hex>`（url 可为相对地址，按配置
  /// 地址 resolve）。R28 前这类订阅在换源时只有一句「不能直接换源」，
  /// 但用户手里大量猫源正是这形态。现提取 spider：
  /// - spider 是 .py → 转 [_swapToPython] 登记（resolved 后的地址）；
  /// - spider 是 .js / .js.md5 → 下载并按 ;md5; 段或伴随 .md5 校验，
  ///   之后与直给 .js/.md5 走同一条 [_finishSwap] 部署链；
  /// - 其余（jar spider、无 spider、顶层不是对象）→ 明确报 config
  ///   阶段错误并保持当前源，不假装成功。
  /// 注意：部署的是 spider JS 本身，其 /config 返回的站点为准；
  /// 配置 JSON 里 sites[] 各自独立 api 的形态不在此路径内（见说明）。
  Future<void> _swapToJsonConfig(
    SubscriptionEntry entry,
    SubscriptionDescriptor descriptor,
    void Function(String) setStage,
  ) async {
    setStage('config');
    final configUrl = descriptor.jsonUrl ?? entry.address;
    final resp = await http.get(Uri.parse(configUrl)).timeout(AppConfig.sourceDownloadTimeout);
    if (resp.statusCode != 200) throw '配置 JSON 下载失败 HTTP ${resp.statusCode}';
    Object? decoded;
    try {
      decoded = jsonDecode(resp.body);
    } catch (_) {
      throw '配置内容不是合法 JSON';
    }
    if (decoded is! Map<String, dynamic>) {
      throw '配置 JSON 顶层不是对象（可能是订阅列表地址），无法从中提取 spider';
    }
    final spiderRaw = (decoded['spider'] ?? '').toString().trim();
    if (spiderRaw.isEmpty) {
      throw '配置 JSON 中没有 spider 字段，无法部署其 JS 源；'
          '请改用该配置指向的 .js / .md5 地址添加';
    }
    final segments = spiderRaw
        .split(';')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isEmpty) throw '配置 spider 字段为空';
    String? expectedMd5;
    for (var i = 0; i + 1 < segments.length; i++) {
      if (segments[i].toLowerCase() == 'md5') {
        expectedMd5 = SubscriptionScriptCache.extractMd5(segments[i + 1]);
      }
    }
    final resolved = Uri.parse(configUrl).resolve(segments.first).toString();
    final spiderDesc = SubscriptionDescriptor.classify(resolved);
    if (spiderDesc.kind == SubscriptionKind.py) {
      setStage('python');
      await _swapToPython(entry, spiderDesc);
      return;
    }
    if (spiderDesc.kind != SubscriptionKind.js &&
        spiderDesc.kind != SubscriptionKind.md5) {
      throw '配置 spider 不是 JS 地址（$resolved），暂不支持（jar 等形态）';
    }
    setStage('download');
    final jsUrl = spiderDesc.jsUrl ?? resolved;
    final jsResp = await http.get(Uri.parse(jsUrl)).timeout(AppConfig.sourceDownloadTimeout);
    if (jsResp.statusCode != 200) throw 'spider JS 下载失败 HTTP ${jsResp.statusCode}';
    final bytes = Uint8List.fromList(jsResp.bodyBytes);
    if (expectedMd5 == null && spiderDesc.md5Url != null) {
      setStage('md5');
      if (spiderDesc.kind == SubscriptionKind.md5) {
        // spider 直给 .md5：与订阅直给 .md5 同规，校验链断裂即中止。
        final m = await http.get(Uri.parse(spiderDesc.md5Url!)).timeout(AppConfig.sourceDownloadTimeout);
        if (m.statusCode != 200) {
          throw 'spider 的 MD5 校验文件下载失败 HTTP ${m.statusCode}，已中止换源';
        }
        expectedMd5 = SubscriptionScriptCache.extractMd5(
          String.fromCharCodes(m.bodyBytes),
        );
        if (expectedMd5 == null) {
          throw 'spider 的 MD5 校验文件内容无效（未找到 32 位 md5），已中止换源';
        }
      } else {
        // .js 的伴随 .md5 是尽力校验，失败不阻断（与订阅主路径一致）。
        try {
          final m = await http.get(Uri.parse(spiderDesc.md5Url!)).timeout(AppConfig.sourceDownloadTimeout);
          if (m.statusCode == 200) {
            expectedMd5 = SubscriptionScriptCache.extractMd5(
              String.fromCharCodes(m.bodyBytes),
            );
          }
        } catch (_) {
          // 尽力而为：无伴随校验文件时靠脚本自证与验活兜底。
        }
      }
    }
    await _finishSwap(entry, bytes, expectedMd5: expectedMd5, setStage: setStage);
  }

  /// 换源后半段（JS 路径共用）：缓存落盘 → 引擎就绪 → SourceManager.swap。
  ///
  /// 成功才标 active（订阅侧与 Store 侧同时），失败一律不标——保证
  /// 「当前使用」标记永远与实际部署的源一致（R30 一致性要求）。
  /// SourceManager 返回的 error 已带 deploy/load/verify 阶段前缀，
  /// 这里原样透出并记日志（旧版此分支不记日志，日志中心查不到）。
  Future<void> _finishSwap(
    SubscriptionEntry entry,
    Uint8List bytes, {
    String? expectedMd5,
    void Function(String)? setStage,
  }) async {
    setStage?.call('cache');
    // 校验后落盘（Y02：坏数据不落盘）。md5 mismatch 在此抛错，stage=cache。
    await _cache.store(data: bytes, address: entry.address, expectedMd5: expectedMd5);

    setStage?.call('engine');
    // 首次换源前启动引擎（H05：仅此刻触碰 Node，非启动期）。
    final ready = await AppRuntime.instance.bootstrap.ensureReady();
    if (ready == null) throw '引擎启动失败（Node 宿主未就绪，详情见日志中心 bootstrap 条目）';

    setStage?.call('deploy');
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
      AppLogger.instance.error(
        '换源失败[stage=manager]: ${result.error}',
        screen: '订阅',
        operation: 'swap',
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('换源失败，已保持当前源：${result.error}')),
      );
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
        title: Text(widget.appBarTitle),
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
              _buildSitesOverview(subs),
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

  /// R30：当前源站点总览（biecuile「搜索哪些资源」面板的同口径呈现）。
  ///
  /// 数据源 = 全局 Store.sites：它由 main() 的 sourceChanged 监听在
  /// 换源/冷启动恢复成功后写入，是 App 内站点清单的单一真相源；
  /// 本页不另行触发 Node 请求（不违背 H05，且避免为看总览先启引擎）。
  /// 站点为空时给明确空态文案（说明怎样才会有内容），绝不留白。
  /// 可搜索口径与搜索页完全一致：MatchCollector.buildSearchPool。
  Widget _buildSitesOverview(SubscriptionManager subs) {
    final sites = _store?.sites ?? const <Site>[];
    if (sites.isEmpty) {
      return const ListTile(
        leading: Icon(Icons.list_alt_outlined),
        title: Text('当前源站点'),
        subtitle: Text('暂无站点清单：先在下方添加源并点「换源」，部署成功后'
            '这里会列出该源的全部站点与可搜索数。'),
      );
    }
    final pool = MatchCollector().buildSearchPool(sites);
    final searchableKeys = pool.map((s) => s.key).toSet();
    final searchable = sites.where((s) => searchableKeys.contains(s.key)).toList();
    final others = sites.where((s) => !searchableKeys.contains(s.key)).toList();
    final activeId = _store?.activeSourceId ?? '';
    SubscriptionEntry? activeEntry;
    for (final e in subs.entries) {
      if (e.id == activeId) activeEntry = e;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.list_alt_outlined),
          title: const Text('当前源站点'),
          subtitle: Text(
            '${activeEntry != null ? '当前源：${activeEntry.name} · ' : ''}'
            '共 ${sites.length} 个站点 · 可搜索 ${pool.length} 个',
          ),
        ),
        if (searchable.isNotEmpty) _buildSiteGroup('可搜索站点', searchable),
        if (others.isNotEmpty) _buildSiteGroup('配置 / 不可搜索站点', others),
      ],
    );
  }

  Widget _buildSiteGroup(String title, List<Site> group) {
    return ExpansionTile(
      title: Text('$title（${group.length}）'),
      initiallyExpanded: group.length <= 40,
      children: [
        for (final s in group)
          ListTile(
            dense: true,
            leading: Icon(
              s.isPython ? Icons.code : Icons.javascript,
              size: 20,
            ),
            title: Text(s.displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(s.key, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: Colors.blueGrey.shade700,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                s.kindLabel,
                style: const TextStyle(color: Colors.white, fontSize: 10),
              ),
            ),
          ),
      ],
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
