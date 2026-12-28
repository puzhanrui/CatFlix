import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../channels/cat_bridge.dart';
import 'log_redactor.dart';
import 'log_timestamp.dart';

/// 日志上报主端点（自有域名，大陆可达性通常优于 workers.dev）。
const String kLogIngestEndpoint = 'https://logs.susu888.us.ci/ingest';

// R98：不再设备端点切换。workers.dev 路由未启用恒 404，
// 偶发失败切过去后永久堵死；始终走主端点，失败回队
// 等 30 秒定时重试。

/// 上报鉴权 header `X-Ingest-Token` 的值。
const String kLogIngestToken =
    '48a2b061e2639ea9bee325cbea1f7daf9250c6fc5333f3ac';

/// 上报携带的 App 版本，与 pubspec / iOS CFBundleVersion 对齐。
/// R106：带 R 轮次后缀（dong 要求日志能分轮次），以后每轮
/// 与 kDiagVersion 同步更新本值与 kLogDiagVersion。
const String kLogAppVersion = '2.0.0+64-R173';
const String kLogDiagVersion = 'v64-R173';

const String kLogUploadEnabledPrefKey = 'log.upload.enabled';
const String _kPrefDeviceId = 'log.device.id';
const String _kPrefCrashMarker = 'log.crash.reported';

/// 内存队列上限，防止长时间离线导致 OOM。
/// R93：上报范围扩到带 [stage= 的 INFO，队列调大但有界。
const int _kQueueLimit = 2000;

/// 单批上报条数（Workers 端限制单批 ≤200）。
/// R99：100 条长日志单批触发服务端 KV 子请求上限返回 500，
/// 降为 20 条小批（flush 每轮多批续发，队列/回队不变）。
const int _kBatchSize = 20;

/// 单次 flush 最多发几批，避免后台任务无限循环。
const int _kMaxBatchesPerFlush = 20;

/// 单字段最大字符数（Workers 端对 message 截断到 4000）。
const int _kMaxFieldChars = 4000;
const Duration _kFlushInterval = Duration(seconds: 30);
const Duration _kRequestTimeout = Duration(seconds: 10);

/// R96：单轮 flush 整体超时兜底，防任何挂起锁死 _flushing。
const Duration _kFlushTimeout = Duration(seconds: 30);

/// 单条上报日志，字段与 Workers `/ingest` 约定一致。
class LogEntry {
  const LogEntry({
    required this.ts,
    required this.level,
    required this.screen,
    required this.operation,
    required this.message,
    required this.stack,
  });

  final String ts;
  final String level;
  final String screen;
  final String operation;
  final String message;
  final String stack;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ts': ts,
        'level': level,
        'screen': screen,
        'operation': operation,
        'message': message,
        'stack': stack,
      };
}

/// 日志自动上报器（单例）。
///
/// * 收 error / warn，及带 [stage= 的 info 阶段日志
///   （R93，远程定位靠阶段日志；普通 info/debug 不收）；
/// * 攒够 [_kBatchSize] 条或每 30 秒批量 flush，error 立即 flush；
/// * 失败静默：网络失败即丢弃该批次，绝不弹窗、绝不影响 App 功能；
/// * 所有重活走后台 Future，热路径只做内存入队。
class LogReporter {
  LogReporter._();
  static final LogReporter instance = LogReporter._();

  final Queue<LogEntry> _queue = Queue<LogEntry>();
  SharedPreferences? _prefs;
  String _deviceId = '';
  bool _uploadEnabled = true;
  bool _started = false;
  bool _flushing = false;
  Timer? _timer;
  Completer<void>? _readyCompleter;

  /// R96：就绪标记。start 先跑完时 completer 可能尚未创建，
  /// 只靠 complete 已有 completer 会让之后新建的 completer
  /// 永不完成、flush 永久挂起；标记与 completer 双保险。
  bool _readyDone = false;

  /// R96：flush 轮次号，整体超时后作废旧轮次的后续批次。
  int _flushSeq = 0;

  // R95：最近一次上报结果（日志中心页显示，排查静默失败）。
  DateTime? _lastUploadAt;
  String _lastUploadHost = '';
  int? _lastUploadStatus;
  String _lastUploadError = '';
  int _lastUploadSent = 0;

  /// 本地日志回调（AppLogger 注册，避免循环 import）。
  void Function(String message)? localLogSink;

  DateTime? get lastUploadAt => _lastUploadAt;
  String get lastUploadHost => _lastUploadHost;
  int? get lastUploadStatus => _lastUploadStatus;
  String get lastUploadError => _lastUploadError;
  int get lastUploadSent => _lastUploadSent;
  int get pendingCount => _queue.length;
  bool get lastUploadOk =>
      _lastUploadAt != null &&
      _lastUploadError.isEmpty &&
      (_lastUploadStatus ?? 0) >= 200 &&
      (_lastUploadStatus ?? 0) < 300;

  void _recordUpload({
    required String host,
    int? status,
    String error = '',
    int sent = 0,
  }) {
    _lastUploadAt = DateTime.now();
    _lastUploadHost = host;
    _lastUploadStatus = status;
    _lastUploadError = error;
    _lastUploadSent = sent;
    // 本地运行日志一行；operation=log-upload 在入队门
    // 排除，不会把上报结果本身再上报造成循环。
    try {
      localLogSink?.call(
        '[stage=log-upload] host=$host status=${status ?? '-'} '
        'error=${error.isEmpty ? '-' : error} sent=$sent '
        'pending=${_queue.length}',
      );
    } catch (_) {}
  }

  /// 初始化完成闸门：启动前的 boot 日志入队后触发的 flush 会等在这里，
  /// 直到 [start] 拿到 deviceId / 开关状态后再真正发包。
  Future<void> get _ready {
    if (_readyDone) return Future<void>.value();
    final completer = _readyCompleter ??= Completer<void>();
    return completer.future;
  }

  /// 当前开关的内存镜像（设置页 Switch 用）。
  bool get isEnabled => _uploadEnabled;

  /// R93：设备号（日志中心页显示+复制，用户报给我
  /// 按 deviceId 查询远程日志）。start 完成前为空。
  String get deviceId => _deviceId;

  /// 等 start 拿到/生成 deviceId（最多等 3 秒，超时
  /// 返回当前值，不挂起页面）。
  Future<String> deviceIdReady() async {
    if (_deviceId.isNotEmpty) return _deviceId;
    try {
      await _ready.timeout(const Duration(seconds: 3));
    } catch (_) {
      // 静默：返回当前值（可能为空）。
    }
    return _deviceId;
  }

  /// 更新上报开关。
  ///
  /// [persist] 为 false 时只同步内存镜像（设置页从 SharedPreferences
  /// 读到初值后调用，避免重复写盘）。
  void setEnabled(bool enabled, {bool persist = true}) {
    _uploadEnabled = enabled;
    if (!enabled) _queue.clear();
    if (!persist) return;
    final prefs = _prefs;
    if (prefs != null) {
      unawaited(prefs.setBool(kLogUploadEnabledPrefKey, enabled));
    } else {
      unawaited(_writeEnabledWhenReady(enabled));
    }
  }

  Future<void> _writeEnabledWhenReady(bool enabled) async {
    await _ready;
    try {
      await _prefs?.setBool(kLogUploadEnabledPrefKey, enabled);
    } catch (_) {
      // 静默。
    }
  }

  /// 启动定时 flush、读取开关与 deviceId、补报上次崩溃快照。
  /// 由 main() 在 runApp 之后 fire-and-forget 调用。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      _prefs = await SharedPreferences.getInstance();
    } catch (_) {
      _prefs = null;
    }
    _uploadEnabled = _prefs?.getBool(kLogUploadEnabledPrefKey) ?? true;
    _deviceId = _prefs?.getString(_kPrefDeviceId) ?? '';
    if (_deviceId.isEmpty) {
      _deviceId = _newDeviceId();
      try {
        await _prefs?.setString(_kPrefDeviceId, _deviceId);
      } catch (_) {
        // 持久化失败也要用内存 deviceId 继续上报。
      }
    }
    _readyDone = true;
    final ready = _readyCompleter;
    if (ready != null && !ready.isCompleted) ready.complete();

    // R106：boot 日志带轮次版本号，远程日志一眼分轮次。
    enqueue(
      'info',
      ts: localLogTimestampNow(),
      screen: '启动',
      operation: 'boot',
      message: '[stage=boot] version=$kLogAppVersion '
          'diag=$kLogDiagVersion',
    );
    _timer?.cancel();
    _timer = Timer.periodic(_kFlushInterval, (_) => unawaited(flush()));
    unawaited(_reportCrashSnapshot());
    unawaited(flush());
  }

  /// R100：info 只上报关键 stage 白名单。服务端每条日志
  /// 一次 KV 写，免费额度易耗尽（真机持续 500）；error/warn
  /// 全收，其余 stage info 只留本地运行日志不上报。
  // R116：补齐此前已埋但不在白名单的诊断 stage（engine-search
  // 首当其冲——R115 搜索诊断日志因此从未上报）。按功能组前缀
  // 收口：搜索/详情/蜘蛛/直播/引擎宿主/Python/JS 子集/HTML/
  // 导入/配置/首页/代理/播放恢复/内核/本地/短剧/字幕等。
  // 高频低价值的 cache-hit/miss、proxy-segment 仍不收，避免
  // 刷爆上报队列；error/warn 本就全收不受此表影响。
  static const List<String> _kKeyStagePrefixes = <String>[
    '[stage=engine-search',
    '[stage=engine-outbound',
    '[stage=search-',
    '[stage=detail',
    '[stage=spider-',
    '[stage=py-service',
    '[stage=python',
    '[stage=node-host',
    '[stage=js-subset',
    '[stage=local-js',
    '[stage=html-',
    '[stage=import',
    '[stage=config-',
    '[stage=home-',
    '[stage=continue-watch',
    '[stage=orientation',
    '[stage=hero-trailer',
    '[stage=site-home',
    '[stage=live',
    '[stage=bg-check',
    '[stage=bg-next-track',
    '[stage=music',
    '[stage=lx-',
    '[stage=swap',
    '[stage=push-',
    '[stage=proxy',
    '[stage=playlist-shape',
    '[danmu-',
    '[stage=recovery',
    '[stage=re-resolve',
    '[stage=restore-',
    '[stage=kernel',
    '[stage=mpv-',
    '[stage=avplayer-',
    '[stage=playback',
    '[stage=prepare',
    '[stage=open',
    '[stage=episode-',
    '[stage=stall',
    '[stage=first-frame',
    '[stage=short-',
    '[stage=subtitle-',
    '[stage=pan-',
    '[stage=cover-',
    '[stage=dock',
    '[stage=local',
    '[stage=loopback',
    '[stage=source-edit',
    '[stage=store-',
    '[stage=manager',
    '[stage=refresh',
    '[stage=line-switch',
    '[stage=skip-',
    '[stage=background-',
    '[stage=log-rate-limit',
    '[stage=boot',
    '[stage=crash',
  ];

  bool _isKeyStageInfo(String message, String operation) {
    if (operation == 'boot' || operation == 'crash') return true;
    for (final prefix in _kKeyStagePrefixes) {
      if (message.contains(prefix)) return true;
    }
    return false;
  }

  /// 入队一条日志。同步、O(1) 均摊，可在任意热路径调用。
  /// error/warn 全收；info 只收关键 stage 白名单（R100），
  /// 普通 info 与 debug 不收，控制上报量。
  void enqueue(
    String level, {
    required String ts,
    String screen = '',
    String operation = '',
    String message = '',
    String stack = '',
  }) {
    if (!_uploadEnabled) return;
    if (operation == 'log-upload') return;
    if (level != 'error' &&
        level != 'warn' &&
        !(level == 'info' && _isKeyStageInfo(message, operation))) {
      return;
    }
    final entry = LogEntry(
      ts: ts,
      level: level,
      screen: screen,
      operation: operation,
      message: _clip(redactLog(message)),
      stack: _clip(redactLog(stack)),
    );
    _queue.addLast(entry);
    if (_queue.length > _kQueueLimit) {
      final drop = _queue.length - _kQueueLimit;
      for (var i = 0; i < drop; i++) {
        _queue.removeFirst();
      }
    }
    if (level == 'error' || _queue.length >= _kBatchSize) {
      unawaited(flush());
    }
  }

  /// 上报启动失败项（BootReport.failure）。
  ///
  /// `_BootGuard._record` 已经通过 AppLogger.error 入队过同一条，
  /// 这里按 `operation=boot` + 阶段名去重，保证只发一条。
  void reportBootFailure({
    required String phase,
    required Object error,
    required StackTrace stack,
  }) {
    if (!_uploadEnabled) return;
    final marker = '启动阶段[$phase]失败';
    if (_queue
        .any((e) => e.operation == 'boot' && e.message.contains(marker))) {
      unawaited(flush());
      return;
    }
    enqueue(
      'error',
      // R58：与运行日志统一，本地时区带偏移（原 UTC Z）。
      ts: localLogTimestampNow(),
      screen: '启动',
      operation: 'boot',
      message: '$marker: $error',
      stack: stack.toString(),
    );
  }

  /// 上次运行的原生崩溃快照：启动后读一次，去重后作为 error 立即上报。
  Future<void> _reportCrashSnapshot() async {
    try {
      if (!_uploadEnabled) return;
      final snapshot = await CatBridge.instance.crashSnapshot();
      if (snapshot.trim().isEmpty) return;
      if (_prefs?.getString(_kPrefCrashMarker) == snapshot) return;
      enqueue(
        'error',
        // R58：本地时区带偏移（原 UTC Z）。
        ts: localLogTimestampNow(),
        screen: '崩溃',
        operation: 'crash',
        message: '上次运行崩溃快照',
        stack: snapshot,
      );
      try {
        await _prefs?.setString(_kPrefCrashMarker, snapshot);
      } catch (_) {
        // 静默。
      }
      unawaited(flush());
    } catch (_) {
      // 原生插件未注册等异常静默降级。
    }
  }

  /// R95：失败批次放回队列头部（保持顺序），超上限丢最旧。
  void _requeue(List<LogEntry> batch) {
    for (var i = batch.length - 1; i >= 0; i--) {
      _queue.addFirst(batch[i]);
    }
    while (_queue.length > _kQueueLimit) {
      _queue.removeLast();
    }
  }

  /// 把队列里的日志分批 POST 到 /ingest；任何异常都吞掉。
  /// R96：整体超时兜底，超时作废本轮并记录失败状态，
  /// _flushing 必释放，不再被任何挂起锁死。
  Future<void> flush() async {
    if (_flushing) return;
    _flushing = true;
    final seq = ++_flushSeq;
    try {
      await _flushInner(seq).timeout(_kFlushTimeout);
    } on TimeoutException {
      _flushSeq++;
      _recordUpload(
          host: Uri.parse(kLogIngestEndpoint).host, error: 'FlushTimeout');
    } catch (_) {
      // 兜底：任何异常都不得影响 App。
    } finally {
      _flushing = false;
    }
    // 本轮 flush 期间新入队的 error/crash 再补一轮，保证即时上报。
    // R95：失败批次已回队时不立即重试，避免失败死循环，
    // 等 30 秒定时或手动立即上报。
    if (_uploadEnabled && _queue.isNotEmpty && lastUploadOk) {
      unawaited(flush());
    }
  }

  Future<void> _flushInner(int seq) async {
    try {
      await _ready;
      if (!_uploadEnabled) return;
      for (var batchNo = 0;
          batchNo < _kMaxBatchesPerFlush &&
              _queue.isNotEmpty &&
              seq == _flushSeq;
          batchNo++) {
        final batch = <LogEntry>[];
        for (var i = 0; i < _kBatchSize && _queue.isNotEmpty; i++) {
          batch.add(_queue.removeFirst());
        }
        if (batch.isEmpty) break;
        final body = <String, dynamic>{
          'deviceId': _deviceId.isEmpty ? 'unknown' : _deviceId,
          'appVersion': kLogAppVersion,
          'logs': batch.map((e) => e.toJson()).toList(growable: false),
        };
        const endpoint = kLogIngestEndpoint;
        final host = Uri.parse(endpoint).host;
        try {
          final response = await http
              .post(
                Uri.parse(endpoint),
                headers: <String, String>{
                  'Content-Type': 'application/json; charset=utf-8',
                  'X-Ingest-Token': kLogIngestToken,
                },
                body: jsonEncode(body),
              )
              .timeout(_kRequestTimeout);
          if (response.statusCode >= 200 && response.statusCode < 300) {
            _recordUpload(
                host: host, status: response.statusCode, sent: batch.length);
          } else {
            _requeue(batch);
            _recordUpload(host: host, status: response.statusCode);
            break;
          }
        } catch (e) {
          // R95：失败批次放回队列头部下轮重试，不再丢弃；
          // 异常类型名记录供日志中心页诊断。
          _requeue(batch);
          _recordUpload(host: host, error: e.runtimeType.toString());
          break;
        }
      }
    } catch (_) {
      // 兜底：任何异常都不得影响 App。
    }
  }

  /// 生成稳定 deviceId：优先 uuid v4，异常时退化为时间戳 + 随机数。
  String _newDeviceId() {
    try {
      return const Uuid().v4();
    } catch (_) {
      return '${DateTime.now().microsecondsSinceEpoch}-'
          '${Random().nextInt(1 << 30)}';
    }
  }

  String _clip(String text) {
    if (text.length <= _kMaxFieldChars) return text;
    return text.substring(0, _kMaxFieldChars);
  }
}
