import UIKit
import Flutter

/// D3 诊断版触摸探针总开关：默认开启；发版时改为 false 即一键关闭整套原生探针。
let kTouchProbeEnabled = true

// 显式指定 ObjC 类名，保证 main.m 引用的 _OBJC_CLASS_$_AppDelegate 符号可解析。
// 注意：Runner-Bridging-Header.h 不再 import AppDelegate.h，避免 Swift/ObjC 同名类冲突。
// D3：遵循 UIGestureRecognizerDelegate，允许探针与 FlutterView 内部手势共存。
@objc(AppDelegate) class AppDelegate: FlutterAppDelegate, UIGestureRecognizerDelegate {
    /// 强持有自建 engine：确保 UI 渲染与插件注册共用同一个 engine 实例。
    /// storyboard 模式下 FlutterViewController(initWithCoder:) 会私建 engine，
    /// 与注册到 FlutterAppDelegate 的 engine 不一致，是本次触摸全失效的根因。
    private var flutterEngine: FlutterEngine?

    // === D3 原生触摸探针：完全绕过 Flutter，纯 UIKit 判定触摸是否到达原生层 ===
    /// 强持有探针手势与计数标签，避免释放后无法更新计数。
    private var touchProbeGesture: UITapGestureRecognizer?
    private var touchProbeLabel: UILabel?
    private var touchProbeTapCount: Int = 0

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // 先调用 super，避免 FlutterAppDelegate 自建 window 覆盖 programmatic rootVC。
        super.application(application, didFinishLaunchingWithOptions: launchOptions)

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

        // 5) D3 诊断：programmatic window 就绪后安装纯原生触摸探针（完全绕过 Flutter）。
        installTouchProbe(on: window)

        return true
    }

    // MARK: - D3 原生触摸探针

    /// 在 window 上挂载 native tap 手势 + 左上角计数标签。
    /// 全部走 UIKit 响应链，不经 Flutter / MethodChannel，用于 100% 区分问题层：
    /// 原生能收到点击 => 故障在 Flutter/engine 层；收不到 => 故障在 UIKit/系统触摸层。
    private func installTouchProbe(on window: UIWindow) {
        guard kTouchProbeEnabled else { return }

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTouchProbe(_:)))
        tap.cancelsTouchesInView = false      // 绝不吞掉触摸，否则影响 Flutter 自身手势
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self                    // 允许与 FlutterView 内部手势同时识别
        window.addGestureRecognizer(tap)
        touchProbeGesture = tap

        let label = UILabel()
        let top = max(window.safeAreaInsets.top, 20) + 4
        label.frame = CGRect(x: 8, y: top, width: 200, height: 30)
        label.text = "TOUCH PROBE v64-D3: 0 taps"
        label.textColor = .white
        label.font = UIFont.systemFont(ofSize: 11)
        label.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        label.textAlignment = .left
        label.layer.cornerRadius = 4
        label.clipsToBounds = true
        label.isUserInteractionEnabled = false // 不干扰触摸命中
        window.addSubview(label)
        touchProbeLabel = label

        NSLog("[TouchProbe] D3 原生触摸探针已安装（cancelsTouchesInView=false）")
    }

    /// 探针命中：计数 +1、更新标签、NSLog，并弹原生 alert。
    @objc private func handleTouchProbe(_ gesture: UITapGestureRecognizer) {
        guard kTouchProbeEnabled else { return }

        touchProbeTapCount += 1
        let point = gesture.location(in: window)
        let tapCount = gesture.tapCount
        let message = String(
            format: "原生层收到点击 @ (%.0f,%.0f) tapCount=%ld",
            Double(point.x), Double(point.y), tapCount
        )

        touchProbeLabel?.text = "TOUCH PROBE v64-D3: \(touchProbeTapCount) taps"
        NSLog("[TouchProbe] #%ld %@", touchProbeTapCount, message)

        presentTouchProbeAlert(message: "\(message) · 累计 \(touchProbeTapCount) 次")
    }

    /// 主线程兜底呈现 alert；沿 presentedViewController 链取最顶层控制器，
    /// 并校验其 view 在 window 层级中，避免 "view not in hierarchy" 崩溃。
    private func presentTouchProbeAlert(message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            let alert = UIAlertController(title: "TOUCH PROBE", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))

            var top: UIViewController? = self.window?.rootViewController
            while let presented = top?.presentedViewController {
                top = presented
            }
            guard let presenter = top, presenter.view.window != nil else {
                NSLog("[TouchProbe] 无可呈现控制器（view 不在 window 层级），跳过 alert；计数与 NSLog 仍生效")
                return
            }
            presenter.present(alert, animated: false, completion: nil)
        }
    }

    /// 允许探针手势与 FlutterView 内部手势（及其他原生手势）同时识别，互不吞并。
    @objc func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        return true
    }
}
