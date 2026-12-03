import UIKit
import Flutter

// 显式指定 ObjC 类名，保证 main.m 引用的 _OBJC_CLASS_$_AppDelegate 符号可解析。
// 注意：Runner-Bridging-Header.h 不再 import AppDelegate.h，避免 Swift/ObjC 同名类冲突。
@objc(AppDelegate) class AppDelegate: FlutterAppDelegate {
    /// 强持有自建 engine：确保 UI 渲染与插件注册共用同一个 engine 实例。
    /// storyboard 模式下 FlutterViewController(initWithCoder:) 会私建 engine，
    /// 与注册到 FlutterAppDelegate 的 engine 不一致，是本次触摸全失效的根因。
    private var flutterEngine: FlutterEngine?

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // === 触摸全失效修复：改为 programmatic 标准启动（Flutter 官方推荐）===
        // 1) 显式创建 engine 并 run，保证 engine 已 attach、Dart isolate 在运行，
        //    方法通道/事件通道有活跃 binaryMessenger，触摸事件才能送达 widget 层。
        let engine = FlutterEngine(name: "catflix")
        engine.run()
        flutterEngine = engine

        // 2) GeneratedPluginRegistrant 必须与 FlutterViewController 使用同一 engine。
        //    旧代码注册到 self(FlutterAppDelegate)，落在另一个 engine 上，插件通道错配。
        GeneratedPluginRegistrant.register(with: engine)

        // 3) 4 个自定义插件同样注册到这个 engine。
        //    Flutter 3.16 的 registrar(forPlugin:) 返回 optional，保留既有解包修复。
        if let registrar = engine.registrar(forPlugin: "CatNodeRuntimePlugin") {
            CatNodeRuntimePlugin.register(with: registrar)
        }
        if let registrar = engine.registrar(forPlugin: "CatHLSProxyPlugin") {
            CatHLSProxyPlugin.register(with: registrar)
        }
        if let registrar = engine.registrar(forPlugin: "CatLogPlugin") {
            CatLogPlugin.register(with: registrar)
        }
        if let registrar = engine.registrar(forPlugin: "CatConfigWebViewPlugin") {
            CatConfigWebViewPlugin.register(with: registrar)
        }

        // 4) 手动创建 window 与 rootViewController，绕开 Main.storyboard。
        //    工程无 SceneDelegate / UIApplicationSceneManifest，window 生命周期由 AppDelegate 管理。
        //    使用显式 engine 构造 FlutterViewController，杜绝 initWithCoder 私建 engine。
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
        self.window = window
        window.makeKeyAndVisible()

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }
}
