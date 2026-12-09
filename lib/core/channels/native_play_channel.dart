import '../channels/cat_bridge.dart';

/// 原生播放通道（T05）：prepare() / openNativeFallback() / 进度上报。
/// 厚封装 CatBridge 的 play channel，加入日志与降级策略，供播放器层调用。
class NativePlayChannel {
  NativePlayChannel({CatBridge? bridge}) : _bridge = bridge ?? CatBridge.instance;

  final CatBridge _bridge;

  /// Swift 安全链前置：把 m3u8/分片/AES KEY 改写成 127.0.0.1 本地 http。
  /// [forceDirect] 时不代理、原样直连（结果 transport/reason 可观测）。
  Future<PreparedPlay> prepare(
    String url,
    Map<String, String> headers, {
    bool forceDirect = false,
  }) async {
    final result = await _bridge.prepare(url, headers, forceDirect: forceDirect);
    return result;
  }

  /// MPV 失败 → Swift AVPlayer + SecureHLSLoader（trust-all 代理）。
  Future<bool> openNativeFallback(
    String url,
    Map<String, String> headers, {
    required Duration position,
  }) async {
    final ok = await _bridge.openNativeFallback(url, headers, position.inSeconds);
    return ok;
  }

  /// 更新代理 header 快照（二次解析换线路时）。
  Future<void> updateHeaders(Map<String, String> headers) =>
      _bridge.setPlaybackHeaders(headers);
}
