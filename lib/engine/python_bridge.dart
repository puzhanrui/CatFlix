import 'dart:async';
import 'dart:convert';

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
    } catch (_) {
      _available = false;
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
    if (!await runtime.ensureStarted()) return null;
    var id = '';
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) id = (decoded['id'] ?? '').toString();
    } catch (_) {
      // payload 由本类 encode* 生成，解析失败只会来自外部直调 call() 的畸形输入。
    }
    final completer = Completer<String>();
    final subscription = runtime.messages.listen((data) {
      try {
        final text = utf8.decode(data);
        final decoded = jsonDecode(text);
        if (decoded is Map &&
            (decoded['id'] ?? '').toString() == id &&
            !completer.isCompleted) {
          completer.complete(text);
        }
      } catch (_) {
        // 非 JSON 帧忽略：本桥只承载 main.py 的 JSON 协议帧。
      }
    });
    try {
      final bytes = utf8.encode(payload);
      final deadline = DateTime.now().add(timeout ?? callTimeout);
      var sent = false;
      while (!sent && DateTime.now().isBefore(deadline)) {
        sent = runtime.send(bytes);
        if (!sent) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      }
      if (!sent) return null;
      final remaining = deadline.difference(DateTime.now());
      if (remaining.isNegative) {
        throw PythonCallException('python bridge timeout');
      }
      return await completer.future.timeout(remaining);
    } on TimeoutException {
      throw PythonCallException('python bridge timeout');
    } finally {
      await subscription.cancel();
    }
  }
}
