import 'package:flutter/foundation.dart';

import '../channels/cat_bridge.dart';
import 'log_redactor.dart';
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
  ///
  /// 实现下沉到 [redactLog] 纯函数，与 LogReporter 共享，
  /// 避免 AppLogger ↔ LogReporter 循环 import。
  static String redact(String input) => redactLog(input);

  void log(LogLevel level, String message,
      {String screen = '', String operation = ''}) {
    final safe = redact(message);
    final ts = DateTime.now().toUtc().toIso8601String();
    final line = '[$ts][${level.name.toUpperCase()}]'
        '${screen.isEmpty ? '' : '[$screen]'}'
        '${operation.isEmpty ? '' : '[$operation]'} $safe';
    _memory.add(line);
    if (_memory.length > _maxMemoryLines) {
      _memory.removeRange(0, _memory.length - _maxMemoryLines);
    }
    if (kDebugMode) debugPrint(line);

    // 只上报 error / warn，info / debug 不入队，降低流量与隐私风险。
    if (level == LogLevel.warn || level == LogLevel.error) {
      try {
        LogReporter.instance.enqueue(
          level.name,
          ts: ts,
          screen: screen,
          operation: operation,
          message: safe,
        );
      } catch (_) {
        // 上报系统自身异常绝不能影响本地日志 / App 主流程。
      }
    }
    CatBridge.instance
        .log(level.name, safe, screen: screen, operation: operation);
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
