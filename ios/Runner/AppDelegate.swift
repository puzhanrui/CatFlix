import UIKit
import Flutter

// 显式指定 ObjC 类名，保证 main.m 引用的 _OBJC_CLASS_$_AppDelegate 符号可解析。
@objc(AppDelegate) class AppDelegate: FlutterAppDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // 注册三个 Hybrid 原生插件（架构 §1.1）：Node 宿主 / HLS 安全链 / 日志。
        // Flutter 插件通过 GeneratedPluginRegistrant 自动注册（media_kit/webview 等）。
        GeneratedPluginRegistrant.register(with: self)

        // 显式注册自定义插件（Flutter 3.16 的 registrar(forPlugin:) 返回 optional，需解包）。
        if let r = self.registrar(forPlugin: "CatNodeRuntimePlugin") { CatNodeRuntimePlugin.register(with: r) }
        if let r = self.registrar(forPlugin: "CatHLSProxyPlugin") { CatHLSProxyPlugin.register(with: r) }
        if let r = self.registrar(forPlugin: "CatLogPlugin") { CatLogPlugin.register(with: r) }
        if let r = self.registrar(forPlugin: "CatConfigWebViewPlugin") { CatConfigWebViewPlugin.register(with: r) }
        // R28：Python 通道边界插件（阶段 C：serious_python 接入点）。
        if let r = self.registrar(forPlugin: "CatPythonPlugin") { CatPythonPlugin.register(with: r) }

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }
}
