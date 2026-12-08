import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;

import '../core/logging/app_logger.dart';
import 'media_kit_controller.dart';

/// MPV 失败看门狗（Q2 工程细节 3，R41 改写）：MPV error 或 5s 无首帧
/// → 报告失败，由 PlayerPage 按设置决定是否切换到 AVPlayer。
///
/// R41 之前这里还负责「回退 Swift AVPlayer」（fallbackToNative →
/// NativePlayChannel.openNativeFallback），但 Swift 侧只是占位
/// （CatHLSProxyPlugin 明确写着「阶段 A 占位……当前返回 false」），
/// 所谓回退只有一张静态图、并无 AVPlayer 在播。R41 用真正的
/// video_player/AVPlayer 内核替代了这条假回退链（见 player_page.dart
/// 的 _handleKernelFailure），本类只剩纯看门狗；Swift 占位方法与
/// NativePlayChannel.openNativeFallback 现已无调用方，留待后续清理。
/// 配置开关 playEngine=native 的旧注随之失效（见 PlaySettings）。
class NativeHlsSafety {
  NativeHlsSafety({required this.controller});

  final MediaKitController controller;

  static const Duration _firstFrameWatchdog = Duration(seconds: 5);
  Timer? _watchdog;
  bool _reported = false;

  StreamSubscription<String>? _errorSub;
  StreamSubscription<Duration>? _posSub;

  /// 启动看门狗：5s 内无 position 推进或收到 error 则报告失败。
  /// 重复调用先取消旧订阅（R41：内核切换回 MPV 时会重新 watch，
  /// 旧订阅不取消会双重触发）。
  void watch({
    required void Function(String reason, Duration pos) onFailure,
    required VoidCallback onFirstFrame,
  }) {
    _watchdog?.cancel();
    _errorSub?.cancel();
    _posSub?.cancel();
    _reported = false;
    var gotFrame = false;

    _posSub = controller.position.listen((pos) {
      if (pos > Duration.zero && !gotFrame) {
        gotFrame = true;
        _watchdog?.cancel();
        onFirstFrame();
      }
    });

    _errorSub = controller.errors.listen((msg) {
      if (!_reported) _report(msg, onFailure);
    });

    _watchdog = Timer(_firstFrameWatchdog, () {
      if (!gotFrame && !_reported) {
        _report('5s 无首帧', onFailure);
      }
    });
  }

  void _report(String reason, void Function(String, Duration) onFailure) {
    _reported = true;
    _watchdog?.cancel();
    AppLogger.instance.warn('MPV 播放失败: $reason',
        screen: '播放', operation: 'mpv-watchdog');
    onFailure(reason, controller.lastPosition);
  }

  void dispose() {
    _watchdog?.cancel();
    _errorSub?.cancel();
    _posSub?.cancel();
  }
}
