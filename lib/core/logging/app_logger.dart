import 'package:flutter/foundation.dart';

import '../channels/cat_bridge.dart';
import 'log_reporter.dart';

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
  static String _redactKeyValue(String input, String key) {
    final lower = input.toLowerCase();
    var result = input;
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
          result = result.substring(0, i) + '***' + result.substring(end);
          return _redactKeyValue(result, key);
        }
      }
      from = idx + key.length;
    }
    return result;
  }

  void log(LogLevel level, String message, {String screen = '', String operation = ''}) {
    final safe = redact(message);
    final ts = DateTime.now().toUtc().toIso8601String();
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
      ..writeln('=== Dart memory log ===')
      ..writeln(_memory.join('\n'))
      ..writeln('=== Native log ===')
      ..writeln(native);
    return buffer.toString();
  }
}
