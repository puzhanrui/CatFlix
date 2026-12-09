import 'package:flutter/services.dart';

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

  /// R46：AirPlay 路由选择器通道（原生 CatAirPlayPlugin，
  /// AVRoutePickerView）。通道名与 orientation 等插件同前缀。
  static const MethodChannel _airPlayChannel =
      MethodChannel('com.catflix.catflix/airplay');

  /// 弹出系统 AirPlay 路由选择器（附近 Apple TV 等设备列表）。
  ///
  /// 返回 true 表示选择器已成功触发弹出（不表示用户已选定
  /// 设备）；无可用窗口/原生插件未注册/任何通道异常都返回
  /// false，不抛异常，调用方 toast 如实提示即可。
  ///
  /// 内核边界（调用方负责提示，本方法不感知内核）：AVPlayer
  /// 内核选定路由后画面+声音投到接收端；MPV 内核画面走纹理
  /// 渲染，AirPlay 只能路由音频，投画面须先切 AVPlayer。
  /// 流边界：接收端可能自己拉流，127.0.0.1 本地代理地址对它
  /// 不可达、httpHeaders 也不随投屏传递，代理流/靠请求头放行
  /// 的直连流可能投屏失败或回落镜像（详见 CatAirPlayPlugin）。
  Future<bool> showAirPlayPicker() async {
    try {
      return await _airPlayChannel.invokeMethod<bool>('showRoutePicker') ??
          false;
    } catch (_) {
      return false;
    }
  }
}
