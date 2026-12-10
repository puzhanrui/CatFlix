/// R58：日志时间戳统一为设备本地时区 + UTC 偏移。
///
/// 此前 Dart 侧用 `DateTime.now().toUtc().toIso8601String()`
///（UTC，尾缀 Z），Swift 侧 `ISO8601DateFormatter` 默认也是
/// GMT，用户在 Asia/Shanghai 看日志要自己 +8 小时换算。现
/// 统一格式化为本地时间带偏移，如
/// `2026-12-10T14:37:41.123+08:00`，仍是合法 ISO8601，
/// 远程上报端可直接解析。手工格式化，不引时区库：
/// `DateTime.now()` 本就是设备本地时间，偏移取
/// [DateTime.timeZoneOffset]（含夏令时当下偏移）。
String formatLocalLogTimestamp(DateTime value) {
  final local = value.isUtc ? value.toLocal() : value;
  String p2(int n) => n.toString().padLeft(2, '0');
  final offset = local.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final abs = offset.abs();
  final offsetHours = p2(abs.inHours);
  final offsetMinutes = p2(abs.inMinutes.remainder(60));
  final offsetSeconds = abs.inSeconds.remainder(60);
  // 极少数历史时区偏移带秒（如 +08:05:43），有则一并写出，
  // 保证偏移与本地墙钟严格对应；常规时区为 ±HH:MM。
  final offsetText = offsetSeconds == 0
      ? '$sign$offsetHours:$offsetMinutes'
      : '$sign$offsetHours:$offsetMinutes:${p2(offsetSeconds)}';
  final year = local.year.toString().padLeft(4, '0');
  final millis = local.millisecond.toString().padLeft(3, '0');
  return '$year-${p2(local.month)}-${p2(local.day)}'
      'T${p2(local.hour)}:${p2(local.minute)}:${p2(local.second)}'
      '.$millis$offsetText';
}

/// 当前时刻的本地日志时间戳。
String localLogTimestampNow() => formatLocalLogTimestamp(DateTime.now());
