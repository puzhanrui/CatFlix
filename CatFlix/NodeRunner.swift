import Foundation
import Darwin
import CryptoKit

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

/// 一次换源的结果（catflix-host.js `POST /__catflix_reload` 的响应）。
/// v62：`tag` 映射 worker 的 runID——每次换源必变，可用于确认「确实新起了一个 Worker」。
/// 进程级 instanceTag 仅用于 19789 心跳（isControlAlive），与本字段正交。
struct ReloadResult: Decodable {
    var ok: Bool = false
    var generation: UInt64 = 0
    var instanceTag: String = ""
    /// 引擎上报的运行状态：ready / reloading / rolled_back / safe_mode。
    var state: String = ""
    var error: String? = nil

    enum CodingKeys: String, CodingKey {
        case ok, generation, state, error
        case instanceTag = "tag"
    }

    init(ok: Bool, generation: UInt64, instanceTag: String, error: String?) {
        self.init(ok: ok, generation: generation, instanceTag: instanceTag, state: "", error: error)
    }

    init(ok: Bool, generation: UInt64, instanceTag: String, state: String, error: String?) {
        self.ok = ok
        self.generation = generation
        self.instanceTag = instanceTag
        self.state = state
        self.error = error
    }

    /// 宽容解码：字段缺失 / 类型异常一律走默认值，绝不因脏响应抛出。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        generation = (try? container.decode(UInt64.self, forKey: .generation)) ?? 0
        instanceTag = (try? container.decode(String.self, forKey: .instanceTag)) ?? ""
        state = (try? container.decode(String.self, forKey: .state)) ?? ""
        error = try? container.decode(String.self, forKey: .error)
    }
}

enum NodeRunnerError: LocalizedError {
    case stagingMissing

    var errorDescription: String? {
        switch self {
        case .stagingMissing: return "暂存脚本不存在，无法提交热重载"
        }
    }
}

/// Node.js 运行时管理器。
/// 全局副作用（dlopen/setenv/chdir/freopen/setvbuf）收敛进唯一启动 Task，只执行一次；
/// ensureStarted 并发调用 await 同一 Task（single-flight），彻底消除双份 V8 / 端口争抢。
final class NodeRunner {

    static let shared = NodeRunner()

    /// 猫源监听端口（本地回环，不对外）。冷门高端口降低冲突概率。
    static let port: Int = 19788
    /// engine-boot.js 控制端点端口：只做 reload/ping，Swift baseURL 始终指向 19788。
    static let controlPort: Int = 19789

    private let lock = NSLock()
    private var _state: NodeRunnerState = .idle
    private var startTask: Task<Bool, Never>?
    private var thread: Thread?
    /// 启动代号：订阅换源时自增，使在途的旧启动结果作废，防止旧 /health 轮询把状态写回 ready。
    private var startGeneration: UInt64 = 0
    /// 本次 node_start 进程的启动代号；engine-boot.js 注入到所有 HTTP 响应头，
    /// waitReady 只认同代号的 /health，杜绝旧进程仍占 19788 时误判为"新脚本已就绪"。
    private var currentInstanceTag: String = ""
    /// 进程内换源代数（与 instanceTag 进程代数正交），成功 reload 后 +1。
    private var _reloadGeneration: UInt64 = 0
    /// node_start 在本进程是否已被调用过。控制端点常驻会让 node_start 永不返回，
    /// 二次调用必然造成双份 V8；因此最多调用一次，后续复用控制端点重载脚本。
    private var nodeLaunchGuard: Bool = false

    /// 唯一真相：当前引擎状态。
    var state: NodeRunnerState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    /// 线程安全的引擎状态查询（供 SubscriptionManager 判断能否热换源）。
    var engineState: NodeRunnerState { state }

    var baseURL: String { "http://127.0.0.1:\(NodeRunner.port)" }
    var controlBaseURL: String { "http://127.0.0.1:\(NodeRunner.controlPort)" }

    /// 当前进程内换源代数（线程安全）。
    var reloadGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _reloadGeneration
    }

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

    /// 暴露 engine-boot.js 的探针结果供日志/诊断：状态 + [CATFLIX_PROBE] 行。
    func engineDiagnostics() -> String {
        var lines: [String] = [
            "state=\(state.rawValue)  baseURL=\(baseURL)  index.js已部署=\(FileManager.default.fileExists(atPath: entryPath))"
        ]
        let runLog = URL(fileURLWithPath: (nodeHome as NSString).appendingPathComponent("node-stdout.log"))
        if let text = try? String(contentsOf: runLog, encoding: .utf8) {
            let probes = text.split(separator: "\n").filter { $0.contains("[CATFLIX_PROBE]") }
            lines.append(probes.isEmpty ? "probe=<无 [CATFLIX_PROBE] 输出>" : probes.joined(separator: "\n"))
        } else {
            lines.append("probe=<node-stdout.log 不可读>")
        }
        return lines.joined(separator: "\n")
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

    /// 磁盘脚本路径（供 commit/回滚与 staging 使用）。v62 起不再作为 node_start 的 argv[1]：
    /// 猫源改由 catflix-host.js 在 Worker 内加载，主线程绝不 require 猫源。
    private var entryPath: String {
        (nodeHome as NSString).appendingPathComponent("pkg/index.js")
    }

    /// v62 node_start 入口：常驻宿主（只持有 Worker + 19789 控制端点，不含任何源路径）。
    /// worker_threads 已由 framework 的 AddLinkedBinding/worker_threads 符号验证可行
    /// （与 MiraPlay 使用同一份字节级相同的 NodeMobile.framework）。
    private var hostEntryPath: String {
        (nodeHome as NSString).appendingPathComponent("catflix-host.js")
    }

    /// 热重载暂存脚本：与主 index.js 同目录（相对依赖一致），确认成功前绝不覆盖主脚本。
    private var stagedPath: String {
        (nodeHome as NSString).appendingPathComponent("pkg/index.next.js")
    }

    // MARK: - 启动（状态机 + single-flight）

    /// 确保引擎启动。并发调用 await 同一 Task，只有一个真正执行全局副作用。
    func ensureStarted() async -> Bool {
        lock.lock()
        switch _state {
        case .ready:
            // 进入 switch 前已持锁（NSLock 非递归，禁止重复 lock），直接读 tag 后解锁。
            let expectedTag = currentInstanceTag
            lock.unlock()
            // 轻量探针：只做一次 /config 判活（isConfigReady 不写 diag、不打 /health）。
            // 命中立即返回，避免每次搜索前 /health(404)+/config(200) 刷屏；失败再回退完整 waitReady。
            if await isConfigReady(expectedTag: expectedTag) {
                return true
            }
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

        // 唯一事实源：控制端点心跳（进程级真相）。engineState 与 nodeLaunchGuard 不再用于选分支。
        // nodeLaunchGuard 仅降级为兜底：ping 偶发失败但本进程确实调过 node_start 时，
        // 仍不二次 dlopen（双份 V8 比一次失败的 reload 危险得多）。
        let controlAlive = await isControlAlive()
        lock.lock()
        let generation = startGeneration
        let guardLaunched = nodeLaunchGuard
        lock.unlock()
        let alreadyLaunched = controlAlive || guardLaunched
        diag("启动分叉依据：isControlAlive=\(controlAlive) nodeLaunchGuard=\(guardLaunched) → \(alreadyLaunched ? "热重载" : "冷启动")")

        // 阶段 1：部署运行时（尊重订阅源）。
        WatchdogSnapshot.shared.mark(.engineDeploy, operation: "部署 Node 运行时", engineState: "starting")
        guard deployRuntime() else {
            diag("❌ deployRuntime 失败，放弃启动 Node")
            fail("部署运行时失败")
            return false
        }
        diag("deployRuntime 完成：\(entryPath)")

        // 阶段 2：node_start 已在本进程调用过时绝不二次调用。
        // 控制端点常驻让 node_start 永不返回（事件循环非空），二次 dlopen+node_start
        // 会产生双份 V8 堆并争抢全局状态。改为让同一进程 reload 主脚本复用。
        var instanceTag: String = ""
        if alreadyLaunched {
            diag("控制端点可达（进程常驻，controlAlive=\(controlAlive)）：跳过二次 node_start，改用控制端点重载主脚本")
            let result = await reload(scriptPath: entryPath, generation: 0)
            if !result.ok {
                fail("控制端点重载主脚本失败：\(result.error ?? "未知错误")")
                return false
            }
            // 进程未变：currentInstanceTag 保持原值。
            lock.lock()
            instanceTag = currentInstanceTag
            lock.unlock()
            // reload 内部探针已确认就绪、已同步 _state=.ready 并作废在途 startTask；
            // 且它自增了 startGeneration，继续走 waitReady+guard 必然返回 false。
            // 直接成功返回，避免上层把已 ready 的引擎误判为启动失败。
            WatchdogSnapshot.shared.mark(.engineReady, operation: "控制端点 reload 后引擎就绪", engineState: "ready")
            diag("✅ Node 引擎就绪（reload 路径，instanceTag=\(instanceTag)）")
            return true
        } else {
            // 在后台线程 dlopen framework 并启动 node_start。生成实例代号：
            // engine-boot.js 注入所有 HTTP 响应头，waitReady 据此区分本次进程与占端口的旧进程。
            instanceTag = Self.makeInstanceTag()
            lock.lock()
            currentInstanceTag = instanceTag
            lock.unlock()
            diag("本次启动代号 instanceTag=\(instanceTag)")
            WatchdogSnapshot.shared.mark(.engineDlopen, operation: "加载 NodeMobile.framework", engineState: "starting")
            startEngineThread(instanceTag: instanceTag)
        }

        // 阶段 3：等待 /health 就绪。
        WatchdogSnapshot.shared.mark(.engineNodeStart, operation: "node_start 解析猫源", engineState: "starting")
        WatchdogSnapshot.shared.mark(.engineHealthWait, operation: "等待就绪探针 /health → /config", engineState: "starting")
        let ok = await waitReady()

        lock.lock()
        // 换源期间旧启动完成：结果作废，不覆盖新流程的状态。
        guard generation == startGeneration else {
            lock.unlock()
            diag("订阅换源：旧启动流程结果作废（generation \(generation)）")
            return false
        }
        if ok {
            _state = .ready
            startTask = nil
            WatchdogSnapshot.shared.mark(.engineReady, operation: "引擎就绪", engineState: "ready")
            diag("✅ Node 引擎就绪（instanceTag=\(instanceTag)）")
        } else {
            _state = .failed
            startTask = nil
            WatchdogSnapshot.shared.mark(.engineHealthWait, operation: "/health 与 /config 均未就绪或代号不匹配", engineState: "failed")
            diag("❌ 就绪探针（/health → /config）超时或代号不匹配，引擎启动失败（已复位为 failed）")
        }
        lock.unlock()
        return ok
    }

    /// 订阅换源前置复位【仅限冷启动路径】：调用前必须已由 isControlAlive() 确认进程真死。
    /// state 回 idle、清在途 startTask、自增代号断开旧就绪轮询心跳。
    /// 进程活着时严禁调用——否则 state 被写下 idle 会诱导 ensureStarted 误入 reload 交叉路径。
    /// ready/starting/failed 但心跳存活，一律只走 NodeRunner.reload() 热重载。
    func resetForSourceSwap() async {
        diag("订阅换源：复位引擎状态（清 startTask / 断开 health 心跳）")
        lock.lock()
        _state = .idle
        let pending = startTask
        startTask = nil
        startGeneration &+= 1
        lock.unlock()
        pending?.cancel()
        let probe = engineDiagnostics()
        diag("换源后探针：\(probe)")
    }

    /// 失败复位后重试。已 ready 时直接返回，不重复启动。
    func restart() async -> Bool {
        if state == .ready { return await waitReady() }
        lock.lock()
        _state = .idle
        startTask = nil
        startGeneration &+= 1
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
    /// - Parameter instanceTag: 本次启动代号，经环境变量交给 engine-boot.js 注入响应头。
    private func startEngineThread(instanceTag: String) {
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
            // 新源只认 DEV_HTTP_PORT（DEV_HTTP_PORT||PORT||9988 的旧源也认它），两边统一到同一端口。
            setenv("DEV_HTTP_PORT", String(NodeRunner.port), 1)
            // engine-boot.js 热重载控制端点端口；Swift 只连它，baseURL 始终指向 19788。
            setenv("CATFLIX_CONTROL_PORT", String(NodeRunner.controlPort), 1)
            setenv("HOST", "127.0.0.1", 1)
            setenv("HOME", self.nodeHome, 1)
            setenv("NODE_PATH", self.nodeHome, 1)
            setenv("NODE_ENV", "production", 1)
            setenv("NODE_NO_WARNINGS", "1", 1)
            // 启动代号交给 engine-boot.js：其注入 X-CatFlix-Instance-Tag 响应头，
            // waitReady 据此区分"本次启动的进程"与"仍占端口的旧进程"。
            setenv("CATFLIX_INSTANCE_TAG", instanceTag, 1)
            // v62：把磁盘主脚本作为冷启动提示交给宿主；宿主在 Worker 内加载它，
            // 主线程自己绝不 require/compile 猫源。换源仍由 /__catflix_reload 驱动。
            setenv("CATFLIX_INITIAL_SCRIPT", self.entryPath, 1)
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
            // v62: argv[1] = 常驻宿主 catflix-host.js（不再是 pkg/index.js）。
            var arg1 = strdup(self.hostEntryPath)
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
            // 只在 node_start 真正被调用后置位：framework 缺失 / dlopen / dlsym 失败
            // 都会提前 return，标志保持 false，下次仍可重新冷启动。
            self.lock.lock()
            self.nodeLaunchGuard = true
            self.lock.unlock()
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

    /// 生成实例代号：毫秒时间戳 + 8 位随机串，同一进程内不会重复。
    private static func makeInstanceTag() -> String {
        let millis = Int(Date().timeIntervalSince1970 * 1000)
        return "\(millis)-\(String(UUID().uuidString.prefix(8)))"
    }

    /// 等待猫源就绪，总 deadline 60s（含每次 HTTP 往返），120 次轮询仅作双重保险。
    /// 首选 /health（兼容有该路由的源），兜底 /config（200 + tag 匹配 + JSON 合法）。
    /// 订阅源对 /health 与 / 均 404，改用 /config 后不再空等 60s。
    /// 取消感知 + 实例代号校验：旧进程占 19788 时 tag 不匹配 → 继续等。
    private func waitReady() async -> Bool {
        guard let healthURL = URL(string: baseURL + "/health") else { return false }
        lock.lock()
        let expectedTag = currentInstanceTag
        lock.unlock()
        var loggedMismatch = false
        // 总 deadline：原 for 次数只约束 sleep，不含 HTTP 往返，最坏会超过 60s。
        let deadline = Date().addingTimeInterval(60)

        for _ in 0..<120 {
            if Task.isCancelled { return false }
            if Date() > deadline {
                diag("❌ 就绪探针总 deadline 60s 到，停止等待")
                return false
            }

            // 首选 /health：内置源返回 {"ok":true}，成功路径与行为完全不变。
            do {
                let (data, resp) = try await Net.session.data(from: healthURL)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   obj["ok"] as? Bool == true {
                    let actualTag = http.value(forHTTPHeaderField: "X-CatFlix-Instance-Tag") ?? ""
                    if actualTag.isEmpty {
                        // 兼容旧版 engine-boot（未注入代号）：按健康响应接受，避免误伤正常启动。
                        return true
                    }
                    if !expectedTag.isEmpty && actualTag == expectedTag {
                        return true
                    }
                    if !loggedMismatch {
                        loggedMismatch = true
                        diag("⚠️ /health 代号不匹配（期望 \(expectedTag)，实际 \(actualTag)）：旧进程仍占端口，继续等待本次启动")
                    }
                }
            } catch { /* 还没起来，继续等 */ }

            // 兜底：订阅源通常没有 /health 路由，改认 /config（200 + tag 匹配 + JSON 合法）。
            // /config 是所有订阅源必有路由；tag 由 engine-boot 注入所有响应头，
            // 旧进程占端口时代号不匹配，不会被误判为就绪。空站点 body 也接受（不强制非空）。
            if await isConfigReady(expectedTag: expectedTag) {
                diag("✅ /health 不可用，/config 兜底就绪（instanceTag=\(expectedTag)）")
                return true
            }

            do {
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                return false
            }
        }
        return false
    }

    /// 就绪兜底探测：GET /config，判据与 JS probeSourceReady 完全一致
    /// （200 + tag 匹配 + JSON 合法，不强制非空）。
    /// 诊断快照记录实际命中路由与状态码，豆儿源 /health、/ 双 404 可在看门狗里直接看到。
    private func isConfigReady(expectedTag: String) async -> Bool {
        guard let url = URL(string: baseURL + SourceProbe.path) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await Net.probeSession.data(for: request)
            guard let http = resp as? HTTPURLResponse else { return false }
            let actualTag = http.value(forHTTPHeaderField: "X-CatFlix-Instance-Tag") ?? ""
            if http.statusCode != 200 {
                WatchdogSnapshot.shared.markProbe(route: SourceProbe.path,
                                                  statusCode: http.statusCode, tag: "")
            }
            let verdict = SourceProbe.evaluate(statusCode: http.statusCode,
                                               actualTag: actualTag,
                                               expectedTag: expectedTag,
                                               isValidJSON: SourceProbe.isValidJSON(data))
            if verdict.ready {
                WatchdogSnapshot.shared.markProbe(route: SourceProbe.path,
                                                  statusCode: http.statusCode, tag: actualTag)
            }
            return verdict.ready
        } catch {
            return false
        }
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
                // 订阅源有效：绝不用 bundle 覆盖（用户要求：订阅脚本是唯一猫源）。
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

            // v62 部署宿主 + Worker 运行时：engine-boot.js（--require 垫片）、
            // catflix-host.js（常驻宿主 + 19789）、6 个 MiraPlay Worker JS、兼容垫片。
            // 猫源只在 source-worker-runtime.js 的 Worker 内加载，主线程绝不加载源。
            let engineFiles = [
                "engine-boot.js",
                "catflix-host.js",
                "catflix-compat-shims.js",
                "source-runtime-protocol.js",
                "source-worker-host.js",
                "source-worker-child-guard.js",
                "source-worker-runtime.js",
                "node-output-guard.js",
                "node-network-serialization-guard.js",
            ]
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
            // 冷启动不读 staging；清掉上次异常中断残留的 index.next.js。
            if fm.fileExists(atPath: stagedPath) { try? fm.removeItem(atPath: stagedPath) }

            // .cache 目录（猫源写缓存）。
            let parent = (nodeHome as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: (parent as NSString).appendingPathComponent(".cache"),
                                   withIntermediateDirectories: true)
            try fm.createDirectory(atPath: (homeDir as NSString).appendingPathComponent(".cache"),
                                   withIntermediateDirectories: true)

            // v62: 同时确认磁盘脚本与常驻宿主都已部署，否则 node_start 入口缺失。
            return fm.fileExists(atPath: entryPath) && fm.fileExists(atPath: hostEntryPath)
        } catch {
            diag("❌ 部署失败: \(error)")
            return false
        }
    }

    // MARK: - 热重载控制通道（19789）

    /// 进程级真相：GET /__catflix_ping 心跳。控制端点在 reload / 回滚 / Safe Mode
    /// 期间永不关闭，是判断"Node 进程是否活着"的唯一事实源。
    /// 判据：ok==true && tag==currentInstanceTag（期望 tag 或响应 tag 为空时只判 ok，兼容旧引擎）。
    /// 1s 短超时；任何异常都返回 false，绝不抛给调用方。
    func isControlAlive() async -> Bool {
        guard let url = URL(string: controlBaseURL + "/__catflix_ping") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await Net.probeSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return false }
            var ok = false
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                ok = obj["ok"] as? Bool == true
            }
            guard ok else { return false }
            let actualTag = http.value(forHTTPHeaderField: "X-CatFlix-Instance-Tag") ?? ""
            lock.lock()
            let expectedTag = currentInstanceTag
            lock.unlock()
            // 与 JS probeSourceReady 对称：仅期望 tag 为空时放行；
            // 响应无 tag 但期望非空一律视为旧进程，绝不误判就绪。
            if expectedTag.isEmpty { return true }
            return actualTag == expectedTag
        } catch {
            return false
        }
    }

    /// 请求常驻宿主换源：POST /__catflix_reload（catflix-host.js 的 19789 控制端点）。
    /// v62：载荷带 action/sourceID/runID/generation/scriptPath/sourceHome/
    /// sourceCompatibilityPath/nativeServerPort/fallbackScriptPath。宿主把 run 转成
    /// SourceWorkerHost.runSource：terminate 旧 Worker → 新起一个 Worker 加载新脚本。
    /// generation 严格单调递增；runID 每次不同，响应 tag=worker runID（换源必变）。
    /// v63：超时覆盖宿主最坏串行路径 = 停旧源(≤5s) + 19788 端口释放门闩(≤8s) +
    /// 新源启动(≤30s) ≈ 43s + 2s 序列化余量。正常源 1-5s 就绪，用户无感；仅失败路径才逼近上限。
    /// 保证 Swift 返回值与宿主真实状态一致；本方法不改状态、不覆盖主脚本。
    func reload(scriptPath: String, generation: UInt64) async -> ReloadResult {
        guard let url = URL(string: controlBaseURL + "/__catflix_reload") else {
            return ReloadResult(ok: false, generation: generation,
                                instanceTag: "", error: "控制端点地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 46

        let runID = Self.makeInstanceTag()
        let sourceID = "catflix"   // 逻辑源 ID；三元组由 (sourceID, runID, generation) 组成
        let nextGen = generation &+ 1  // 严格单调递增；宿主还会再 clamp 到内部最大值 +1
        let body: [String: Any] = [
            "action": "run",
            "scriptPath": scriptPath,
            "fallbackScriptPath": entryPath,   // 新源失败 → 宿主用旧脚本新起 Worker 回滚
            "sourceID": sourceID,
            "runID": runID,
            "generation": nextGen,
            "expectedGeneration": generation,
            "sourceHome": nodeHome,
            "sourceCompatibilityPath": (nodeHome as NSString).appendingPathComponent("pkg"),
            "nativeServerPort": NodeRunner.port,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await Net.session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ReloadResult(ok: false, generation: generation,
                                    instanceTag: "", error: "控制端点返回异常响应")
            }
            var result = (try? JSONDecoder().decode(ReloadResult.self, from: data))
                ?? ReloadResult(ok: false, generation: generation,
                                instanceTag: "", error: "控制端点响应解析失败")
            if let header = http.value(forHTTPHeaderField: "X-CatFlix-Reload-Generation"),
               let parsed = UInt64(header) {
                result.generation = parsed
            }
            // v62：换源代号以 worker runID 为准（换源必变），不被进程的 instanceTag 覆盖。
            // X-CatFlix-Instance-Tag 是进程级心跳代号，仅 isControlAlive 使用。
            if let runTag = http.value(forHTTPHeaderField: "X-CatFlix-Run-Id"), !runTag.isEmpty {
                result.instanceTag = runTag
            }
            result.ok = result.ok && (200..<300).contains(http.statusCode)
            if result.ok {
                lock.lock()
                _reloadGeneration = result.generation
                // 探针已确认新源在 19788 提供服务：同步状态机为 ready，作废在途旧启动。
                // 否则 engineState 停在 .failed 时，后续 fetchAllSites→ensureStarted
                // 会再次进入 performStart→reload(主 index.js)，把刚换的新源交叉覆盖。
                let pendingStart = startTask
                startTask = nil
                startGeneration &+= 1
                _state = .ready
                lock.unlock()
                pendingStart?.cancel()
                diag("热重载成功：generation=\(result.generation) tag=\(result.instanceTag)（状态机已同步 ready）")
            } else {
                diag("热重载失败：generation=\(result.generation) state=\(result.state) error=\(result.error ?? "未知")")
                if result.state == "safe_mode" {
                    diag("⚠️ 引擎进入 Safe Mode：19788 仅提供空 /config；磁盘主脚本与源列表均未变")
                }
            }
            return result
        } catch {
            diag("热重载请求失败：\(error.localizedDescription)")
            return ReloadResult(ok: false, generation: generation,
                                instanceTag: "", error: error.localizedDescription)
        }
    }

    /// 把下载好的脚本写到 pkg/index.next.js（暂存，不动主 index.js）。
    func stageScript(_ data: Data) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            atPath: (stagedPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try data.write(to: URL(fileURLWithPath: stagedPath), options: .atomic)
    }

    /// 暂存脚本路径（供 reload 请求体使用）。
    func stagedScriptPath() -> String { stagedPath }

    /// v61-①②「当前部署脚本 MD5」真相源：直接读磁盘主 index.js 内容计算。
    /// 绝不用内存记录值（state.actualMD5）冒充真相——记录值可能与磁盘主脚本分叉。
    /// 读失败返回 nil，调用方据此退化为「只按 /config 站点对齐」，不误判幂等。
    func deployedScriptMD5() -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: entryPath)),
              !data.isEmpty else { return nil }
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02hhx", $0) }.joined()
    }

    /// 确认新源生效后，用暂存脚本原子覆盖主 index.js（唯一回滚基准前移）。
    /// 调用方约束（架构 §1.4 不变量）：全工程仅两处调用——热重载返回 ok:true 之后，
    /// 或 isControlAlive()==false 的冷启动路径。失败分支只允许 discardStagedScript()。
    func commitScript() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedPath) else { throw NodeRunnerError.stagingMissing }
        if fm.fileExists(atPath: entryPath) {
            _ = try fm.replaceItemAt(
                URL(fileURLWithPath: entryPath),
                withItemAt: URL(fileURLWithPath: stagedPath)
            )
        } else {
            try fm.moveItem(atPath: stagedPath, toPath: entryPath)
        }
        diag("已提交新脚本到 pkg/index.js")
    }

    /// 回滚：删除暂存脚本；主 index.js 保持上一版成功脚本不变。
    func discardStagedScript() {
        try? FileManager.default.removeItem(atPath: stagedPath)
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

    /// 清除订阅脚本（无内置源可回退）：下次启动若仍是 builtin 模式才会从 bundle 部署。
    func restoreBuiltinSource() {
        let pkgEntry = (nodeHome as NSString).appendingPathComponent("pkg/index.js")
        try? FileManager.default.removeItem(atPath: pkgEntry)
        diag("已删除订阅脚本（无内置源可回退，请重新配置订阅）")
    }

    // MARK: - 搜索路由自愈

    /// 进程内重新 bootstrap 主脚本以重建 /spider 路由（不改脚本内容、不改订阅状态）。
    /// 与订阅换源的区别：只复用已确认的脚本，成功不写 generation 语义；
    /// reload() 内部已做 /config 主动探针并同步状态机 ready。
    func reloadCurrentScript() async -> ReloadResult {
        diag("搜索自愈：重新 bootstrap 主脚本以重建 /spider 路由")
        return await reload(scriptPath: entryPath, generation: reloadGeneration)
    }
}
