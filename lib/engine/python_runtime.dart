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

  sp.PythonBridge? _bridge;
  bool _started = false;
  Future<bool>? _starting;

  /// bridge 懒建：ReceivePort 在首次访问时才打开，构造本身不启动解释器。
  sp.PythonBridge get bridge => _bridge ??= sp.PythonBridge();

  /// 双向通道号（main.py 经 BCL_PY_BRIDGE_PORT 读到的就是这个值）。
  int get port => bridge.port;

  /// Python → Dart 的原始消息流（每帧一条 JSON 文本的 UTF-8 字节）。
  Stream<Uint8List> get messages => bridge.messages;

  /// Dart → Python 发送一帧；返回 false 表示解释器未初始化或 main.py
  /// 尚未注册处理器（serious_python 文档语义：可稍后重试，非致命错误）。
  bool send(Uint8List bytes) => bridge.send(bytes);

  bool get started => _started;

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
      SeriousPython.run(
        appFileName: 'main.py',
        environmentVariables: <String, String>{
          'BCL_PY_BRIDGE_PORT': '${bridge.port}',
          'BCL_PY_HOME': home.path,
          'BCL_PY_STATUS': '${support.path}/python_status.txt',
        },
      );
      _started = true;
      AppLogger.instance.info(
        'Python 运行时已启动（bridge port=${bridge.port}）',
        screen: '源管理',
        operation: 'pythonRuntime',
      );
      return true;
    } catch (e) {
      AppLogger.instance.error(
        'Python 运行时启动失败: $e',
        screen: '源管理',
        operation: 'pythonRuntime',
      );
      return false;
    }
  }
}
