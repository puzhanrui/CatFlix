import Foundation
import Flutter
import WebKit

/// 配置页原生 WebView 插件（可选增强，C01）。
/// 首版配置页主路径用 webview_flutter（T04）；本插件提供 trust-all 加载能力，
/// 供需要原生 WKWebView + 自签证书场景时调用（open url）。
final class CatConfigWebViewPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.catflix.catflix/configWebView",
                                           binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(CatConfigWebViewPlugin(), channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "canOpen":
            // webview_flutter 已能提供配置页；告知上层无需Native接管。
            result(false)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}

/// trust-all 的 WKWebView 导航代理（保留 v63 SourceConfigView 行为：target=_blank 同窗打开）。
final class CatWebViewNavDelegate: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let opensBlank = navigationAction.targetFrame == nil
            || navigationAction.targetFrame?.isMainFrame == false
        if navigationAction.navigationType == .linkActivated, opensBlank,
           let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}
