import Foundation
import Darwin

// NodeMobile 采用 dlopen 运行时加载，而非静态链接：
// 静态 LC_LOAD_DYLIB 会在 App 启动的 dyld 阶段强制加载 framework，
// 一旦签名/TeamID 校验不过，进程在显示界面前就被杀死（打开即闪退，且无标准崩溃日志）。
// 运行时按需加载后，framework 出问题只影响猫源，App 本身永远能打开。
private typealias NodeStartFunc = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

private func nodeFrameworkPath() -> String? {
    let candidates = [
        Bundle.main.bundleURL.appendingPathComponent("Frameworks/NodeMobile.framework/NodeMobile").path,
        Bundle.main.bundleURL.appendingPathComponent("NodeMobile.framework/NodeMobile").path
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) }
}

/// Node 引擎状态机（架构 §6.5）：用状态而非布尔，失败可复位，杜绝并发重复启动。
enum NodeRunnerState: String {
    case idle
    case starting
    case ready
    case failed
}

/// Node.js 运行时管理器。
/// 全局副作用（dlopen/setenv/chdir/freopen/setvbuf）收敛进唯一启动 Task，只执行一次；
/// ensureStarted 并发调用 await 同一 Task（single-flight），彻底消除双份 V8 / 端口争抢。
final class NodeRunner {

    static let shared = NodeRunner()

    /// 猫源监听端口（本地回环，不对外）。冷门高端口降低冲突概率。
    static let port: Int = 19788

    private let lock = NSLock()
    private var _state: NodeRunnerState = .idle
    private var startTask: Task<Bool, Never>?
    private var thread: Thread?

    /// 唯一真相：当前引擎状态。
    var state: NodeRunnerState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    var baseURL: String { "http://127.0.0.1:\(NodeRunner.port)" }

    // 源模式读自 UserDefaults，避免与 SubscriptionManager 循环依赖。
    private var currentSourceMode: String {
        UserDefaults.standard.string(forKey: "catflix_source_mode") ?? "builtin"
    }

    // 诊断日志：写 Documents（Info.plist 开了 UIFileSharing，用户可在「文件」App 直接取）。
    private var diagnosticURL: URL {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? FileManager.default.temporaryDirectory.path
        return URL(fileURLWithPath: base).appendingPathComponent("catflix-诊断日志.txt")
    }

    func diagnosticLog() -> String {
        let isStarted = state
        let entryExists = FileManager.default.fileExists(atPath: entryPath)
        var parts: [String] = [
            "=== 引擎状态 ===\nstate=\(isStarted.rawValue)  baseURL=\(baseURL)  index.js已部署=\(entryExists)"
        ]
        if let swiftLog = try? String(contentsOf: diagnosticURL, encoding: .utf8) {
            parts.append("=== Swift 引擎日志 ===\n" + swiftLog)
        }
        let runLog = URL(fileURLWithPath: (nodeHome as NSString).appendingPathComponent("node-stdout.log"))
        if let nodeLog = try? String(contentsOf: runLog, encoding: .utf8), !nodeLog.isEmpty {
            parts.append("=== Node 输出（尾部）===\n" + String(nodeLog.suffix(4000)))
        }
        return parts.joined(separator: "\n\n")
    }

    /// 内部诊断：写文件 + 转发到 AppLogger（§9 日志唯一入口）。
    private func diag(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        if let handle = try? FileHandle(forWritingTo: diagnosticURL) {
            handle.seekToEndOfFile()
            if let data = line.data(using: .utf8) { try? handle.write(contentsOf: data) }
            try? handle.close()
        } else {
            try? line.write(to: diagnosticURL, atomically: false, encoding: .utf8)
        }
        AppLogger.shared.log(.debug, message, screen: "引擎", operation: "NodeRunner")
    }

    func clearDiagnosticLog() {
        try? FileManager.default.removeItem(at: diagnosticURL)
    }

    // 沙盒里 Node 项目根（可写）。禁止 NSHomeDirectory()（被 setenv(HOME) 污染）。
    private var nodeHome: String {
        let paths = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)
        let base = paths.first ?? FileManager.default.temporaryDirectory.path
        return (base as NSString).appendingPathComponent("nodejs")
    }

    /// 引擎入口：直接把猫源 index.js 交给 node_start。
    /// 不塞 worker_threads 宿主（nodejs-mobile 上 new Worker() 会打崩进程）。
    private var entryPath: String {
        (nodeHome as NSString).appendingPathComponent("pkg/index.js")
    }

    // MARK: - 启动（状态机 + single-flight）

    /// 确保引擎启动。并发调用 await 同一 Task，只有一个真正执行全局副作用。
    func ensureStarted() async -> Bool {
        lock.lock()
        switch _state {
        case .ready:
            lock.unlock()
            // 就绪后仍做一次轻量 health 探测（命中即返回），兼容引擎被回收的情况。
            return await waitReady()

        case .starting:
            let task = startTask
            lock.unlock()
            if let task = task { return await task.value }
            return await waitReady()

        case .idle, .failed:
            _state = .starting
            let task = Task<Bool, Never> { [weak self] in
                guard let self = self else { return false }
                return await self.performStart()
            }
            startTask = task
            lock.unlock()
            return await task.value
        }
    }

    /// 唯一启动路径：部署 → dlopen → node_start → health，全程 checkpoint 打点。
    private func performStart() async -> Bool {
        diag("ensureStarted 开始，进入 Node 启动流程（state=starting）")

        // 阶段 1：部署运行时（尊重订阅源）。
        WatchdogSnapshot.shared.mark(.engineDeploy, operation: "部署 Node 运行时", engineState: "starting")
        guard deployRuntime() else {
            diag("❌ deployRuntime 失败，放弃启动 Node")
            fail("部署运行时失败")
            return false
        }
        diag("deployRuntime 完成：\(entryPath)")

        // 阶段 2：在后台线程 dlopen framework 并启动 node_start。
        // node_start 阻塞跑事件循环，绝不能放主线程。
        WatchdogSnapshot.shared.mark(.engineDlopen, operation: "加载 NodeMobile.framework", engineState: "starting")
        startEngineThread()

        // 阶段 3：等待 /health 就绪。
        WatchdogSnapshot.shared.mark(.engineNodeStart, operation: "node_start 解析 6.6MB 猫源", engineState: "starting")
        WatchdogSnapshot.shared.mark(.engineHealthWait, operation: "等待 /health 200", engineState: "starting")
        let ok = await waitReady()

        lock.lock()
        if ok {
            _state = .ready
            startTask = nil
            WatchdogSnapshot.shared.mark(.engineReady, operation: "引擎就绪", engineState: "ready")
            diag("✅ Node 引擎就绪")
        } else {
            _state = .failed
            startTask = nil
            WatchdogSnapshot.shared.mark(.engineHealthWait, operation: "/health 超时", engineState: "failed")
            diag("❌ /health 超时，引擎启动失败（已复位为 failed）")
        }
        lock.unlock()
        return ok
    }

    /// 失败复位后重试。已 ready 时直接返回，不重复启动。
    func restart() async -> Bool {
        if state == .ready { return await waitReady() }
        lock.lock()
        _state = .idle
        startTask = nil
        lock.unlock()
        return await ensureStarted()
    }

    /// 空闲预热：首屏稳定后由 App 延迟调用（首屏后 5s，见 CatFlixApp.schedulePrewarm）。
    /// 内存守卫说明：真机内存水位由 engine-boot.js 的输出限流与 Watchdog 阶段快照保护，
    /// 此处不再依赖可能不可见的 os 符号（os_proc_available_memory），编译不确定性清零。
    func prewarmIfIdle() async {
        guard state == .idle else {
            diag("跳过空闲预热：当前 state=\(state.rawValue)")
            return
        }
        diag("开始空闲预热")
        _ = await ensureStarted()
    }

    private func fail(_ reason: String) {
        lock.lock()
        _state = .failed
        startTask = nil
        lock.unlock()
        AppLogger.shared.log(.error, reason, screen: "引擎", operation: "NodeRunner")
    }

    /// 启动 Node 线程。全局副作用只在此处、且只在唯一启动路径内执行一次。
    private func startEngineThread() {
        let thread = Thread { [weak self] in
            guard let self = self else { return }

            guard let fwPath = nodeFrameworkPath() else {
                self.diag("❌ 找不到 NodeMobile.framework，猫源引擎不可用（App 正常运行）")
                self.fail("找不到 framework")
                return
            }
            guard let handle = dlopen(fwPath, RTLD_NOW | RTLD_LOCAL) else {
                let err = String(cString: dlerror())
                self.diag("❌ dlopen framework 失败: \(err)（App 正常运行，猫源不可用）")
                self.fail("dlopen 失败：\(err)")
                return
            }
            guard let symbol = dlsym(handle, "node_start") else {
                let err = String(cString: dlerror())
                self.diag("❌ dlsym node_start 失败: \(err)")
                dlclose(handle)
                self.fail("dlsym 失败：\(err)")
                return
            }
            let nodeStart = unsafeBitCast(symbol, to: NodeStartFunc.self)
            self.diag("✅ framework 加载成功，找到 node_start")

            setenv("PORT", String(NodeRunner.port), 1)
            setenv("HOST", "127.0.0.1", 1)
            setenv("HOME", self.nodeHome, 1)
            setenv("NODE_PATH", self.nodeHome, 1)
            setenv("NODE_ENV", "production", 1)
            setenv("NODE_NO_WARNINGS", "1", 1)
            // 不设 --max-old-space-size（128MB 曾致 OOM）；用 engine-boot.js 双层保护。
            // 关键修复：绝不用 NODE_OPTIONS 注入 --require —— bootPath 含空格
            // ("Application Support")，NODE_OPTIONS 按空格分词会把路径截断成
            // ".../Library/Application" → MODULE_NOT_FOUND → nodejs-mobile 终止进程。
            // --require 改由 argv 独立元素注入（下方构造 argv 处），此处仅清除残留双保险。
            let bootPath = (self.nodeHome as NSString).appendingPathComponent("engine-boot.js")
            unsetenv("NODE_OPTIONS")
            if FileManager.default.fileExists(atPath: bootPath) {
                self.diag("已清除 NODE_OPTIONS，engine-boot 改由 argv --require 注入")
            } else {
                self.diag("⚠️ engine-boot.js 缺失，跳过保护预加载")
            }
            self.nodeHome.withCString { chdir($0) }

            let runLog = (self.nodeHome as NSString).appendingPathComponent("node-stdout.log")
            try? FileManager.default.removeItem(atPath: runLog)
            runLog.withCString { p in
                _ = freopen(p, "a", stdout)
                _ = freopen(p, "a", stderr)
            }
            setvbuf(stdout, nil, _IOLBF, 0)

            // argv 是预先切好的 C 字符串数组，--require 作为独立元素，其路径内空格不会再被分词。
            var arg0 = strdup("node")
            var argBoot: UnsafeMutablePointer<CChar>? = FileManager.default.fileExists(atPath: bootPath)
                ? strdup("--require=\(bootPath)") : nil
            var arg1 = strdup(self.entryPath)
            var args: [UnsafeMutablePointer<CChar>?] = [arg0]
            if let b = argBoot { args.append(b) }
            args.append(arg1)
            args.append(nil)
            var argvDesc = ""
            for item in args {
                if let item = item {
                    argvDesc += (argvDesc.isEmpty ? "" : " ") + String(cString: item)
                }
            }
            self.diag("即将调用 node_start，argv=[\(argvDesc)]")
            let result = args.withUnsafeMutableBufferPointer { buf in
                nodeStart(Int32(buf.count - 1), buf.baseAddress)
            }
            free(arg0); if let b = argBoot { free(b) }; free(arg1)
            self.diag("node_start 返回 \(result)（非 0 表示 Node 异常退出）")
            dlclose(handle)
        }
        thread.name = "catflix.node"
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
        self.thread = thread
    }

    /// 等待猫源 /health 就绪，最多 ~30 秒。
    private func waitReady() async -> Bool {
        guard let url = URL(string: baseURL + "/health") else { return false }
        for _ in 0..<120 {
            do {
                let (data, resp) = try await Net.session.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   obj["ok"] as? Bool == true {
                    return true
                }
            } catch { /* 还没起来，继续等 */ }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    // MARK: - 部署运行时

    /// 把 bundle 里的 nodejs-project 拷到可写沙盒。
    /// sourceMode=subscription 且本地 index.js 有效时跳过覆盖，保护订阅源（架构 §6.2）。
    private func deployRuntime() -> Bool {
        guard let bundle = Bundle.main.resourceURL else { return false }
        let fm = FileManager.default

        func bundled(_ name: String) -> URL? {
            let candidates = [
                bundle.appendingPathComponent(name),
                bundle.appendingPathComponent("nodejs-project/" + name),
                bundle.appendingPathComponent("nodejs-project/source/" + name)
            ]
            return candidates.first { fm.fileExists(atPath: $0.path) }
        }

        let pkgDir = (nodeHome as NSString).appendingPathComponent("pkg")
        let homeDir = (nodeHome as NSString).appendingPathComponent("home")

        do {
            try fm.createDirectory(atPath: nodeHome, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: pkgDir, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: homeDir, withIntermediateDirectories: true)

            let pkgEntry = (pkgDir as NSString).appendingPathComponent("index.js")
            let localSize = (try? fm.attributesOfItem(atPath: pkgEntry)[.size] as? Int) ?? -1
            let subscriptionValid = currentSourceMode == "subscription" && localSize > 0

            if subscriptionValid {
                // 订阅源有效：绝不用 bundle 覆盖，内置源文件保留在 bundle 作为兜底。
                diag("保留订阅源 index.js（\(localSize) bytes），跳过 bundle 覆盖")
            } else {
                guard let srcEntry = bundled("index.js") else {
                    diag("❌ bundle 内找不到猫源 index.js")
                    return false
                }
                let srcSize = (try? fm.attributesOfItem(atPath: srcEntry.path)[.size] as? Int) ?? 0
                if srcSize != localSize {
                    if fm.fileExists(atPath: pkgEntry) { try? fm.removeItem(atPath: pkgEntry) }
                    try fm.copyItem(at: srcEntry, to: URL(fileURLWithPath: pkgEntry))
                    diag("已部署猫源 index.js（\(srcSize) bytes）")
                }
            }

            // 部署输出/网络保护脚本 engine-boot.js。
            let engineFiles = ["engine-boot.js"]
            for name in engineFiles {
                guard let src = bundled(name) else {
                    diag("⚠️ bundle 内找不到 \(name)")
                    continue
                }
                let dst = URL(fileURLWithPath: (nodeHome as NSString).appendingPathComponent(name))
                if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
            }
            diag("已部署引擎文件：\(engineFiles.filter { bundled($0) != nil }.joined(separator: ", "))")

            // 清理旧版本遗留，避免两份源混淆。
            let legacyEntry = (nodeHome as NSString).appendingPathComponent("index.js")
            if fm.fileExists(atPath: legacyEntry) { try? fm.removeItem(atPath: legacyEntry) }
            let legacySource = (nodeHome as NSString).appendingPathComponent("source")
            if fm.fileExists(atPath: legacySource) { try? fm.removeItem(atPath: legacySource) }

            // .cache 目录（猫源写缓存）。
            let parent = (nodeHome as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: (parent as NSString).appendingPathComponent(".cache"),
                                   withIntermediateDirectories: true)
            try fm.createDirectory(atPath: (homeDir as NSString).appendingPathComponent(".cache"),
                                   withIntermediateDirectories: true)

            return fm.fileExists(atPath: entryPath)
        } catch {
            diag("❌ 部署失败: \(error)")
            return false
        }
    }

    // MARK: - 源替换（订阅）

    /// 原子替换沙盒 index.js（订阅下载后调用）。
    func replaceSource(_ data: Data) throws {
        let pkgEntry = (nodeHome as NSString).appendingPathComponent("pkg/index.js")
        try FileManager.default.createDirectory(
            atPath: (pkgEntry as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try data.write(to: URL(fileURLWithPath: pkgEntry), options: .atomic)
    }

    /// 兼容旧调用点。
    func replaceSource(with data: Data) throws {
        try replaceSource(data)
    }

    /// 恢复内置源：删除本地脚本，下次启动 deployRuntime 从 bundle 重拷（重启生效）。
    func restoreBuiltinSource() {
        let pkgEntry = (nodeHome as NSString).appendingPathComponent("pkg/index.js")
        try? FileManager.default.removeItem(atPath: pkgEntry)
        diag("已删除订阅脚本，下次启动将恢复内置源")
    }
}
