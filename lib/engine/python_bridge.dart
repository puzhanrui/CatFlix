import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

/// PY 运行时不可用（原生 serious_python 尚未接入时的明确错误，绝不静默吞掉）。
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

/// Python 引擎（Q3：阶段 C / R28 接通 Dart 侧）。
///
/// 契约来自随包 main.py（op 表）与 runner.py（method 表）——这两份文件与
/// biecuile 包内 python.bundle/app/ 的同名文件逐字节一致，biecuile 的 iOS
/// 宿主正是用 serious_python（Python.framework 3.13 + dart_bridge）在进程内
/// 跑同一份 main.py，并通过环境变量 BCL_PY_BRIDGE_PORT / BCL_PY_HOME /
/// BCL_PY_STATUS 约定桥端口与工作目录。
///
/// 本类 R28 的接法（与阶段 C 规划一致）：
///   Dart --MethodChannel('com.catflix.catflix/python')--> 原生 CatPythonPlugin
///   原生插件负责启动 serious_python 并把 JSON 请求串送入 dart_bridge 端口，
///   回传 {"id","ok","result"|"error"} JSON 串。
/// 原生运行时未接入时插件回 PY_RUNTIME_UNAVAILABLE 错误，本类据此把
/// [enabled] 置 false 并抛 [PythonRuntimeUnavailable]，调用方给出明确提示，
/// 不再像首版那样静默 return null 让 PY 源「点了没反应」。
class PythonBridge {
  PythonBridge({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(channelName);

  /// 通道名（与 ios/Runner/Plugins/CatPythonPlugin.swift 保持一致）。
  static const String channelName = 'com.catflix.catflix/python';

  /// 全局单例（与 CatBridge.instance 同范式，各页面/客户端共享同一可用性结论）。
  static final PythonBridge instance = PythonBridge();

  final MethodChannel _channel;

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

  /// 探测运行时：op=ping 成功回 Python 版本串；通道缺失/插件报错即不可用。
  Future<bool> probe() async {
    try {
      final result = await _sendRaw(<String, dynamic>{'op': opPing});
      _version = result?.toString() ?? '';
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
  /// 运行时未激活抛 [PythonRuntimeUnavailable]；源抛错抛 [PythonCallException]。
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
        'PY 运行时未激活：原生 serious_python 尚未接入（见 R28 说明），.py 源暂时无法调用',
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
        'PY 运行时未激活：原生 serious_python 尚未接入（见 R28 说明），.py 源暂时无法调用',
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

  /// 通道调用：原生插件未注册（MissingPlugin）或回 PY_RUNTIME_UNAVAILABLE 时
  /// 返回 null 并标记不可用；其余 PlatformException 原样上抛给调用方区分。
  Future<String?> _invoke(String payload, {Duration? timeout}) async {
    try {
      return await _channel
          .invokeMethod<String>('handle', payload)
          .timeout(timeout ?? callTimeout);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      if (e.code == 'PY_RUNTIME_UNAVAILABLE') return null;
      rethrow;
    } on TimeoutException {
      throw PythonCallException('python bridge timeout');
    }
  }
}
