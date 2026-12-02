import Foundation
import Flutter
#if canImport(Darwin)
import Darwin
#endif

/// Node 宿主原生插件（T02）：dlopen NodeMobile → node_start(argc, argv)。
/// 移植 v63 NodeRunner 的 dlopen/dlsym/argv 构造范式（已验证 worker_threads 可用）。
/// argv = ["node", hostJsPath, controlPort, token, tmpDir]，
/// 对应 cat_host.js 的 process.argv.slice(2) = [controlPort, token, tmpDir]。
final class CatNodeRuntimePlugin: NSObject, FlutterPlugin {
    private typealias NodeStartFunc = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

    private let lock = NSLock()
    private var launchGuard = false
    private var diagnosticLines: [String] = []
    private let diagLock = NSLock()

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.catflix.catflix/engine",
                                           binaryMessenger: registrar.messenger())
        let instance = CatNodeRuntimePlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "start":
            let args = call.arguments as? [String: Any] ?? [:]
            let ok = start(
                controlPort: args["controlPort"] as? Int ?? 19790,
                token: args["token"] as? String ?? "",
                tmpDir: args["tmpDir"] as? String ?? "",
                hostJsPath: args["hostJsPath"] as? String ?? ""
            )
            result(ok)
        case "deploySource":
            let args = call.arguments as? [String: Any] ?? [:]
            result(deploySource(args))
        case "deleteSourceDir":
            let args = call.arguments as? [String: Any] ?? [:]
            result(deleteSourceDir(args))
        case "diagnosticLog":
            result(diagnosticLog())
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - 唯一启动路径（single-flight）

    private func start(controlPort: Int, token: String, tmpDir: String, hostJsPath: String) -> Bool {
        lock.lock()
        if launchGuard {
            lock.unlock()
            diag("node_start 已调用过，跳过二次 dlopen（双份 V8 危险）")
            return true
        }
        launchGuard = true
        lock.unlock()

        guard let frameworkPath = Self.nodeFrameworkPath() else {
            diag("找不到 NodeMobile.framework")
            releaseLaunchGuard() // B6：失败回滚，允许后续重试
            return false
        }
        guard let handle = dlopen(frameworkPath, RTLD_NOW | RTLD_LOCAL) else {
            let err = String(cString: dlerror())
            diag("dlopen 失败: \(err)")
            releaseLaunchGuard() // B6
            return false
        }
        guard let symbol = dlsym(handle, "node_start") else {
            let err = String(cString: dlerror())
            diag("dlsym node_start 失败: \(err)")
            dlclose(handle)
            releaseLaunchGuard() // B6
            return false
        }
        let nodeStart = unsafeBitCast(symbol, to: NodeStartFunc.self)

        // 与 cat_host.js 契约：env 与 cwd。
        setenv("TMPDIR", tmpDir, 1)
        setenv("HOME", tmpDir, 1)
        setenv("NODE_ENV", "production", 1)
        setenv("NODE_NO_WARNINGS", "1", 1)
        setenv("HOST", "127.0.0.1", 1)
        tmpDir.withCString { chdir($0) }

        // stdout 重定向到文件，避免污染 Flutter 日志；engine-boot 垫片可选注入。
        let logPath = (tmpDir as NSString).appendingPathComponent("node-stdout.log")
        try? FileManager.default.removeItem(atPath: logPath)
        logPath.withCString { p in
            _ = freopen(p, "a", stdout)
            _ = freopen(p, "a", stderr)
        }
        setvbuf(stdout, nil, _IOLBF, 0)

        // argv: ["node", hostJsPath, controlPort, token, tmpDir]
        var arg0 = strdup("node")
        var arg1 = strdup(hostJsPath)
        var arg2 = strdup(String(controlPort))
        var arg3 = strdup(token)
        var arg4 = strdup(tmpDir)
        var args: [UnsafeMutablePointer<CChar>?] = [arg0, arg1, arg2, arg3, arg4, nil]
        diag("node_start argv: node <host.js> \(controlPort) <token> \(tmpDir)")

        let result = args.withUnsafeMutableBufferPointer { buf in
            nodeStart(Int32(buf.count - 1), buf.baseAddress)
        }
        free(arg0); free(arg1); free(arg2); free(arg3); free(arg4)
        dlclose(handle)
        diag("node_start 返回 \(result)")
        return true
    }

    /// B6：启动失败时回滚 single-flight 标志，允许后续重试。
    private func releaseLaunchGuard() {
        lock.lock()
        launchGuard = false
        lock.unlock()
    }

    // MARK: - 源目录部署（字节级搬运，不改 index.js —— 红线 R2）

    private func deploySource(_ args: [String: Any]) -> String? {
        guard let id = args["id"] as? String,
              let bytes = args["bytes"] as? FlutterStandardTypedData else { return nil }
        let tmpDir = args["tmpDir"] as? String ?? NSTemporaryDirectory()
        let dir = (tmpDir as NSString).appendingPathComponent("sources/\(id)")
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let index = (dir as NSString).appendingPathComponent("index.js")
            try bytes.data.write(to: URL(fileURLWithPath: index), options: .atomic)
            if let cfg = args["configBytes"] as? FlutterStandardTypedData {
                let config = (dir as NSString).appendingPathComponent("index.config.js")
                try cfg.data.write(to: URL(fileURLWithPath: config), options: .atomic)
            }
            return dir
        } catch {
            diag("deploySource 失败: \(error.localizedDescription)")
            return nil
        }
    }

    private func deleteSourceDir(_ args: [String: Any]) -> Bool {
        guard let id = args["id"] as? String else { return false }
        let tmpDir = args["tmpDir"] as? String ?? NSTemporaryDirectory()
        let dir = (tmpDir as NSString).appendingPathComponent("sources/\(id)")
        return (try? FileManager.default.removeItem(atPath: dir)) != nil
    }

    // MARK: - 诊断

    private func diagnosticLog() -> String {
        diagLock.lock(); defer { diagLock.unlock() }
        var out = diagnosticLines.joined(separator: "\n")
        if let data = try? Data(contentsOf: URL(fileURLWithPath: NSTemporaryDirectory() + "/node-stdout.log")) {
            out += "\n--- node stdout ---\n" + (String(data: data, encoding: .utf8) ?? "")
        }
        return out
    }

    private func diag(_ message: String) {
        diagLock.lock(); defer { diagLock.unlock() }
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)"
        diagnosticLines.append(line)
        if diagnosticLines.count > 500 { diagnosticLines.removeFirst(diagnosticLines.count - 500) }
        NSLog("[CatNodeRuntime] \(line)")
    }

    private static func nodeFrameworkPath() -> String? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Frameworks/NodeMobile.framework/NodeMobile").path,
            Bundle.main.bundleURL.appendingPathComponent("NodeMobile.framework/NodeMobile").path,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }
}
