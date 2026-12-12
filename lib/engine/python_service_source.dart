import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/logging/app_logger.dart';
import '../core/models/live_source.dart';
import '../data/live_registry.dart';
import 'python_bridge.dart';

/// R75：服务型 PY 直播源支持（改 App 兼容源，不改源）。
///
/// 背景：有一类 .py 源不是 TVBox Spider，而是独立 HTTP 服务
/// 脚本——自己 argparse 收端口、ThreadingHTTPServer +
/// serve_forever，对外提供 /health 与 /all.m3u 聚合订阅，
/// 频道清单（/<slug>.m3u8）分片直连上游 CDN。旧链把这种
/// 文件当蜘蛛 init 验活必失败（无 Spider 类、模块级无
/// homeContent 等函数，runner 回退模块本身后 init 缺失或
/// home 调用 AttributeError）。
///
/// 兼容方式：识别形态 → 在 serious_python 宿主里以线程按
/// __main__ 语义运行脚本原件（runpy + sys.argv 注入 App
/// 选定的空闲端口与脚本自带开关，如 --no-4k 跳过 iOS 跑
/// 不了的外部二进制后端——用它自己的命令行开关，不是改
/// 源）→ 轮询 /health 就绪 → 把 http://127.0.0.1:<port>/
/// all.m3u 注册进现有直播体系（LiveRegistry），频道进直播
/// 页、点频道走现有直播播放链。源文件一字不改。

/// PY 源形态（静态识别结果）。
enum PySourceShape { spider, service, unknown }

/// 端口传参约定（静态识别）：位置参数 / --port 选项 / 无。
enum PyPortArgStyle { positional, flag, none }

/// 一次静态识别的全部特征（日志与可读错误共用，不编造）。
class PyShapeInfo {
  const PyShapeInfo({
    required this.shape,
    required this.hasSpiderClass,
    required this.hasSpiderFunctions,
    required this.hasHttpServer,
    required this.hasServeForever,
    required this.hasMainGuard,
    required this.portArgStyle,
    required this.supportsNo4k,
    required this.hasHealthRoute,
    required this.hasAllM3uRoute,
  });

  final PySourceShape shape;
  final bool hasSpiderClass;
  final bool hasSpiderFunctions;
  final bool hasHttpServer;
  final bool hasServeForever;
  final bool hasMainGuard;
  final PyPortArgStyle portArgStyle;

  /// 脚本自带 --no-4k 开关（文本含该字面量才传，argparse
  /// 对未知参数会直接退出，绝不乱传）。
  final bool supportsNo4k;
  final bool hasHealthRoute;
  final bool hasAllM3uRoute;

  String get summary => 'shape=${shape.name} spiderClass=$hasSpiderClass '
      'spiderFns=$hasSpiderFunctions httpServer=$hasHttpServer '
      'serveForever=$hasServeForever mainGuard=$hasMainGuard '
      'portArg=${portArgStyle.name} no4k=$supportsNo4k '
      'health=$hasHealthRoute allM3u=$hasAllM3uRoute';

  /// 按脚本自带约定拼 argv：[脚本路径, 端口, 自带开关…]。
  /// 无端口约定返回 null（调用方给可读错误，不猜端口）。
  List<String>? argvFor(String path, int port) {
    final argv = <String>[path];
    switch (portArgStyle) {
      case PyPortArgStyle.positional:
        argv.add('$port');
      case PyPortArgStyle.flag:
        argv.addAll(<String>['--port', '$port']);
      case PyPortArgStyle.none:
        return null;
    }
    if (supportsNo4k) argv.add('--no-4k');
    return argv;
  }
}

/// 静态识别 PY 源形态（只读文本，绝不执行）。
///
/// 规则（顺序即优先级）：
/// 1. 蜘蛛型：顶格 `class Spider`，或模块级蜘蛛函数
///    （homeContent/searchContent/categoryContent 任一顶格
///    def，runner 本就支持模块级函数回退）→ 现有链。
///    同时含 HTTP 服务特征也走蜘蛛链（保持既有行为，
///    日志 summary 可见双特征）。
/// 2. 服务型：无蜘蛛特征，且含 HTTPServer/
///    ThreadingHTTPServer 字面量 + serve_forever 调用。
///    main 守卫不作硬条件（顶层直接起服务的脚本 runpy
///    同样能跑），只记特征。端口约定另行识别：文本含
///    `--port` → 选项式；含 argparse 且含 port 字面量，
///    或读 sys.argv → 位置参数式；都没有 → none，激活时
///    给可读错误（不知道怎么把端口告诉它，不猜默认端口
///    硬连——默认端口可能被占且无法停服/换端口）。
/// 3. 其余 unknown：激活时给可读错误并列出缺失特征。
PyShapeInfo classifyPySourceText(String text) {
  final hasSpiderClass =
      RegExp(r'^\s*class\s+Spider\b', multiLine: true).hasMatch(text);
  final hasSpiderFunctions = RegExp(
    r'^def\s+(homeContent|searchContent|categoryContent|getHomeContent)\s*\(',
    multiLine: true,
  ).hasMatch(text);
  final hasHttpServer = text.contains('ThreadingHTTPServer') ||
      RegExp(r'\bHTTPServer\b').hasMatch(text);
  final hasServeForever = text.contains('serve_forever');
  final hasMainGuard = RegExp(
    r'''__name__\s*==\s*['"]__main__['"]''',
  ).hasMatch(text);
  final PyPortArgStyle portArgStyle;
  if (text.contains('--port')) {
    portArgStyle = PyPortArgStyle.flag;
  } else if ((text.contains('argparse') && text.contains('port')) ||
      text.contains('sys.argv')) {
    portArgStyle = PyPortArgStyle.positional;
  } else {
    portArgStyle = PyPortArgStyle.none;
  }
  final PySourceShape shape;
  if (hasSpiderClass || hasSpiderFunctions) {
    shape = PySourceShape.spider;
  } else if (hasHttpServer && hasServeForever) {
    shape = PySourceShape.service;
  } else {
    shape = PySourceShape.unknown;
  }
  return PyShapeInfo(
    shape: shape,
    hasSpiderClass: hasSpiderClass,
    hasSpiderFunctions: hasSpiderFunctions,
    hasHttpServer: hasHttpServer,
    hasServeForever: hasServeForever,
    hasMainGuard: hasMainGuard,
    portArgStyle: portArgStyle,
    supportsNo4k: text.contains('--no-4k'),
    hasHealthRoute: text.contains('/health'),
    hasAllM3uRoute: text.contains('/all.m3u'),
  );
}

/// 服务型 PY 源启动失败（带 stage，调用方原样展示）。
class PythonServiceException implements Exception {
  const PythonServiceException(this.stage, this.message);
  final String stage;
  final String message;
  @override
  String toString() => '[$stage] $message';
}

/// R75：服务型 PY 直播源的生命周期管理器（单例）。
///
/// 同时只跑一个服务（当前源）：切换到服务型源启动、切走/
/// 删除停止（经 LiveRegistry 构成变化监听兜底，见
/// [_onRegistryChanged]）、冷启动当前源是它时由恢复链重新
/// 拉起（端口每次重选，持久化构成里的旧端口 URL 随恢复
/// 重新登记覆盖）。服务崩了由直播页健康检查发现并自动
/// 重启一次/手动重启（[restartCurrent]）。
class PythonServiceSource extends ChangeNotifier {
  PythonServiceSource._() {
    // 切走/删除兜底：构成所属条目不再是本服务条目即停服。
    // 激活顺序是先启服务再 replaceForEntry（同 entryId），
    // 监听只在构成通知时判定，不会误杀刚启动的服务。
    LiveRegistry.instance.addListener(_onRegistryChanged);
  }

  static final PythonServiceSource instance = PythonServiceSource._();

  String _entryId = '';
  String _entryName = '';
  String _path = '';
  PyShapeInfo? _shape;
  int _port = 0;
  bool _running = false;
  bool _busy = false;
  String _lastError = '';

  String get entryId => _entryId;
  String get entryName => _entryName;
  int get port => _port;
  bool get running => _running;
  bool get busy => _busy;
  String get lastError => _lastError;

  /// 本管理器是否持有某条目的服务记录（直播页判能否重启）。
  bool manages(String entryId) =>
      entryId.isNotEmpty && _entryId == entryId && _path.isNotEmpty;

  String get baseUrl => 'http://127.0.0.1:$_port';
  String get playlistUrl => '$baseUrl/all.m3u';

  void _onRegistryChanged() {
    if (!_running || _entryId.isEmpty) return;
    final registryEntry = LiveRegistry.instance.entryId;
    if (registryEntry.isNotEmpty && registryEntry != _entryId) {
      unawaited(stop(reason: '切走当前源'));
    } else if (registryEntry.isEmpty) {
      unawaited(stop(reason: '直播构成已清空（删除/失效）'));
    }
  }

  /// 启动服务并等 /health 就绪，成功返回直播列表源条目。
  ///
  /// 幂等：同条目同文件且健康检查通过直接复用（重复点卡片
  /// 不重启服务、频道不断流）。端口冲突/脚本早死换端口
  /// 重试最多 3 次。失败抛 [PythonServiceException] 且不留
  /// 半死服务（尽力停服），调用方保持当前源不变。
  Future<LiveSourceEntry> start({
    required String entryId,
    required String entryName,
    required String path,
    required PyShapeInfo shape,
  }) async {
    if (_running && _entryId == entryId && _path == path) {
      if (await checkHealth()) {
        _entryName = entryName;
        AppLogger.instance.info(
          '服务型 PY 源已在运行，复用[stage=py-service-reuse] '
          'name=$entryName port=$_port',
          screen: '订阅',
          operation: 'pyService',
        );
        return _liveSource(entryName);
      }
      AppLogger.instance.warn(
        '服务型 PY 源健康检查失败，重启[stage=py-service-restart] '
        'name=$entryName port=$_port',
        screen: '订阅',
        operation: 'pyService',
      );
    }
    if (shape.portArgStyle == PyPortArgStyle.none) {
      throw const PythonServiceException(
        'py-service-argv',
        '识别为 HTTP 服务型 PY 源，但没找到端口传参约定'
            '（--port 选项或 argparse/sys.argv 位置参数），'
            '无法把本地端口告诉它，已拒绝启动',
      );
    }
    // 旧服务（别的条目/同条目不健康）先停，避免双服务并存；
    // 记录随即清空，启动失败不留指向旧源的重启记录。
    if (_running || _entryId.isNotEmpty) {
      await stop(reason: '启动新服务前清理');
    }
    _entryId = '';
    _entryName = '';
    _path = '';
    _shape = null;
    _busy = true;
    notifyListeners();
    try {
      Object? lastFailure;
      for (var attempt = 1; attempt <= 3; attempt++) {
        final port = await _pickFreePort();
        final argv = shape.argvFor(path, port)!;
        AppLogger.instance.info(
          '服务型 PY 源启动[stage=py-service-start] name=$entryName '
          'attempt=$attempt port=$port argv=${argv.skip(1).join(' ')} '
          '${shape.summary}',
          screen: '订阅',
          operation: 'pyService',
        );
        try {
          final status = await PythonBridge.instance.startService(
            key: entryId,
            path: path,
            argv: argv,
          );
          AppLogger.instance.info(
            '服务型 PY 源宿主回报[stage=py-service-spawn] '
            'state=${status['state']} alive=${status['alive']} '
            'captured=${status['captured']} port=${status['port']} '
            'error=${status['error']}',
            screen: '订阅',
            operation: 'pyService',
          );
          final boundPort = (status['port'] as num?)?.toInt() ?? 0;
          final effectivePort = boundPort > 0 ? boundPort : port;
          await _waitHealthy(entryId, effectivePort);
          _entryId = entryId;
          _entryName = entryName;
          _path = path;
          _shape = shape;
          _port = effectivePort;
          _running = true;
          _lastError = '';
          AppLogger.instance.info(
            '服务型 PY 源就绪[stage=py-service-ok] name=$entryName '
            'port=$_port playlist=$playlistUrl',
            screen: '订阅',
            operation: 'pyService',
          );
          return _liveSource(entryName);
        } catch (e) {
          lastFailure = e;
          AppLogger.instance.warn(
            '服务型 PY 源启动尝试失败[stage=py-service-retry] '
            'attempt=$attempt port=$port error=$e',
            screen: '订阅',
            operation: 'pyService',
          );
          // 半死服务清理后再换端口（停不掉的如实记日志，
          // 新端口不受旧端口占用影响）。
          await _stopQuietly(entryId, '启动失败清理');
        }
      }
      _lastError = '$lastFailure';
      throw PythonServiceException(
        'py-service-start',
        '服务型 PY 源启动失败（已换端口重试 3 次）：$lastFailure',
      );
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  LiveSourceEntry _liveSource(String entryName) => LiveSourceEntry(
        name: entryName,
        url: playlistUrl,
        // origin 标记供直播页识别：健康检查/自动重启只对
        // 本机服务源做，普通远程列表源不走这条。
        origin: 'py-service',
      );

  /// 轮询 /health 直到就绪（上限 15 秒）。脚本线程早死
  /// （端口被占/语法错/依赖缺失）经 svcStatus 立即暴露，
  /// 不等满超时。/health 回非 200 但有 HTTP 响应连续 3 次
  /// 视为服务已起（个别脚本无 /health 路由），最终由
  /// /all.m3u 频道拉取验活判定，不在此误杀。
  Future<void> _waitHealthy(String entryId, int port) async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    var httpResponses = 0;
    var polls = 0;
    while (DateTime.now().isBefore(deadline)) {
      polls++;
      try {
        final resp = await http
            .get(Uri.parse('http://127.0.0.1:$port/health'))
            .timeout(const Duration(seconds: 2));
        if (resp.statusCode == 200) {
          AppLogger.instance.info(
            '服务型 PY 源 /health 就绪[stage=py-service-health] '
            'port=$port polls=$polls',
            screen: '订阅',
            operation: 'pyService',
          );
          return;
        }
        httpResponses++;
        if (httpResponses >= 3) {
          AppLogger.instance.warn(
            '服务型 PY 源 /health 非 200 但服务有响应'
            '[stage=py-service-health] port=$port '
            'status=${resp.statusCode}，以 /all.m3u 验活为准',
            screen: '订阅',
            operation: 'pyService',
          );
          return;
        }
      } catch (_) {
        // 连接拒绝 = 还没监听，继续轮询。
      }
      // 线程已死就别等了：把脚本异常/日志尾带出来。
      if (polls % 4 == 0) {
        try {
          final status =
              await PythonBridge.instance.serviceStatus(entryId);
          if (status['alive'] != true) {
            final tail = (status['logTail'] as List?)
                    ?.map((e) => e.toString())
                    .join(' | ') ??
                '';
            throw PythonServiceException(
              'py-service-exit',
              '脚本线程已退出 state=${status['state']} '
                  'error=${status['error']}'
                  '${tail.isEmpty ? '' : ' 日志尾：$tail'}',
            );
          }
        } on PythonServiceException {
          rethrow;
        } catch (_) {
          // 状态查询失败不阻断健康轮询。
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    throw PythonServiceException(
      'py-service-health',
      '服务 15 秒内 /health 未就绪（port=$port），脚本可能卡在启动期',
    );
  }

  /// 单次健康检查（直播页进页/播放前用，有界 2 秒）。
  Future<bool> checkHealth() async {
    if (!_running || _port <= 0) return false;
    try {
      final resp = await http
          .get(Uri.parse('$baseUrl/health'))
          .timeout(const Duration(seconds: 2));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// 直播页重启入口：停旧起新并把新端口 URL 重新登记进
  /// 直播构成（构成快照沿用现有，频道缓存随构成替换清空）。
  /// 成功返回 true；无服务记录（冷启动恢复未完成）返回
  /// false，调用方走全链换源重建。
  Future<bool> restartCurrent() async {
    if (_entryId.isEmpty || _path.isEmpty || _shape == null) {
      return false;
    }
    final entryId = _entryId;
    final entryName = _entryName;
    final path = _path;
    final shape = _shape!;
    AppLogger.instance.info(
      '服务型 PY 源手动/自动重启[stage=py-service-restart] '
      'name=$entryName oldPort=$_port',
      screen: '直播',
      operation: 'pyService',
    );
    await stop(reason: '重启');
    final source = await start(
      entryId: entryId,
      entryName: entryName,
      path: path,
      shape: shape,
    );
    // 验活频道列表再登记，登记的构成一定能拉到频道。
    await LiveRegistry.instance.fetchChannels(source, force: true);
    await LiveRegistry.instance.replaceForEntry(
      entryId: entryId,
      entryName: entryName,
      extract: LiveExtract(sources: <LiveSourceEntry>[source]),
      composition: LiveRegistry.instance.composition,
    );
    return true;
  }

  /// 停服并清记录。捕获不到 server 实例时宿主回报
  /// stopped=false——如实记日志（线程无法强杀，端口可能
  /// 仍被占，下次启动换新端口不受影响），不假装已停。
  Future<void> stop({required String reason}) async {
    final entryId = _entryId;
    final wasRunning = _running;
    _running = false;
    _port = 0;
    if (entryId.isEmpty) {
      notifyListeners();
      return;
    }
    // 记录保留 entryId/path/shape 供 restartCurrent 使用；
    // 切走/删除时由调用方语义决定是否 forget（见 forget）。
    notifyListeners();
    if (!wasRunning) return;
    await _stopQuietly(entryId, reason);
  }

  Future<void> _stopQuietly(String entryId, String reason) async {
    try {
      final result = await PythonBridge.instance.stopService(entryId);
      AppLogger.instance.info(
        '服务型 PY 源停服[stage=py-service-stop] reason=$reason '
        'stopped=${result['stopped']} state=${result['state']} '
        'error=${result['error']}',
        screen: '订阅',
        operation: 'pyService',
      );
      if (result['stopped'] != true) {
        AppLogger.instance.warn(
          '服务型 PY 源未能主动停服[stage=py-service-stop-failed] '
          'reason=$reason error=${result['error']}；脚本线程'
          '可能仍在后台监听旧端口，杀进程可清除',
          screen: '订阅',
          operation: 'pyService',
        );
      }
    } catch (e) {
      AppLogger.instance.warn(
        '服务型 PY 源停服调用失败[stage=py-service-stop] '
        'reason=$reason error=$e',
        screen: '订阅',
        operation: 'pyService',
      );
    }
  }

  /// 删除条目时彻底忘记服务记录（停服 + 清 entry/path，
  /// 之后直播页不再对已删源尝试重启）。
  Future<void> forget(String entryId) async {
    if (_entryId != entryId) return;
    await stop(reason: '删除源');
    _entryId = '';
    _entryName = '';
    _path = '';
    _shape = null;
    _lastError = '';
    notifyListeners();
  }

  /// 选空闲本地端口：绑 loopback 0 号端口拿到系统分配后
  /// 立即释放给脚本用（释放与脚本绑定之间有极小竞态，
  /// 被抢占时启动失败换端口重试兜底）。
  Future<int> _pickFreePort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  /// 脚本日志尾（诊断用，失败时拼进日志）。
  Future<List<String>> logTail() async {
    if (_entryId.isEmpty) return const <String>[];
    try {
      final status = await PythonBridge.instance.serviceStatus(_entryId);
      final tail = status['logTail'];
      return tail is List
          ? tail.map((e) => e.toString()).toList()
          : const <String>[];
    } catch (_) {
      return const <String>[];
    }
  }
}

/// 服务型源频道列表验活共用：拉 /all.m3u 并解析频道数，
/// 失败抛带 stage 的可读错误（激活链与重启链同口径）。
/// 复用 LiveRegistry.fetchChannels 的解析与缓存，登记后
/// 直播页进页直接命中缓存。
Future<int> verifyPyServicePlaylist(LiveSourceEntry source) async {
  final channels =
      await LiveRegistry.instance.fetchChannels(source, force: true);
  return channels.length;
}

/// 静态读文件文本分类（导入/激活共用；读失败回 unknown
/// 特征全空，调用方按各自口径报错，不在此抛）。
Future<PyShapeInfo> classifyPyFile(String path) async {
  try {
    final bytes = await File(path).readAsBytes();
    return classifyPySourceText(utf8.decode(bytes, allowMalformed: true));
  } catch (_) {
    return classifyPySourceText('');
  }
}
