import Foundation
import Flutter

/// 敏感值脱敏（文件级函数：C 函数指针闭包不能捕获动态 Self 类型）。
private func catLogRedact(_ input: String) -> String {
    var out = input
    let keys = ["token", "apikey", "api_key", "authorization", "cookie", "x-token"]
    for key in keys {
        let pattern = "(?i)(" + key + ")([\\s\"']*[:=][\\s\"']*)([^,;&\\s\"'}]+)"
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range,
                                                 withTemplate: "$1$2***")
        }
    }
    if let bearer = try? NSRegularExpression(pattern: "(?i)Bearer\\s+[A-Za-z0-9._-]+") {
        let range = NSRange(out.startIndex..., in: out)
        out = bearer.stringByReplacingMatches(in: out, options: [], range: range,
                                              withTemplate: "Bearer ***")
    }
    return out
}

/// R58：日志时间戳用设备本地时区带偏移（如 +08:00）。
/// ISO8601DateFormatter 默认 GMT（尾缀 Z），与 Dart 侧
/// log_timestamp.dart 统一为本地时间；文件级函数供崩溃
/// 处理器（C 函数指针闭包不能捕获）直接调用。
private func catLogIsoNow() -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone.current
    return f.string(from: Date())
}

/// 崩溃/日志共享存储（崩溃处理器无 registrar，故用静态单例）。
private final class CatLogStore {
    static let shared = CatLogStore()
    private let lock = NSLock()
    private var lines: [String] = []
    private var crash: String = ""
    private let maxLines = 1000

    func append(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
    }

    func setCrash(_ text: String) {
        lock.lock(); crash = text; lock.unlock()
    }

    func snapshot() -> (lines: [String], crash: String) {
        lock.lock(); defer { lock.unlock() }
        return (lines, crash)
    }
}

/// 日志插件（T05，L01/L02）：内存环形缓冲 + 崩溃快照 + 导出 + 脱敏。
/// 移植 v63 AppLogger / LogRedactor / LogExporter / CrashReporter 的核心语义。
final class CatLogPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.catflix.catflix/log",
                                           binaryMessenger: registrar.messenger())
        let instance = CatLogPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        // R64：日志会话分享通道（Dart 侧 AppLogger.shareSession 调
        // 'catflix/share' 的 shareFile，用 UIActivityViewController
        // 分享会话 txt 文件；iOS 15 兼容）。
        let shareChannel = FlutterMethodChannel(name: "catflix/share",
                                                binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: shareChannel)
        // R77：配置二维码页「用浏览器打开」通道（Dart 侧
        // ConfigQrPage 调 'catflix/open_url' 的 openUrl；
        // 工程无 url_launcher 依赖，借本插件注册新通道，
        // 免新增 Swift 文件改工程引用。iOS 15 兼容）。
        let openUrlChannel = FlutterMethodChannel(name: "catflix/open_url",
                                                  binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: openUrlChannel)
        instance.installCrashHandlers()
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "log":
            let level = args["level"] as? String ?? "info"
            let message = args["message"] as? String ?? ""
            let screen = args["screen"] as? String ?? ""
            let op = args["operation"] as? String ?? ""
            CatLogStore.shared.append("[\(catLogIsoNow())][\(level.uppercased())][\(screen)][\(op)] \(Self.redact(message))")
            result(true)
        case "crashSnapshot":
            result(CatLogStore.shared.snapshot().crash)
        case "export":
            let s = CatLogStore.shared.snapshot()
            result(s.lines.joined(separator: "\n"))
        case "shareFile":
            // R64：系统分享会话日志 txt（Dart 侧已校验文件存在；
            // 此处再校验一次，缺文件回 false，Dart 侧退回剪贴板）。
            guard let path = args["path"] as? String, !path.isEmpty,
                  FileManager.default.fileExists(atPath: path) else {
                result(false)
                return
            }
            let url = URL(fileURLWithPath: path)
            let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            guard let root = UIApplication.shared.keyWindow?.rootViewController else {
                result(false)
                return
            }
            var presenter = root
            while let presented = presenter.presentedViewController {
                presenter = presented
            }
            if let popover = activity.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                            y: presenter.view.bounds.midY,
                                            width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            presenter.present(activity, animated: true)
            result(true)
        case "openUrl":
            // R77：系统浏览器打开 http(s) 地址（配置二维码页
            // 局域网地址等）。只放行 http/https，其余回 false，
            // Dart 侧降级为复制地址并提示，不假装已打开。
            guard let urlString = args["url"] as? String,
                  let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                result(false)
                return
            }
            UIApplication.shared.open(url, options: [:]) { success in
                result(success)
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// 捕获 NSException，写崩溃快照（v63 CrashReporter 的 NSException 分支）。
    private func installCrashHandlers() {
        NSSetUncaughtExceptionHandler { exception in
            let reason = exception.reason ?? ""
            let stack = exception.callStackSymbols.joined(separator: "\n")
            // R58：崩溃快照带本地时区时间戳（此前无时间）。
            let text = "[\(catLogIsoNow())] NSException: \(exception.name.rawValue) \(reason)\n\(stack)"
            CatLogStore.shared.setCrash(catLogRedact(text))
        }
    }

    /// 敏感值脱敏：token/apikey/cookie/Bearer（与 Dart 侧 AppLogger.redact 双保险）。
    static func redact(_ input: String) -> String {
        return catLogRedact(input)
    }
}
