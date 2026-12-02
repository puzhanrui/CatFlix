import 'dart:convert';

/// Python 引擎契约预留（Q3：首版随包、阶段 C 启用运行时）。
///
/// 契约来自 main.py:59-88（op 表）与 runner.py:151-216（method 表）。
/// 本类首版只定义协议与 JSON 编组，不启动 Python 解释器；运行时由阶段 C 的
/// serious_python / dart_bridge 插件接管（MethodChannel: com.catflix.catflix/python）。
class PythonBridge {
  PythonBridge();

  /// dart_bridge JSON op（main.py）。
  static const String opPing = 'ping';
  static const String opCall = 'call';
  static const String opProxy = 'proxy';
  static const String opPort = 'port';
  static const String opNetProxy = 'netProxy';
  static const String opRelease = 'release';

  /// runner.call 支持的 method（runner.py:151-216）。
  static const Set<String> methods = <String>{
    'home', 'homeVideo', 'category', 'detail', 'search', 'player', 'live',
    'download', 'isVideoFormat', 'manualVideoCheck', 'getName', 'getDependence', 'action', 'init',
  };

  bool _enabled = false;
  bool get enabled => _enabled;
  set enabled(bool value) => _enabled = value;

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

  /// 首版占位：运行时未启用时返回 null，调用方须走 Node 猫源路径。
  /// 阶段 C 在此接 MethodChannel('com.catflix.catflix/python').invokeMethod。
  Future<Map<String, dynamic>?> call(Map<String, dynamic> request) async {
    if (!_enabled) return null;
    return null;
  }
}
