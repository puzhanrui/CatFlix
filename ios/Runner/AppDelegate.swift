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
        // R44：重力方向传感器（播放页重力旋转，CoreMotion）。
        if let r = self.registrar(forPlugin: "CatOrientationPlugin") { CatOrientationPlugin.register(with: r) }
        // R46：AirPlay 投屏路由选择器（AVRoutePickerView）。
        if let r = self.registrar(forPlugin: "CatAirPlayPlugin") { CatAirPlayPlugin.register(with: r) }
        // R47：本地导入文件选择器（UIDocumentPickerViewController）。
        if let r = self.registrar(forPlugin: "CatDocumentPickerPlugin") { CatDocumentPickerPlugin.register(with: r) }
        // R73 续轮：播放页系统控制（亮度/音量/后台播放音频会话）。
        if let r = self.registrar(forPlugin: "CatPlayerControlsPlugin") { CatPlayerControlsPlugin.register(with: r) }
        // R29：Python 运行时改由 serious_python_darwin 插件经
        // GeneratedPluginRegistrant 自动注册（进程内 dart_bridge 直连），
        // R28 的 CatPythonPlugin 通道边界插件已删除，不再显式注册。

        // R104：冷启动经分享/「打开方式」带文件进来时
        // launchOptions 带 url，先复制暂存排队，Dart 就绪后
        // 拉取导入（见 CatDocumentPickerPlugin.handleIncoming）。
        if let url = launchOptions?[.url] as? URL, url.isFileURL {
            CatDocumentPickerPlugin.handleIncoming(urls: [url])
        }

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    // R104：分享面板/文件 App「打开方式」选 CatFlix 时系统
    // 经此回调送 file URL（本工程无 SceneDelegate，storyboard
    // 生命周期）。文件复制进沙盒暂存后经 document_picker
    // channel 推给 Dart 导入；非文件 URL 交回 Flutter 处理。
    override func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        if url.isFileURL {
            return CatDocumentPickerPlugin.handleIncoming(urls: [url])
        }
        return super.application(app, open: url, options: options)
    }
}
