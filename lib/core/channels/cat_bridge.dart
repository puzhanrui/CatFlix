import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

import '../config/app_config.dart';

/// 播放安全链 prepare() 的返回（原生 Swift 改写 m3u8/分片/KEY 为本地 http）。
class PreparedPlay {
  final String url;
  final Map<String, String> headers;
  final bool proxied;

  /// R44：实际传输方式 'proxy' / 'direct'（旧原生不返回时按 proxied 推导）。
  final String transport;

  /// R44：降级/直连原因，如 ok / forceDirect / invalidURL /
  /// unsupportedScheme / proxyNotReady / platformError；空串 = 未知。
  final String reason;

  const PreparedPlay({
    required this.url,
    this.headers = const {},
    this.proxied = false,
    this.transport = 'direct',
    this.reason = '',
  });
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
  final EventChannel _playEvents =
      const EventChannel('${AppConfig.channelPrefix}/playEvents');

  /// R44 代理日志行回调（原生 playEvents 已脱敏：只有 host/状态/字节，
  /// 无 query/cookie/签名串）。
  ///
  /// 不能在本文件直接 import AppLogger：app_logger.dart 已 import
  /// 本文件（转发原生 log），反向 import 成环。故用回调注入，由
  /// main 在 initEventStream 前接线一行：
  /// `CatBridge.instance.onPlayLog = (line) =>
  ///    AppLogger.instance.info(line, screen: '播放', operation: 'proxy');`
  /// 未接线时降级为原生 log 通道落盘（与 AppLogger 同一导出源）+
  /// debugPrint，日志不丢、只是不进 Dart 内存环形缓冲。
  void Function(String line)? onPlayLog;

  StreamSubscription<dynamic>? _eventSub;
  StreamSubscription<dynamic>? _playEventSub;
  final StreamController<Map<dynamic, dynamic>> _events =
      StreamController<Map<dynamic, dynamic>>.broadcast();

  /// 引擎 stdout/status 事件流（L02 引擎诊断）。
  Stream<Map<dynamic, dynamic>> get engineEvents => _events.stream;

  void initEventStream() {
    if (_eventSub == null) {
      _eventSub = _engineEvents
          .receiveBroadcastStream()
          .listen((event) {
            if (event is Map) _events.add(event);
          }, onError: (Object e) {
            // 原生侧未实现 EventChannel 时静默降级，不影响主流程。
          });
    }
    if (_playEventSub == null) {
      _playEventSub = _playEvents
          .receiveBroadcastStream()
          .listen((event) {
            if (event is! String || event.isEmpty) return;
            final sink = onPlayLog;
            if (sink != null) {
              sink(event);
            } else {
              // 未注入 AppLogger 回调：走原生 log 通道（fire-and-forget）。
              debugPrint('[play] $event');
              log('info', event, screen: '播放', operation: 'proxy');
            }
          }, onError: (Object e) {
            // 旧原生无 playEvents 时静默降级，不影响播放。
          });
    }
  }

  void dispose() {
    _eventSub?.cancel();
    _eventSub = null;
    _playEventSub?.cancel();
    _playEventSub = null;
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
      // R79：原生调用加超时上限——旧版 invokeMethod 无
      // 超时，原生侧挂起时换源转圈无上限。start 含 dlopen，
      // 15s 足够；超时按未受理处理，走死闩/快速失败文案。
      final r = await _engine.invokeMethod<bool>('start', <String, dynamic>{
        'controlPort': controlPort,
        'token': token,
        'tmpDir': tmpDir,
        'hostJsPath': hostJsPath,
      }).timeout(const Duration(seconds: 15));
      return r ?? false;
    } on PlatformException catch (_) {
      return false;
    } on TimeoutException {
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
      // R79：同 engineStart，部署写文件加 15s 上限防无限转圈。
      return await _engine.invokeMethod<String>('deploySource', <String, dynamic>{
        'id': id,
        'bytes': bytes,
        'tmpDir': tmpDir,
        if (configBytes != null) 'configBytes': configBytes,
      }).timeout(const Duration(seconds: 15));
    } on PlatformException catch (_) {
      return null;
    } on TimeoutException {
      return null;
    }
  }

  /// engine/deleteSourceDir：unload 后清理目录。
  Future<bool> deleteSourceDir(String id, {required String tmpDir}) async {
    try {
      // R79：删目录在换源成功路径上 await，5s 上限防拖住提示。
      return await _engine.invokeMethod<bool>('deleteSourceDir', {
        'id': id,
        'tmpDir': tmpDir,
      }).timeout(const Duration(seconds: 5)) ?? false;
    } on PlatformException catch (_) {
      return false;
    } on TimeoutException {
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
  ///
  /// [forceDirect] 为 true 时原生不代理，原 URL + headers 返回
  /// proxied=false / transport='direct' / reason='forceDirect'
  /// （直连对照/代理故障绕行用）。任何降级都带 reason，不静默。
  /// [stripAds] 为 true 时原生在 playlist 改写时过滤插播广告
  /// 片段组（R73 续轮设置 → 播放 → 去除 m3u8 插播广告；
  /// 仅点播传 true，直播与 fm 网关不传）。
  Future<PreparedPlay> prepare(
    String url,
    Map<String, String> headers, {
    bool forceDirect = false,
    bool stripAds = false,
  }) async {
    try {
      final r = await _play.invokeMethod<Map<dynamic, dynamic>>('prepare', <String, dynamic>{
        'url': url,
        'headers': headers,
        'forceDirect': forceDirect,
        'stripAds': stripAds,
      });
      if (r == null) {
        return PreparedPlay(
          url: url,
          headers: headers,
          proxied: false,
          transport: 'direct',
          reason: forceDirect ? 'forceDirect' : 'emptyResult',
        );
      }
      final outHeaders = <String, String>{};
      (r['headers'] as Map?)?.forEach((k, v) => outHeaders[k.toString()] = v.toString());
      final proxied = r['proxied'] == true;
      return PreparedPlay(
        url: (r['url'] ?? url).toString(),
        headers: outHeaders.isEmpty ? headers : outHeaders,
        proxied: proxied,
        transport: (r['transport'] ?? (proxied ? 'proxy' : 'direct')).toString(),
        reason: (r['reason'] ?? '').toString(),
      );
    } on PlatformException catch (_) {
      // 原生安全链不可用：降级为真实地址直连，由 MPV httpHeaders 兜底。
      return PreparedPlay(
        url: url,
        headers: headers,
        proxied: false,
        transport: 'direct',
        reason: forceDirect ? 'forceDirect' : 'platformError',
      );
    }
  }

  /// play/proxyResource：R60 fm.res 本地网关。与 [prepare]
  /// 同一原生代理（127.0.0.1 随机端口、token 映射 headers、
  /// Range/重定向/Content-Type/CORS 透传），但不刷新播放
  /// 全局 headers 快照、原生不逐次打日志（调用方采样）。
  /// 失败返回 proxied=false + reason + 原 URL，调用方回退
  /// 直连并点名，不静默。
  Future<PreparedPlay> proxyResource(
    String url,
    Map<String, String> headers,
  ) async {
    try {
      final r = await _play
          .invokeMethod<Map<dynamic, dynamic>>('proxyResource', <String, dynamic>{
        'url': url,
        'headers': headers,
      });
      if (r == null) {
        return PreparedPlay(
          url: url,
          headers: headers,
          proxied: false,
          transport: 'direct',
          reason: 'emptyResult',
        );
      }
      final outHeaders = <String, String>{};
      (r['headers'] as Map?)?.forEach((k, v) => outHeaders[k.toString()] = v.toString());
      final proxied = r['proxied'] == true;
      return PreparedPlay(
        url: (r['url'] ?? url).toString(),
        headers: outHeaders.isEmpty ? headers : outHeaders,
        proxied: proxied,
        transport: (r['transport'] ?? (proxied ? 'proxy' : 'direct')).toString(),
        reason: (r['reason'] ?? '').toString(),
      );
    } on PlatformException catch (_) {
      return PreparedPlay(
        url: url,
        headers: headers,
        proxied: false,
        transport: 'direct',
        reason: 'platformError',
      );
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
