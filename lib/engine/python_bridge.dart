import 'dart:async';
import 'dart:convert';

import '../core/logging/app_logger.dart';
import 'python_runtime.dart';

/// PY 运行时不可用（解释器启动失败/桥始终未就绪时的明确错误，绝不静默吞掉）。
class PythonRuntimeUnavailable implements Exception {
  PythonRuntimeUnavailable(this.message);
  final String message;
  @override
  String toString() => 'PythonRuntimeUnavailable: $message';
}

/// Python 源调用失败（解释器已就绪，但源本身抛错，错误串来自 runner/main.py）。
class PythonCallException implements Exception {
  PythonCallException(this.message);
  final String message;
  @override
  String toString() => 'PythonCallException: $message';
}

/// Python 引擎（Q3：阶段 C / R28 接通 Dart 侧协议 / R29 接通真实运行时）。
///
/// 契约来自随包 main.py（op 表）与 runner.py（method 表）——这两份文件与
/// biecuile 包内 python.bundle/app/ 的同名文件逐字节一致，biecuile 的 iOS
/// 宿主正是用 serious_python（Python.framework 3.13 + dart_bridge）在进程内
/// 跑同一份 main.py，并通过环境变量 BCL_PY_BRIDGE_PORT / BCL_PY_HOME /
/// BCL_PY_STATUS 约定桥端口与工作目录。
///
/// R28 的接法是经 MethodChannel 落到原生 CatPythonPlugin 占位插件（运行时
/// 未接入时回 PY_RUNTIME_UNAVAILABLE）。R29 改为 serious_python 4.x 的
/// 进程内 dart_bridge 直连，不再需要自有原生通道插件：
///   Dart --sp.PythonBridge.send(UTF-8 JSON)--> 进程内 CPython 的 main.py
///   main.py 以 dart_bridge.send_bytes 按 {"id",...} 回帧，
///   本类在 [PythonRuntime.messages] 上按 id 匹配响应。
/// 解释器由 [PythonRuntime] 懒启动（首次 PY 调用才拉起，镜像 Node 引导）。
/// 对外 API 与 R28 完全一致（probe / call / callSpider / setPort /
/// setNetProxy / releaseSpider / encode* / decodeResponse），调用方无感。
class PythonBridge {
  PythonBridge();

  /// R28 时期的 MethodChannel 名（历史记录；R29 起传输已改为进程内
  /// dart_bridge，此通道与 CatPythonPlugin.swift 一并退役）。
  static const String channelName = 'com.catflix.catflix/python';

  /// 全局单例（与 CatBridge.instance 同范式，各页面/客户端共享同一可用性结论）。
  static final PythonBridge instance = PythonBridge();

  /// dart_bridge JSON op（main.py）。
  static const String opPing = 'ping';
  static const String opCall = 'call';
  static const String opProxy = 'proxy';
  static const String opPort = 'port';
  static const String opNetProxy = 'netProxy';
  static const String opRelease = 'release';

  /// R75：服务型 PY 直播源启停/状态（runner.service_*）。
  static const String opSvcStart = 'svcStart';
  static const String opSvcStop = 'svcStop';
  static const String opSvcStatus = 'svcStatus';
  static const String opSvcLogs = 'svcLogs';

  /// runner.call 支持的 method（runner.py method 表）。
  static const Set<String> methods = <String>{
    'home', 'homeVideo', 'category', 'detail', 'search', 'player', 'live',
    'download', 'isVideoFormat', 'manualVideoCheck', 'getName', 'getDependence', 'action', 'init',
  };

  /// 单次桥调用超时：PY 源 init 常要联网，给比 Node 业务更宽的上限。
  /// 该上限同时覆盖「等解释器就绪可发送」与「等响应」两段。
  static const Duration callTimeout = Duration(seconds: 20);

  bool? _available;
  String _version = '';
  int _seq = 0;
  String _lastProbeDetail = '';

  /// 最近一次 probe 失败的分阶段详情（send 恒 false / 发出无回帧 /
  /// 状态文件内容），供激活层拼进用户可见错误，R51 起不再丢弃。
  String get lastProbeDetail => _lastProbeDetail;

  /// R51：messages 改单次长驻订阅 + 按 id 分发。官方文档未声明该流
  /// 是否 broadcast，旧版每次调用 listen+cancel 在单订阅流上第二次
  /// listen 会抛 StateError；长驻订阅两种流都安全。
  final Map<String, Completer<String>> _pending =
      <String, Completer<String>>{};
  bool _listening = false;

  void _ensureListening() {
    if (_listening) return;
    _listening = true;
    // R52：监听建立时记录 bridge.port，与 main.py 状态文件 port 对照。
    AppLogger.instance.info(
      'PY bridge messages 监听已建立[stage=python-probe] '
      'bridge port=${PythonRuntime.instance.port}',
      screen: '源管理',
      operation: 'pythonBridge',
    );
    PythonRuntime.instance.messages.listen((data) {
      try {
        final text = utf8.decode(data);
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          final completer = _pending.remove((decoded['id'] ?? '').toString());
          if (completer != null && !completer.isCompleted) {
            completer.complete(text);
          }
        }
      } catch (_) {
        // 非 JSON 帧忽略：本桥只承载 main.py 的 JSON 协议帧。
      }
    });
  }

  /// 运行时是否可用：以最近一次 [probe]/调用的真实结果为准（未知时 false）。
  bool get enabled => _available == true;

  /// probe 成功时解释器回的 Python 版本串（op=ping 的 result）。
  String get pythonVersion => _version;

  set enabled(bool value) => _available = value;

  /// 编组请求：{"id","op",...}，与 dart_bridge 收发格式一致。
  String encodeRequest({
    required String id,
    required String op,
    Map<String, dynamic> extra = const {},
  }) {
    return jsonEncode(<String, dynamic>{'id': id, 'op': op, ...extra});
  }

  /// method 调用的请求体（op=call）。
  String encodeCall({
    required String id,
    required String key,
    required String path,
    required String method,
    String ext = '',
    List<dynamic> args = const [],
  }) {
    if (!methods.contains(method)) {
      throw ArgumentError('unsupported python method: $method');
    }
    return encodeRequest(id: id, op: opCall, extra: <String, dynamic>{
      'key': key,
      'path': path,
      'ext': ext,
      'method': method,
      'args': jsonEncode(args),
    });
  }

  /// 解析 dart_bridge 响应：{"id","ok","result"|"error"}。
  Map<String, dynamic> decodeResponse(String raw) {
    final decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
  }

  /// 探测运行时：op=ping 成功回 Python 版本串；启动失败/无响应即不可用。
  ///
  /// R29 修正 R28 的一个假阳性：R28 在 _sendRaw 返回 null（运行时不可用）
  /// 时也把 _available 置 true，probe 会误报可用；现 null 明确判不可用。
  Future<bool> probe() async {
    try {
      final result = await _sendRaw(<String, dynamic>{'op': opPing});
      if (result == null) {
        _available = false;
        return enabled;
      }
      _version = result.toString();
      _available = true;
      _lastProbeDetail = '';
      AppLogger.instance.info(
        'PY probe 成功[stage=python-probe] version=$_version',
        screen: '源管理',
        operation: 'pythonBridge',
      );
    } catch (e) {
      _available = false;
      if (_lastProbeDetail.isEmpty) _lastProbeDetail = '$e';
    }
    return enabled;
  }

  /// 发送一条已编组的请求 Map，返回响应 Map（含 result/error 原样）。
  /// 运行时不可用时返回 null（协议层兼容首版签名）；业务层请用 [callSpider]，
  /// 它会把不可用转成明确的 [PythonRuntimeUnavailable]。
  Future<Map<String, dynamic>?> call(Map<String, dynamic> request) async {
    final id = (request['id'] ?? 'cf-${++_seq}').toString();
    final payload = encodeRequest(
      id: id,
      op: (request['op'] ?? opCall).toString(),
      extra: <String, dynamic>{
        for (final e in request.entries)
          if (e.key != 'id' && e.key != 'op') e.key: e.value,
      },
    );
    final raw = await _invoke(payload);
    if (raw == null) return null;
    return decodeResponse(raw);
  }

  /// 蜘蛛调用（op=call）：返回 runner 统一成的 JSON 文本结果。
  ///
  /// 参数编组与 runner.call(key, path, ext, method, args_json) 一一对应：
  /// args 是位置参数数组（如 search=[关键词, quick, 页码]）。
  /// 运行时不可用抛 [PythonRuntimeUnavailable]；源抛错抛 [PythonCallException]。
  Future<String> callSpider({
    required String key,
    required String path,
    required String method,
    String ext = '',
    List<dynamic> args = const [],
    Duration? timeout,
  }) async {
    if (_available == false) {
      throw PythonRuntimeUnavailable(
        'PY 运行时不可用：serious_python 解释器未能就绪（见 R29 说明），.py 源暂时无法调用',
      );
    }
    final id = 'cf-${++_seq}';
    final payload = encodeCall(
      id: id,
      key: key,
      path: path,
      method: method,
      ext: ext,
      args: args,
    );
    final raw = await _invoke(payload, timeout: timeout);
    if (raw == null) {
      _available = false;
      throw PythonRuntimeUnavailable(
        'PY 运行时不可用：serious_python 解释器未能就绪（见 R29 说明），.py 源暂时无法调用',
      );
    }
    final resp = decodeResponse(raw);
    if (resp['ok'] == true) {
      _available = true;
      final result = resp['result'];
      return result is String ? result : jsonEncode(result ?? '');
    }
    throw PythonCallException((resp['error'] ?? 'python call failed').toString());
  }

  /// op=port：把本地 HLS 代理端口同步给 runner（Proxy.port）。
  Future<void> setPort(int port) async {
    await _sendRaw(<String, dynamic>{'op': opPort, 'port': port});
  }

  /// op=netProxy：同步网络代理地址（空串 = 清除）。
  Future<void> setNetProxy(String url) async {
    await _sendRaw(<String, dynamic>{'op': opNetProxy, 'url': url});
  }

  /// op=release：释放某 key 的蜘蛛实例（源 destroy）。
  Future<void> releaseSpider(String key) async {
    await _sendRaw(<String, dynamic>{'op': opRelease, 'key': key});
  }

  /// R75 op=svcStart：在宿主线程里按 __main__ 运行服务型脚本
  /// 原件（argv 注入端口与脚本自带开关，不改源文件）。返回
  /// runner 状态 Map（state/alive/port/captured/error/logTail）。
  /// 宿主侧最长阻塞等捕获 server 实例 8 秒，故超时放宽到 15 秒。
  Future<Map<String, dynamic>> startService({
    required String key,
    required String path,
    required List<String> argv,
  }) async {
    final resp = await call(<String, dynamic>{
      'op': opSvcStart,
      'key': key,
      'path': path,
      'argv': argv,
    }).timeout(const Duration(seconds: 15));
    return _serviceResult(resp, 'svcStart');
  }

  /// R75 op=svcStop：停服（捕获到 server 实例才真停，见
  /// runner.service_stop）；返回 stopped/state/error。
  Future<Map<String, dynamic>> stopService(String key) async {
    final resp = await call(<String, dynamic>{
      'op': opSvcStop,
      'key': key,
    }).timeout(const Duration(seconds: 10));
    return _serviceResult(resp, 'svcStop');
  }

  /// R75 op=svcStatus：服务状态与脚本日志尾（print 捕获）。
  Future<Map<String, dynamic>> serviceStatus(String key) async {
    final resp = await call(<String, dynamic>{
      'op': opSvcStatus,
      'key': key,
    }).timeout(const Duration(seconds: 10));
    return _serviceResult(resp, 'svcStatus');
  }

  /// R94 op=svcLogs：增量取服务脚本日志（since 序号之后）。
  Future<Map<String, dynamic>> serviceLogs(String key,
      {int since = 0}) async {
    final resp = await call(<String, dynamic>{
      'op': opSvcLogs,
      'key': key,
      'since': since,
    }).timeout(const Duration(seconds: 10));
    return _serviceResult(resp, 'svcLogs');
  }

  Map<String, dynamic> _serviceResult(
      Map<String, dynamic>? resp, String op) {
    if (resp == null) {
      throw PythonRuntimeUnavailable('PY 运行时不可用：$op 无响应');
    }
    if (resp['ok'] != true) {
      throw PythonCallException(
          (resp['error'] ?? '$op failed').toString());
    }
    final result = resp['result'];
    return result is Map
        ? Map<String, dynamic>.from(result)
        : <String, dynamic>{};
  }

  Future<dynamic> _sendRaw(Map<String, dynamic> request) async {
    final resp = await call(request);
    if (resp == null) return null;
    if (resp['ok'] == true) return resp['result'];
    throw PythonCallException((resp['error'] ?? 'python op failed').toString());
  }

  /// 桥调用（R29：进程内 dart_bridge 直连）：
  /// 1. 先经 [PythonRuntime.ensureStarted] 懒启动解释器，启动失败返回 null；
  /// 2. 先订阅响应流再发送——bridge 的 send 在解释器未初始化或 main.py
  ///    尚未注册处理器时返回 false（serious_python 文档语义），故在总时限内
  ///    轮询重试发送；始终发不出去视为运行时不可用，返回 null；
  /// 3. 响应按请求 id 在消息流上匹配；发出后超时未回抛 [PythonCallException]，
  ///    与 R28 的超时语义保持一致。
  Future<String?> _invoke(String payload, {Duration? timeout}) async {
    final runtime = PythonRuntime.instance;
    // R52：对齐官方顺序——先建 bridge + listen messages，再 run。
    // 旧版监听在 ensureStarted（即 SeriousPython.run）之后才建；
    // 现在提前到 run 之前，全程同一 bridge 实例、长驻订阅不重建。
    _ensureListening();
    if (!await runtime.ensureStarted()) {
      _lastProbeDetail = '解释器启动失败：${runtime.lastStartError}；'
          '状态文件=${await runtime.readStatus() ?? '不存在（main.py 未启动）'}';
      return null;
    }
    var id = '';
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) id = (decoded['id'] ?? '').toString();
    } catch (_) {
      // payload 由本类 encode* 生成，解析失败只会来自外部直调 call() 的畸形输入。
    }
    final completer = Completer<String>();
    _pending[id] = completer;
    try {
      final bytes = utf8.encode(payload);
      final budget = timeout ?? callTimeout;
      final deadline = DateTime.now().add(budget);
      final sw = Stopwatch()..start();
      var sent = false;
      var attempts = 0;
      var lastStatusLogMs = 0;
      while (!sent && DateTime.now().isBefore(deadline)) {
        attempts++;
        sent = runtime.send(bytes);
        if (!sent) {
          // R51：等待 handler 注册期间每 5 秒记一次状态文件进度，
          // 下次日志能直接看出 main.py 卡在哪一步。
          if (sw.elapsedMilliseconds - lastStatusLogMs >= 5000) {
            lastStatusLogMs = sw.elapsedMilliseconds;
            AppLogger.instance.info(
              'PY 等待 handler 注册[stage=python-probe] '
              'elapsed=${sw.elapsedMilliseconds}ms attempts=$attempts '
              'bridge port=${runtime.port} '
              'status=${await runtime.readStatus() ?? '不存在（main.py 未启动）'}',
              screen: '源管理',
              operation: 'pythonBridge',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      }
      if (!sent) {
        _lastProbeDetail = 'send 恒 false（handler 未注册）'
            'attempts=$attempts elapsed=${sw.elapsedMilliseconds}ms '
            'Dart bridge port=${runtime.port}；'
            '状态文件=${await runtime.readStatus() ?? '不存在（main.py 未启动）'}';
        AppLogger.instance.error(
          'PY 桥发送失败[stage=python-probe] $_lastProbeDetail',
          screen: '源管理',
          operation: 'pythonBridge',
        );
        return null;
      }
      AppLogger.instance.info(
        'PY 桥已发送[stage=python-probe] id=$id attempts=$attempts '
        'elapsed=${sw.elapsedMilliseconds}ms',
        screen: '源管理',
        operation: 'pythonBridge',
      );
      final remaining = deadline.difference(DateTime.now());
      if (remaining.isNegative) {
        _lastProbeDetail = '已发送但预算耗尽未回帧；'
            '状态文件=${await runtime.readStatus() ?? '不存在'}';
        throw PythonCallException('python bridge timeout');
      }
      return await completer.future.timeout(remaining);
    } on TimeoutException {
      _lastProbeDetail = '已发送但无回帧（handler 已注册、响应未达）；'
          '状态文件=${await runtime.readStatus() ?? '不存在'}';
      AppLogger.instance.error(
        'PY 桥响应超时[stage=python-probe] $_lastProbeDetail',
        screen: '源管理',
        operation: 'pythonBridge',
      );
      throw PythonCallException('python bridge timeout');
    } finally {
      _pending.remove(id);
    }
  }
}
