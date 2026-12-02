import 'dart:async';
import 'dart:typed_data';

import '../core/channels/cat_bridge.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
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

  const SourceSnapshot({
    required this.activeId,
    required this.activePort,
    required this.sites,
    required this.generation,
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
    if (!isFirst && id == oldId && _activePort > 0) {
      return SwapResult(ok: true, oldId: oldId, newId: id, newPort: _activePort);
    }

    // 1) 字节级搬运到新目录（红线 R2：不改 index.js 内容）。
    final dir = await _bridge.deploySource(
      id,
      bytes,
      configBytes: configBytes,
      tmpDir: _tmpDir,
    );
    if (dir == null || dir.isEmpty) {
      return SwapResult(
        ok: false, oldId: oldId, newId: id,
        error: 'deploySource 失败',
      );
    }

    // 2) /load(新)，旧 Worker 此刻仍在服务。
    final loaded = await _host.load(id, dir);
    if (loaded.isFail) {
      return SwapResult(ok: false, oldId: oldId, newId: id, error: loaded.error ?? 'load fail');
    }
    final newPort = loaded.valueOr(0);

    // 3) 验活：/config 200 + JSON + 站点 key 非空。
    final ready = await _probe.configReady(newPort);
    if (!ready) {
      // 失败分支：unload 新源，保持旧 active，绝不进 SafeMode。
      await _host.unload(id);
      await _bridge.deleteSourceDir(id, tmpDir: _tmpDir);
      AppLogger.instance.warn('新源验活失败，已回滚', screen: '源管理', operation: 'swap');
      return SwapResult(
        ok: false, oldId: oldId, newId: id,
        error: '新源 /config 验活失败',
      );
    }

    // 4) 原子切换真相源 + 拉取新站点清单。
    final siteMaps = await _probe.fetchSites(newPort);
    final newSites = siteMaps
        .whereType<Map<String, dynamic>>()
        .map(Site.fromJson)
        .toList(growable: false);
    _activeId = id;
    _activePort = newPort;
    _sites = newSites;
    _generation++;

    // 5) 验活成功后 unload 旧源（100ms 内），保证失败时旧源一直活着。
    if (!isFirst && oldId.isNotEmpty && oldId != id) {
      await _host.unload(oldId);
      await _bridge.deleteSourceDir(oldId, tmpDir: _tmpDir);
    }

    await _probe.detectConfigPath(newPort);
    _changed.add(SourceSnapshot(
      activeId: _activeId,
      activePort: _activePort,
      sites: _sites,
      generation: _generation,
    ));
    AppLogger.instance.info(
      '换源成功 $oldId -> $id @ $newPort, sites=${_sites.length}',
      screen: '源管理', operation: 'swap',
    );
    return SwapResult(ok: true, oldId: oldId, newId: id, newPort: newPort);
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
