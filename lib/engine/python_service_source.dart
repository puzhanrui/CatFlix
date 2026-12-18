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
    required this.portArgEvidence,
    required this.supportsNo4k,
    required this.supportsNoEngine,
    required this.supportsDataDir,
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

  /// 端口约定判定依据（stage 日志用，如
  /// `add_argument-positional` / `add_argument-flag` /
  /// `argv-flag` / `argv-positional` / `weak-positional` /
  /// `none`），真机日志一眼看出走了哪条规则。
  final String portArgEvidence;

  /// 脚本自带 --no-4k 开关（须是它自己的参数声明或
  /// sys.argv 手工判断才传；全文出现字面量不算——可能
  /// 只是注释/子进程参数，argparse 对未知参数直接退出）。
  final bool supportsNo4k;

  /// R92：脚本自带 --no-engine 开关（ysp-live v9.4 类：
  /// 设备协议纯脚本内、只有关 WASM 伴生引擎的开关）。
  /// 这类脚本传 --no-engine 且绝不传 --no-4k——后者会
  /// 关掉设备协议，只剩 JCE 通道返回 empty m3u8，
  /// 每频道「暂无数据」（真机 2026-12-13，用户自建
  /// 同脚本 m3u 能播 CCTV6 1080p 证实）。判定标准与
  /// supportsNo4k 相同：只认它自己的参数声明/手工
  /// argv 判断。
  final bool supportsNoEngine;

  /// R94：脚本声明 --data-dir（持久化目录参数）。声明才传，
  /// 指向脚本目录下可写子目录，避免设备状态文件因目录
  /// 不可写落不下来、每次冷启动重新注册。判定同上。
  final bool supportsDataDir;
  final bool hasHealthRoute;
  final bool hasAllM3uRoute;

  String get summary => 'shape=${shape.name} spiderClass=$hasSpiderClass '
      'spiderFns=$hasSpiderFunctions httpServer=$hasHttpServer '
      'serveForever=$hasServeForever mainGuard=$hasMainGuard '
      'portArg=${portArgStyle.name}($portArgEvidence) '
      'no4k=$supportsNo4k noEngine=$supportsNoEngine '
      'dataDir=$supportsDataDir '
      'health=$hasHealthRoute allM3u=$hasAllM3uRoute';

  /// 按脚本自带约定拼 argv：[脚本路径, 端口, 自带开关…]。
  /// 无端口约定返回 null（调用方给可读错误，不猜端口）。
  List<String>? argvFor(String path, int port, {String? dataDir}) {
    final argv = <String>[path];
    switch (portArgStyle) {
      case PyPortArgStyle.positional:
        argv.add('$port');
      case PyPortArgStyle.flag:
        argv.addAll(<String>['--port', '$port']);
      case PyPortArgStyle.none:
        return null;
    }
    // R92 参数策略：声明 --no-engine 的新脚本只关
    // WASM 伴生引擎、保留纯脚本内设备协议，不传
    // --no-4k；无 --no-engine 的旧脚本保持传
    // --no-4k（外部二进制手机跑不了）；两者皆无不传。
    if (supportsNoEngine) {
      argv.add('--no-engine');
    } else if (supportsNo4k) {
      argv.add('--no-4k');
    }
    if (supportsDataDir && dataDir != null && dataDir.isNotEmpty) {
      argv.addAll(<String>['--data-dir', dataDir]);
    }
    return argv;
  }

  /// R76 兜底切换后的有效形态（启动成功后存入管理器，
  /// 重启沿用纠正后的约定，不再重蹈误判）。
  PyShapeInfo withPortArgStyle(PyPortArgStyle style, String evidence) =>
      PyShapeInfo(
        shape: shape,
        hasSpiderClass: hasSpiderClass,
        hasSpiderFunctions: hasSpiderFunctions,
        hasHttpServer: hasHttpServer,
        hasServeForever: hasServeForever,
        hasMainGuard: hasMainGuard,
        portArgStyle: style,
        portArgEvidence: evidence,
        supportsNo4k: supportsNo4k,
        supportsNoEngine: supportsNoEngine,
        supportsDataDir: supportsDataDir,
        hasHealthRoute: hasHealthRoute,
        hasAllM3uRoute: hasAllM3uRoute,
      );

  /// R76：--no-4k 被脚本报 unrecognized 时去掉它重试的
  /// 有效形态（识别误判的兜底，见 start 的重试链）。
  PyShapeInfo withoutNo4k() => PyShapeInfo(
        shape: shape,
        hasSpiderClass: hasSpiderClass,
        hasSpiderFunctions: hasSpiderFunctions,
        hasHttpServer: hasHttpServer,
        hasServeForever: hasServeForever,
        hasMainGuard: hasMainGuard,
        portArgStyle: portArgStyle,
        portArgEvidence: portArgEvidence,
        supportsNo4k: false,
        supportsNoEngine: supportsNoEngine,
        supportsDataDir: supportsDataDir,
        hasHealthRoute: hasHealthRoute,
        hasAllM3uRoute: hasAllM3uRoute,
      );

  /// R92：--no-engine 被脚本报 unrecognized 时去掉它
  /// 重试的有效形态（同 withoutNo4k 兜底）。去掉后
  /// 若脚本同时声明 --no-4k，argvFor 会按旧策略补传
  /// --no-4k——识别误判时行为与 R91 一致。
  PyShapeInfo withoutNoEngine() => PyShapeInfo(
        shape: shape,
        hasSpiderClass: hasSpiderClass,
        hasSpiderFunctions: hasSpiderFunctions,
        hasHttpServer: hasHttpServer,
        hasServeForever: hasServeForever,
        hasMainGuard: hasMainGuard,
        portArgStyle: portArgStyle,
        portArgEvidence: portArgEvidence,
        supportsNo4k: supportsNo4k,
        supportsNoEngine: false,
        supportsDataDir: supportsDataDir,
        hasHealthRoute: hasHealthRoute,
        hasAllM3uRoute: hasAllM3uRoute,
      );
  /// R94：--data-dir 被拒时去掉重试的有效形态。
  PyShapeInfo withoutDataDir() => PyShapeInfo(
        shape: shape,
        hasSpiderClass: hasSpiderClass,
        hasSpiderFunctions: hasSpiderFunctions,
        hasHttpServer: hasHttpServer,
        hasServeForever: hasServeForever,
        hasMainGuard: hasMainGuard,
        portArgStyle: portArgStyle,
        portArgEvidence: portArgEvidence,
        supportsNo4k: supportsNo4k,
        supportsNoEngine: supportsNoEngine,
        supportsDataDir: false,
        hasHealthRoute: hasHealthRoute,
        hasAllM3uRoute: hasAllM3uRoute,
      );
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
///    同样能跑），只记特征。端口约定另行识别（见
///    [_detectPortArgStyle]，R76 修：只认脚本自己的参数
///    声明/手工 argv 解析，全文出现 `--port` 字面量不算
///    ——ysp-live.py 给外部 4K 二进制传 `--port`，R75
///    全文 contains 误判选项式，真机 SystemExit(2)
///    unrecognized arguments: --port）；识别不到 → none，
///    激活时给可读错误（不知道怎么把端口告诉它，不猜
///    默认端口硬连——默认端口可能被占且无法停服/换端口）。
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
  final portArg = _detectPortArgStyle(text);
  final portArgStyle = portArg.$1;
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
    portArgEvidence: portArg.$2,
    supportsNo4k: _detectOwnFlag(text, '--no-4k'),
    supportsNoEngine: _detectOwnFlag(text, '--no-engine'),
    supportsDataDir: _detectOwnFlag(text, '--data-dir'),
    hasHealthRoute: text.contains('/health'),
    hasAllM3uRoute: text.contains('/all.m3u'),
  );
}

/// 收集脚本自己参数声明的打头字符串字面量组：
/// `add_argument('port', …)` → ['port']（位置参数）、
/// `add_argument('-p', '--port', …)` → ['-p', '--port']
/// （选项式）、click 的 option/argument 同理。只取声明
/// 开头连续的字面量（help= 等后面的字符串不算），
/// 注释/子进程命令里的 `--port` 字面量不在声明里，
/// 不会被误认（R75 全文 contains 的误判根源）。
List<List<String>> _declaredArgTokens(String text) {
  final groups = <List<String>>[];
  final callPattern = RegExp(
    r'(?:add_argument|click\.option|click\.argument)\s*\(([^)]*)\)',
  );
  final literalPattern = RegExp(r'''['"]([^'"]*)['"]''');
  for (final call in callPattern.allMatches(text)) {
    final args = call.group(1) ?? '';
    final tokens = <String>[];
    var cursor = 0;
    for (final literal in literalPattern.allMatches(args)) {
      // 字面量之间只允许空白与逗号；出现 type=/help=
      // 等代码即声明的打头部分结束，后面不再收集。
      final gap = args.substring(cursor, literal.start);
      if (!RegExp(r'^[\s,]*$').hasMatch(gap)) break;
      tokens.add(literal.group(1) ?? '');
      cursor = literal.end;
    }
    if (tokens.isNotEmpty) groups.add(tokens);
  }
  return groups;
}

/// 端口传参约定识别（R76）。优先级（强→弱，返回
/// (约定, 判定依据)）：
/// 1. argparse/click 声明：打头字面量含 `--port` →
///    选项式；首字面量恰为 `port` → 位置式。两者都
///    声明（罕见）取选项式，启动兜底切换仍可纠正。
/// 2. sys.argv 手工解析：`'--port' in sys.argv` /
///    `argv.index('--port')` / `startswith('--port=')` /
///    `== '--port'`（getopt 循环）→ 选项式；getopt
///    长选项表含 `port=`/`port:` → 选项式；
///    `sys.argv[1]` → 位置式。
/// 3. 弱证据（argparse+port 字面量，或读 sys.argv 但
///    看不出拼法）：猜位置式——这类服务脚本位置参数
///    更常见，且猜错有启动期 unrecognized 兜底切换
///    纠正（见 start），不会像 R75 那样换端口盲重试。
/// 4. 全无证据 → none，拒绝启动给可读错误，不猜。
(PyPortArgStyle, String) _detectPortArgStyle(String text) {
  final declared = _declaredArgTokens(text);
  final declaredFlag =
      declared.any((tokens) => tokens.contains('--port'));
  final declaredPositional =
      declared.any((tokens) => tokens.first == 'port');
  if (declaredFlag && declaredPositional) {
    return (PyPortArgStyle.flag, 'add_argument-both-flag');
  }
  if (declaredFlag) {
    return (PyPortArgStyle.flag, 'add_argument-flag');
  }
  if (declaredPositional) {
    return (PyPortArgStyle.positional, 'add_argument-positional');
  }
  final manualFlag = RegExp(
        r'''['"]--port=?['"]\s+in\s+(?:sys\.)?argv'''
        r'''|(?:sys\.)?argv\.(?:index|count)\(\s*['"]--port['"]'''
        r'''|\.startswith\(\s*['"]--port='''
        r'''|==\s*['"]--port['"]''',
      ).hasMatch(text) ||
      (text.contains('getopt') &&
          RegExp(r'''['"]port[:=]['"]''').hasMatch(text));
  if (manualFlag) {
    return (PyPortArgStyle.flag, 'argv-flag');
  }
  if (RegExp(r'(?:sys\.)?argv\[\s*1\s*\]').hasMatch(text)) {
    return (PyPortArgStyle.positional, 'argv-positional');
  }
  if ((text.contains('argparse') &&
          RegExp(r'\bport\b').hasMatch(text)) ||
      text.contains('sys.argv')) {
    return (PyPortArgStyle.positional, 'weak-positional');
  }
  return (PyPortArgStyle.none, 'none');
}

/// 脚本自己的开关（--no-4k / --no-engine，R76 扫查、
/// R92 泛化）：只认参数声明打头字面量、sys.argv 手工
/// 判断、getopt 长选项表；注释/子进程/帮助文本里的
/// 字面量不算，误传会被 argparse 以 unrecognized
/// arguments 拒绝。识别仍可能漏（动态拼名等），启动期
/// 有去掉重试兜底。
bool _detectOwnFlag(String text, String flag) {
  if (_declaredArgTokens(text)
      .any((tokens) => tokens.contains(flag))) {
    return true;
  }
  final escaped = RegExp.escape(flag);
  if (RegExp(
    "['\"]$escaped['\"]\\s+in\\s+(?:sys\\.)?argv"
    "|\\.startswith\\(\\s*['\"]$escaped"
    "|==\\s*['\"]$escaped['\"]",
  ).hasMatch(text)) {
    return true;
  }
  final bare = flag.replaceFirst('--', '');
  return text.contains('getopt') &&
      RegExp("['\"]${RegExp.escape(bare)}['\"]").hasMatch(text);
}

/// 启动失败是否参数类（传参约定大概率猜错）：argparse
/// 拒绝未知参数/缺必填参数都以 SystemExit(2) 退出，
/// 日志尾含其原文。端口占用（OSError Address already
/// in use）、语法/依赖错误不命中，仍走换端口重试。
bool _isArgStyleFailure(String failureText) =>
    failureText.contains('unrecognized arguments') ||
    failureText.contains('the following arguments are required') ||
    failureText.contains('SystemExit(2)');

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

  /// R126：独立服务标记（服务页启动）。独立服务不随换源
  /// 停服、重启不整体替换直播构成，只更新服务订阅源。
  bool _standalone = false;
  bool get standalone => _standalone;

  /// R128：固定端口（独立服务，0=自动选空闲端口）。
  /// 固定时每次启动/重启都用同一端口，订阅地址稳定；
  /// 被占用明确报错，不偷偷换端口。
  int _fixedPort = 0;

  /// R94：源日志增量游标与诊断限频。
  int _logSeq = 0;
  DateTime? _lastDiagAt;

  /// R76 并发启动互斥：进行中的启动（冷启动恢复与手动
  /// 换源可能同时启动同一服务，真机日志 attempt 计数
  /// 交叉、双方停服清理互清记录 state=none）。同条目
  /// 同文件后来者等待并复用这次启动结果；不同条目排队
  /// 等它落定再启动，绝不双开抢端口/互清宿主记录。
  Future<LiveSourceEntry>? _startInFlight;
  String _startInFlightEntryId = '';
  String _startInFlightPath = '';
  int _startInFlightRunId = 0;
  int _startRunSeq = 0;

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
    if (_standalone) return;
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
  /// 重试最多 3 次；R76：参数类失败（SystemExit(2) /
  /// unrecognized arguments / 缺必填参数）先自动换另一
  /// 种端口传参约定重试一次（位置式↔选项式，不消耗换
  /// 端口次数），--no-4k 被报 unrecognized 时去掉它
  /// 重试一次——识别误判不再换端口盲重试 3 次同错。
  /// 失败抛 [PythonServiceException] 且不留
  /// 半死服务（尽力停服），调用方保持当前源不变。
  Future<LiveSourceEntry> start({
    required String entryId,
    required String entryName,
    required String path,
    required PyShapeInfo shape,
    bool standalone = false,
    int fixedPort = 0,
  }) async {
    _standalone = standalone;
    _fixedPort = fixedPort;
    final inFlight = _startInFlight;
    if (inFlight != null) {
      if (_startInFlightEntryId == entryId &&
          _startInFlightPath == path) {
        // 同一源已有启动进行中：等待并复用其结果（失败
        // 同因抛出，不再重复一轮注定同错的启动）。
        AppLogger.instance.info(
          '服务型 PY 源已有启动进行中，复用等待'
          '[stage=py-service-start-join] name=$entryName '
          'run=$_startInFlightRunId',
          screen: '订阅',
          operation: 'pyService',
        );
        await inFlight;
        return _liveSource(entryName);
      }
      // 不同源：排队等当前启动落定（成败都等），再走
      // 自己的启动（届时会先停旧服务），不双开。
      AppLogger.instance.info(
        '服务型 PY 源启动排队等待'
        '[stage=py-service-start-queue] name=$entryName '
        'waitingRun=$_startInFlightRunId '
        'waitingEntry=$_startInFlightEntryId',
        screen: '订阅',
        operation: 'pyService',
      );
      try {
        await inFlight;
      } catch (_) {
        // 前一次启动失败不阻断本次排队启动。
      }
      return start(
        entryId: entryId,
        entryName: entryName,
        path: path,
        shape: shape,
        standalone: standalone,
        fixedPort: fixedPort,
      );
    }
    final runId = ++_startRunSeq;
    final completer = Completer<LiveSourceEntry>();
    _startInFlight = completer.future;
    _startInFlightEntryId = entryId;
    _startInFlightPath = path;
    _startInFlightRunId = runId;
    // 无复用等待者时失败不算未处理异步错误（等待者
    // 仍从 completer.future 收到同一失败）。
    unawaited(
      completer.future.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {},
      ),
    );
    try {
      final source = await _startOnce(
        entryId: entryId,
        entryName: entryName,
        path: path,
        shape: shape,
        runId: runId,
      );
      completer.complete(source);
      return source;
    } catch (e, stack) {
      completer.completeError(e, stack);
      rethrow;
    } finally {
      if (identical(_startInFlight, completer.future)) {
        _startInFlight = null;
        _startInFlightEntryId = '';
        _startInFlightPath = '';
        _startInFlightRunId = 0;
      }
    }
  }

  Future<LiveSourceEntry> _startOnce({
    required String entryId,
    required String entryName,
    required String path,
    required PyShapeInfo shape,
    required int runId,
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
      // R76 有效形态：兜底切换/去掉 --no-4k 后更新，
      // 成功时存入 _shape，重启沿用纠正后的约定。
      var effectiveShape = shape;
      var styleSwitched = false;
      var no4kDropped = false;
      var noEngineDropped = false;
      var dataDirDropped = false;
      // R94：脚本声明 --data-dir 时指向脚本目录下可写
      // 子目录（localsources 沙盒内），设备状态持久化。
      String? dataDir;
      if (effectiveShape.supportsDataDir) {
        try {
          final dir = Directory(
              '${File(path).parent.path}/.catflix-data');
          await dir.create(recursive: true);
          dataDir = dir.path;
        } catch (_) {
          dataDir = null;
        }
      }
      for (var attempt = 1; attempt <= 3; attempt++) {
        final int port;
        if (_fixedPort > 0) {
          // R128 固定端口：先探占用（重启时旧线程可能
          // 还没释放，短重试几次），真被占明确报错，
          // 不换端口偷偷改订阅地址。
          var free = false;
          for (var probe = 0; probe < 6 && !free; probe++) {
            try {
              final socket = await ServerSocket.bind(
                  InternetAddress.loopbackIPv4, _fixedPort);
              await socket.close();
              free = true;
            } catch (_) {
              await Future<void>.delayed(
                  const Duration(milliseconds: 400));
            }
          }
          if (!free) {
            throw PythonServiceException(
              'py-service-port',
              '固定端口 $_fixedPort 被占用，服务没启动。'
                  '关掉占用该端口的程序，或在服务页改一个固定端口再启动',
            );
          }
          port = _fixedPort;
        } else {
          port = await _pickFreePort();
        }
        final argv = effectiveShape.argvFor(path, port,
            dataDir: dataDirDropped ? null : dataDir)!;
        AppLogger.instance.info(
          '服务型 PY 源启动[stage=py-service-start] name=$entryName '
          'run=$runId attempt=$attempt port=$port '
          'argv=${argv.skip(1).join(' ')} '
          'styleSwitched=$styleSwitched no4kDropped=$no4kDropped '
          'noEngineDropped=$noEngineDropped '
          '${effectiveShape.summary}',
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
          _shape = effectiveShape;
          _port = effectivePort;
          _running = true;
          _lastError = '';
          AppLogger.instance.info(
            '服务型 PY 源就绪[stage=py-service-ok] name=$entryName '
            'run=$runId port=$_port playlist=$playlistUrl',
            screen: '订阅',
            operation: 'pyService',
          );
          _logSeq = 0;
          // R94：启动后延时收一轮源自身日志（设备注册等
          // 异步初始化在 /health 就绪后才跑）。
          unawaited(Future<void>.delayed(
              const Duration(seconds: 6),
              () => dumpDiagnostics(reason: 'started')));
          return _liveSource(entryName);
        } catch (e) {
          lastFailure = e;
          AppLogger.instance.warn(
            '服务型 PY 源启动尝试失败[stage=py-service-retry] '
            'attempt=$attempt port=$port error=$e',
            screen: '订阅',
            operation: 'pyService',
          );
          // 半死服务清理后再重试（停不掉的如实记日志，
          // 新端口不受旧端口占用影响）。
          await _stopQuietly(entryId, '启动失败清理');
          // R76 参数类失败兜底：换约定/去掉 --no-4k
          // 各重试一次，不消耗换端口次数（attempt--）。
          // 判定看错误文本（脚本日志尾含 argparse 原文）：
          // unrecognized 明确点名 --no-4k 先去掉它；
          // 其余参数类失败换另一种端口传参约定。
          final failureText = '$e';
          if (!dataDirDropped &&
              effectiveShape.supportsDataDir &&
              failureText.contains('unrecognized arguments') &&
              failureText.contains('--data-dir')) {
            dataDirDropped = true;
            effectiveShape = effectiveShape.withoutDataDir();
            attempt--;
            AppLogger.instance.warn(
              '服务型 PY 源 --data-dir 被脚本拒绝，去掉后重试'
              '[stage=py-service-argv-fallback] name=$entryName',
              screen: '订阅',
              operation: 'pyService',
            );
          } else if (!noEngineDropped &&
              effectiveShape.supportsNoEngine &&
              failureText.contains('unrecognized arguments') &&
              failureText.contains('--no-engine')) {
            noEngineDropped = true;
            effectiveShape = effectiveShape.withoutNoEngine();
            attempt--;
            AppLogger.instance.warn(
              '服务型 PY 源 --no-engine 被脚本拒绝，去掉后重试'
              '[stage=py-service-argv-fallback] name=$entryName '
              'portArg=${effectiveShape.portArgStyle.name} '
              '(${effectiveShape.portArgEvidence})',
              screen: '订阅',
              operation: 'pyService',
            );
          } else if (!no4kDropped &&
              effectiveShape.supportsNo4k &&
              failureText.contains('unrecognized arguments') &&
              failureText.contains('--no-4k')) {
            no4kDropped = true;
            effectiveShape = effectiveShape.withoutNo4k();
            attempt--;
            AppLogger.instance.warn(
              '服务型 PY 源 --no-4k 被脚本拒绝，去掉后重试'
              '[stage=py-service-argv-fallback] name=$entryName '
              'portArg=${effectiveShape.portArgStyle.name} '
              '(${effectiveShape.portArgEvidence})',
              screen: '订阅',
              operation: 'pyService',
            );
          } else if (!styleSwitched && _isArgStyleFailure(failureText)) {
            styleSwitched = true;
            final from = effectiveShape.portArgStyle;
            final to = from == PyPortArgStyle.flag
                ? PyPortArgStyle.positional
                : PyPortArgStyle.flag;
            effectiveShape = effectiveShape.withPortArgStyle(
              to,
              'fallback-from-${from.name}',
            );
            attempt--;
            AppLogger.instance.warn(
              '服务型 PY 源端口传参约定切换重试'
              '[stage=py-service-argv-fallback] name=$entryName '
              'from=${from.name} to=${to.name}',
              screen: '订阅',
              operation: 'pyService',
            );
          }
        }
      }
      _lastError = '$lastFailure';
      throw PythonServiceException(
        'py-service-start',
        '服务型 PY 源启动失败（portArg='
            '${effectiveShape.portArgStyle.name}'
            '(${effectiveShape.portArgEvidence}) '
            '兜底切换=${styleSwitched ? '已换约定' : '未触发'}'
            '${no4kDropped ? '、已去掉 --no-4k' : ''}'
            '${noEngineDropped ? '、已去掉 --no-engine' : ''}，'
            '换端口重试 3 次）：$lastFailure',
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
        origin: _standalone ? 'service' : 'py-service',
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

  /// 等进行中的启动落定（成败都等，失败由启动方报告）。
  /// 只供 restartCurrent/forget 用；start 链内部绝不调用
  /// （会等自己死锁），其清理停服走 stop 直达。
  Future<void> _awaitStartSettled() async {
    final inFlight = _startInFlight;
    if (inFlight == null) return;
    try {
      await inFlight;
    } catch (_) {
      // 启动失败已由启动调用方处理。
    }
  }

  /// 直播页重启入口：停旧起新并把新端口 URL 重新登记进
  /// 直播构成（构成快照沿用现有，频道缓存随构成替换清空）。
  /// 成功返回 true；无服务记录（冷启动恢复未完成）返回
  /// false，调用方走全链换源重建。
  Future<bool> restartCurrent() async {
    // R76：有启动进行中先等它落定再读记录/停服，避免
    // stop 掉正在启动的服务、随后 start 又复用其结果。
    await _awaitStartSettled();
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
    final wasStandalone = _standalone;
    await stop(reason: '重启');
    final source = await start(
      entryId: entryId,
      entryName: entryName,
      path: path,
      shape: shape,
      standalone: wasStandalone,
      fixedPort: _fixedPort,
    );
    // 验活频道列表再登记，登记的构成一定能拉到频道。
    await LiveRegistry.instance.fetchChannels(source, force: true);
    if (wasStandalone) {
      // R126：独立服务重启只更新服务订阅源地址（端口可能
      // 变），不整体替换当前源直播构成。
      await LiveRegistry.instance.addOrUpdateServiceSource(
        LiveSourceEntry(
            name: entryName, url: source.url, origin: 'service'),
      );
      return true;
    }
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
    // R76：该条目正在启动时记录已被清空，先等启动落定
    // 再判定/停服，否则启动完成会留下一个已删源的服务。
    if (_startInFlightEntryId == entryId) {
      await _awaitStartSettled();
    }
    if (_entryId != entryId) return;
    await stop(reason: '删除源');
    _entryId = '';
    _entryName = '';
    _path = '';
    _shape = null;
    _standalone = false;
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

  /// R94：把源自身日志增量 + /diag 摘要写进 App 运行
  /// 日志。启动后与频道播放失败时调用，60 秒限频防刷屏。
  /// 脱敏：完整 URL 只留 scheme://host，疑似令牌长串打码。
  Future<void> dumpDiagnostics({required String reason}) async {
    if (_entryId.isEmpty) return;
    final now = DateTime.now();
    if (_lastDiagAt != null &&
        now.difference(_lastDiagAt!) <
            const Duration(seconds: 60)) {
      return;
    }
    _lastDiagAt = now;
    try {
      final result = await PythonBridge.instance
          .serviceLogs(_entryId, since: _logSeq);
      final lines = (result['lines'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          const <String>[];
      _logSeq = (result['seq'] as num?)?.toInt() ?? _logSeq;
      AppLogger.instance.info(
        '服务型 PY 源日志[stage=py-service-log] '
        'reason=$reason lines=${lines.length} seq=$_logSeq',
        screen: '直播',
        operation: 'pyService',
      );
      for (final line in lines) {
        AppLogger.instance.info(
          '[stage=py-service-log] ${_redactServiceLog(line)}',
          screen: '直播',
          operation: 'pyService',
        );
      }
    } catch (_) {
      // 日志拉取失败不影响播放链。
    }
    if (_port > 0) {
      try {
        final resp = await http
            .get(Uri.parse('http://127.0.0.1:$_port/diag'))
            .timeout(const Duration(seconds: 3));
        if (resp.statusCode == 200) {
          var body = utf8.decode(resp.bodyBytes,
              allowMalformed: true);
          if (body.length > 3000) {
            body = '${body.substring(0, 3000)}…(截断)';
          }
          AppLogger.instance.info(
            '服务型 PY 源诊断[stage=py-service-diag] '
            'reason=$reason ${_redactServiceLog(body)}',
            screen: '直播',
            operation: 'pyService',
          );
        }
      } catch (_) {
        // 无 /diag 静默跳过。
      }
    }
  }

  static String _redactServiceLog(String text) {
    var out = text.replaceAllMapped(
      RegExp(r'https?://[^\s/]+[^\s]*'),
      (m) {
        final uri = Uri.tryParse(m.group(0) ?? '');
        return uri == null
            ? '[url]'
            : '${uri.scheme}://${uri.host}/…';
      },
    );
    out = out.replaceAll(
        RegExp(r'[A-Za-z0-9_\-]{32,}'), '[redacted]');
    return out;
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
