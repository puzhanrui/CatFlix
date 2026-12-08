import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import '../../widgets/theme.dart';
import 'subscription_page.dart';

/// R31：资源页卡片排序方式（工具栏排序菜单）。
enum _SourceSort { original, name, latency }

/// 源管理页（Y01-Y05）：列表 / 添加 / 重命名 / 删除 / 切换（换源）/ 缓存清除 / 配置入口。
///
/// R30：本页即「资源」Tab 本体（此前资源 Tab 误挂 MatchResourcesPage，
/// 见 main_shell.dart 的 R30 说明）。新增当前源站点总览（biecuile
/// 「搜索哪些资源」面板的口径：站点总数 / 可搜索数 + 分组站点列表），
/// 站点数据直接读全局 Store（换源成功后由 sourceChanged 自动刷新）。
///
/// R31：视觉全面对齐 biecuile 资源页（用户视频 f026/f028）：页头
/// 大标题 + 胶囊工具栏、类型筛选胶囊、双列源卡片网格（类型图标 /
/// 延迟 / 日期 / 站点计数，激活卡蓝色描边）、站点总览收成胶囊下
/// 的可折叠细条、添加改为 f028 式底部弹层。本轮只动呈现与卡片
/// 数据（测速/计数/添加时间，见 SubscriptionEntry 的 R31 字段），
/// _swapTo 换源全链与 R30 行为保持不变。脚本缓存 / 配置中心 /
/// 日志入口已由设置页（SettingsTabPage）承载，本页不再重复列出。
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

  /// R31：正在换源的目标条目 id（卡片上转圈用）；_swapping 仍是
  /// 全局锁，语义与 R30 一致。
  String? _swappingId;

  /// R31 呈现状态：类型筛选（null=全部）、名称搜索、排序方式、
  /// 站点总览展开、正在测速的条目集合、打开页自动测速只跑一次。
  SubscriptionKind? _typeFilter;
  String _nameQuery = '';
  bool _searchOpen = false;
  final TextEditingController _searchController = TextEditingController();
  _SourceSort _sort = _SourceSort.original;
  bool _overviewExpanded = false;
  final Set<String> _probing = <String>{};
  bool _autoProbed = false;

  /// R32：卡片「…」菜单的落点（GestureDetector onTapDown 记录，
  /// showMenu 锚在该点弹出；菜单项与 R31 的 PopupMenuButton 一致）。
  Offset? _menuTapPosition;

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
      // R31：条目就绪后自动测速一次（biecuile 卡片带延迟值），
      // 并发后台进行，不阻塞页面。
      _maybeAutoProbe();
    });
  }

  @override
  void dispose() {
    _store?.removeListener(_onStoreChanged);
    _searchController.dispose();
    super.dispose();
  }

  /// 换源成功 → sourceChanged → Store.setSites/notifyListeners → 总览刷新。
  void _onStoreChanged() {
    if (mounted) setState(() {});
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

  /// R31：卡片/菜单的换源入口包装——只负责记录「正在换源的卡片」
  /// 供转圈展示，换源本体仍是 [_swapTo]（含其 _swapping 锁语义）。
  Future<void> _startSwap(SubscriptionEntry entry) async {
    if (_swapping) return;
    setState(() => _swappingId = entry.id);
    try {
      await _swapTo(entry);
    } finally {
      if (mounted) setState(() => _swappingId = null);
    }
  }

  /// R31：把一份站点清单的计数（总数 / 可搜索数，与站点总览同
  /// 口径）记回订阅条目并持久化，供卡片在非激活态显示上次已知值。
  void _recordSiteCounts(String entryId, List<Site> sites) {
    final pool = MatchCollector().buildSearchPool(sites);
    _subscriptions?.recordSiteCounts(entryId, sites.length, pool.length);
  }

  /// R31：打开页面自动测速只跑一次（条目加载完成后触发）。
  void _maybeAutoProbe() {
    if (_autoProbed || _subscriptions == null) return;
    _autoProbed = true;
    _probeAll();
  }

  /// R31：对全部条目并发测速（工具栏「全部测速」与自动测速共用），
  /// 单条结果各自回填，不阻塞 UI。
  void _probeAll() {
    final subs = _subscriptions;
    if (subs == null) return;
    for (final e in subs.entries) {
      unawaited(_probeLatency(e));
    }
  }

  /// R31：测速目标 = 条目地址本身的主 URL（与换源的第一个请求
  /// 一致）：md5 源测其 .md5 文件、js 测脚本、py 测 .py、json 测配置。
  String _probeUrlFor(SubscriptionEntry entry) {
    final d = SubscriptionDescriptor.classify(entry.address);
    switch (d.kind) {
      case SubscriptionKind.md5:
        return d.md5Url ?? entry.address;
      case SubscriptionKind.js:
        return d.jsUrl ?? entry.address;
      case SubscriptionKind.py:
        return d.pyUrl ?? entry.address;
      case SubscriptionKind.json:
        return d.jsonUrl ?? entry.address;
    }
  }

  /// R31：单个条目测速。只等响应头到达即停表（脚本正文可达数 MB，
  /// 不下载）：拿到任何 HTTP 响应即记耗时（状态码不论，测的是连通
  /// 与响应速度）；异常/超时记失败。结果经 SubscriptionManager
  /// 持久化，重启后仍显示；全程 mounted/disposed 守卫。
  Future<void> _probeLatency(SubscriptionEntry entry) async {
    if (_probing.contains(entry.id)) return;
    _probing.add(entry.id);
    if (mounted) setState(() {});
    final sw = Stopwatch()..start();
    try {
      final client = http.Client();
      try {
        await client
            .send(http.Request('GET', Uri.parse(_probeUrlFor(entry))))
            .timeout(AppConfig.latencyProbeTimeout);
        sw.stop();
        _subscriptions?.recordLatency(entry.id, sw.elapsedMilliseconds);
      } finally {
        // 不读正文：关 client 即中断连接，响应体随之丢弃。
        client.close();
      }
    } catch (_) {
      sw.stop();
      _subscriptions?.recordLatencyFailure(entry.id);
    } finally {
      _probing.remove(entry.id);
      if (mounted) setState(() {});
    }
  }

  /// R31：添加资源底部弹层（对齐 biecuile 视频 f028 的行样式：
  /// 彩色圆形图标 + 粗体标题 + 灰色副标题 + chevron）。只列
  /// CatFlix 真实存在的添加路径：网络地址订阅（其表单内含单个
  /// 地址 / 订阅地址 / 粘贴 JSON 批量三种模式）。biecuile 的
  /// WebDAV/直播/ZIP 等行 CatFlix 不支持，不放占位行。
  Future<void> _showAddSheet() async {
    final sheetColor = Theme.of(context).cardColor;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: sheetColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 8, 6),
              child: Row(
                children: [
                  const Text('添加资源',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
            _buildAddRow(
              icon: Icons.link,
              color: AppTheme.pink,
              title: '网络地址订阅',
              subtitle: '.md5 / .js / .py / TVBox 配置地址，也可粘贴 JSON 批量添加',
              onTap: () {
                Navigator.pop(ctx);
                _openAdd();
              },
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
  }

  Widget _buildAddRow({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Container(
        width: 42,
        height: 42,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        child: Icon(icon, color: Colors.white, size: 22),
      ),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
      subtitle: Text(subtitle,
          style: const TextStyle(color: Colors.grey, fontSize: 12)),
      trailing: const Icon(Icons.chevron_right, color: Colors.grey),
      onTap: onTap,
    );
  }

  /// R32：卡片「…」菜单（替代 R31 的 PopupMenuButton，菜单项与
  /// 回调完全一致；唯一变化是触发器从 48px IconButton 换成
  /// 28px 的 GestureDetector，卡片第 1 行才降得下来）。
  Future<void> _showCardMenu(SubscriptionEntry entry) async {
    if (_swapping) return;
    final pos = _menuTapPosition ?? Offset.zero;
    final value = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx, pos.dy),
      items: const [
        PopupMenuItem(value: 'use', child: Text('使用 / 换源')),
        PopupMenuItem(value: 'probe', child: Text('测速')),
        PopupMenuItem(value: 'rename', child: Text('重命名')),
        PopupMenuItem(value: 'copy', child: Text('复制地址')),
        PopupMenuItem(value: 'delete', child: Text('删除')),
      ],
    );
    if (value == null || !mounted) return;
    switch (value) {
      case 'use':
        _startSwap(entry);
        break;
      case 'probe':
        unawaited(_probeLatency(entry));
        break;
      case 'rename':
        _rename(entry);
        break;
      case 'copy':
        _copyAddress(entry);
        break;
      case 'delete':
        _confirmDelete(entry);
        break;
    }
  }

  /// R31：复制源地址（卡片菜单）。
  void _copyAddress(SubscriptionEntry entry) {
    Clipboard.setData(ClipboardData(text: entry.address));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('地址已复制')),
    );
  }

  /// R31：删除确认（替代旧版侧滑直接删除，防误删）。
  void _confirmDelete(SubscriptionEntry entry) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除源'),
        content: Text('确定删除「${entry.name}」？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () {
              _subscriptions?.deleteEntry(entry.id);
              Navigator.pop(ctx);
              if (mounted) setState(() {});
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已删除')),
              );
            },
            child: const Text('删除'),
          ),
        ],
      ),
    );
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

      // R36：UZN 源常带配套 index.config.js（start(config) 入参，含 pans 等
      // 默认配置）。缺它时 smdl 这类源 start() 读 config.pans.list 崩溃为
      // /load 500。尽力下载伴生 config，失败不阻断主 js 换源流程。
      final configBytes = await _tryFetchSourceConfig(jsUrl);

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
      await _finishSwap(entry, bytes,
          expectedMd5: expectedMd5, configBytes: configBytes, setStage: (s) {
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
    // R36：同样尽力下载 spider JS 的伴生 index.config.js（缺它源 start 崩溃）。
    final configBytes = await _tryFetchSourceConfig(jsUrl);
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
    await _finishSwap(entry, bytes,
        expectedMd5: expectedMd5, configBytes: configBytes, setStage: setStage);
  }

  /// R36：尽力下载 UZN 源的伴生 index.config.js。
  ///
  /// 写源规范中一个源由 index.js + 可选 index.config.js 组成，cat_host.js
  /// 把 config 作为 start(config) 入参；smdl 这类源 start() 直接读
  /// config.pans.list，缺 config 会 /load 500。派生规则：把 jsUrl 结尾的
  /// `index.js`（或通用 `.js`）换成 `index.config.js`，保留 query/fragment。
  /// 全程 fail-soft：404/网络错/超时都返回 null，绝不阻断主 js 换源。
  static Future<Uint8List?> _tryFetchSourceConfig(String jsUrl) async {
    try {
      var pathPart = jsUrl;
      var suffix = '';
      for (final sep in const ['?', '#']) {
        final i = pathPart.indexOf(sep);
        if (i >= 0) {
          suffix = pathPart.substring(i);
          pathPart = pathPart.substring(0, i);
          break;
        }
      }
      final lowered = pathPart.toLowerCase();
      String configPath;
      if (lowered.endsWith('index.js')) {
        configPath = pathPart.substring(0, pathPart.length - 8) + 'index.config.js';
      } else if (lowered.endsWith('.js')) {
        configPath = pathPart.substring(0, pathPart.length - 3) + '.config.js';
      } else {
        return null;
      }
      final resp = await http
          .get(Uri.parse(configPath + suffix))
          .timeout(AppConfig.sourceDownloadTimeout);
      if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) return null;
      return Uint8List.fromList(resp.bodyBytes);
    } catch (_) {
      return null;
    }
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
    Uint8List? configBytes,
    void Function(String)? setStage,
  }) async {
    setStage?.call('cache');
    // 校验后落盘（Y02：坏数据不落盘）。md5 mismatch 在此抛错，stage=cache。
    // R36：伴存 index.config.js，冷启动恢复时按同一 md5 读出。
    await _cache.store(data: bytes, address: entry.address,
        expectedMd5: expectedMd5, configBytes: configBytes);

    setStage?.call('engine');
    // 首次换源前启动引擎（H05：仅此刻触碰 Node，非启动期）。
    final ready = await AppRuntime.instance.bootstrap.ensureReady();
    if (ready == null) throw '引擎启动失败（Node 宿主未就绪，详情见日志中心 bootstrap 条目）';

    setStage?.call('deploy');
    final manager = AppRuntime.instance.manager;
    // R36：把伴生 config 作为 start(config) 入参传给引擎，修 smdl 缺 config 崩溃。
    final result = await manager.swap(entry.id, bytes, configBytes: configBytes);
    if (!mounted) return;
    if (result.ok) {
      _subscriptions?.setActive(entry.id);
      AppRuntime.instance.store.setActiveSource(entry.id);
      // R31：把本次部署成功的站点计数记回条目（manager.sites 在
      // swap 返回前已同步更新），卡片可显示站点数 / 可搜索数。
      _recordSiteCounts(entry.id, manager.sites);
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
    // R31：PY 源同样记站点计数（单站点），与 JS 路径一致。
    _recordSiteCounts(entry.id, <Site>[site]);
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
      body: subs == null
          ? const Center(child: CircularProgressIndicator())
          : Stack(
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildHeader(),
                    if (_searchOpen) _buildSearchField(),
                    _buildCapsules(subs),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.only(bottom: 16),
                        children: [
                          _buildOverviewStrip(subs),
                          const SizedBox(height: 8),
                          ..._buildGridSection(subs),
                        ],
                      ),
                    ),
                  ],
                ),
                if (_swapping)
                  Container(
                    color: Colors.black45,
                    child: const Center(child: CircularProgressIndicator()),
                  ),
              ],
            ),
    );
  }

  /// R31 页头（对齐 biecuile f026）：大标题「资源」+ 右侧深色胶囊
  /// 工具栏（排序 / 搜索 / 添加 / 全部测速）。biecuile 工具栏的
  /// 时钟图标是源历史功能，CatFlix 没有该功能，故省略（见 R31 说明）。
  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
      child: Row(
        children: [
          Text(widget.appBarTitle,
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold)),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            decoration: BoxDecoration(
              color: _chipColor(),
              borderRadius: BorderRadius.circular(22),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PopupMenuButton<_SourceSort>(
                  icon: const Icon(Icons.tune, size: 20),
                  tooltip: '排序',
                  initialValue: _sort,
                  onSelected: (v) => setState(() => _sort = v),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: _SourceSort.original, child: Text('默认顺序')),
                    PopupMenuItem(value: _SourceSort.name, child: Text('按名称')),
                    PopupMenuItem(value: _SourceSort.latency, child: Text('按延迟')),
                  ],
                ),
                _toolbarButton(Icons.search, '按名称搜索', () {
                  setState(() {
                    _searchOpen = !_searchOpen;
                    if (!_searchOpen) {
                      _nameQuery = '';
                      _searchController.clear();
                    }
                  });
                }),
                _toolbarButton(Icons.add, '添加资源', _showAddSheet),
                _toolbarButton(Icons.speed, '全部测速', _probeAll),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolbarButton(IconData icon, String tooltip, VoidCallback onTap) {
    return IconButton(
      icon: Icon(icon, size: 20),
      tooltip: tooltip,
      onPressed: onTap,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 38, minHeight: 38),
    );
  }

  /// R31：工具栏搜索展开的内联名称筛选框。
  Widget _buildSearchField() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: TextField(
        controller: _searchController,
        autofocus: true,
        decoration: InputDecoration(
          hintText: '按名称筛选源',
          prefixIcon: const Icon(Icons.search, size: 20),
          isDense: true,
          filled: true,
          fillColor: _chipColor(),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(20),
            borderSide: BorderSide.none,
          ),
        ),
        onChanged: (v) => setState(() => _nameQuery = v.trim()),
      ),
    );
  }

  /// R31 类型筛选胶囊（对齐 biecuile f026 顶部分类胶囊行）。
  /// biecuile 的胶囊是源分组；CatFlix 订阅没有分组字段，这里诚实
  /// 映射为按地址类型筛选：全部 + 实际存在的类型各一（带计数），
  /// 选中态用 App 粉（AppTheme.pink）填充白字（见 R31 说明）。
  Widget _buildCapsules(SubscriptionManager subs) {
    final counts = <SubscriptionKind, int>{};
    for (final e in subs.entries) {
      final k = SubscriptionDescriptor.classify(e.address).kind;
      counts[k] = (counts[k] ?? 0) + 1;
    }
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        children: [
          _capsule('全部 ${subs.entries.length}', _typeFilter == null,
              () => setState(() => _typeFilter = null)),
          for (final kind in SubscriptionKind.values)
            if ((counts[kind] ?? 0) > 0)
              _capsule(
                '${_kindName(kind)} ${counts[kind]}',
                _typeFilter == kind,
                () => setState(
                    () => _typeFilter = _typeFilter == kind ? null : kind),
              ),
        ],
      ),
    );
  }

  Widget _capsule(String label, bool selected, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? AppTheme.pink : _chipColor(),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.bold : FontWeight.normal,
              color: selected ? Colors.white : null,
            ),
          ),
        ),
      ),
    );
  }

  String _kindName(SubscriptionKind kind) {
    switch (kind) {
      case SubscriptionKind.md5:
        return 'MD5';
      case SubscriptionKind.js:
        return 'JS';
      case SubscriptionKind.json:
        return 'JSON';
      case SubscriptionKind.py:
        return 'PY';
    }
  }

  Color _surfaceColor() => Theme.of(context).brightness == Brightness.dark
      ? AppTheme.darkSurface
      : AppTheme.lightSurface;

  Color _chipColor() => Theme.of(context).brightness == Brightness.dark
      ? AppTheme.darkChip
      : const Color(0xFFE8E8EE);

  /// R31：当前源站点总览收成胶囊下的一条可折叠细条（数据与口径
  /// 同 R30：Store.sites + MatchCollector.buildSearchPool，本页不
  /// 另行触发 Node 请求）。展开后按 biecuile r006 的分组行样式
  /// 列站点；无站点时一行说明文案，绝不留白。
  Widget _buildOverviewStrip(SubscriptionManager subs) {
    final sites = _store?.sites ?? const <Site>[];
    if (sites.isEmpty) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(16, 2, 16, 0),
        child: Text(
          '暂无站点清单：先添加源并点卡片换源，部署成功后这里会显示站点总数与可搜索数。',
          style: TextStyle(color: Colors.grey, fontSize: 12),
        ),
      );
    }
    final pool = MatchCollector().buildSearchPool(sites);
    final searchableKeys = pool.map((s) => s.key).toSet();
    final searchable =
        sites.where((s) => searchableKeys.contains(s.key)).toList();
    final others =
        sites.where((s) => !searchableKeys.contains(s.key)).toList();
    final activeId = _store?.activeSourceId ?? '';
    SubscriptionEntry? activeEntry;
    for (final e in subs.entries) {
      if (e.id == activeId) activeEntry = e;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _overviewExpanded = !_overviewExpanded),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '当前源 ${activeEntry?.name ?? '—'} · ${sites.length} 站 · 可搜索 ${pool.length}',
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w600),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Icon(
                  _overviewExpanded ? Icons.expand_less : Icons.expand_more,
                  size: 20,
                  color: Colors.grey,
                ),
              ],
            ),
          ),
        ),
        if (_overviewExpanded) ...[
          if (searchable.isNotEmpty) _buildSiteGroup('可搜索站点', searchable),
          if (others.isNotEmpty) _buildSiteGroup('配置 / 不可搜索站点', others),
        ],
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
            title: Text(s.displayName,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle:
                Text(s.key, maxLines: 1, overflow: TextOverflow.ellipsis),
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

  /// R31：筛选（类型胶囊 + 名称搜索）与排序后的可见条目。
  List<SubscriptionEntry> _visibleEntries(SubscriptionManager subs) {
    final list = subs.entries.where((e) {
      if (_typeFilter != null &&
          SubscriptionDescriptor.classify(e.address).kind != _typeFilter) {
        return false;
      }
      if (_nameQuery.isNotEmpty &&
          !e.name.toLowerCase().contains(_nameQuery.toLowerCase())) {
        return false;
      }
      return true;
    }).toList();
    switch (_sort) {
      case _SourceSort.original:
        break;
      case _SourceSort.name:
        list.sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        break;
      case _SourceSort.latency:
        // 已测速按毫秒升序；未测速/失败（lastLatencyMs 为 null）排最后。
        list.sort((a, b) =>
            (a.lastLatencyMs ?? (1 << 30)).compareTo(b.lastLatencyMs ?? (1 << 30)));
        break;
    }
    return list;
  }

  List<Widget> _buildGridSection(SubscriptionManager subs) {
    if (subs.entries.isEmpty) {
      return const [
        Padding(
          padding: EdgeInsets.all(32),
          child: Center(child: Text('还没有源，点右上角 + 添加')),
        ),
      ];
    }
    final visible = _visibleEntries(subs);
    if (visible.isEmpty) {
      return const [
        Padding(
          padding: EdgeInsets.all(32),
          child: Center(child: Text('没有符合条件的源')),
        ),
      ];
    }
    return [
      GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          crossAxisSpacing: 12,
          mainAxisSpacing: 12,
          // R33：固定行高 116——实测 biecuile 真机截图卡片高约 115.7pt
          // （1125×2436 @3x，卡片 y 504→848px，宽 493px ≈ 164.3pt，
          // 行间距 12-13pt）；R32 的 110 略矮，且副文案在真机上会
          // 折两行、类型图标约 35pt。固定行高而非宽高比，高度与
          // 屏宽无关，窄屏也不会溢出。行高验算见本文件 _buildCard 注释。
          mainAxisExtent: 116,
        ),
        itemCount: visible.length,
        itemBuilder: (_, i) => _buildCard(visible[i], subs),
      ),
    ];
  }

  /// R31 源卡片（对齐 biecuile f026）：深色圆角卡——类型小图标 +
  /// 粗体源名 + 「…」菜单 / 类型·host 副文案（激活时蓝色「当前
  /// 使用」）/ 彩色延迟 + 日期 / 站点数 + 可搜索数。激活卡整卡
  /// 蓝色描边。点卡 = 换源（沿用 R30 的 _swapTo 全链，激活卡点
  /// 击走 SourceManager 的 no-op 重同步，语义与 R30 一致）；
  /// 换源中目标卡转圈且全页锁定（R30 的 _swapping 语义不变）。
  ///
  /// R33 紧凑验算（mainAxisExtent 116）：内边距上下 8+8=16；
  /// 第 1 行 34（类型图标 34 / 标题 14px ≈ 17 / 紧凑菜单 28，
  /// R31 的 PopupMenuButton 内含 48px IconButton 是旧行高
  /// 136 的主因，已改用 GestureDetector + showMenu）；
  /// 间隙 2 + 副文案 11px 两行 ≈ 27（最坏情况：副文案折行，
  /// 如 biecuile 真机截图「TVBox · 潇洒」；单行时约 14，
  /// 多余空间由 Spacer 吸收）+ 间隙 4 + 延迟行 12px ≈ 15；
  /// Spacer 吸剩余约 2；统计行 14px 图标 ≈ 16。
  /// 固定项合计 ≈ 114 ≤ 116，无溢出余量约 2px。
  Widget _buildCard(SubscriptionEntry entry, SubscriptionManager subs) {
    final active = entry.id == subs.activeId;
    final descriptor = SubscriptionDescriptor.classify(entry.address);
    final swappingThis = _swappingId == entry.id;
    // 站点计数：激活且与 Store 当前源一致时显示实时值，否则显示
    // 上次换源成功记下的值，未激活过显示「-」。
    int? siteCount = entry.lastSiteCount;
    int? searchableCount = entry.lastSearchableCount;
    if (active && entry.id == (_store?.activeSourceId ?? '')) {
      final sites = _store?.sites ?? const <Site>[];
      if (sites.isNotEmpty) {
        siteCount = sites.length;
        searchableCount = MatchCollector().buildSearchPool(sites).length;
      }
    }
    return Material(
      color: _surfaceColor(),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: _swapping ? null : () => _startSwap(entry),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: active ? Colors.blue : Colors.transparent,
              width: 1.5,
            ),
          ),
          padding: const EdgeInsets.fromLTRB(10, 8, 2, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _typeIcon(descriptor.kind),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      entry.name,
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.bold),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (swappingThis)
                    const Padding(
                      padding: EdgeInsets.all(5),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else
                    // R32：PopupMenuButton 内含 48px IconButton，会把第 1 行
                    // 顶到 48px 高；改用 28px 的 GestureDetector 触发器 +
                    // showMenu，菜单项与 R31 完全一致（见 _showCardMenu）。
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapDown: (d) => _menuTapPosition = d.globalPosition,
                      onTap: _swapping ? null : () => _showCardMenu(entry),
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(Icons.more_horiz, size: 20),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                active ? '当前使用' : _subLine(entry, descriptor),
                style: TextStyle(
                  fontSize: 11,
                  color: active ? Colors.blue : Colors.grey,
                ),
                // R33：真机截图副文案折两行（如「TVBox · 潇洒」），
                // 源名仍保持单行省略。
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  _latencyLabel(entry),
                  const SizedBox(width: 8),
                  Text(
                    _dateLabel(entry),
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
              const Spacer(),
              Row(
                children: [
                  const Icon(Icons.layers_outlined, size: 14, color: Colors.grey),
                  const SizedBox(width: 4),
                  Text(siteCount?.toString() ?? '-',
                      style: const TextStyle(fontSize: 12)),
                  const SizedBox(width: 14),
                  const Icon(Icons.search, size: 14, color: Colors.grey),
                  const SizedBox(width: 4),
                  Text(searchableCount?.toString() ?? '-',
                      style: const TextStyle(fontSize: 12)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 卡片左上角的类型小方图标（Material 图标复刻 biecuile 的
  /// 类型标识，不使用 biecuile 的任何素材）。
  Widget _typeIcon(SubscriptionKind kind) {
    final IconData icon;
    switch (kind) {
      case SubscriptionKind.md5:
        icon = Icons.fingerprint;
        break;
      case SubscriptionKind.js:
        icon = Icons.javascript;
        break;
      case SubscriptionKind.json:
        icon = Icons.data_object;
        break;
      case SubscriptionKind.py:
        icon = Icons.code;
        break;
    }
    return Container(
      // R33：真机截图类型图标约 35pt（x 95→201px，y 567→673px @3x），
      // 取 34；字形按 R32 比例放大（13/20 → 22/34），圆角同比例。
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: _chipColor(),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Icon(icon, size: 22, color: Colors.grey.shade300),
    );
  }

  /// 副文案：类型 · host（如「MD5 · 9280.kstore.space」），对齐
  /// biecuile 卡片的「TVBox · 潇洒」二级信息位。
  String _subLine(SubscriptionEntry entry, SubscriptionDescriptor d) {
    var host = '';
    try {
      host = Uri.parse(entry.address).host;
    } catch (_) {
      host = '';
    }
    return host.isEmpty ? d.kindLabel : '${d.kindLabel} · $host';
  }

  /// 延迟文案（对齐 biecuile 配色）：<500ms 绿、500ms–2s 橙、
  /// >2s 红；测速中灰色「检测中…」；失败红色「超时」；
  /// 从未测速灰色「未检测」。<1s 显示 ms，≥1s 显示一位小数 s。
  Widget _latencyLabel(SubscriptionEntry entry) {
    if (_probing.contains(entry.id)) {
      return const Text('检测中…',
          style: TextStyle(fontSize: 12, color: Colors.grey));
    }
    final ms = entry.lastLatencyMs;
    if (ms != null) {
      final label =
          ms < 1000 ? '${ms}ms' : '${(ms / 1000).toStringAsFixed(1)}s';
      final color =
          ms < 500 ? Colors.green : (ms <= 2000 ? Colors.orange : Colors.red);
      return Text(label,
          style: TextStyle(
              fontSize: 12, fontWeight: FontWeight.bold, color: color));
    }
    if (entry.latencyFailed) {
      return const Text('超时',
          style: TextStyle(
              fontSize: 12, fontWeight: FontWeight.bold, color: Colors.red));
    }
    return const Text('未检测',
        style: TextStyle(fontSize: 12, color: Colors.grey));
  }

  /// 日期文案：近时用相对时间（「N 分钟前」，与 biecuile 一致），
  /// 更早用 yyyy-MM-dd；老条目无添加时间显示「—」，不伪造。
  String _dateLabel(SubscriptionEntry entry) {
    final t = entry.addedAt;
    if (t == null) return '—';
    final dt = DateTime.fromMillisecondsSinceEpoch(t);
    final now = DateTime.now();
    final diff = now.difference(dt);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24 && dt.day == now.day) return '${diff.inHours} 小时前';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)}';
  }
}
