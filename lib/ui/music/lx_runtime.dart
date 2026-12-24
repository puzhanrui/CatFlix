import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../core/logging/app_logger.dart';
import '../../data/local_source_store.dart';
import '../../data/subscription_manager.dart';
import '../../engine/runtime.dart';

/// R135：洛雪 LX 音源运行时。每个 LX 条目对应一个独立
/// Node Worker（包装器 assets/engine/lx-host.js + 用户脚本
/// 经 index.config.js 注入），不走 SourceSwapper 换源链、
/// 不动当前猫源（见 SourceManager.loadStandalone）。
///
/// 脚本来源两条：
/// - 远程链接条目：下载后缓存在
///   ApplicationSupport/lxscripts/<entryId>.js（主副本，
///   不进 scriptcache 防淘汰），之后打开先用缓存、后台
///   不自动更新（脚本更新靠编辑地址/重新添加，第一期
///   口径；地址变更时缓存按地址哈希失效重下）；
/// - 本地导入条目：读 localsources 主副本（与其它本地源
///   同一存储，删除条目连带删文件）。
///
/// 宿主死亡（Node 进程退出/Worker 被带走）时调用失败，
/// 这里卸掉旧登记、重新部署重试一次；仍失败如实报错，
/// 不无限重试。
class LxSourceInfo {
  const LxSourceInfo({
    required this.key,
    required this.name,
    required this.qualitys,
  });

  final String key;
  final String name;
  final List<String> qualitys;
}

class LxInitResult {
  const LxInitResult({required this.sources, this.error});

  /// 脚本 inited 声明的平台（key → 信息）；失败时为空。
  final Map<String, LxSourceInfo> sources;
  final String? error;

  bool get ok => error == null;
}

class LxResolveResult {
  const LxResolveResult({this.url, this.error});

  final String? url;
  final String? error;

  bool get ok => url != null && url!.isNotEmpty;
}

class _LxWorker {
  _LxWorker({required this.port, required this.scriptHash});

  final int port;
  final String scriptHash;
  Map<String, LxSourceInfo>? sources;
}

class LxRuntime {
  LxRuntime._();

  static final LxRuntime instance = LxRuntime._();

  final Map<String, _LxWorker> _workers = <String, _LxWorker>{};
  final Map<String, Future<LxInitResult>> _initInFlight =
      <String, Future<LxInitResult>>{};

  static String _workerId(String entryId) => 'lx-$entryId';

  /// 确保条目脚本已部署并完成 init，返回平台/音质声明。
  /// 同条目并发调用合并为一次（页面重建不重复部署）。
  Future<LxInitResult> ensureInit(SubscriptionEntry entry) {
    final pending = _initInFlight[entry.id];
    if (pending != null) return pending;
    late final Future<LxInitResult> fut;
    fut = _ensureInitInternal(entry).whenComplete(() {
      if (identical(_initInFlight[entry.id], fut)) {
        _initInFlight.remove(entry.id);
      }
    });
    _initInFlight[entry.id] = fut;
    return fut;
  }

  Future<LxInitResult> _ensureInitInternal(SubscriptionEntry entry) async {
    final sw = Stopwatch()..start();
    final script = await _loadScriptText(entry);
    if (script.error != null) {
      _logImport(entry, sw, 0, script.error!);
      return LxInitResult(
        sources: const <String, LxSourceInfo>{},
        error: script.error,
      );
    }
    final hash = md5.convert(utf8.encode(script.text!)).toString();
    var worker = _workers[entry.id];
    if (worker != null && worker.scriptHash != hash) {
      // 脚本内容变了（地址变更重下/重新导入）：旧 Worker
      // 跑的是旧脚本，必须卸掉重新部署（宿主同 id load
      // 是幂等返回旧端口，不卸不会更新）。
      await _unload(entry.id);
      worker = null;
    }
    if (worker != null && worker.sources != null) {
      return LxInitResult(sources: worker.sources!);
    }
    var result = await _deployAndInit(entry, script.text!, hash);
    if (result.error != null && _looksLikeHostDown(result.error!)) {
      // 宿主死亡重载重试一次（引擎 ensureReady 内含探活/
      // 重启自愈，见 _deployAndInit）。
      await _unload(entry.id);
      result = await _deployAndInit(entry, script.text!, hash);
    }
    _logImport(
      entry,
      sw,
      result.sources.length,
      result.error ?? 'ok',
    );
    return result;
  }

  Future<LxInitResult> _deployAndInit(
    SubscriptionEntry entry,
    String scriptText,
    String hash,
  ) async {
    final tmpDir = await AppRuntime.instance.bootstrap.ensureReady();
    if (tmpDir == null) {
      return const LxInitResult(
        sources: <String, LxSourceInfo>{},
        error: '音乐引擎未就绪，请完全关闭 App 后重新打开再试',
      );
    }
    Uint8List wrapperBytes;
    try {
      final data = await rootBundle.load('assets/engine/lx-host.js');
      wrapperBytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
    } catch (_) {
      return const LxInitResult(
        sources: <String, LxSourceInfo>{},
        error: 'LX 包装器加载失败，请重新安装 App 后再试',
      );
    }
    final configBytes = utf8.encode(
      'module.exports = ${jsonEncode(<String, dynamic>{'lxScript': scriptText})};',
    );
    final port = await AppRuntime.instance.manager.loadStandalone(
      _workerId(entry.id),
      wrapperBytes,
      configBytes: Uint8List.fromList(configBytes),
    );
    if (port <= 0) {
      return const LxInitResult(
        sources: <String, LxSourceInfo>{},
        error: 'LX 脚本启动失败（引擎未就绪或脚本异常），请稍后重试',
      );
    }
    _workers[entry.id] = _LxWorker(port: port, scriptHash: hash);
    final resp = await _post(port, '/lx/init', const <String, dynamic>{},
        timeout: const Duration(seconds: 25));
    if (resp.error != null) {
      return LxInitResult(
        sources: const <String, LxSourceInfo>{},
        error: resp.error,
      );
    }
    final body = resp.body!;
    if (body['ok'] != true) {
      return LxInitResult(
        sources: const <String, LxSourceInfo>{},
        error: 'LX 脚本初始化失败：${(body['error'] ?? '未知错误').toString()}',
      );
    }
    final sources = <String, LxSourceInfo>{};
    final rawSources = body['sources'];
    if (rawSources is Map) {
      rawSources.forEach((key, value) {
        if (value is! Map) return;
        final qualitys = <String>[];
        final rawQualitys = value['qualitys'];
        if (rawQualitys is List) {
          for (final q in rawQualitys) {
            qualitys.add(q.toString());
          }
        }
        sources[key.toString()] = LxSourceInfo(
          key: key.toString(),
          name: (value['name'] ?? key).toString(),
          qualitys: qualitys,
        );
      });
    }
    if (sources.isEmpty) {
      return const LxInitResult(
        sources: <String, LxSourceInfo>{},
        error: 'LX 脚本未声明可用平台（inited sources 为空）',
      );
    }
    _workers[entry.id]?.sources = sources;
    return LxInitResult(sources: sources);
  }

  /// 取播放直链。Worker 不在/宿主死亡时重新 init 后重试
  /// 一次；脚本 reject 的错误原样透出（已在包装器脱敏）。
  Future<LxResolveResult> resolve(
    SubscriptionEntry entry, {
    required String source,
    required String quality,
    required Map<String, dynamic> musicInfo,
  }) async {
    final sw = Stopwatch()..start();
    var result = await _resolveOnce(entry, source, quality, musicInfo);
    if (!result.ok && _looksLikeHostDown(result.error ?? '')) {
      await _unload(entry.id);
      final init = await ensureInit(entry);
      if (init.ok) {
        result = await _resolveOnce(entry, source, quality, musicInfo);
      }
    }
    AppLogger.instance.info(
      '[stage=lx-resolve] source=$source quality=$quality '
      'ok=${result.ok} host=${result.ok ? (Uri.tryParse(result.url!)?.host ?? '-') : '-'} '
      'ms=${sw.elapsedMilliseconds}',
      screen: '音乐',
      operation: 'lx-resolve',
    );
    return result;
  }

  Future<LxResolveResult> _resolveOnce(
    SubscriptionEntry entry,
    String source,
    String quality,
    Map<String, dynamic> musicInfo,
  ) async {
    var worker = _workers[entry.id];
    if (worker == null) {
      final init = await ensureInit(entry);
      if (!init.ok) return LxResolveResult(error: init.error);
      worker = _workers[entry.id];
      if (worker == null) {
        return const LxResolveResult(error: 'LX 脚本未启动，请重试');
      }
    }
    final resp = await _post(
      worker.port,
      '/lx/resolve',
      <String, dynamic>{
        'source': source,
        'quality': quality,
        'musicInfo': musicInfo,
      },
      timeout: const Duration(seconds: 35),
    );
    if (resp.error != null) return LxResolveResult(error: resp.error);
    final body = resp.body!;
    if (body['ok'] == true) {
      final url = (body['url'] ?? '').toString();
      if (url.isNotEmpty) return LxResolveResult(url: url);
      return const LxResolveResult(error: 'LX 脚本未返回播放地址');
    }
    return LxResolveResult(
      error: (body['error'] ?? '取链失败').toString(),
    );
  }

  /// 删除条目时调用：停 Worker + 删远程脚本缓存
  /// （本地导入主副本由 LocalSourceStore 统一删）。
  Future<void> forget(SubscriptionEntry entry) async {
    await _unload(entry.id);
    try {
      final file = await _cacheFile(entry.id);
      if (await file.exists()) await file.delete();
      final meta = await _cacheMetaFile(entry.id);
      if (await meta.exists()) await meta.delete();
    } catch (_) {}
  }

  Future<void> _unload(String entryId) async {
    _workers.remove(entryId);
    await AppRuntime.instance.manager.unloadStandalone(_workerId(entryId));
  }

  bool _looksLikeHostDown(String error) {
    return error.contains('连接被拒绝') ||
        error.contains('Connection refused') ||
        error.contains('连接已断开') ||
        error.contains('SocketException') ||
        error.contains('引擎未就绪') ||
        error.contains('脚本启动失败');
  }

  // ---------------- 脚本获取 ----------------

  Future<File> _cacheFile(String entryId) async {
    final support = await getApplicationSupportDirectory();
    return File('${support.path}/lxscripts/$entryId.js');
  }

  Future<File> _cacheMetaFile(String entryId) async {
    final support = await getApplicationSupportDirectory();
    return File('${support.path}/lxscripts/$entryId.url');
  }

  Future<({String? text, String? error})> _loadScriptText(
    SubscriptionEntry entry,
  ) async {
    if (entry.isLocal) {
      final path = await LocalSourceStore.entryFileAbs(entry);
      if (path == null) {
        return (text: null, error: '本地 LX 脚本路径解析失败，请重新导入');
      }
      try {
        final text = await File(path).readAsString();
        if (text.trim().isEmpty) {
          return (text: null, error: '本地 LX 脚本是空文件，请重新导入');
        }
        return (text: text, error: null);
      } catch (_) {
        return (text: null, error: '本地 LX 脚本读取失败，文件可能已被删除，请重新导入');
      }
    }
    // 远程：缓存与当前地址一致就用缓存（离线也能开），
    // 地址变更（编辑过）缓存失效重新下载。
    final cache = await _cacheFile(entry.id);
    final meta = await _cacheMetaFile(entry.id);
    try {
      if (await cache.exists() && await meta.exists()) {
        final cachedUrl = (await meta.readAsString()).trim();
        if (cachedUrl == entry.address) {
          final text = await cache.readAsString();
          if (text.trim().isNotEmpty) return (text: text, error: null);
        }
      }
    } catch (_) {}
    try {
      final resp = await http.get(
        Uri.parse(entry.address),
        headers: const {
          'User-Agent':
              'Mozilla/5.0 (iPhone; CPU iPhone OS 15_3_1 like Mac OS X) '
                  'AppleWebKit/605.1.15 (KHTML, like Gecko) '
                  'Version/15.4 Mobile/15E148 Safari/604.1',
        },
      ).timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) {
        return (
          text: null,
          error: 'LX 脚本下载失败（HTTP ${resp.statusCode}），请检查链接',
        );
      }
      final text = utf8.decode(resp.bodyBytes, allowMalformed: true);
      if (text.trim().isEmpty) {
        return (text: null, error: 'LX 脚本链接返回空内容，请检查链接');
      }
      try {
        await cache.parent.create(recursive: true);
        await cache.writeAsString(text, flush: true);
        await meta.writeAsString(entry.address, flush: true);
      } catch (_) {
        // 缓存写失败不挡本次使用（下次打开重新下载）。
      }
      return (text: text, error: null);
    } on TimeoutException {
      return (text: null, error: 'LX 脚本下载超时，请检查网络后重试');
    } catch (_) {
      return (text: null, error: 'LX 脚本下载失败（网络异常），请检查链接与网络');
    }
  }

  // ---------------- 本机 Worker 调用 ----------------

  Future<({Map<String, dynamic>? body, String? error})> _post(
    int port,
    String path,
    Map<String, dynamic> payload, {
    required Duration timeout,
  }) async {
    try {
      final resp = await http
          .post(
            Uri.parse('http://127.0.0.1:$port$path'),
            headers: const {'content-type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(timeout);
      if (resp.statusCode != 200) {
        return (body: null, error: 'LX 脚本服务异常（HTTP ${resp.statusCode}）');
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is Map) {
        return (body: decoded.cast<String, dynamic>(), error: null);
      }
      return (body: null, error: 'LX 脚本服务返回异常');
    } on TimeoutException {
      return (body: null, error: 'LX 脚本响应超时，请重试');
    } on SocketException {
      return (body: null, error: 'LX 脚本服务连接被拒绝（引擎可能已停止）');
    } catch (e) {
      final text = e.toString();
      if (text.contains('Connection refused') ||
          text.contains('Connection reset')) {
        return (body: null, error: 'LX 脚本服务连接被拒绝（引擎可能已停止）');
      }
      return (body: null, error: 'LX 脚本服务调用失败，请重试');
    }
  }

  /// 日志只记 host/来源/平台数/耗时，不记脚本内容与完整链接。
  void _logImport(
    SubscriptionEntry entry,
    Stopwatch sw,
    int sourceCount,
    String result,
  ) {
    AppLogger.instance.info(
      '[stage=lx-import] host=${entry.isLocal ? 'local' : (Uri.tryParse(entry.address)?.host ?? '-')} '
      'sources=$sourceCount result=${result == 'ok' ? 'ok' : 'fail'} '
      'ms=${sw.elapsedMilliseconds}',
      screen: '音乐',
      operation: 'lx-import',
    );
  }
}
