import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../config/app_config.dart';

/// 播放安全链 prepare() 的返回（原生 Swift 改写 m3u8/分片/KEY 为本地 http）。
class PreparedPlay {
  final String url;
  final Map<String, String> headers;
  final bool proxied;

  const PreparedPlay({required this.url, this.headers = const {}, this.proxied = false});
}

/// Dart ↔ 原生 MethodChannel/EventChannel 单例封装（架构 §5.2）。
///
/// Channel 前缀统一 `com.catflix.catflix/`（Bundle ID 命名空间，红线 R3）。
class CatBridge {
  CatBridge._();
  static final CatBridge instance = CatBridge._();

  final MethodChannel _engine =
      const MethodChannel('${AppConfig.channelPrefix}/engine');
  final MethodChannel _play =
      const MethodChannel('${AppConfig.channelPrefix}/play');
  final MethodChannel _log =
      const MethodChannel('${AppConfig.channelPrefix}/log');
  final EventChannel _engineEvents =
      const EventChannel('${AppConfig.channelPrefix}/engineEvents');

  StreamSubscription<dynamic>? _eventSub;
  final StreamController<Map<dynamic, dynamic>> _events =
      StreamController<Map<dynamic, dynamic>>.broadcast();

  /// 引擎 stdout/status 事件流（L02 引擎诊断）。
  Stream<Map<dynamic, dynamic>> get engineEvents => _events.stream;

  void initEventStream() {
    if (_eventSub != null) return;
    _eventSub = _engineEvents
        .receiveBroadcastStream()
        .listen((event) {
          if (event is Map) _events.add(event);
        }, onError: (Object e) {
          // 原生侧未实现 EventChannel 时静默降级，不影响主流程。
        });
  }

  void dispose() {
    _eventSub?.cancel();
    _eventSub = null;
    _events.close();
  }

  /// engine/start：只调一次，原生内部 dlopen + single-flight。
  /// argv = ["node", hostJsPath, controlPort, token, tmpDir]。
  Future<bool> engineStart({
    required int controlPort,
    required String token,
    required String tmpDir,
    required String hostJsPath,
  }) async {
    try {
      final r = await _engine.invokeMethod<bool>('start', <String, dynamic>{
        'controlPort': controlPort,
        'token': token,
        'tmpDir': tmpDir,
        'hostJsPath': hostJsPath,
      });
      return r ?? false;
    } on PlatformException catch (_) {
      return false;
    }
  }

  /// engine/deploySource：字节级搬运到 <tmpDir>/sources/<id>/index.js，不改字节（红线 R2）。
  Future<String?> deploySource(
    String id,
    Uint8List bytes, {
    Uint8List? configBytes,
    required String tmpDir,
  }) async {
    try {
      return await _engine.invokeMethod<String>('deploySource', <String, dynamic>{
        'id': id,
        'bytes': bytes,
        'tmpDir': tmpDir,
        if (configBytes != null) 'configBytes': configBytes,
      });
    } on PlatformException catch (_) {
      return null;
    }
  }

  /// engine/deleteSourceDir：unload 后清理目录。
  Future<bool> deleteSourceDir(String id, {required String tmpDir}) async {
    try {
      return await _engine.invokeMethod<bool>('deleteSourceDir', {
        'id': id,
        'tmpDir': tmpDir,
      }) ?? false;
    } on PlatformException catch (_) {
      return false;
    }
  }

  /// engine/diagnosticLog：聚合 stdout / 引擎状态（L02）。
  Future<String> diagnosticLog() async {
    try {
      return await _engine.invokeMethod<String>('diagnosticLog', <String, dynamic>{}) ?? '';
    } on PlatformException catch (_) {
      return '';
    }
  }

  /// play/prepare：Swift 安全链改写 m3u8/分片/KEY 为 127.0.0.1 本地 http。
  Future<PreparedPlay> prepare(String url, Map<String, String> headers) async {
    try {
      final r = await _play.invokeMethod<Map<dynamic, dynamic>>('prepare', <String, dynamic>{
        'url': url,
        'headers': headers,
      });
      if (r == null) return PreparedPlay(url: url, headers: headers, proxied: false);
      final outHeaders = <String, String>{};
      (r['headers'] as Map?)?.forEach((k, v) => outHeaders[k.toString()] = v.toString());
      return PreparedPlay(
        url: (r['url'] ?? url).toString(),
        headers: outHeaders.isEmpty ? headers : outHeaders,
        proxied: r['proxied'] == true,
      );
    } on PlatformException catch (_) {
      // 原生安全链不可用：降级为真实地址直连，由 MPV httpHeaders 兜底。
      return PreparedPlay(url: url, headers: headers, proxied: false);
    }
  }

  /// play/openNativeFallback：MPV 失败 → Swift AVPlayer + SecureHLSLoader。
  Future<bool> openNativeFallback(String url, Map<String, String> headers, int positionSec) async {
    try {
      return await _play.invokeMethod<bool>('openNativeFallback', <String, dynamic>{
        'url': url,
        'headers': headers,
        'positionSec': positionSec,
      }) ?? false;
    } on PlatformException catch (_) {
      return false;
    }
  }

  /// play/setPlaybackHeaders：更新代理 header 快照。
  Future<bool> setPlaybackHeaders(Map<String, String> headers) async {
    try {
      return await _play.invokeMethod<bool>('setPlaybackHeaders', {'headers': headers}) ?? false;
    } on PlatformException catch (_) {
      return false;
    }
  }

  /// log/log：敏感值调用方先脱敏（L01/L02）。
  Future<void> log(String level, String message, {String screen = '', String operation = ''}) async {
    try {
      await _log.invokeMethod<bool>('log', <String, dynamic>{
        'level': level,
        'screen': screen,
        'operation': operation,
        'message': message,
      });
    } on PlatformException catch (_) {
      // 日志失败不影响主流程。
    }
  }

  Future<String> crashSnapshot() async {
    try {
      return await _log.invokeMethod<String>('crashSnapshot', <String, dynamic>{}) ?? '';
    } on PlatformException catch (_) {
      return '';
    }
  }

  Future<String> exportLog() async {
    try {
      return await _log.invokeMethod<String>('export', <String, dynamic>{}) ?? '';
    } on PlatformException catch (_) {
      return '';
    }
  }
}
