import Foundation
import Flutter
#if canImport(Darwin)
import Darwin
#endif

/// Node 宿主原生插件（T02）：dlopen NodeMobile → node_start(argc, argv)。
/// 移植 v63 NodeRunner 的 dlopen/dlsym/argv 构造范式（已验证 worker_threads 可用）。
/// argv = ["node", "--require=<tmpDir>/cat-compat.js", hostJsPath, controlPort, token, tmpDir]，
/// --require 只进入 process.execArgv（Worker 自动继承），不污染 process.argv；
/// 对应 cat_host.js 的 process.argv.slice(2) = [controlPort, token, tmpDir]（契约不变）。
final class CatNodeRuntimePlugin: NSObject, FlutterPlugin {
    private typealias NodeStartFunc = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

    /// Worker 兼容垫片文件名，与 lib/engine/engine_bootstrap.dart 的 kCatCompatFileName 对齐。
    private static let compatFileName = "cat-compat.js"

    private let lock = NSLock()
    private var launchGuard = false
    /// R76：最近一次启动的 tmpDir，diagnosticLog 据此读对
    /// node-stdout.log 路径（旧版读 NSTemporaryDirectory，
    /// 与实际落点 Application Support/nodejs 不一致，宿主
    /// stdout 永远进不了诊断报告，死亡原因无从查起）。
    private var lastTmpDir: String = ""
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

    /// 受理引擎启动（同步签名保持不变，Flutter 侧契约不变）。
    ///
    /// 关键修复：node_start 因宿主常驻控制端点永不返回，绝不能在 Flutter method
    /// channel 回调线程里同步调用——否则 result(_:) 永不回调、Dart 侧 engineStart
    /// 的 await 永久挂起。此处只做 single-flight 检查 + 拉起后台线程，立即返回 true
    /// 表示“启动已受理”；真正的 dlopen/dlsym/setenv/chdir/node_start 全部移入
    /// 名为 catflix.node 的后台线程（照搬 v63 已验证范式）。引擎是否真就绪由
    /// Dart 侧 engineStart 之后的 ping() 轮询 /ping 判定，该链路保持不变。
    private func start(controlPort: Int, token: String, tmpDir: String, hostJsPath: String) -> Bool {
        lock.lock()
        if launchGuard {
            lock.unlock()
            diag("node_start 已受理，跳过二次 dlopen（双份 V8 危险）")
            return true
        }
        launchGuard = true
        lastTmpDir = tmpDir
        lock.unlock()

        let thread = Thread { [weak self] in
            guard let self = self else { return }

            guard let frameworkPath = CatNodeRuntimePlugin.nodeFrameworkPath() else {
                self.diag("找不到 NodeMobile.framework")
                self.releaseLaunchGuard() // 失败回滚，允许后续重试
                return
            }
            guard let handle = dlopen(frameworkPath, RTLD_NOW | RTLD_LOCAL) else {
                let err = String(cString: dlerror())
                self.diag("dlopen 失败: \(err)")
                self.releaseLaunchGuard()
                return
            }
            guard let symbol = dlsym(handle, "node_start") else {
                let err = String(cString: dlerror())
                self.diag("dlsym node_start 失败: \(err)")
                dlclose(handle)
                self.releaseLaunchGuard()
                return
            }
            let nodeStart = unsafeBitCast(symbol, to: NodeStartFunc.self)

            // 与 cat_host.js 契约：env 与 cwd。
            // cat_host.js 启动即 fs.mkdirSync(process.env.NODE_PATH)，故 NODE_PATH 必须指向 tmpDir。
            setenv("TMPDIR", tmpDir, 1)
            setenv("HOME", tmpDir, 1)
            setenv("NODE_ENV", "production", 1)
            setenv("NODE_NO_WARNINGS", "1", 1)
            setenv("HOST", "127.0.0.1", 1)
            setenv("NODE_PATH", tmpDir, 1)
            // controlPort 即 cat_host.js 的动态控制端口（argv[2]），环境变量指向同一端口，
            // 让 Worker 内的源脚本能读到宿主端口；不臆造新端口。
            // R37 修复：绝不再把 DEV_HTTP_PORT 设为控制口 19790。
            //   真机上 19790 已被 cat_host 控制 server 占用。多数源（唐三/豆儿）的
            //   listen 递归用递增后的端口重试，能正确避开；但 smdl 这类源的递归是
            //   `let c = process.env.DEV_HTTP_PORT || x; listen(c, EADDRINUSE -> o(x+1))`
            //   —— c 永远取 DEV_HTTP_PORT=19790，x+1 根本不生效，于是反复 listen 被
            //   占用的控制口直到「源启动超时」，/load 500 → 换源失败。
            //   本地精确复刻（控制口=DEV_HTTP_PORT=19790，no-wasm+compat）实测：
            //   BEFORE smdl 必现 load 500；移除 DEV_HTTP_PORT 后 smdl 走默认 9988、
            //   /config 返回 58 站，唐三(93 站)/豆儿(62 站)行为完全不变。
            //   保留 PORT=19790 供读 PORT 的源使用（唐三读 DEV_HTTP_PORT||PORT||9988，
            //   移除前者后仍得 19790，行为一致）；显式 unset DEV_HTTP_PORT 确保干净。
            setenv("PORT", String(controlPort), 1)
            unsetenv("DEV_HTTP_PORT")
            setenv("CATFLIX_CONTROL_PORT", String(controlPort), 1)
            // v63 明确：绝不用 NODE_OPTIONS 注入 --require（路径含空格会被分词截断），此处清除残留。
            unsetenv("NODE_OPTIONS")
            tmpDir.withCString { chdir($0) }

            // stdout 重定向到文件，避免污染 Flutter 日志。
            let logPath = (tmpDir as NSString).appendingPathComponent("node-stdout.log")
            try? FileManager.default.removeItem(atPath: logPath)
            logPath.withCString { p in
                _ = freopen(p, "a", stdout)
                _ = freopen(p, "a", stderr)
            }
            setvbuf(stdout, nil, _IOLBF, 0)

            // v64-R7：Worker 兼容垫片。--require 作为独立 argv 元素插在 hostJsPath 之前。
            // 关键机制（已实测）：--require=<js> 只写入 process.execArgv，不污染 process.argv；
            // Worker 自动继承 process.execArgv，主进程带一次即可让所有 Worker 自动装垫片。
            // 路径含空格安全：预切好的 C 字符串数组元素，不会再被分词（v63 engine-boot 同理）。
            // 文件名与 lib/engine/engine_bootstrap.dart 的 kCatCompatFileName 对齐。
            let compatPath = (tmpDir as NSString).appendingPathComponent(CatNodeRuntimePlugin.compatFileName)
            let compatExists = FileManager.default.fileExists(atPath: compatPath)
            if !compatExists {
                self.diag("compat.js 缺失，跳过 --require（fail-open）")
            }

            // argv: ["node", --require?, hostJsPath, controlPort, token, tmpDir]
            // cat_host.js: process.argv.slice(2) = [controlPort, token, tmpDir]（契约不变）。
            var arg0 = strdup("node")
            var argRequire: UnsafeMutablePointer<CChar>? = compatExists ? strdup("--require=\(compatPath)") : nil
            var arg1 = strdup(hostJsPath)
            var arg2 = strdup(String(controlPort))
            var arg3 = strdup(token)
            var arg4 = strdup(tmpDir)
            var args: [UnsafeMutablePointer<CChar>?] = [arg0]
            if let requireArg = argRequire { args.append(requireArg) }
            args.append(contentsOf: [arg1, arg2, arg3, arg4, nil])
            let requireDesc = compatExists ? "--require=<compat.js> " : ""
            self.diag("node_start argv: node \(requireDesc)<host.js> \(controlPort) <token> \(tmpDir)")

            let result = args.withUnsafeMutableBufferPointer { buf in
                nodeStart(Int32(buf.count - 1), buf.baseAddress)
            }
            free(arg0); free(argRequire); free(arg1); free(arg2); free(arg3); free(arg4)
            dlclose(handle)
            self.diag("node_start 返回 \(result)（宿主已退出）")
            // R76：node_start 返回即宿主已死，必须释放启动闩锁，
            // 否则 Dart 侧自愈重启永远被「已受理」假放行、/ping
            // 永不通。注意 NodeMobile 官方注明引擎退出后同进程
            // 重启不受支持——再次 start 是尽力恢复，成败由 Dart
            // 侧 /ping 判定，失败给用户可读文案请重开 App。
            self.releaseLaunchGuard()
        }
        thread.name = "catflix.node"
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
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
            // R123 换源提速：同源重复部署且字节未变时跳过写盘
            // （大源 index.js 数 MB，atomic 写+落盘是 deploy
            // 阶段主要成本）；字节不同才写，红线不改内容不变。
            let index = (dir as NSString).appendingPathComponent("index.js")
            let existing = try? Data(contentsOf: URL(fileURLWithPath: index))
            if existing != bytes.data {
                try bytes.data.write(to: URL(fileURLWithPath: index), options: .atomic)
            }
            if let cfg = args["configBytes"] as? FlutterStandardTypedData {
                let config = (dir as NSString).appendingPathComponent("index.config.js")
                let existingCfg = try? Data(contentsOf: URL(fileURLWithPath: config))
                if existingCfg != cfg.data {
                    try cfg.data.write(to: URL(fileURLWithPath: config), options: .atomic)
                }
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
        lock.lock()
        let tmpDir = lastTmpDir
        lock.unlock()
        let stdoutPath = tmpDir.isEmpty
            ? NSTemporaryDirectory() + "/node-stdout.log"
            : (tmpDir as NSString).appendingPathComponent("node-stdout.log")
        if let data = try? Data(contentsOf: URL(fileURLWithPath: stdoutPath)) {
            out += "\n--- node stdout ---\n" + (String(data: data, encoding: .utf8) ?? "")
        }
        return out
    }

    private func diag(_ message: String) {
        diagLock.lock(); defer { diagLock.unlock() }
        // R58：引擎诊断时间戳改设备本地时区带偏移（此前
        // ISO8601DateFormatter 默认 GMT，尾缀 Z），与运行
        // 日志统一；node stdout 原样透传，其内部时间不在此列。
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone.current
        let line = "[\(f.string(from: Date()))] \(message)"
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
