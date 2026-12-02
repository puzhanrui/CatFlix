import UIKit
import Flutter

@objc class AppDelegate: FlutterAppDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // 注册三个 Hybrid 原生插件（架构 §1.1）：Node 宿主 / HLS 安全链 / 日志。
        // Flutter 插件通过 GeneratedPluginRegistrant 自动注册（media_kit/webview 等）。
        GeneratedPluginRegistrant.register(with: self)

        // 显式注册自定义插件（若未走 CocoaPods 自动注册）。
        CatNodeRuntimePlugin.register(with: self.registrar(forPlugin: "CatNodeRuntimePlugin"))
        CatHLSProxyPlugin.register(with: self.registrar(forPlugin: "CatHLSProxyPlugin"))
        CatLogPlugin.register(with: self.registrar(forPlugin: "CatLogPlugin"))
        CatConfigWebViewPlugin.register(with: self.registrar(forPlugin: "CatConfigWebViewPlugin"))

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }
}
