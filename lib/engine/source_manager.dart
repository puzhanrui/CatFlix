import 'dart:async';
import 'dart:typed_data';

import '../core/channels/cat_bridge.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/live_source.dart';
import '../core/models/site.dart';
import 'node_host_client.dart';
import 'source_probe.dart';

/// 换源结果（架构类图 SwapResult）。
class SwapResult {
  final bool ok;
  final String oldId;
  final String newId;
  final int newPort;
  final String error;

  const SwapResult({
    required this.ok,
    required this.oldId,
    required this.newId,
    this.newPort = 0,
    this.error = '',
  });
}

/// 源快照（sourceChanged 事件载荷）。
class SourceSnapshot {
  final String activeId;
  final int activePort;
  final List<Site> sites;
  final int generation;

  /// R54：该源 /config 提取的直播构成（随快照同步到 LiveRegistry）。
  final LiveExtract liveExtract;

  const SourceSnapshot({
    required this.activeId,
    required this.activePort,
    required this.sites,
    required this.generation,
    this.liveExtract = const LiveExtract(),
  });
}

/// 换源编排 + 动态端口单一真相源 + 最小回滚（架构 §5.4 / §6.2 / Q7）。
///
/// 不变量：/load(新) → configReady(newPort) → 原子切 activeId/activePort → /unload(旧)。
/// 失败分支：/unload(新) + 保持旧 active，旧源继续服务。绝不先 unload 旧；不进 SafeMode、不做清单对齐。
class SourceManager {
  SourceManager({
    NodeHostClient? host,
    SourceProbe? probe,
    CatBridge? bridge,
  })  : _host = host ?? NodeHostClient(),
        _probe = probe ?? SourceProbe(),
        _bridge = bridge ?? CatBridge.instance;

  final NodeHostClient _host;
  final SourceProbe _probe;
  final CatBridge _bridge;

  /// 引擎工作目录（ensureStarted 时由 App 传入），deploySource 写在此目录下。
  String _tmpDir = '';
  String get tmpDir => _tmpDir;

  /// 动态端口唯一真相源。任何模块读端口都走这里，禁止缓存。
  int _activePort = 0;
  int get activePort => _activePort;

  String _activeId = '';
  String get activeId => _activeId;

  bool get hasActive => _activeId.isNotEmpty && _activePort > 0;

  /// 本地 UI 代次保护计数（不发给宿主，cat_host.js 无 generation 概念）。
  int _generation = 0;
  int get generation => _generation;

  List<Site> _sites = <Site>[];
  List<Site> get sites => List.unmodifiable(_sites);

  /// R54：当前源直播构成（与 _sites 同步提交/回滚）。
  LiveExtract _liveExtract = const LiveExtract();
  LiveExtract get liveExtract => _liveExtract;

  final StreamController<SourceSnapshot> _changed =
      StreamController<SourceSnapshot>.broadcast();
  Stream<SourceSnapshot> get onSourceChanged => _changed.stream;

  /// B5：换源串行锁。所有换源事务排入同一 Future 链，保证同一时刻只有一个
  /// /load→验活→切 active→/unload(old) 事务；杜绝并发读同一 oldId 导致 worker 残留。
  Future<void> _swapChain = Future<void>.value();

  /// 是否有换源事务进行中（供 UI 禁用按钮）。
  bool _swapping = false;
  bool get isSwapping => _swapping;

  Future<SwapResult> _enqueueSwap(Future<SwapResult> Function() action) {
    final result = _swapChain.then((_) async {
      _swapping = true;
      try {
        return await action();
      } finally {
        _swapping = false;
      }
    });
    // 无论成功失败都让链继续，避免一次失败卡死后续换源。
    _swapChain = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  bool _started = false;

  /// 冷启动：dlopen NodeMobile + 轮询 /ping。首屏零 Node（H05）由 UI 控制何时调用。
  Future<bool> ensureStarted({
    required String tmpDir,
    required String hostJsPath,
  }) async {
    if (_started) return true;
    _tmpDir = tmpDir;
    // token 进程内随机，写入配置供 HTTP 客户端使用。
    final token = _makeToken();
    _host.token = token;
    final ok = await _bridge.engineStart(
      controlPort: AppConfig.controlPort,
      token: token,
      tmpDir: tmpDir,
      hostJsPath: hostJsPath,
    );
    if (!ok) {
      AppLogger.instance.error('Node 引擎启动失败', screen: '源管理', operation: 'engineStart');
      return false;
    }
    final alive = await _host.ping();
    _started = alive;
    if (!alive) {
      AppLogger.instance.error('宿主 /ping 未就绪', screen: '源管理', operation: 'ping');
    }
    return alive;
  }

  /// 首次加载（无旧源）：deploy → /load → 验活 → 提交。
  Future<SwapResult> loadFirst(String id, Uint8List bytes, {Uint8List? configBytes}) {
    return _enqueueSwap(
      () => _swapInternal(id, bytes, configBytes: configBytes, isFirst: true),
    );
  }

  /// 换源：先启新验活，后 unload 旧；失败保留旧源。串行执行（B5）。
  Future<SwapResult> swap(String id, Uint8List bytes, {Uint8List? configBytes}) {
    return _enqueueSwap(
      () => _swapInternal(id, bytes, configBytes: configBytes, isFirst: false),
    );
  }

  Future<SwapResult> _swapInternal(
    String id,
    Uint8List bytes, {
    Uint8List? configBytes,
    required bool isFirst,
  }) async {
    final oldId = _activeId;
    // 同一 id 重复 /load 宿主直接返回已有 ready（cat_host.js:42-43），
    // 这里视为幂等成功，不再重复部署。
    // R30：no-op 成功也要重发快照。此前 PY 登记流程只改 Store 不改
    // 本管理器：用户先启 PY 源、再点回这个 JS 源时，旧版 no-op 直接
    // 返回 ok 却不发 onSourceChanged，Store 里仍是 PY 的单站点清单，
    // 与订阅侧「当前使用」标记分叉。重发快照让 Store 回同步到本
    // 管理器持有的真实站点清单。
    if (!isFirst && id == oldId && _activePort > 0) {
      _changed.add(SourceSnapshot(
        activeId: _activeId,
        activePort: _activePort,
        sites: _sites,
        generation: _generation,
        liveExtract: _liveExtract,
      ));
      AppLogger.instance.info(
        '换源 no-op：已是当前源，已重新同步站点清单 sites=${_sites.length}',
        screen: '源管理', operation: 'swap',
      );
      return SwapResult(ok: true, oldId: oldId, newId: id, newPort: _activePort);
    }

    // 1) 字节级搬运到新目录（红线 R2：不改 index.js 内容）。
    // R30：以下各阶段失败的 error 一律带阶段前缀（deploy/load/verify），
    // UI 与日志据此定位，不再只有一句笼统的「换源失败」。
    final dir = await _bridge.deploySource(
      id,
      bytes,
      configBytes: configBytes,
      tmpDir: _tmpDir,
    );
    if (dir == null || dir.isEmpty) {
      AppLogger.instance.error('换源失败[deploy]: deploySource 未返回目录', screen: '源管理', operation: 'swap');
      return SwapResult(
        ok: false, oldId: oldId, newId: id,
        error: 'deploy: deploySource 失败（原生部署未返回目录）',
      );
    }

    // 2) /load(新)，旧 Worker 此刻仍在服务。
    final loaded = await _host.load(id, dir);
    if (loaded.isFail) {
      AppLogger.instance.error('换源失败[load]: ${loaded.error}', screen: '源管理', operation: 'swap');
      return SwapResult(ok: false, oldId: oldId, newId: id, error: 'load: ${loaded.error ?? 'load fail'}');
    }
    final newPort = loaded.valueOr(0);

    // 3) 验活：/config 200 + JSON + 站点 key 非空（R30 起为轮询版，
    // 基础预算见 AppConfig.configProbeTotalTimeout；R35 起自适应延期
    // 至 configProbeMaxTotalTimeout，硬失败快停，见 SourceProbe）。
    // R35：configReady 返回诊断而非 bool——失败时日志与 error 必须
    // 带上判据（HTTP 状态/响应预览/原始-解析站点数），否则下一次
    // 失败仍无法定位。回滚语义不变：unload 新源，保持旧 active。
    final diagnosis = await _probe.configReady(newPort);
    if (!diagnosis.ready) {
      // 失败分支：unload 新源，保持旧 active，绝不进 SafeMode。
      await _host.unload(id);
      await _bridge.deleteSourceDir(id, tmpDir: _tmpDir);
      AppLogger.instance.error(
        '换源失败[verify]: 新源 /config 验活失败，已回滚'
        '（port=$newPort，${diagnosis.logDetail}）',
        screen: '源管理', operation: 'swap');
      return SwapResult(
        ok: false, oldId: oldId, newId: id,
        error: 'verify: ${diagnosis.shortReason}',
      );
    }

    // 4) 原子切换真相源 + 拉取新站点清单。
    // R38 O5：configReady 验活成功时已经解析过同一份 /config，
    // 直接复用它带回的站点清单（diagnosis.sites），不再为同一份
    // /config 再发一次 fetchSites。fetchSites 只作兜底：ready 要求
    // 至少 1 条 Map 条目，理论上走不到；走到时仍按 R30 规则，空
    // 清单即 verify 失败回滚。
    var siteMaps = diagnosis.sites;
    var sitesRaw = diagnosis.rawSiteCount;
    var sitesParsed = diagnosis.parsedSiteCount;
    var liveExtract = diagnosis.liveExtract;
    if (siteMaps.isEmpty) {
      final fetch = await _probe.fetchSites(newPort);
      siteMaps = fetch.sites;
      sitesRaw = fetch.rawCount;
      sitesParsed = fetch.parsedCount;
      liveExtract = fetch.liveExtract;
    }
    final newSites = siteMaps
        .map(Site.fromJson)
        .toList(growable: false);
    // R30：站点清单为空绝不提交切换。旧版 fetchSites 单次 3s 超时即
    // 静默返回空表，切换照常「成功」、Store 被刷成 0 站点（首页/搜索/
    // 资源页全空）。现 fetchSites 已带重试；重试后仍为空按 verify
    // 阶段失败处理：回滚新源、保持旧 active 与旧站点清单不动
    // （与 v63 SourceSwapGuard.mayReplaceSources 同语义）。
    if (newSites.isEmpty) {
      await _host.unload(id);
      await _bridge.deleteSourceDir(id, tmpDir: _tmpDir);
      AppLogger.instance.error(
        '换源失败[verify]: /config 站点清单为空，已回滚'
        '（port=$newPort，原始 $sitesRaw 条，解析后 $sitesParsed 条）',
        screen: '源管理', operation: 'swap');
      return SwapResult(
        ok: false, oldId: oldId, newId: id,
        error: 'verify: /config 已就绪但站点清单为空'
            '（原始 $sitesRaw 条，解析后 $sitesParsed 条），已保持当前源',
      );
    }
    _activeId = id;
    _activePort = newPort;
    _sites = newSites;
    _liveExtract = liveExtract;
    _generation++;

    // 5) 验活成功后 unload 旧源（100ms 内），保证失败时旧源一直活着。
    if (!isFirst && oldId.isNotEmpty && oldId != id) {
      await _host.unload(oldId);
      await _bridge.deleteSourceDir(oldId, tmpDir: _tmpDir);
    }

    // R38 O4：配置页路径嗅探（detectConfigPath）不再在快照前 await——
    // 它只决定配置页 WebView 打开哪个路径，最多拖 6s（2 路径 × 3s），
    // 不应挡住换源成功的快照与提示。快照先发，嗅探后台补跑；用户点开
    // 配置页前一般早已跑完，极端情况下读到旧值也只是回退默认 /website。
    _changed.add(SourceSnapshot(
      activeId: _activeId,
      activePort: _activePort,
      sites: _sites,
      generation: _generation,
      liveExtract: _liveExtract,
    ));
    unawaited(_probe.detectConfigPath(newPort));
    AppLogger.instance.info(
      '换源成功 $oldId -> $id @ $newPort, sites=${_sites.length}',
      screen: '源管理', operation: 'swap',
    );
    return SwapResult(ok: true, oldId: oldId, newId: id, newPort: newPort);
  }

  /// R54：部署一个「额外」Worker（子集单站 JS，见
  /// subset_js_deployer），不触碰当前 active 源/站点清单/快照：
  /// 同一 cat_host 可并行跑多个 Worker（各自独立端口），额外站
  /// 以绝对 api（http://127.0.0.1:<port>/spider/<key>/3）派发，
  /// NodeCatClient._spiderUri 对绝对 api 原样使用。返回端口，
  /// 失败返回 0 并记 stage 日志。调用方负责在换源替换构成时
  /// 经 [unloadExtraWorker] 卸载，防 worker 泄漏。
  /// 前置：引擎已 ensureReady（tmpDir 已设、宿主已 listen）。
  Future<int> deployExtraWorker(String id, Uint8List bytes) async {
    if (_tmpDir.isEmpty) {
      AppLogger.instance.error(
        '额外 Worker 部署失败[stage=js-subset-deploy] id=$id 引擎未就绪',
        screen: '源管理',
        operation: 'deployExtraWorker',
      );
      return 0;
    }
    final dir = await _bridge.deploySource(id, bytes, tmpDir: _tmpDir);
    if (dir == null || dir.isEmpty) {
      AppLogger.instance.error(
        '额外 Worker 部署失败[stage=js-subset-deploy] id=$id '
        'deploySource 未返回目录',
        screen: '源管理',
        operation: 'deployExtraWorker',
      );
      return 0;
    }
    final loaded = await _host.load(id, dir);
    if (loaded.isFail) {
      AppLogger.instance.error(
        '额外 Worker 启动失败[stage=js-subset-load] id=$id ${loaded.error}',
        screen: '源管理',
        operation: 'deployExtraWorker',
      );
      await _bridge.deleteSourceDir(id, tmpDir: _tmpDir);
      return 0;
    }
    final port = loaded.valueOr(0);
    AppLogger.instance.info(
      '额外 Worker 已部署[stage=js-subset-load] id=$id port=$port',
      screen: '源管理',
      operation: 'deployExtraWorker',
    );
    return port;
  }

  /// R54：卸载额外 Worker 并清理其部署目录（换源替换构成时调用；
  /// 卸载失败只记日志，不阻塞换源成功路径）。
  Future<void> unloadExtraWorker(String id) async {
    final ok = await _host.unload(id);
    if (_tmpDir.isNotEmpty) {
      await _bridge.deleteSourceDir(id, tmpDir: _tmpDir);
    }
    AppLogger.instance.info(
      '额外 Worker 已卸载[stage=js-subset-unload] id=$id ok=$ok',
      screen: '源管理',
      operation: 'unloadExtraWorker',
    );
  }

  /// 显式回滚入口：加载旧源字节并 swap 回去（阶段 C 增强；首版靠 swap 失败自动保留旧源）。
  Future<bool> rollback(String oldId, Uint8List oldBytes) async {
    final r = await swap(oldId, oldBytes);
    return r.ok;
  }

  String _makeToken() {
    final ms = DateTime.now().microsecondsSinceEpoch;
    return 'cf-${ms.toRadixString(36)}-${(ms * 2654435761).toRadixString(36)}';
  }

  void dispose() {
    _changed.close();
    _host.dispose();
  }
}
