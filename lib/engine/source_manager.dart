import 'dart:async';
import 'dart:typed_data';

import '../core/channels/cat_bridge.dart';
import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../core/models/live_source.dart';
import '../core/models/site.dart';
import '../core/result.dart';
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

  /// R117：当前源出站请求摘要（搜索空结果定性用）。
  Future<List<Map<String, dynamic>>> outboundSince(int sinceMs) =>
      _activeId.isEmpty
          ? Future.value(const [])
          : _host.outboundSince(_activeId, sinceMs);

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

  Future<SwapResult> _enqueueSwap(Future<SwapResult> Function() action) =>
      _enqueueSerial<SwapResult>(action, markSwapping: true);

  /// R76：串行链泛化——换源事务与宿主自愈重载共用同一条链，
  /// 杜绝「自愈重载旧源」与「换新源」并发交错。链内动作绝不能
  /// 再 _enqueueSerial 等自己（死锁）；链内自愈走内部直调版本。
  Future<T> _enqueueSerial<T>(
    Future<T> Function() action, {
    bool markSwapping = false,
  }) {
    final result = _swapChain.then((_) async {
      if (markSwapping) _swapping = true;
      try {
        return await action();
      } finally {
        if (markSwapping) _swapping = false;
      }
    });
    // 无论成功失败都让链继续，避免一次失败卡死后续换源。
    _swapChain = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  bool _started = false;

  /// R76：宿主启动参数留存，宿主死亡后走同一启动链重启。
  /// token 必须复用首启的值：若旧宿主其实还活着（探活假阴性），
  /// 换新 token 会让 /ping 恒 403、把活宿主误判成死宿主。
  String _hostJsPath = '';
  String _token = '';

  /// R76：当前 active Worker 是否确认活着。宿主死亡/重启后置
  /// false——此时 activePort 是死端口，换源 no-op 与业务请求
  /// 都必须先重载，不能假装当前源还在服务。
  bool _activeWorkerAlive = false;

  /// R76：active 源字节留存（自愈重载用）。只留当前一份，
  /// 换源成功时替换；宿主重启后无需重新下载即可重载。
  Uint8List? _activeBytes;
  Uint8List? _activeConfigBytes;

  /// R76：首启/重启单飞。并发 ensureStarted/换源/业务自愈
  /// 合并到同一个 Future，绝不双开宿主。
  Future<bool>? _startFuture;
  Future<bool>? _restartFuture;
  int _restartCount = 0;

  /// R79：宿主已死闩锁。真机日志（19:42 闲置约 6 分钟后
  /// Node 宿主已死）：同进程 node_start 已受理、跳过二次
  /// dlopen，重启本就无效（NodeMobile 引擎退出后同进程
  /// 重启不受支持），旧版却每次点换源都重付「探活 3s +
  /// 重启等待 10s」，用户重试 5 次每次转圈 13–15s。
  /// 现首次重启失败即置闩：之后每次进入只做一次 500ms
  /// /ping 复检（宿主若其实活着/迟到起来，复检通过即
  /// 解闩继续），不通立即失败并给明确文案，不再等 10s。
  bool _hostDeadLatched = false;

  /// 宿主已死且同进程重启无效（UI 文案判定用）。
  bool get hostDeadLatched => _hostDeadLatched;

  /// R79：宿主已死时的统一用户文案（换源 toast 与日志共用）。
  static const String hostDeadMessage = '引擎已停止，请完全关闭 App 后重新打开';

  /// 冷启动：dlopen NodeMobile + 轮询 /ping。首屏零 Node（H05）由 UI 控制何时调用。
  /// R76：已启动不再无条件返回 true——先探活，宿主已死则走
  /// 重启自愈（旧版 _started 一次性闩锁，宿主死后每次换源都
  /// 在 /load 连接被拒且永不恢复，真机 16:30 三连失败即此）。
  Future<bool> ensureStarted({
    required String tmpDir,
    required String hostJsPath,
  }) {
    _tmpDir = tmpDir;
    _hostJsPath = hostJsPath;
    // R79：已置死闩时不再走首启链（首启 /ping 预算 10s，
    // 每点一次换源重付一次正是日志里的 13–15s 转圈）；
    // ensureHostAlive 内只做 500ms 复检后快速失败。
    if (_started || _hostDeadLatched) {
      return ensureHostAlive(reason: 'ensureStarted');
    }
    final pending = _startFuture;
    if (pending != null) return pending;
    late final Future<bool> fut;
    fut = _startHostFirst().whenComplete(() {
      if (identical(_startFuture, fut)) _startFuture = null;
    });
    _startFuture = fut;
    return fut;
  }

  Future<bool> _startHostFirst() async {
    if (_token.isEmpty) _token = _makeToken();
    _host.token = _token;
    final ok = await _bridge.engineStart(
      controlPort: AppConfig.controlPort,
      token: _token,
      tmpDir: _tmpDir,
      hostJsPath: _hostJsPath,
    );
    if (!ok) {
      AppLogger.instance.error('Node 引擎启动失败', screen: '源管理', operation: 'engineStart');
      return false;
    }
    final alive = await _host.ping();
    _started = alive;
    if (!alive) {
      // R79：首启 10s 仍不通同样置闩——后续换源只做
      // 500ms 复检（宿主迟到起来时复检可解闩），不再
      // 每次重付首启的 10s 等待。
      _hostDeadLatched = true;
      AppLogger.instance.error(
        '宿主 /ping 未就绪[stage=node-host-dead-latch]，$hostDeadMessage',
        screen: '源管理',
        operation: 'ping',
      );
    }
    return alive;
  }

  /// R76：宿主存活保证（统一自愈入口）。未首启返回 false 不
  /// 擅自拉起 Node（首屏零 Node 约束）；已启动先 /ping 复检，
  /// 不通才重启。换源前（EngineBootstrap.ensureReady）与业务
  /// 请求失败后都走这里，重启单飞合并。
  Future<bool> ensureHostAlive({required String reason}) async {
    final sw = Stopwatch()..start();
    if (!_started) {
      // 从未首启（无留存参数）不擅自拉起；首启过但重启失败
      // 时允许再次尝试重启，否则一次失败后换源被永久挡在
      // ensureReady 门外、连 /load 自愈都走不到。
      // R79：已置死闩时 _restartHost 内只做 500ms 复检
      // 后快速失败，不再每次重付重启等待。
      if (_hostJsPath.isEmpty) return false;
      final ok = await _restartHost(reason);
      _logStageMs('ensure-host-alive', sw, 'reason=$reason ok=$ok');
      return ok;
    }
    // R79：探活改单次快探——活着时毫秒级返回（换源命中
    // 路径每次都走这里，旧版 3s 轮询首探成功同样快，但
    // 宿主已死时要把 3s 轮询等满才进重启）。连接被拒是
    // 确定性死亡信号（lastPingRefused），直接进重启；
    // 只有超时类失败（宿主可能被源同步 JS 短暂占满）才
    // 隔 300ms 再确认一次，避免假阴性误杀活宿主。
    if (await _host.pingOnce(timeout: const Duration(milliseconds: 800))) {
      _logStageMs('ensure-host-alive', sw, 'reason=$reason ok=true');
      return true;
    }
    if (!_host.lastPingRefused) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (await _host.pingOnce(timeout: const Duration(milliseconds: 800))) {
        _logStageMs('ensure-host-alive', sw, 'reason=$reason ok=true');
        return true;
      }
    }
    AppLogger.instance.warn(
      'Node 宿主 /ping 不通[stage=node-host-dead] reason=$reason，尝试重启',
      screen: '源管理',
      operation: 'hostHeal',
    );
    final ok = await _restartHost(reason);
    _logStageMs('ensure-host-alive', sw, 'reason=$reason ok=$ok');
    return ok;
  }

  /// R79：阶段耗时日志（换源全链各阶段 ms，下次真机日志
  /// 可直接读出慢在哪一段，不再靠时间戳相减猜）。
  void _logStageMs(String stage, Stopwatch sw, String detail) {
    AppLogger.instance.info(
      '阶段耗时[stage=swap-timing] $stage ${sw.elapsedMilliseconds}ms $detail',
      screen: '源管理',
      operation: 'swapTiming',
    );
  }

  /// R76：重启 Node 宿主（单飞合并并发请求）。
  Future<bool> _restartHost(String reason) {
    final pending = _restartFuture;
    if (pending != null) return pending;
    late final Future<bool> fut;
    fut = _restartHostInternal(reason).whenComplete(() {
      if (identical(_restartFuture, fut)) _restartFuture = null;
    });
    _restartFuture = fut;
    return fut;
  }

  Future<bool> _restartHostInternal(String reason) async {
    // R79：死闩已置——同进程重启已证无效，不再重复
    // engineStart + 长等。只做一次 500ms /ping 复检：
    // 宿主若其实还活着（探活假阴性）或迟到起来，复检
    // 通过即解闩、按已启动继续；不通立即失败（总等待
    // ≤500ms，被拒时近乎即时），文案由调用方透出
    // hostDeadMessage。
    if (_hostDeadLatched) {
      final sw = Stopwatch()..start();
      final alive =
          await _host.pingOnce(timeout: const Duration(milliseconds: 500));
      if (alive) {
        _hostDeadLatched = false;
        _started = true;
        AppLogger.instance.info(
          'Node 宿主复检通过、死闩解除[stage=node-host-latch-clear] '
          'reason=$reason',
          screen: '源管理',
          operation: 'hostHeal',
        );
      } else {
        AppLogger.instance.warn(
          'Node 宿主已死闩锁中[stage=node-host-dead-latch] '
          'reason=$reason，快速失败，$hostDeadMessage',
          screen: '源管理',
          operation: 'hostHeal',
        );
      }
      _logStageMs('host-restart-latched', sw, 'reason=$reason ok=$alive');
      return alive;
    }
    final sw = Stopwatch()..start();
    _started = false;
    _activeWorkerAlive = false;
    _host.clearWorkers();
    _restartCount++;
    AppLogger.instance.warn(
      'Node 宿主重启开始[stage=node-host-restart] reason=$reason '
      'attempt=$_restartCount port=${AppConfig.controlPort}',
      screen: '源管理',
      operation: 'hostHeal',
    );
    if (_tmpDir.isEmpty || _hostJsPath.isEmpty) {
      AppLogger.instance.error(
        'Node 宿主重启失败[stage=node-host-restart-fail] 启动参数未留存',
        screen: '源管理',
        operation: 'hostHeal',
      );
      return false;
    }
    if (_token.isEmpty) _token = _makeToken();
    _host.token = _token;
    final ok = await _bridge.engineStart(
      controlPort: AppConfig.controlPort,
      token: _token,
      tmpDir: _tmpDir,
      hostJsPath: _hostJsPath,
    );
    if (!ok) {
      AppLogger.instance.error(
        'Node 宿主重启失败[stage=node-host-restart-fail] engineStart 未受理',
        screen: '源管理',
        operation: 'hostHeal',
      );
      return false;
    }
    // R79：重启等待从 10s 压到 2.5s（间隔 200ms）——
    // 原生侧 node_start 已受理即跳过二次 dlopen，同进程
    // 重启若有效，宿主 listen 是毫秒级的事；2.5s 不通
    // 即引擎已退出、重启无效，再等只是转圈。首启仍用
    // 10s（dlopen + 引擎冷启 legitimately 慢）。
    final alive = await _host.ping(
      totalTimeout: const Duration(milliseconds: 2500),
      interval: const Duration(milliseconds: 200),
    );
    _started = alive;
    if (alive) {
      _hostDeadLatched = false;
      AppLogger.instance.info(
        'Node 宿主重启成功[stage=node-host-restart-ok] attempt=$_restartCount',
        screen: '源管理',
        operation: 'hostHeal',
      );
    } else {
      // NodeMobile 官方注明引擎退出后同进程重启不受支持；若
      // node_start 已返回，这里 /ping 仍不通即属该情形，只能
      // 请用户完全关闭 App 重开——文案与日志都如实说明。
      // R79：置死闩，之后每次换源只做 500ms 复检快速失败。
      _hostDeadLatched = true;
      AppLogger.instance.error(
        'Node 宿主重启后 /ping 仍不通[stage=node-host-restart-fail] '
        'attempt=$_restartCount（引擎可能已退出，同进程重启不受支持）'
        '，$hostDeadMessage',
        screen: '源管理',
        operation: 'hostHeal',
      );
    }
    _logStageMs('host-restart', sw, 'reason=$reason ok=$alive');
    return alive;
  }

  /// R76：/load 自愈包装。连接被拒（宿主已死）→ /ping 确认 →
  /// 重启宿主 → 重试一次 /load；源自身 /load 500 不触发重启
  /// （那是源的问题，重启宿主无用且会误杀当前源）。
  /// 只能在串行链内或无并发换源时调用（换源/额外 Worker 部署
  /// 都满足）；重启本身单飞。
  Future<Result<int>> _loadWithHeal(
    String id,
    String dir, {
    required String context,
  }) async {
    var loaded = await _host.load(id, dir);
    if (!loaded.isFail || !_host.lastLoadHostDown) return loaded;
    final firstError = loaded.error ?? 'load fail';
    AppLogger.instance.warn(
      '/load 连接被拒[stage=node-host-load-refused] context=$context '
      'id=$id error=$firstError',
      screen: '源管理',
      operation: 'hostHeal',
    );
    // /ping 还通说明只是瞬时抖动（控制口在、单请求被重置），
    // 不重启宿主，直接重试一次。
    if (await _host.pingOnce(timeout: const Duration(milliseconds: 600))) {
      loaded = await _host.load(id, dir);
      AppLogger.instance.info(
        '/load 瞬时失败重试[stage=node-host-retry] context=$context '
        'ok=${!loaded.isFail} port=${loaded.valueOr(0)} '
        'error=${loaded.error ?? ''}',
        screen: '源管理',
        operation: 'hostHeal',
      );
      return loaded;
    }
    final restarted = await _restartHost('load-refused:$context');
    if (!restarted) {
      // R79：文案与死闩路径统一，用户一眼知道要杀 App 重开，
      // 不再反复点换源重试。
      return Result<int>.fail(
        '$hostDeadMessage（原始错误：$firstError）',
      );
    }
    loaded = await _host.load(id, dir);
    AppLogger.instance.info(
      '宿主重启后 /load 重试[stage=node-host-retry] context=$context '
      'ok=${!loaded.isFail} port=${loaded.valueOr(0)} '
      'error=${loaded.error ?? ''}',
      screen: '源管理',
      operation: 'hostHeal',
    );
    if (loaded.isFail && _host.lastLoadHostDown) {
      _hostDeadLatched = true;
      return Result<int>.fail(
        '$hostDeadMessage（原始错误：${loaded.error}）',
      );
    }
    return loaded;
  }

  /// R76：业务路径自愈（搜索/详情/播放解析等连接被拒时调用）：
  /// 重启宿主并用留存字节重载当前 active 源，更新 activePort
  /// 后发快照，调用方重试一次原请求。排入换源串行链，与换源
  /// 事务互斥；宿主与 Worker 都活着时快速返回 true 不做事。
  /// R173：业务自愈单飞 + 死闩节流。2026-12-28 日志实证：
  /// 引擎闲置死后全局搜索 64 站并发连接被拒，每站各排一个
  /// 自愈进串行链，逐个打「自愈开始/闩锁中/swapTiming」三条
  /// 日志（18:21 一分钟 486 条 hostHeal），搜索也要等串行链
  /// 逐个排空。现并发自愈合并为同一个 Future；死闩已置时
  /// 10 秒内直接返回 false 不排队不打日志，满 10 秒才放行
  /// 一次复检（宿主迟到活过来时仍可解闩重载）。
  Future<bool>? _healFuture;
  DateTime? _lastLatchedHealAt;

  Future<bool> healActiveWorker({required String reason}) {
    final pending = _healFuture;
    if (pending != null) return pending;
    if (_hostDeadLatched) {
      final now = DateTime.now();
      final last = _lastLatchedHealAt;
      if (last != null && now.difference(last).inSeconds < 10) {
        return Future<bool>.value(false);
      }
      _lastLatchedHealAt = now;
    }
    late final Future<bool> fut;
    fut = _enqueueSerial<bool>(() => _healActiveWorkerInternal(reason))
        .whenComplete(() {
      if (identical(_healFuture, fut)) _healFuture = null;
    });
    _healFuture = fut;
    return fut;
  }

  Future<bool> _healActiveWorkerInternal(String reason) async {
    if (_activeId.isEmpty) return false;
    if (!_started && _hostJsPath.isEmpty) return false;
    if (_started &&
        _activeWorkerAlive &&
        await _host.pingOnce(timeout: const Duration(milliseconds: 800))) {
      return true;
    }
    AppLogger.instance.warn(
      'active Worker 自愈开始[stage=node-host-heal] reason=$reason '
      'activeId=$_activeId oldPort=$_activePort',
      screen: '源管理',
      operation: 'hostHeal',
    );
    if (!await _restartHost('heal-active:$reason')) return false;
    final bytes = _activeBytes;
    if (bytes == null) {
      AppLogger.instance.error(
        'active Worker 自愈失败[stage=node-host-heal-fail] '
        '无留存源字节，请手动重新换源',
        screen: '源管理',
        operation: 'hostHeal',
      );
      return false;
    }
    final dir = await _bridge.deploySource(
      _activeId,
      bytes,
      configBytes: _activeConfigBytes,
      tmpDir: _tmpDir,
    );
    if (dir == null || dir.isEmpty) {
      AppLogger.instance.error(
        'active Worker 自愈失败[stage=node-host-heal-fail] deploy 失败',
        screen: '源管理',
        operation: 'hostHeal',
      );
      return false;
    }
    final loaded = await _host.load(_activeId, dir);
    if (loaded.isFail) {
      AppLogger.instance.error(
        'active Worker 自愈失败[stage=node-host-heal-fail] '
        '重载 /load 失败：${loaded.error}',
        screen: '源管理',
        operation: 'hostHeal',
      );
      return false;
    }
    final newPort = loaded.valueOr(0);
    final diagnosis = await _probe.configReady(newPort);
    if (!diagnosis.ready) {
      await _host.unload(_activeId);
      AppLogger.instance.error(
        'active Worker 自愈失败[stage=node-host-heal-fail] '
        '重载验活失败 port=$newPort ${diagnosis.logDetail}',
        screen: '源管理',
        operation: 'hostHeal',
      );
      return false;
    }
    _activePort = newPort;
    if (diagnosis.sites.isNotEmpty) {
      _sites = diagnosis.sites.map(Site.fromJson).toList(growable: false);
      _liveExtract = diagnosis.liveExtract;
    }
    _activeWorkerAlive = true;
    _generation++;
    _changed.add(SourceSnapshot(
      activeId: _activeId,
      activePort: _activePort,
      sites: _sites,
      generation: _generation,
      liveExtract: _liveExtract,
    ));
    unawaited(_probe.detectConfigPath(newPort));
    AppLogger.instance.info(
      'active Worker 自愈成功[stage=node-host-heal-ok] '
      'activeId=$_activeId port=$newPort sites=${_sites.length}',
      screen: '源管理',
      operation: 'hostHeal',
    );
    return true;
  }

  /// 首次加载（无旧源）：deploy → /load → 验活 → 提交。
  Future<SwapResult> loadFirst(String id, Uint8List bytes,
      {Uint8List? configBytes, void Function(String)? onProgress}) {
    return _enqueueSwap(
      () => _swapInternal(id, bytes,
          configBytes: configBytes, isFirst: true, onProgress: onProgress),
    );
  }

  /// 换源：先启新验活，后 unload 旧；失败保留旧源。串行执行（B5）。
  /// R79：[onProgress] 回报阶段文案（部署/启动/拉取站点），
  /// UI 转圈旁显示，用户能看出卡在哪一步而非干等。
  Future<SwapResult> swap(String id, Uint8List bytes,
      {Uint8List? configBytes, void Function(String)? onProgress}) {
    return _enqueueSwap(
      () => _swapInternal(id, bytes,
          configBytes: configBytes, isFirst: false, onProgress: onProgress),
    );
  }

  Future<SwapResult> _swapInternal(
    String id,
    Uint8List bytes, {
    Uint8List? configBytes,
    required bool isFirst,
    void Function(String)? onProgress,
  }) async {
    final totalSw = Stopwatch()..start();
    final oldId = _activeId;
    // 同一 id 重复 /load 宿主直接返回已有 ready（cat_host.js:42-43），
    // 这里视为幂等成功，不再重复部署。
    // R30：no-op 成功也要重发快照。此前 PY 登记流程只改 Store 不改
    // 本管理器：用户先启 PY 源、再点回这个 JS 源时，旧版 no-op 直接
    // 返回 ok 却不发 onSourceChanged，Store 里仍是 PY 的单站点清单，
    // 与订阅侧「当前使用」标记分叉。重发快照让 Store 回同步到本
    // 管理器持有的真实站点清单。
    // R76：no-op 前提是 active Worker 确认活着。宿主死过/
    // 重启过时 _activePort 是死端口，必须走完整 deploy/load
    // 重载同一源，不能重发快照假装成功。
    if (!isFirst && id == oldId && _activePort > 0 && !_activeWorkerAlive) {
      AppLogger.instance.warn(
        '换源同源重载[stage=node-host-reload-same] id=$id '
        'active Worker 已失效，走完整 /load',
        screen: '源管理', operation: 'swap',
      );
    }
    if (!isFirst && id == oldId && _activePort > 0 && _activeWorkerAlive) {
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
    // R79：每阶段回报文案 + 记耗时 ms（stage=swap-timing）。
    onProgress?.call('部署源文件…');
    var stageSw = Stopwatch()..start();
    final dir = await _bridge.deploySource(
      id,
      bytes,
      configBytes: configBytes,
      tmpDir: _tmpDir,
    );
    _logStageMs('swap-deploy', stageSw, 'id=$id ok=${dir != null}');
    if (dir == null || dir.isEmpty) {
      AppLogger.instance.error('换源失败[deploy]: deploySource 未返回目录', screen: '源管理', operation: 'swap');
      return SwapResult(
        ok: false, oldId: oldId, newId: id,
        error: 'deploy: deploySource 失败（原生部署未返回目录）',
      );
    }

    // 2) /load(新)，旧 Worker 此刻仍在服务。
    // R76：走自愈包装——宿主已死（连接被拒）时重启宿主后
    // 重试一次，不再三次手动换源三次被拒。
    onProgress?.call('启动源服务…');
    stageSw = Stopwatch()..start();
    final loaded = await _loadWithHeal(id, dir, context: 'swap');
    _logStageMs('swap-load', stageSw, 'id=$id ok=${!loaded.isFail}');
    if (loaded.isFail) {
      // R156：load 失败（含 Dart 侧超时）必须清掉宿主里这个
      // id 的残留 Worker。旧版直接返回，宿主 sources 里还挂着
      // 未完成的 ready，用户马上重试同源会拿到同一条挂死的
      // promise 继续等「启动」，看起来像超时叠加。unload 后
      // 重试是全新 Worker。宿主已死时 unload 快速失败不拖延。
      await _host.unload(id, timeout: const Duration(seconds: 2));
      if (id == oldId) _activeWorkerAlive = false;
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
    onProgress?.call('拉取站点清单…');
    stageSw = Stopwatch()..start();
    final diagnosis = await _probe.configReady(newPort);
    _logStageMs('swap-verify', stageSw,
        'id=$id ready=${diagnosis.ready} attempts=${diagnosis.attempts}');
    if (!diagnosis.ready) {
      // 失败分支：unload 新源，保持旧 active，绝不进 SafeMode。
      await _host.unload(id, timeout: const Duration(seconds: 2));
      // R76：同源重载失败时被 unload 的就是 active Worker 本人，
      // 失效标记同步置 false，下次业务/换源走自愈重载。
      if (id == oldId) _activeWorkerAlive = false;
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
      await _host.unload(id, timeout: const Duration(seconds: 2));
      if (id == oldId) _activeWorkerAlive = false;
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
    // R76：留存字节供宿主死亡后自愈重载（只留当前一份）。
    _activeBytes = bytes;
    _activeConfigBytes = configBytes;
    _activeWorkerAlive = true;
    _generation++;

    // R123 换源提速：快照先发（见下 _changed.add），旧源
    // unload/删目录移到快照之后——新源已提交，旧源清理不该
    // 挡住 UI 刷新与「已切换」提示。清理仍 await 在 return
    // 前完成，避免快速换回旧源时删目录与重新部署竞态。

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
    _logStageMs('swap-total', totalSw, '$oldId->$id sites=${_sites.length}');
    // 5) 快照已发后再 unload 旧源（R123，见上）；失败时旧源
    // 一直活着的语义不变（走到这里新源已验活提交）。
    if (!isFirst && oldId.isNotEmpty && oldId != id) {
      final cleanupSw = Stopwatch()..start();
      await _host.unload(oldId, timeout: const Duration(seconds: 2));
      await _bridge.deleteSourceDir(oldId, tmpDir: _tmpDir);
      _logStageMs('swap-cleanup', cleanupSw, 'oldId=$oldId');
    }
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
    // R76：同换源走自愈包装（宿主已死则重启后重试一次）。
    // 注意重启会带走其它额外 Worker 与 active Worker——后者
    // 由 healActiveWorker 在下次业务请求时重载，前者由子集
    // 部署方在下次构成替换时重新部署（见回报扫查清单）。
    final loaded = await _loadWithHeal(id, dir, context: 'extra-worker');
    if (loaded.isFail) {
      AppLogger.instance.error(
        '额外 Worker 启动失败[stage=js-subset-load] id=$id ${loaded.error}',
        screen: '源管理',
        operation: 'deployExtraWorker',
      );
      // R156：同换源，清残留 Worker 防重试拿到挂死 promise。
      await _host.unload(id, timeout: const Duration(seconds: 2));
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

  /// R135：部署一个「独立」Worker（洛雪 LX 音源包装器，
  /// 见 lx_runtime.dart），与 [deployExtraWorker] 同为不触碰
  /// 当前 active 源/站点清单/快照的并行 Worker，区别是带
  /// configBytes（index.config.js，用户脚本原文经它注入）。
  /// 返回业务端口，失败返回 0 并记 stage 日志。前置：引擎
  /// 已 ensureReady（tmpDir 已设、宿主已 listen）。同 id
  /// 重复 load 宿主直接返回已有端口（cat_host.js 幂等），
  /// 调用方更新脚本时须先 [unloadStandalone] 再重新部署，
  /// 否则跑的还是旧脚本。
  Future<int> loadStandalone(
    String id,
    Uint8List bytes, {
    Uint8List? configBytes,
  }) async {
    if (_tmpDir.isEmpty) {
      AppLogger.instance.error(
        '独立 Worker 部署失败[stage=lx-import] id=$id 引擎未就绪',
        screen: '源管理',
        operation: 'loadStandalone',
      );
      return 0;
    }
    final dir = await _bridge.deploySource(
      id,
      bytes,
      configBytes: configBytes,
      tmpDir: _tmpDir,
    );
    if (dir == null || dir.isEmpty) {
      AppLogger.instance.error(
        '独立 Worker 部署失败[stage=lx-import] id=$id '
        'deploySource 未返回目录',
        screen: '源管理',
        operation: 'loadStandalone',
      );
      return 0;
    }
    // 同换源走自愈包装（宿主已死则重启后重试一次；重启会
    // 带走 active Worker 与其它独立 Worker，前者由
    // healActiveWorker 在下次业务请求时重载，后者由 LX
    // 运行时在调用失败时重载重试一次）。
    final loaded = await _loadWithHeal(id, dir, context: 'lx-standalone');
    if (loaded.isFail) {
      AppLogger.instance.error(
        '独立 Worker 启动失败[stage=lx-import] id=$id ${loaded.error}',
        screen: '源管理',
        operation: 'loadStandalone',
      );
      await _bridge.deleteSourceDir(id, tmpDir: _tmpDir);
      return 0;
    }
    final port = loaded.valueOr(0);
    AppLogger.instance.info(
      '独立 Worker 已部署[stage=lx-import] id=$id port=$port',
      screen: '源管理',
      operation: 'loadStandalone',
    );
    return port;
  }

  /// R135：卸载独立 Worker 并清理部署目录（LX 音源删除/
  /// 更新脚本时调用；卸载失败只记日志不阻塞）。
  Future<void> unloadStandalone(String id) async {
    final ok = await _host.unload(id);
    if (_tmpDir.isNotEmpty) {
      await _bridge.deleteSourceDir(id, tmpDir: _tmpDir);
    }
    AppLogger.instance.info(
      '独立 Worker 已卸载[stage=lx-import] id=$id ok=$ok',
      screen: '源管理',
      operation: 'unloadStandalone',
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
