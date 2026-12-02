import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;

import '../core/channels/native_play_channel.dart';
import '../core/logging/app_logger.dart';
import 'media_kit_controller.dart';

/// MPV 失败回退策略（Q2 工程细节 3）：MPV error 或 5s 无首帧 → Swift AVPlayer。
/// 用户无感，记日志；极端情况可全局走原生链（配置开关 playEngine=native）。
class NativeHlsSafety {
  NativeHlsSafety({required this.controller, NativePlayChannel? native})
      : _native = native ?? NativePlayChannel();

  final MediaKitController controller;
  final NativePlayChannel _native;

  static const Duration _firstFrameWatchdog = Duration(seconds: 5);
  Timer? _watchdog;
  bool _fallenBack = false;

  StreamSubscription<String>? _errorSub;
  StreamSubscription<Duration>? _posSub;

  /// 启动看门狗：5s 内无 position 推进或收到 error 则回退。
  void watch({
    required Function(bool ok, Duration pos) onFallbackResult,
    required VoidCallback onFirstFrame,
  }) {
    _fallenBack = false;
    var gotFrame = false;

    _posSub = controller.position.listen((pos) {
      if (pos > Duration.zero && !gotFrame) {
        gotFrame = true;
        _watchdog?.cancel();
        onFirstFrame();
      }
    });

    _errorSub = controller.errors.listen((msg) {
      if (!_fallenBack) _fallback(msg, onFallbackResult);
    });

    _watchdog = Timer(_firstFrameWatchdog, () {
      if (!gotFrame && !_fallenBack) {
        _fallback('5s 无首帧', onFallbackResult);
      }
    });
  }

  Future<void> _fallback(String reason, Function(bool ok, Duration pos) onResult) async {
    _fallenBack = true;
    _watchdog?.cancel();
    AppLogger.instance.warn('MPV 回退原生: $reason', screen: '播放', operation: 'fallback');
    // 具体 url/headers 由 player_page 提供（prepare 结果）；此处只记录策略，
    // 真正 fallback 调用由 player_page 通过 _native.openNativeFallback 触发。
    onResult(false, controller.lastPosition);
  }

  /// 由播放页调用的实际回退（带完整上下文）。
  Future<bool> fallbackToNative(
    String url,
    Map<String, String> headers, {
    required Duration position,
  }) async {
    final ok = await _native.openNativeFallback(url, headers, position: position);
    if (ok) {
      AppLogger.instance.info('已切换原生播放', screen: '播放', operation: 'fallback');
    }
    return ok;
  }

  void dispose() {
    _watchdog?.cancel();
    _errorSub?.cancel();
    _posSub?.cancel();
  }
}
