import Flutter
import Foundation

/// Python 通道边界插件（R28，阶段 C）。
///
/// 通道契约（与 lib/engine/python_bridge.dart 一一对应）：
///   channel: com.catflix.catflix/python
///   method:  "handle"，arguments = 一条 dart_bridge JSON 请求串
///            {"id","op",...}（op 表见随包 main.py：ping/call/proxy/port/
///            netProxy/release），返回同格式的响应 JSON 串
///            {"id","ok","result"|"error"}。
///
/// biecuile 的同类宿主（其 Runner.app 实测）做法：serious_python 在进程内
/// 启动 Python 3.13（Python.framework / dart_bridge.framework，bundle id
/// dev.flet.python.runtime / dev.flet.dartbridge），以应用包内
/// python.bundle/app/main.py 为入口，环境变量约定
/// BCL_PY_BRIDGE_PORT / BCL_PY_HOME / BCL_PY_STATUS；main.py 通过
/// dart_bridge 端口收发上面的 JSON。CatFlix 随包的 main.py / runner.py
/// 与 biecuile 包内同名文件逐字节一致，入口侧无需再改。
///
/// 本插件目前只守住通道边界：serious_python 尚未以 Flutter 插件形式接入
/// 本工程（其 pub 版本与本工程 Dart 3.2 / Flutter 3.16.9 的兼容约束无法
/// 在不构建的前提下核实，故未赌博写进 pubspec）。未接入时一律回
/// PY_RUNTIME_UNAVAILABLE 错误，Dart 侧据此把 PythonBridge.enabled 置
/// false 并给用户明确提示，绝不假装 PY 源可用。
///
/// 激活只剩这一步（见包内 R28-修改说明.md）：
/// 1. 在 pubspec 引入与 Dart >=3.2.0 <4.0.0 / iOS 15 兼容的 serious_python
///    版本（引入时以该版本 pubspec 的 environment 约束为准复核）；
/// 2. 由 Dart 侧（或本插件）在启动时以 python.bundle 方式组织
///    main.py + runner.py + base/ + site-packages 并调 SeriousPython.run，
///    环境变量按 BCL_PY_* 约定；
/// 3. 把本插件 handle 的转发实现换成向 dart_bridge 端口投递请求串并回传
///    响应串（协议不变，Dart 侧零改动）。
final class CatPythonPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.catflix.catflix/python",
                                           binaryMessenger: registrar.messenger())
        let instance = CatPythonPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "handle":
            result(FlutterError(
                code: "PY_RUNTIME_UNAVAILABLE",
                message: "serious_python 原生运行时尚未接入本工程（见 R28 说明），.py 源暂时无法调用",
                details: nil
            ))
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}
