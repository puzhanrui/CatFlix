/// R70：代理分片 404 熔断计数器（静态枢纽）。
///
/// Swift 代理把每条脱敏日志行经 playEvents 发给 Dart（main.dart
/// 的 CatBridge.onPlayLog 在记 AppLogger 之前先调
/// [noteProxyLine]）；本枢纽只数 `err=bad_target` 行：
/// - 连续满 [kSegmentBreakerThreshold]（5）条即调一次
///   [onThresholdReached]（PlayerSession 单例在构造时挂接，
///   动作是停恢复梯子、报「分片拉取失败，请换个结果或重新解析」）；
/// - 其它 [stage=proxy] 行（取流成功/其它状态）清零——只有
///   「连续」才熔断，零星 404 不误杀；
/// - 新打开/首帧时 PlayerSession 主动 [reset]，不把上一集的
///   计数带到下一集。
///
/// 注意：计数读的是 onPlayLog 原行（AppLogger 限频之前）；Swift
/// 侧 bad_target 行按分片 path 不同不合并，654 行分片 404 不会
/// 被采样吞掉。本枢纽不记任何 URL/签名，只数行。
class ProxySegmentMonitor {
  ProxySegmentMonitor._();

  /// 连续分片 404 熔断阈值（R70：5 个）。
  static const int kSegmentBreakerThreshold = 5;

  static int consecutiveBadTarget = 0;

  /// 达阈值时调用一次（调用后计数不清零，由会话侧 reset；
  /// 阈值后继续来的 bad_target 行不再重复调，直到 reset 后
  /// 重新计数）。
  static void Function()? onThresholdReached;

  static void noteProxyLine(String line) {
    if (line.contains('err=bad_target')) {
      consecutiveBadTarget++;
      if (consecutiveBadTarget == kSegmentBreakerThreshold) {
        onThresholdReached?.call();
      }
      return;
    }
    if (line.contains('[stage=proxy]')) {
      consecutiveBadTarget = 0;
    }
  }

  static void reset() {
    consecutiveBadTarget = 0;
  }
}
