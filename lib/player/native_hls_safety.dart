import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import 'media_kit_controller.dart';

/// MPV 失败看门狗（Q2 工程细节 3，R41 改写、R42 分阶段、R44 时序修正）：
/// MPV error 或长时间无首帧 → 报告失败，由 PlayerSession 的有界恢复
/// 梯子决定下一步（重试代理/重新解析/直连/另一内核），不再直接
/// finalize 或只切一次内核。
///
/// 预算：基础 [AppConfig.playFirstFrameTimeout]（12s）；期间只要有
/// 活动信号（拿到 duration / 进入 buffering / playing），总截止延长
/// 到基础 + [AppConfig.playFirstFrameActivityExtension]（20s）。
/// R44：截止点以 kernel-open 时刻为基准——调用方在真正 open 之前
/// 就 watch 并传入 startedAt，stop/prepare/open 本身的耗时都计入
/// 预算，不再出现「open 挂 12s + 看门狗再等 12s」的双倍黑屏；
/// watch 启动时补查 controller 当前 buffering/duration，活动信号
/// 若在订阅前已到达也不会漏掉延长。计划预算与实际 elapsed 都记
/// stage 日志，失败原因带 pos/duration/buffering 快照。
class NativeHlsSafety {
  NativeHlsSafety({required this.controller});

  final MediaKitController controller;

  Timer? _watchdog;
  bool _reported = false;
  bool _extended = false;

  StreamSubscription<String>? _errorSub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<void>? _activitySub;

  /// 启动看门狗：无首帧且无活动则报告失败；有活动延长一次。
  /// 重复调用先取消旧订阅（恢复梯子每次尝试重新 watch，
  /// 旧订阅不取消会双重触发）。[startedAt] 是 kernel-open 时刻，
  /// 缺省取 watch 调用时刻。
  void watch({
    required void Function(String reason, Duration pos) onFailure,
    required VoidCallback onFirstFrame,
    Duration startAt = Duration.zero,
    DateTime? startedAt,
    Duration? baseBudget,
    Duration? activityExtension,
  }) {
    _watchdog?.cancel();
    _errorSub?.cancel();
    _posSub?.cancel();
    _activitySub?.cancel();
    _reported = false;
    _extended = false;
    var gotFrame = false;
    final openStartedAt = startedAt ?? DateTime.now();
    // R123：本机引擎慢流由调用方传入放宽预算，缺省普通预算。
    final base = baseBudget ?? AppConfig.playFirstFrameTimeout;
    final extendedTotal =
        base + (activityExtension ?? AppConfig.playFirstFrameActivityExtension);

    AppLogger.instance.info(
        '[stage=mpv-watchdog-plan] base=${base.inSeconds}s '
        'extendedTotal=${extendedTotal.inSeconds}s '
        'elapsedAtArm=${DateTime.now().difference(openStartedAt).inMilliseconds}ms',
        screen: '播放',
        operation: 'mpv-watchdog');

    void arm(Duration totalBudget) {
      _watchdog?.cancel();
      final deadline = openStartedAt.add(totalBudget);
      final remaining = deadline.difference(DateTime.now());
      _watchdog = Timer(remaining.isNegative ? Duration.zero : remaining, () {
        if (gotFrame || _reported) return;
        final elapsedMs =
            DateTime.now().difference(openStartedAt).inMilliseconds;
        _report(
            '[stage=mpv-first-frame-timeout] planned=${totalBudget.inSeconds}s '
            'elapsed=${elapsedMs}ms 无首帧 '
            'pos=${controller.lastPosition.inMilliseconds}ms '
            'duration=${controller.lastDuration.inMilliseconds}ms '
            'buffering=${controller.buffering} '
            'playing=${controller.isPlaying}',
            onFailure);
      });
    }

    void onActivity() {
      if (gotFrame || _reported || _extended) return;
      _extended = true;
      AppLogger.instance.info(
          '[stage=mpv-watchdog-extend] 已有活动信号，首帧总预算延长到 '
          '${extendedTotal.inSeconds}s '
          'elapsed=${DateTime.now().difference(openStartedAt).inMilliseconds}ms',
          screen: '播放',
          operation: 'mpv-watchdog');
      // 延长的是总截止时间，不是活动到达后再加 8s；活动来得早时
      // 也不能把截止点缩到基础预算之前（arm 按总预算算 remaining）。
      arm(extendedTotal);
    }

    _posSub = controller.position.listen((pos) {
      // 续播位置本身不算首帧：必须相对 startAt 真实推进。
      if (pos > startAt + const Duration(milliseconds: 500) && !gotFrame) {
        gotFrame = true;
        _watchdog?.cancel();
        onFirstFrame();
      }
    });

    _activitySub = controller.activity.listen((_) => onActivity());

    _errorSub = controller.errors.listen((msg) {
      if (!_reported) _report('[stage=mpv-error] $msg', onFailure);
    });

    arm(base);
    // R44 补查：订阅前已到达的活动信号（duration 已回/正在缓冲）
    // 不会再从流里重发，启动时直接读 controller 快照补一次延长。
    // controller.stop()/open() 已清掉上一集的 duration/buffering，
    // 这里读到的只可能是本集的信号。
    if (controller.buffering || controller.lastDuration > Duration.zero) {
      onActivity();
    }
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
