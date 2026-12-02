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

  /// 新 Worker：POST /load，返回源上报的动态端口（唯一端口真相源）。
  Future<Result<int>> load(String id, String dir) async {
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
    } catch (_) {
      return false;
    }
  }

  /// 供 SourceManager 读取已记录端口（正常不走缓存，除非回滚分支）。
  int? discoverPort(String id) => _workers[id]?.port;

  String _safeBody(String body) {
    if (body.length > 200) return '${body.substring(0, 200)}…';
    return body;
  }

  void dispose() => _client.close();
}
