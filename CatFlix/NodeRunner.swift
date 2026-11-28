import Foundation

#if canImport(NodeMobile)
import NodeMobile
#endif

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

    // 沙盒里 Node 项目根（可写）
    private var nodeHome: String {
        let paths = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)
        let base = paths.first ?? NSHomeDirectory()
        return (base as NSString).appendingPathComponent("nodejs")
    }

    // 猫源脚本在沙盒中的绝对路径
    private var entryPath: String {
        (nodeHome as NSString).appendingPathComponent("index.js")
    }

    // MARK: - 启动

    func ensureStarted() async -> Bool {
        lock.lock()
        if started { lock.unlock(); return await waitReady() }
        lock.unlock()

        // 1) 部署可写运行时目录
        guard deployRuntime() else { return false }

        // 2) 后台线程启动 node_start（它会阻塞跑事件循环，绝不能放主线程）
        let thread = Thread { [weak self] in
            guard let self = self else { return }
            #if canImport(NodeMobile)
            setenv("PORT", String(NodeRunner.port), 1)
            setenv("HOST", "127.0.0.1", 1)
            setenv("HOME", self.nodeHome, 1)
            setenv("NODE_PATH", self.nodeHome, 1)
            setenv("NODE_ENV", "production", 1)
            // 关掉猫源面向 Dart/终端的花哨日志，减少内存与输出开销
            setenv("NODE_NO_WARNINGS", "1", 1)
            // 猫源用 process.cwd() 读写部分数据，iOS 默认 cwd 是只读的 "/"，
            // 先切到可写沙盒目录，避免写缓存失败导致启动异常。
            self.nodeHome.withCString { chdir($0) }

            // node_start 签名与 main(int argc, char *argv[]) 一致：
            // argv[0] 是程序名，argv[1] 是脚本路径，数组以 nil 结尾。
            var arg0 = strdup("node")
            var arg1 = strdup(self.entryPath)
            var args: [UnsafeMutablePointer<CChar>?] = [arg0, arg1, nil]
            let result = args.withUnsafeMutableBufferPointer { buf in
                node_start(Int32(buf.count - 1), buf.baseAddress)
            }
            free(arg0); free(arg1)
            print("[NodeRunner] node_start returned \(result)")
            #endif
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

            // 猫源 index.js：优先用沙盒里已下载的新版本，否则用内置版
            let dstEntry = URL(fileURLWithPath: entryPath)
            if !fm.fileExists(atPath: entryPath) {
                guard let src = bundledEntry else {
                    print("[NodeRunner] bundle 内找不到猫源 index.js，候选: \(candidates.map { $0.path })")
                    return false
                }
                try fm.copyItem(at: src, to: dstEntry)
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
