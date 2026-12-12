import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;

import '../core/config/app_config.dart';
import '../core/result.dart';

/// 源 Worker 句柄（架构类图 WorkerHandle）。
class WorkerHandle {
  final String id;
  final int port;
  final String dir;
  final DateTime startedAt;
  bool alive;

  WorkerHandle({
    required this.id,
    required this.port,
    required this.dir,
    DateTime? startedAt,
    this.alive = true,
  }) : startedAt = startedAt ?? DateTime.now();
}

/// 宿主 cat_host.js HTTP 客户端（控制端点，一字不改复用其协议）。
///
/// /ping GET  x-token -> 200 {"ok":true,"node":"..."} / 403
/// /load  POST {"id","dir"} + x-token -> 200 {"port":<动态端口>} / 500（60s）
/// /unload POST {"id"} + x-token -> 200 {"ok":true}
class NodeHostClient {
  NodeHostClient({http.Client? client, String? baseUrl, String? token})
      : _client = client ?? http.Client(),
        _baseUrl = baseUrl ?? AppConfig.controlBaseUrl,
        _token = token ?? '';

  final http.Client _client;
  final String _baseUrl;
  String _token;
  final Map<String, WorkerHandle> _workers = <String, WorkerHandle>{};

  Map<String, WorkerHandle> get workers => Map.unmodifiable(_workers);
  String get token => _token;
  set token(String value) => _token = value;

  /// R76：最近一次 /load 是否因宿主控制口连接被拒/重置失败
  /// （宿主已死），与源自身 /load 500（源启动失败）区分。
  /// SourceManager 据此走宿主自愈重试；每次 load() 入口重置。
  bool lastLoadHostDown = false;

  /// R76：异常是否为「宿主进程不在了」类连接错误。http 包把
  /// dart:io SocketException 包成 ClientException（真机日志形态：
  /// `ClientException with SocketException: Connection refused
  /// (OS Error: Connection refused, errno = 61)`），故两层都查；
  /// errno 61 = ECONNREFUSED（iOS/Darwin）。连接重置同属宿主
  /// 中途消失，/load 重试在新宿主上是幂等的，一并纳入。
  static bool isHostDownError(Object e) {
    if (e is SocketException) {
      final code = e.osError?.errorCode;
      if (code == 61 || code == 54) return true; // refused / reset
    }
    final text = e.toString();
    return text.contains('Connection refused') ||
        text.contains('Connection reset by peer') ||
        text.contains('errno = 61');
  }

  Map<String, String> get _headers => {
        AppConfig.tokenHeader: _token,
        'content-type': 'application/json',
      };

  Uri _uri(String path) => Uri.parse('$_baseUrl$path');

  /// 唯一宿主存活探针：轮询 /ping，1s 间隔，总 10s。
  Future<bool> ping({Duration? totalTimeout, Duration? interval}) async {
    final limit = totalTimeout ?? AppConfig.pingTotalTimeout;
    final step = interval ?? AppConfig.pingInterval;
    final deadline = DateTime.now().add(limit);
    while (DateTime.now().isBefore(deadline)) {
      try {
        final resp = await _client
            .get(_uri('/ping'), headers: _headers)
            .timeout(AppConfig.controlTimeout);
        if (resp.statusCode == 200) {
          final body = jsonDecode(resp.body) as Map<String, dynamic>;
          if (body['ok'] == true) return true;
        }
      } on TimeoutException {
        // 继续轮询。
      } on SocketException {
        // 宿主尚未 listen，继续轮询。
      } catch (_) {
        // 忽略单次失败。
      }
      await Future<void>.delayed(step);
    }
    return false;
  }

  /// R76：单次 /ping 探活（不轮询），供自愈判定「宿主是否真死」
  /// 与 ensureReady 的已启动复检。短超时，活着时毫秒级返回。
  Future<bool> pingOnce({Duration timeout = const Duration(seconds: 2)}) async {
    try {
      final resp =
          await _client.get(_uri('/ping'), headers: _headers).timeout(timeout);
      if (resp.statusCode != 200) return false;
      final body = jsonDecode(resp.body) as Map<String, dynamic>;
      return body['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// 新 Worker：POST /load，返回源上报的动态端口（唯一端口真相源）。
  Future<Result<int>> load(String id, String dir) async {
    lastLoadHostDown = false;
    try {
      final resp = await _client
          .post(
            _uri('/load'),
            headers: _headers,
            body: jsonEncode({'id': id, 'dir': dir}),
          )
          .timeout(AppConfig.loadTimeout);
      if (resp.statusCode == 200) {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        final port = int.tryParse((body['port'] ?? '').toString()) ?? 0;
        if (port > 0) {
          _workers[id] = WorkerHandle(id: id, port: port, dir: dir);
          return Result<int>.ok(port);
        }
        return const Result<int>.fail('/load 响应缺少有效 port');
      }
      final body = _safeBody(resp.body);
      return Result<int>.fail('/load HTTP ${resp.statusCode}: $body');
    } on TimeoutException {
      return const Result<int>.fail('/load 超时（>60s）');
    } catch (e) {
      // R76：结构化标记宿主已死，SourceManager 据此自愈重试，
      // 不再靠上层解析错误字符串。
      lastLoadHostDown = isHostDownError(e);
      return Result<int>.fail('/load 异常: $e');
    }
  }

  /// 卸载 Worker：POST /unload -> worker.terminate()，无残留。
  Future<bool> unload(String id) async {
    try {
      final resp = await _client
          .post(_uri('/unload'), headers: _headers, body: jsonEncode({'id': id}))
          .timeout(AppConfig.controlTimeout);
      final ok = resp.statusCode == 200;
      if (ok) _workers.remove(id);
      return ok;
    } catch (e) {
      // R76：宿主已死时 Worker 随宿主一并消失，本地登记必须
      // 同步清掉，否则 discoverPort 会回一个死端口。
      if (isHostDownError(e)) _workers.remove(id);
      return false;
    }
  }

  /// R76：宿主重启后旧 Worker 登记全部失效（新宿主 sources 为空）。
  void clearWorkers() => _workers.clear();

  /// 供 SourceManager 读取已记录端口（正常不走缓存，除非回滚分支）。
  int? discoverPort(String id) => _workers[id]?.port;

  String _safeBody(String body) {
    if (body.length > 200) return '${body.substring(0, 200)}…';
    return body;
  }

  void dispose() => _client.close();
}
