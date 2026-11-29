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
    // 写到 Documents 而不是 Caches：Info.plist 里开了 UIFileSharingEnabled，
    // 用户可以在「文件」App → 我的 iPhone → CatFlix 里直接把日志拿出来发给我们，
    // 不用等他自己想办法导日志。
    private var diagnosticURL: URL {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? NSHomeDirectory()
        return URL(fileURLWithPath: base).appendingPathComponent("catflix-诊断日志.txt")
    }

    func diagnosticLog() -> String {
        // P1 诊断增强：只读状态摘要，不触碰加载机制 / 加固项。
        lock.lock()
        let isStarted = started
        lock.unlock()
        let entryExists = FileManager.default.fileExists(atPath: entryPath)
        var parts: [String] = [
            "=== 引擎状态 ===\nstarted=\(isStarted)  baseURL=\(baseURL)  index.js已部署=\(entryExists)"
        ]
        if let swiftLog = try? String(contentsOf: diagnosticURL, encoding: .utf8) {
            parts.append("=== Swift 引擎日志 ===\n" + swiftLog)
        }
        // Node 侧的 stdout/stderr 尾部（可能有猫源自己的报错）
        let runLog = URL(fileURLWithPath: (nodeHome as NSString).appendingPathComponent("node-stdout.log"))
        if let nodeLog = try? String(contentsOf: runLog, encoding: .utf8), !nodeLog.isEmpty {
            parts.append("=== Node 输出（尾部）===\n" + String(nodeLog.suffix(4000)))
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

    // 引擎入口：直接把猫源 index.js 交给 node_start。
    // 猫源顶层代码自己会 listen（PORT/HOST 从环境变量读），不需要任何 wrapper。
    // 注意：不要在这里塞 worker_threads 宿主。nodejs-mobile 的 Node 跑在
    // 自定义线程上，V8 platform 没有 worker 后端任务，new Worker() 会直接把
    // 进程打崩（表现为"打开 1-3 秒闪退、日志里什么都没有"）。
    private var entryPath: String {
        (nodeHome as NSString).appendingPathComponent("pkg/index.js")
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
            if FileManager.default.fileExists(atPath: bootPath) {
                setenv("NODE_OPTIONS", "--require=\(bootPath)", 1)
                self.diag("NODE_OPTIONS=--require=\(bootPath)")
            } else {
                // 保护脚本缺失时绝不能留 --require 指向不存在的文件：
                // Node 会在启动阶段直接退出，用户看到的就是"打不开"。
                unsetenv("NODE_OPTIONS")
                self.diag("⚠️ engine-boot.js 缺失，跳过保护预加载")
            }
            // 猫源用 process.cwd() 读写数据，iOS 默认 cwd 只读，先切到可写沙盒。
            self.nodeHome.withCString { chdir($0) }

            // 把 Node 的 fd 1/2 接到沙盒文件。猫源的日志器（pino）是直接写 fd 1 的，
            // 只包 process.stdout.write 抓不到。文件每次启动清空，大小天然有界；
            // 这份文件会出现在「文件」App → CatFlix 里，出问题直接发给我们。
            let runLog = (self.nodeHome as NSString).appendingPathComponent("node-stdout.log")
            try? FileManager.default.removeItem(atPath: runLog)
            runLog.withCString { p in
                _ = freopen(p, "a", stdout)
                _ = freopen(p, "a", stderr)
            }
            setvbuf(stdout, nil, _IOLBF, 0)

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

    // 把 App bundle 里的 nodejs-project 拷贝到可写沙盒。
    // 只在首次或版本变化时覆盖（用 md5 标记判断），避免每次启动都拷 6MB。
    private func deployRuntime() -> Bool {
        guard let bundle = Bundle.main.resourceURL else { return false }
        let fm = FileManager.default

        // 引擎文件在 bundle 里的位置：显式声明的资源会被平铺到根目录，
        // 也可能保留 nodejs-project/ 子目录，两种都兼容。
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

            // 1) 猫源本体：放 pkg/（MiraPlay 的 source package 目录，只读语义）
            guard let srcEntry = bundled("index.js") else {
                diag("❌ bundle 内找不到猫源 index.js")
                return false
            }
            let pkgEntry = (pkgDir as NSString).appendingPathComponent("index.js")
            let srcSize = (try? fm.attributesOfItem(atPath: srcEntry.path)[.size] as? Int) ?? 0
            let dstSize = (try? fm.attributesOfItem(atPath: pkgEntry)[.size] as? Int) ?? -1
            if srcSize != dstSize {
                if fm.fileExists(atPath: pkgEntry) { try? fm.removeItem(atPath: pkgEntry) }
                try fm.copyItem(at: srcEntry, to: URL(fileURLWithPath: pkgEntry))
                diag("已部署猫源 index.js（\(srcSize) bytes）")
            }

            // 2) 只部署一个可选的输出/网络保护脚本（engine-boot.js，自包含）。
            //    之前这里还拷了 MiraPlay 的 worker runtime，但那套依赖
            //    worker_threads，在 nodejs-mobile 上会崩，已全部移除。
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

            // 3) 清理旧版本遗留（旧的 index.js / source/ 目录），避免两份源混淆
            let legacyEntry = (nodeHome as NSString).appendingPathComponent("index.js")
            if fm.fileExists(atPath: legacyEntry) { try? fm.removeItem(atPath: legacyEntry) }
            let legacySource = (nodeHome as NSString).appendingPathComponent("source")
            if fm.fileExists(atPath: legacySource) { try? fm.removeItem(atPath: legacySource) }

            // 4) 猫源要写 .cache（NODE_PATH/../.cache 与 NODE_PATH/.cache 两种约定）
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

    // 用新下载的源脚本替换沙盒里的 index.js（源更新时调用）
    func replaceSource(with data: Data) throws {
        let pkgEntry = (nodeHome as NSString).appendingPathComponent("pkg/index.js")
        try data.write(to: URL(fileURLWithPath: pkgEntry), options: .atomic)
    }
}
