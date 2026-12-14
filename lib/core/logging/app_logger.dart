import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../channels/cat_bridge.dart';
import 'log_reporter.dart';
import 'log_timestamp.dart';

/// 日志级别，与原生 CatLogPlugin 对齐。
enum LogLevel { debug, info, warn, error }

/// 一次 App 启动的日志会话（R64：按会话落盘）。
class LogSessionInfo {
  const LogSessionInfo({
    required this.id,
    required this.lineCount,
    required this.sizeBytes,
    required this.startTime,
    required this.endTime,
    required this.isCurrent,
  });

  /// 会话 id = 启动本地时间，如 2026-12-11T09-44-12；同时是文件名（去扩展名）。
  final String id;

  /// 文件行数（扫描文件逐行计数；文件损坏/不可读时为 0）。
  final int lineCount;

  /// 文件字节数。
  final int sizeBytes;

  /// 首行日志时间戳；无有效时间戳行时为 null。
  final DateTime? startTime;

  /// 末行日志时间戳；无有效时间戳行时为 null。
  final DateTime? endTime;

  /// 是否本次启动的会话。
  final bool isCurrent;
}

/// 某会话的读取结果（R64）。
class LogSessionContent {
  const LogSessionContent({
    required this.lines,
    required this.totalLines,
    required this.truncated,
  });

  /// 返回的行（truncated 为 true 时只含尾部 [detailTailLines] 行）。
  final List<String> lines;

  /// 文件总行数。
  final int totalLines;

  /// true = 文件行数超过尾部上限，只返回了尾部。
  final bool truncated;
}

/// 导出（系统分享）某会话的结果（R64）。
enum SessionShareOutcome {
  /// 已调起系统分享。
  shared,

  /// 原生分享通道未接通：已把全文复制到剪贴板作为退路。
  copiedToClipboard,

  /// 会话文件不存在。
  fileMissing,

  /// 分享与退路复制都失败。
  failed,
}

/// 日志门面：Dart 侧先脱敏，再转发原生 CatLogPlugin（L01/L02）。
class AppLogger {
  AppLogger._();
  static final AppLogger instance = AppLogger._();

  /// 内存环形缓冲（原生崩溃时 Dart 侧仍可导出最近日志）。
  static const int _maxMemoryLines = 500;
  final List<String> _memory = <String>[];

  List<String> get memoryLines => List.unmodifiable(_memory);

  // ---------- R64：按启动会话落盘 ----------

  /// 最多保留的会话数；超出时启动清理删最旧（当前会话永不被删）。
  static const int maxSessionCount = 20;

  /// 详情页默认只加载的尾部行数（单会话过大时不全量读入内存）。
  static const int detailTailLines = 500;

  /// initSession 之前产生的日志先缓存在内存里，init 成功后刷入
  /// 会话文件（冷启动早期日志不丢）；上限 2000 行防无界增长。
  static const int _maxPreInitLines = 2000;

  /// 会话文件名合法形式：2026-12-11T09-44-12，可带 -2/-3 防同秒
  /// 两次启动撞名；校验用，拒绝一切含路径分隔符的 id。
  static final RegExp _sessionIdPattern =
      RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}(-\d+)?$');

  /// 系统分享通道（原生侧 UIActivityViewController；未接通时
  /// shareSession 退回剪贴板复制，见 [SessionShareOutcome]）。
  static const MethodChannel _shareChannel =
      MethodChannel('catflix/share');

  String? _sessionId;
  File? _sessionFile;
  bool _sessionReady = false;
  bool _initFailed = false;
  bool _initStarted = false;
  bool _fileOk = false;
  final List<String> _preInitLines = <String>[];
  Future<void> _writeChain = Future<void>.value();

  /// 本次启动的会话 id；initSession 完成前为 null。
  String? get currentSessionId => _sessionId;

  /// 会话文件是否已就绪（可落盘）。
  bool get isSessionReady => _sessionReady;

  /// 把本地时间格式化为会话 id（文件名安全：不用冒号）。
  static String sessionIdFor(DateTime value) {
    final local = value.isUtc ? value.toLocal() : value;
    String p2(int n) => n.toString().padLeft(2, '0');
    return '${local.year.toString().padLeft(4, '0')}-${p2(local.month)}-'
        '${p2(local.day)}T${p2(local.hour)}-${p2(local.minute)}-'
        '${p2(local.second)}';
  }

  /// 会话 id → 展示用「2026-12-11 09:44:12」（同秒撞名后缀 -2 不显示）。
  static String displayTimeForId(String id) {
    final parts = id.split('T');
    if (parts.length != 2) return id;
    final timeParts = parts[1].split('-');
    if (timeParts.length < 3) return id;
    return '${parts[0]} ${timeParts[0]}:${timeParts[1]}:${timeParts[2]}';
  }

  /// main() 尽早调用（WidgetsFlutterBinding 初始化之后、其余启动
  /// 阶段之前）：创建 ApplicationSupport/logs/<会话时间>.txt，刷入
  /// init 前已缓存的日志，并清理超 20 个的旧会话。幂等；任何失败
  /// 只记内存、不抛错、不阻塞启动——失败后日志只走内存缓冲。
  Future<void> initSession() async {
    if (_initStarted) return;
    _initStarted = true;
    try {
      final dir = await _logsDir(create: true);
      if (dir == null) throw StateError('logs 目录不可用');
      var base = sessionIdFor(DateTime.now());
      var id = base;
      var n = 1;
      while (await File('${dir.path}/$id.txt').exists()) {
        n++;
        id = '$base-$n';
      }
      final file = File('${dir.path}/$id.txt');
      await file.writeAsString('', flush: false);
      _sessionId = id;
      _sessionFile = file;
      _fileOk = true;
      _sessionReady = true;
      if (_preInitLines.isNotEmpty) {
        final buffered = List<String>.from(_preInitLines);
        _preInitLines.clear();
        _appendLines(buffered);
      }
      await _pruneOldSessions(dir);
    } catch (_) {
      // 会话落盘不可用：只记内存；init 前缓存的行仍在内存缓冲里。
      _initFailed = true;
      _sessionReady = false;
      _fileOk = false;
      _preInitLines.clear();
    }
  }

  /// 会话目录 ApplicationSupport/logs（不存在时按需创建）。
  Future<Directory?> _logsDir({bool create = false}) async {
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/logs');
      if (create) await dir.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  /// 只保留最近 [maxSessionCount] 个会话文件（按文件名倒序，
  /// 文件名即会话时间，字典序 = 时间序；当前会话最新，永在保留集内）。
  Future<void> _pruneOldSessions(Directory dir) async {
    try {
      final files = await _listSessionFiles(dir);
      files.sort((a, b) => b.path.compareTo(a.path));
      for (final file in files.skip(maxSessionCount)) {
        try {
          await file.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<List<File>> _listSessionFiles(Directory dir) async {
    final files = <File>[];
    try {
      final entries = await dir.list().toList();
      for (final entry in entries) {
        if (entry is File && entry.path.toLowerCase().endsWith('.txt')) {
          files.add(entry);
        }
      }
    } catch (_) {}
    return files;
  }

  /// 会话 id → 文件；id 不合法或文件不存在时返回 null。
  Future<File?> _sessionFileFor(String id) async {
    if (!_sessionIdPattern.hasMatch(id)) return null;
    final dir = await _logsDir();
    if (dir == null) return null;
    final file = File('${dir.path}/$id.txt');
    try {
      return await file.exists() ? file : null;
    } catch (_) {
      return null;
    }
  }

  /// 按时间倒序的会话列表（含行数/大小/起止时间）。
  Future<List<LogSessionInfo>> listSessions() async {
    final dir = await _logsDir();
    if (dir == null) return const <LogSessionInfo>[];
    final files = await _listSessionFiles(dir);
    files.sort((a, b) => b.path.compareTo(a.path));
    final sessions = <LogSessionInfo>[];
    for (final file in files) {
      final name = file.uri.pathSegments.last;
      if (name.length <= 4) continue;
      final id = name.substring(0, name.length - 4);
      if (!_sessionIdPattern.hasMatch(id)) continue;
      int size = 0;
      try {
        size = await file.length();
      } catch (_) {}
      final scan = await _scanFile(file);
      sessions.add(LogSessionInfo(
        id: id,
        lineCount: scan.lines,
        sizeBytes: size,
        startTime: scan.first,
        endTime: scan.last,
        isCurrent: id == _sessionId,
      ));
    }
    return sessions;
  }

  /// 流式扫描文件：逐行计数并取首/末行时间戳，不把全文载入内存。
  Future<({int lines, DateTime? first, DateTime? last})> _scanFile(
      File file) async {
    var count = 0;
    DateTime? first;
    DateTime? last;
    try {
      await for (final line in file
          .openRead()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        count++;
        final ts = _parseLineTimestamp(line);
        first ??= ts;
        if (ts != null) last = ts;
      }
    } catch (_) {}
    return (lines: count, first: first, last: last);
  }

  /// 行首 [2026-12-11T09:44:12.123+08:00] → DateTime；无则 null。
  static DateTime? _parseLineTimestamp(String line) {
    if (!line.startsWith('[')) return null;
    final end = line.indexOf(']');
    if (end <= 1) return null;
    return DateTime.tryParse(line.substring(1, end));
  }

  /// 读某会话：默认只返回尾部 [detailTailLines] 行并标注
  /// truncated（单会话过大时不全量读入内存）；行数以内则全量返回。
  Future<LogSessionContent> readSession(String id,
      {int tailLines = detailTailLines}) async {
    final file = await _sessionFileFor(id);
    if (file == null) {
      return const LogSessionContent(lines: [], totalLines: 0, truncated: false);
    }
    final tail = <String>[];
    var total = 0;
    try {
      await for (final line in file
          .openRead()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        total++;
        tail.add(line);
        if (tail.length > tailLines) {
          tail.removeRange(0, tail.length - tailLines);
        }
      }
    } catch (_) {}
    return LogSessionContent(
      lines: tail,
      totalLines: total,
      truncated: total > tailLines,
    );
  }

  /// 读某会话全文（仅供分享退路复制用；大文件调用方自担）。
  Future<String> readSessionText(String id) async {
    final file = await _sessionFileFor(id);
    if (file == null) return '';
    try {
      return await file.readAsString();
    } catch (_) {
      return '';
    }
  }

  /// 导出某会话的文件（文件名即含会话时间，如
  /// 2026-12-11T09-44-12.txt）；不存在时返回 null。
  Future<File?> exportSessionFile(String id) => _sessionFileFor(id);

  /// 系统分享某会话（原生 UIActivityViewController 分享 txt 文件，
  /// 文件名含会话时间）。原生通道未接通时退回全文复制到剪贴板，
  /// 不假装已分享（调用方按返回值给提示）。
  Future<SessionShareOutcome> shareSession(String id) async {
    final file = await _sessionFileFor(id);
    if (file == null) return SessionShareOutcome.fileMissing;
    try {
      await _shareChannel.invokeMethod<bool>(
          'shareFile', <String, dynamic>{'path': file.path});
      return SessionShareOutcome.shared;
    } on MissingPluginException catch (_) {
      return _copySessionToClipboard(file);
    } on PlatformException catch (_) {
      return _copySessionToClipboard(file);
    }
  }

  Future<SessionShareOutcome> _copySessionToClipboard(File file) async {
    try {
      final text = await file.readAsString();
      await Clipboard.setData(ClipboardData(text: text));
      return SessionShareOutcome.copiedToClipboard;
    } catch (_) {
      return SessionShareOutcome.failed;
    }
  }

  /// 删除某会话。删当前会话时随即重建空文件，之后日志继续落盘。
  Future<bool> deleteSession(String id) async {
    final file = await _sessionFileFor(id);
    if (file == null) return false;
    try {
      final isCurrent = id == _sessionId;
      await file.delete();
      if (isCurrent) {
        try {
          await file.writeAsString('', flush: false);
          _fileOk = true;
        } catch (_) {
          _fileOk = false;
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 清空全部会话：删除 logs 目录下全部会话文件，重建当前会话
  /// 空文件并清空内存缓冲，之后日志继续落盘；最后记一行标记。
  Future<void> clearAllSessions() async {
    final dir = await _logsDir();
    if (dir != null) {
      final files = await _listSessionFiles(dir);
      for (final file in files) {
        try {
          await file.delete();
        } catch (_) {}
      }
      if (_sessionId != null && _sessionFile != null) {
        try {
          await _sessionFile!.writeAsString('', flush: false);
          _fileOk = true;
        } catch (_) {
          _fileOk = false;
        }
      }
    }
    _memory.clear();
    info('运行日志已清空：全部会话文件已删除', screen: '日志', operation: 'logSession');
  }

  /// 追加一行到会话文件（异步串行写，不阻塞调用方；写失败后
  /// 只记内存，不再反复尝试失败的写盘）。
  void _appendToFile(String line) {
    if (!_fileOk || _sessionFile == null) return;
    final file = _sessionFile!;
    _writeChain = _writeChain.then((_) async {
      try {
        await file.writeAsString('$line\n', mode: FileMode.append, flush: false);
      } catch (_) {
        _fileOk = false;
      }
    });
  }

  void _appendLines(List<String> lines) {
    if (lines.isEmpty) return;
    _appendToFile(lines.join('\n'));
  }

  // ---------- R64 以上；以下原有逻辑不动 ----------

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

  /// R59 日志限频：proxy bad_target/bad_request/bad_method 与
  /// mpv-error 同类高频重复行（R58 真机 13 秒数百行，把有用
  /// 日志全冲掉）按「operation+全文」5 秒窗口合并：首条照记，
  /// 窗口内重复只计数，窗口结束补一行汇总。只限这两类，
  /// 其余日志逐条不变。Swift 代理侧 emitLog 同步限频，
  /// Dart 侧再兜一层（mpv-error 只在 Dart 侧产生）。
  final Map<String, int> _rateWindowCounts = <String, int>{};
  final Map<String, Timer> _rateWindowTimers = <String, Timer>{};

  static bool _isRateLimited(String message) =>
      message.contains('err=bad_target') ||
      message.contains('err=bad_request') ||
      message.contains('err=bad_method') ||
      message.contains('[stage=mpv-error]');

  /// 返回 true 表示本条应被合并抑制（首条与非限频类返回 false）。
  bool _shouldSuppress(String message, String operation) {
    if (!_isRateLimited(message)) return false;
    final key = '$operation|$message';
    final count = (_rateWindowCounts[key] ?? 0) + 1;
    _rateWindowCounts[key] = count;
    if (count > 1) return true;
    _rateWindowTimers[key] = Timer(const Duration(seconds: 5), () {
      _rateWindowTimers.remove(key);
      final total = _rateWindowCounts.remove(key) ?? 1;
      if (total > 1) {
        final sample =
            message.length > 80 ? '${message.substring(0, 80)}…' : message;
        log(LogLevel.warn,
            '[stage=log-rate-limit] 同类日志合并 count=$total window=5s '
            '（首条已记，其余 ${total - 1} 条合并）sample=$sample',
            screen: '播放', operation: operation);
      }
    });
    return false;
  }

  void log(LogLevel level, String message, {String screen = '', String operation = ''}) {
    if (_shouldSuppress(message, operation)) return;
    final safe = redact(message);
    // R58：本地时区带偏移（如 +08:00），不再是 UTC 的 Z。
    final ts = localLogTimestampNow();
    final line = '[$ts][${level.name.toUpperCase()}]${screen.isEmpty ? '' : '[$screen]'}${operation.isEmpty ? '' : '[$operation]'} $safe';
    _memory.add(line);
    if (_memory.length > _maxMemoryLines) {
      _memory.removeRange(0, _memory.length - _maxMemoryLines);
    }
    // R64：会话落盘。已就绪追加写文件；未就绪且 init 未失败时先
    // 缓存（init 成功后刷入文件）；init 已失败则只记内存。
    if (_sessionReady) {
      _appendToFile(line);
    } else if (!_initFailed) {
      _preInitLines.add(line);
      if (_preInitLines.length > _maxPreInitLines) {
        _preInitLines.removeRange(0, _preInitLines.length - _maxPreInitLines);
      }
    }
    if (kDebugMode) debugPrint(line);
    CatBridge.instance.log(level.name, safe, screen: screen, operation: operation);
    // warn/error + 带 [stage= 的 info 阶段日志同步入队
    // 远程上报（R93；fire-and-forget），普通 info/debug
    // 不报；入队恒为 O(1) 且内部自行脱敏。
    LogReporter.instance.localLogSink ??=
        (m) => info(m, screen: '日志', operation: 'log-upload');
    if (operation != 'log-upload' &&
        (level == LogLevel.warn ||
            level == LogLevel.error ||
            (level == LogLevel.info && safe.contains('[stage=')))) {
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
