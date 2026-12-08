import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import 'media_kit_controller.dart';

/// MPV 失败看门狗（Q2 工程细节 3，R41 改写、R42 分阶段）：MPV error
/// 或长时间无首帧 → 报告失败，由 PlayerPage 按设置决定是否切换
/// 到 AVPlayer。
///
/// R42 分阶段：本地 HLS 代理要整段下载清单/KEY/分片才回包，加密/
/// 慢 CDN 下旧版 5s 一刀切太短（真机日志 MPV 5s 无首帧、无任何
/// mpv 错误事件）。现基础预算 [AppConfig.playFirstFrameTimeout]
/// （12s）；期间只要有活动信号（拿到 duration / 进入 buffering /
/// playing），说明清单已回、正在拉分片，自动延长一次 8s（总上限
/// 20s）；完全没回音则 12s 报失败。失败原因带 pos/duration/
/// buffering 快照，下次日志能区分卡在哪一层。
class NativeHlsSafety {
  NativeHlsSafety({required this.controller});

  final MediaKitController controller;

  static const Duration _activityExtension = Duration(seconds: 8);
  Timer? _watchdog;
  bool _reported = false;
  bool _extended = false;

  StreamSubscription<String>? _errorSub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<void>? _activitySub;

  /// 启动看门狗：无首帧且无活动则报告失败；有活动延长一次。
  /// 重复调用先取消旧订阅（内核切换回 MPV 时重新 watch，
  /// 旧订阅不取消会双重触发）。
  void watch({
    required void Function(String reason, Duration pos) onFailure,
    required VoidCallback onFirstFrame,
    Duration startAt = Duration.zero,
  }) {
    _watchdog?.cancel();
    _errorSub?.cancel();
    _posSub?.cancel();
    _activitySub?.cancel();
    _reported = false;
    _extended = false;
    var gotFrame = false;
    final startedAt = DateTime.now();

    void arm(Duration budget) {
      _watchdog?.cancel();
      _watchdog = Timer(budget, () {
        if (gotFrame || _reported) return;
        final elapsed = DateTime.now().difference(startedAt).inSeconds;
        _report(
            '[stage=mpv-first-frame-timeout] ${elapsed}s 无首帧 '
            'pos=${controller.lastPosition.inMilliseconds}ms '
            'duration=${controller.lastDuration.inMilliseconds}ms '
            'buffering=${controller.buffering} '
            'playing=${controller.isPlaying}',
            onFailure);
      });
    }

    _posSub = controller.position.listen((pos) {
      // 续播位置本身不算首帧：必须相对 startAt 真实推进。
      if (pos > startAt + const Duration(milliseconds: 500) && !gotFrame) {
        gotFrame = true;
        _watchdog?.cancel();
        onFirstFrame();
      }
    });

    _activitySub = controller.activity.listen((_) {
      if (gotFrame || _reported || _extended) return;
      _extended = true;
      AppLogger.instance.info(
          '[stage=mpv-watchdog-extend] 已有活动信号，首帧总预算延长到 '
          '${AppConfig.playFirstFrameTimeout.inSeconds + _activityExtension.inSeconds}s',
          screen: '播放',
          operation: 'mpv-watchdog');
      // 延长的是总截止时间，不是活动到达后再加 8s；活动来得早时
      // 也不能把截止点缩到基础 12s 之前。
      final deadline = startedAt
          .add(AppConfig.playFirstFrameTimeout + _activityExtension);
      final remaining = deadline.difference(DateTime.now());
      arm(remaining.isNegative ? Duration.zero : remaining);
    });

    _errorSub = controller.errors.listen((msg) {
      if (!_reported) _report('[stage=mpv-error] $msg', onFailure);
    });

    arm(AppConfig.playFirstFrameTimeout);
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
    _activitySub?.cancel();
  }
}
