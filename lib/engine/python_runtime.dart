import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:serious_python/serious_python.dart';
import 'package:serious_python/bridge.dart' as sp;

import '../core/logging/app_logger.dart';

/// R29：serious_python 运行时懒启动引导（镜像 [EngineBootstrap] 的 Node 范式：
/// 首屏零 Python、首次 PY 调用才拉起、全程 fail-soft 只记日志不抛给 UI）。
///
/// 接通方式（serious_python 4.x 的进程内 dart_bridge 传输，与 biecuile 一致）：
/// 1. 先建 [sp.PythonBridge]——它内部持有一个 ReceivePort，`port` 即双向通道号；
/// 2. 把端口号按随包 main.py 的既有契约经环境变量 BCL_PY_BRIDGE_PORT 注入，
///    BCL_PY_HOME / BCL_PY_STATUS 一并按 main.py 读取的变量名给出；
/// 3. SeriousPython.run(appFileName: 'main.py') 在进程内启动 CPython 3.13.15，
///    main.py 读到端口后调用 dart_bridge.set_enqueue_handler_func 注册处理器，
///    之后 JSON 请求/响应全部走 bridge 的 send / messages，不经任何原生通道插件
///    （这也是 R29 删除 CatPythonPlugin.swift 的原因：4.x 的通道工作由
///    serious_python_darwin 在包内完成，App 侧不再需要自有原生桥）。
///
/// Python 应用本体（main.py / runner.py / base/）由 CI 的 serious_python
/// 打包命令在构建期处理并嵌入 app 包（见 pubspec 与 workflow 说明），
/// 本类只负责运行期启动，不做资产落地。
class PythonRuntime {
  PythonRuntime._();

  static final PythonRuntime instance = PythonRuntime._();

  /// R52：bridge 改为单例构造时即建、全程同一实例不重建不 close，
  /// 对齐官方典型用法（先构造 PythonBridge、listen messages、再
  /// SeriousPython.run）。旧版懒建于 _start 拼 env 时，且 messages
  /// 监听在 ensureStarted 之后才建，与官方顺序相反。构造本身不启动
  /// 解释器（只开 ReceivePort），单例首次被访问才构造，首屏零开销。
  final sp.PythonBridge _bridge = sp.PythonBridge();
  bool _started = false;
  Future<bool>? _starting;
  String? _statusPath;
  String _lastStartError = '';

  sp.PythonBridge get bridge => _bridge;

  /// 双向通道号（main.py 经 BCL_PY_BRIDGE_PORT 读到的就是这个值）。
  int get port => bridge.port;

  /// Python → Dart 的原始消息流（每帧一条 JSON 文本的 UTF-8 字节）。
  Stream<Uint8List> get messages => bridge.messages;

  /// Dart → Python 发送一帧；返回 false 表示解释器未初始化或 main.py
  /// 尚未注册处理器（serious_python 文档语义：可稍后重试，非致命错误）。
  bool send(Uint8List bytes) => bridge.send(bytes);

  bool get started => _started;

  /// 最近一次启动失败的原始原因（run 抛错或回错误串），供上层拼进提示。
  String get lastStartError => _lastStartError;

  /// 读 main.py 写的状态文件（BCL_PY_STATUS）。R50 前只写不读，probe
  /// 超时时完全看不出解释器卡在哪一步；R51 起失败诊断必带它。
  /// 文件不存在返回 null（main.py 未启动或环境变量未送达）。
  Future<String?> readStatus() async {
    final path = _statusPath;
    if (path == null) return null;
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final text = (await file.readAsString()).trim();
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  /// 确保解释器已启动；并发调用共享同一次启动。失败返回 false 并记日志，
  /// 由 [PythonBridge] 统一转成 PythonRuntimeUnavailable 给业务层。
  Future<bool> ensureStarted() {
    if (_started) return Future<bool>.value(true);
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<bool> _start() async {
    try {
      final support = await getApplicationSupportDirectory();
      // main.py 会对 BCL_PY_HOME 做 makedirs + chdir（蜘蛛的相对路径基准），
      // 这里先建好并给出绝对路径；BCL_PY_STATUS 是它写启动进度的文件路径。
      final home = Directory('${support.path}/python_home');
      if (!await home.exists()) await home.create(recursive: true);
      _statusPath = '${support.path}/python_status.txt';
      // 删旧状态：本次启动的进度从零记录，避免读到上次进程的残留误判阶段。
      try {
        final stale = File(_statusPath!);
        if (await stale.exists()) await stale.delete();
      } catch (_) {}
      // R51：必须 await。run() 内部先 prepareApp（把 python.bundle 的
      // app/site-packages 落地到 ApplicationSupport，首次可能耗时数秒），
      // 再 spawn 解释器线程；失败形态有两种——prepareApp/getResourcePath
      // 抛错，或 Future 以 'Python exited with code N' 错误串完成（不抛）。
      // R50 未 await 且丢弃返回值，两种失败都被吞，表面只剩 probe 轮询
      // send 恒 false 20 秒。await 后 probe 的 20 秒只覆盖 handler 注册，
      // 不再被首次落地耗时吃掉。
      // R52：run 前记录 bridge.port 实际值，与 main.py 状态文件的
      // port=… 对照（两边不一致 = 环境变量注入/转发问题）。
      AppLogger.instance.info(
        'Python 解释器 spawn 前[stage=python-run] bridge port=${bridge.port}',
        screen: '源管理',
        operation: 'pythonRuntime',
      );
      final sw = Stopwatch()..start();
      final runError = await SeriousPython.run(
        appFileName: 'main.py',
        environmentVariables: <String, String>{
          'BCL_PY_BRIDGE_PORT': '${bridge.port}',
          'BCL_PY_HOME': home.path,
          'BCL_PY_STATUS': _statusPath!,
        },
      );
      if (runError != null && runError.isNotEmpty) {
        _lastStartError = runError;
        AppLogger.instance.error(
          'Python 运行时启动失败[stage=python-run] '
          'elapsed=${sw.elapsedMilliseconds}ms error=$runError '
          'status=${await readStatus() ?? '（状态文件不存在）'}',
          screen: '源管理',
          operation: 'pythonRuntime',
        );
        return false;
      }
      _started = true;
      _lastStartError = '';
      AppLogger.instance.info(
        'Python 解释器已 spawn（bridge port=${bridge.port}，'
        'run 耗时 ${sw.elapsedMilliseconds}ms，'
        'status=${await readStatus() ?? '（状态文件尚不存在）'}）',
        screen: '源管理',
        operation: 'pythonRuntime',
      );
      return true;
    } catch (e) {
      _lastStartError = '$e';
      AppLogger.instance.error(
        'Python 运行时启动失败[stage=python-run] error=$e '
        'status=${await readStatus() ?? '（状态文件不存在）'}',
        screen: '源管理',
        operation: 'pythonRuntime',
      );
      return false;
    }
  }
}
