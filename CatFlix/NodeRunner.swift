import Foundation
import Darwin

// NodeMobile 采用 dlopen 运行时加载，而非静态链接：
// 静态 LC_LOAD_DYLIB 会在 App 启动的 dyld 阶段强制加载 framework，
// 一旦签名/TeamID 校验不过，进程在显示界面前就被杀死（表现为"打开即闪退"，
// 且这类失败不产生标准崩溃日志）。改成运行时按需加载后，framework 出问题
// 只会影响猫源功能，App 本身永远能打开。
private typealias NodeStartFunc = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

private func nodeFrameworkPath() -> String? {
    let candidates = [
        Bundle.main.bundleURL.appendingPathComponent("Frameworks/NodeMobile.framework/NodeMobile").path,
        Bundle.main.bundleURL.appendingPathComponent("NodeMobile.framework/NodeMobile").path
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) }
}

// Node.js 运行时管理器。
//
// CatFlix 通过内嵌的 NodeMobile.xcframework（nodejs-mobile，Node 18.20.4）
// 在 App 进程里启动一个真正的 Node.js 事件循环，用来加载「Fastify 服务端型」
// 猫源（如 kstore 的 index.js.md5）——这类源导出 start/stop、监听本地端口，
// 纯 JavaScriptCore 无法执行，只有完整 Node 运行时能跑。
//
// 启动流程：
//   1) 把打包进 App 的 nodejs-project（猫源 index.js + 守护模块）拷贝到
//      App 沙盒的 Application Support/nodejs 目录（需可写，猫源要写 .cache）。
//   2) 在后台线程调用 node_start，argv 指向 index.js，环境变量设好 PORT/HOST/HOME。
//   3) 猫源自动监听 127.0.0.1:PORT（BTr() 检测 argv[1] 以 index.js 结尾自动启动）。
//   4) 轮询 /health 直到就绪，随后 Swift 用 HTTP 调用猫源的 spider 接口。
final class NodeRunner {

    static let shared = NodeRunner()

    // 猫源监听端口（本地回环，不对外）。用一个不常见的高端口降低冲突概率。
    static let port: Int = 19788

    private var started = false
    private let lock = NSLock()
    private var thread: Thread?

    var baseURL: String { "http://127.0.0.1:\(NodeRunner.port)" }

    // 诊断日志：写到沙盒 Library/Caches/node-diagnostic.log，用户可在「设置」里查看。
    // 移动端 Node 若被 Jetsam 杀死不产生标准崩溃日志，这是唯一能定位的手段。
    private var diagnosticURL: URL {
        let base = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first ?? NSHomeDirectory()
        return URL(fileURLWithPath: base).appendingPathComponent("node-diagnostic.log")
    }

    func diagnosticLog() -> String {
        var parts: [String] = []
        if let swiftLog = try? String(contentsOf: diagnosticURL, encoding: .utf8) {
            parts.append("=== Swift 引擎日志 ===\n" + swiftLog)
        }
        // Node worker 侧日志（engine-main.js 写入，记录 worker 启停/崩溃/退避重启）。
        let engineURL = URL(fileURLWithPath: (nodeHome as NSString).appendingPathComponent("engine-diag.log"))
        if let nodeLog = try? String(contentsOf: engineURL, encoding: .utf8) {
            parts.append("=== Node 引擎日志 ===\n" + nodeLog)
        }
        return parts.isEmpty ? "（暂无诊断日志）" : parts.joined(separator: "\n\n")
    }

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
        print("[NodeRunner] \(message)")
    }

    func clearDiagnosticLog() {
        try? FileManager.default.removeItem(at: diagnosticURL)
    }

    // 沙盒里 Node 项目根（可写）
    private var nodeHome: String {
        let paths = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)
        let base = paths.first ?? NSHomeDirectory()
        return (base as NSString).appendingPathComponent("nodejs")
    }

    // 引擎入口：engine-main.js 在主线程当"管家"，把猫源 index.js 放进 worker
    // 隔离运行（移植自 MiraPlay / iOS Node 最佳实践）。这样猫源崩溃不会带走 App。
    private var entryPath: String {
        (nodeHome as NSString).appendingPathComponent("engine-main.js")
    }

    // MARK: - 启动

    func ensureStarted() async -> Bool {
        lock.lock()
        if started { lock.unlock(); return await waitReady() }
        lock.unlock()

        diag("ensureStarted 开始，进入 Node 启动流程")
        // 1) 部署可写运行时目录
        guard deployRuntime() else {
            diag("❌ deployRuntime 失败，放弃启动 Node")
            return false
        }
        diag("deployRuntime 完成：\(entryPath)")

        // 2) 后台线程 dlopen framework 并启动 node_start（阻塞跑事件循环，绝不能放主线程）
        let thread = Thread { [weak self] in
            guard let self = self else { return }

            // 运行时加载 NodeMobile.framework：失败只影响猫源，不会导致 App 闪退。
            guard let fwPath = nodeFrameworkPath() else {
                self.diag("❌ 找不到 NodeMobile.framework，猫源引擎不可用（App 正常运行）")
                return
            }
            guard let handle = dlopen(fwPath, RTLD_NOW | RTLD_LOCAL) else {
                let err = String(cString: dlerror())
                self.diag("❌ dlopen framework 失败: \(err)（App 正常运行，猫源不可用）")
                return
            }
            guard let symbol = dlsym(handle, "node_start") else {
                let err = String(cString: dlerror())
                self.diag("❌ dlsym node_start 失败: \(err)")
                dlclose(handle)
                return
            }
            let nodeStart = unsafeBitCast(symbol, to: NodeStartFunc.self)
            self.diag("✅ framework 加载成功，找到 node_start")

            setenv("PORT", String(NodeRunner.port), 1)
            setenv("HOST", "127.0.0.1", 1)
            setenv("HOME", self.nodeHome, 1)
            setenv("NODE_PATH", self.nodeHome, 1)
            setenv("NODE_ENV", "production", 1)
            // 关掉猫源面向 Dart/终端的花哨日志，减少内存与输出开销
            setenv("NODE_NO_WARNINGS", "1", 1)
            // —— 移植自 MiraPlay 的移动端 Node 保护 ——
            // 不再设 --max-old-space-size=128：过低的老生代上限会让 6.6MB 猫源
            // 加载即 OOM（点第一个源就闪退），MiraPlay 本身也不设此限制。
            // 改为 --require 预加载 MiraPlay 同款保护脚本 engine-boot.js：
            //   1) stdout/stderr 写入限流，防巨型日志字符串；
            //   2) 给 http/net 核心对象装小摘要 toJSON，阻止 AxiosError/Pino
            //      把整个 Socket 对象图序列化成数百 MB（移动端 Jetsam 主因）。
            let bootPath = (self.nodeHome as NSString).appendingPathComponent("engine-boot.js")
            setenv("NODE_OPTIONS", "--require=\(bootPath)", 1)
            self.diag("NODE_OPTIONS=--require=\(bootPath)")
            // Node worker 侧诊断日志路径（engine-main.js 读取此变量）。
            setenv("CATFLIX_DIAG", (self.nodeHome as NSString).appendingPathComponent("engine-diag.log"), 1)
            // 猫源用 process.cwd() 读写数据，iOS 默认 cwd 只读，先切到可写沙盒。
            self.nodeHome.withCString { chdir($0) }

            self.diag("即将调用 node_start，argv[1]=\(self.entryPath)")
            var arg0 = strdup("node")
            var arg1 = strdup(self.entryPath)
            var args: [UnsafeMutablePointer<CChar>?] = [arg0, arg1, nil]
            let result = args.withUnsafeMutableBufferPointer { buf in
                nodeStart(Int32(buf.count - 1), buf.baseAddress)
            }
            free(arg0); free(arg1)
            self.diag("node_start 返回 \(result)（非 0 表示 Node 异常退出）")
            dlclose(handle)
        }
        thread.name = "catflix.node"
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
        self.thread = thread

        lock.lock(); started = true; lock.unlock()
        return await waitReady()
    }

    // 等待猫源 /health 就绪，最多 ~30 秒
    private func waitReady() async -> Bool {
        let url = URL(string: baseURL + "/health")!
        for _ in 0..<60 {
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

    // 把 App bundle 里的 nodejs-project 拷贝到可写沙盒。
    // 只在首次或版本变化时覆盖（用 md5 标记判断），避免每次启动都拷 6MB。
    private func deployRuntime() -> Bool {
        guard let bundle = Bundle.main.resourceURL else { return false }
        let fm = FileManager.default

        // XcodeGen 可能把资源保留成 nodejs-project/source/index.js，
        // 也可能平铺成 bundle 根目录的 index.js，两种都兼容。
        let candidates = [
            bundle.appendingPathComponent("nodejs-project/source/index.js"),
            bundle.appendingPathComponent("source/index.js"),
            bundle.appendingPathComponent("index.js")
        ]
        let bundledEntry = candidates.first { fm.fileExists(atPath: $0.path) }

        do {
            try fm.createDirectory(atPath: nodeHome, withIntermediateDirectories: true)

            // 1) 猫源本体 index.js（worker 里加载的实际业务脚本）。
            //    沙盒里已有则保留（可能被在线更新过），否则从 bundle 拷入。
            let sourceEntryPath = (nodeHome as NSString).appendingPathComponent("index.js")
            if !fm.fileExists(atPath: sourceEntryPath) {
                guard let src = bundledEntry else {
                    print("[NodeRunner] bundle 内找不到猫源 index.js，候选: \(candidates.map { $0.path })")
                    return false
                }
                try fm.copyItem(at: src, to: URL(fileURLWithPath: sourceEntryPath))
            }

            // 2) 引擎入口 engine-main.js（worker 隔离 + 指数退避重启）。每次覆盖，
            //    确保升级后的隔离逻辑生效。
            let mainDst = URL(fileURLWithPath: entryPath)
            let mainCandidates = [
                bundle.appendingPathComponent("engine-main.js"),
                bundle.appendingPathComponent("nodejs-project/engine-main.js")
            ]
            if let mainSrc = mainCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                if fm.fileExists(atPath: mainDst.path) { try? fm.removeItem(at: mainDst) }
                try fm.copyItem(at: mainSrc, to: mainDst)
                self.diag("已部署 engine-main.js 引擎入口")
            } else {
                self.diag("⚠️ bundle 内找不到 engine-main.js")
            }

            // 3) 保护入口 engine-boot.js（MiraPlay 同款）：XcodeGen 的 folder 资源
            // 常被平铺到 bundle 根目录，因此平铺与子目录两种路径都尝试。
            // 每次覆盖，确保升级后的保护逻辑生效。
            let bootDst = URL(fileURLWithPath: (nodeHome as NSString).appendingPathComponent("engine-boot.js"))
            let bootCandidates = [
                bundle.appendingPathComponent("engine-boot.js"),
                bundle.appendingPathComponent("nodejs-project/engine-boot.js")
            ]
            if let bootSrc = bootCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                if fm.fileExists(atPath: bootDst.path) { try? fm.removeItem(at: bootDst) }
                try fm.copyItem(at: bootSrc, to: bootDst)
                self.diag("已部署 engine-boot.js 保护脚本")
            } else {
                self.diag("⚠️ bundle 内找不到 engine-boot.js")
            }

            // 守护模块（worker 隔离才需要，非必需）：平铺或子目录都尝试拷入
            let libDst = (nodeHome as NSString).appendingPathComponent("lib")
            if !fm.fileExists(atPath: libDst) {
                let libSources = [
                    bundle.appendingPathComponent("nodejs-project/lib"),
                    bundle.appendingPathComponent("lib")
                ]
                if let libSrc = libSources.first(where: { fm.fileExists(atPath: $0.path) }) {
                    try? fm.copyItem(at: libSrc, to: URL(fileURLWithPath: libDst))
                }
            }

            // 猫源要写 .cache 到 __dirname/../.cache（__dirname = nodeHome），
            // 即 Application Support/.cache，同时兼容 nodeHome/.cache。
            let parent = (nodeHome as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: (parent as NSString).appendingPathComponent(".cache"),
                                   withIntermediateDirectories: true)
            try fm.createDirectory(atPath: (nodeHome as NSString).appendingPathComponent(".cache"),
                                   withIntermediateDirectories: true)

            return fm.fileExists(atPath: entryPath)
        } catch {
            print("[NodeRunner] 部署失败: \(error)")
            return false
        }
    }

    // 用新下载的源脚本替换沙盒里的 index.js（源更新时调用）
    func replaceSource(with data: Data) throws {
        try data.write(to: URL(fileURLWithPath: entryPath), options: .atomic)
    }
}
