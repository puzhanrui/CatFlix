import 'package:flutter/foundation.dart';

import '../channels/cat_bridge.dart';
import 'log_reporter.dart';
import 'log_timestamp.dart';

/// 日志级别，与原生 CatLogPlugin 对齐。
enum LogLevel { debug, info, warn, error }

/// 日志门面：Dart 侧先脱敏，再转发原生 CatLogPlugin（L01/L02）。
class AppLogger {
  AppLogger._();
  static final AppLogger instance = AppLogger._();

  /// 内存环形缓冲（原生崩溃时 Dart 侧仍可导出最近日志）。
  static const int _maxMemoryLines = 500;
  final List<String> _memory = <String>[];

  List<String> get memoryLines => List.unmodifiable(_memory);

  /// 敏感值脱敏：apikey / token / cookie / x-token / Authorization。
  static String redact(String input) {
    var out = input;
    // 用逐行扫描脱敏，避免正则字面量中引号/反斜杠的字符串转义歧义。
    const keys = <String>['token', 'apikey', 'api_key', 'authorization', 'cookie', 'x-token'];
    for (final key in keys) {
      out = _redactKeyValue(out, key);
    }
    // Bearer xxx 脱敏。
    final bearer = RegExp(r'Bearer\s+[A-Za-z0-9._-]+', caseSensitive: false);
    out = out.replaceAllMapped(bearer, (m) => 'Bearer ***');
    return out;
  }

  /// 将形如 key=value / "key": "value" 的 value 替换为 ***。
  ///
  /// R40 F2：原实现每脱敏一处就 `return _redactKeyValue(result, key)`
  /// 递归一层，递归深度 = 单条日志串里敏感键出现次数（播放审计候选点 b）；
  /// 且本文件旧版连“已是 ***”的守卫都没有——值已被脱敏成 *** 后，
  /// 下一次扫描仍会把 *** 当成值再替换一次、再递归，无限递归直至
  /// StackOverflowError。改为迭代：同一 while 内用 from 游标继续向后
  /// 扫描；替换后重算 lower（串长变了）；已是 *** 的直接跳过该处。
  static String _redactKeyValue(String input, String key) {
    var result = input;
    var lower = result.toLowerCase();
    var from = 0;
    while (true) {
      final idx = lower.indexOf(key, from);
      if (idx < 0) break;
      var i = idx + key.length;
      // 跳过可选引号与空白，找到分隔符 := 或 :
      while (i < result.length && (result[i] == ' ' || result[i] == '"' || result[i] == "'")) {
        i++;
      }
      if (i < result.length && (result[i] == '=' || result[i] == ':')) {
        i++;
        while (i < result.length && (result[i] == ' ' || result[i] == '"' || result[i] == "'")) {
          i++;
        }
        var end = i;
        while (end < result.length &&
            result[end] != ',' && result[end] != ';' &&
            result[end] != '&' && result[end] != ' ' &&
            result[end] != '"' && result[end] != "'" &&
            result[end] != '}') {
          end++;
        }
        if (end > i) {
          if (result.substring(i, end) == '***') {
            // 已是 ***：继续向后找，不替换、不重扫。
            from = idx + key.length;
            continue;
          }
          result = result.substring(0, i) + '***' + result.substring(end);
          lower = result.toLowerCase();
          // 从该 key 之后继续扫（同一 key 会再次命中，但值已是 ***
          // 会被上方的守卫跳过；重叠的 key 也不会漏）。
          from = idx + key.length;
          continue;
        }
      }
      from = idx + key.length;
    }
    return result;
  }

  void log(LogLevel level, String message, {String screen = '', String operation = ''}) {
    final safe = redact(message);
    // R58：本地时区带偏移（如 +08:00），不再是 UTC 的 Z。
    final ts = localLogTimestampNow();
    final line = '[$ts][${level.name.toUpperCase()}]${screen.isEmpty ? '' : '[$screen]'}${operation.isEmpty ? '' : '[$operation]'} $safe';
    _memory.add(line);
    if (_memory.length > _maxMemoryLines) {
      _memory.removeRange(0, _memory.length - _maxMemoryLines);
    }
    if (kDebugMode) debugPrint(line);
    CatBridge.instance.log(level.name, safe, screen: screen, operation: operation);
    // warn/error 同步入队远程上报（fire-and-forget）；入队恒为 O(1) 且内部自行脱敏。
    if (level == LogLevel.warn || level == LogLevel.error) {
      try {
        LogReporter.instance.enqueue(
          level.name,
          ts: ts,
          screen: screen,
          operation: operation,
          message: safe,
          stack: '',
        );
      } catch (_) {
        // 日志链路自身异常绝不能影响本地日志与 App。
      }
    }
  }

  void debug(String message, {String screen = '', String operation = ''}) =>
      log(LogLevel.debug, message, screen: screen, operation: operation);

  void info(String message, {String screen = '', String operation = ''}) =>
      log(LogLevel.info, message, screen: screen, operation: operation);

  void warn(String message, {String screen = '', String operation = ''}) =>
      log(LogLevel.warn, message, screen: screen, operation: operation);

  void error(String message, {String screen = '', String operation = ''}) =>
      log(LogLevel.error, message, screen: screen, operation: operation);

  Future<String> exportAll() async {
    final native = await CatBridge.instance.exportLog();
    final buffer = StringBuffer()
      ..writeln('=== exported at ${localLogTimestampNow()} '
          '(device local time with UTC offset) ===')
      ..writeln('=== Dart memory log ===')
      ..writeln(_memory.join('\n'))
      ..writeln('=== Native log ===')
      ..writeln(native);
    return buffer.toString();
  }
}
