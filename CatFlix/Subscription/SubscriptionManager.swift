import Foundation
import Combine
import CryptoKit

// MARK: - 订阅状态数据

enum VerifyStatus: String, Codable {
    case none
    case verifying
    case success
    case failed
}

enum SourceMode: String, Codable {
    case builtin
    case subscription
}

struct SubscriptionState: Codable {
    var address: String = ""
    var lastUpdate: Date? = nil
    var status: VerifyStatus = .none
    var expectedMD5: String = ""
    var actualMD5: String = ""
    var mode: SourceMode = .builtin
    var errorMessage: String = ""
}

/// 订阅地址分类结果。
struct SubscriptionDescriptor {
    enum Kind {
        case md5       // *.md5 直链：需下载校验值 + 同目录 index.js
        case js        // index.js 直链：下载后尝试同路径 .md5
        case json      // JSON 订阅：复用 SourceManager.parseSources
    }
    let kind: Kind
    let md5URL: URL?
    let jsURL: URL?
    let jsonURL: URL?
}

enum SubscriptionError: LocalizedError {
    case invalidAddress
    case downloadFailed(String)
    case md5Missing
    case md5Mismatch(expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "订阅地址无效。请填写完整的 http(s) 链接。"
        case .downloadFailed(let detail):
            return "下载失败：\(detail)。请检查网络或地址是否失效。"
        case .md5Missing:
            return "未找到校验文件，已按未校验模式部署。若播放异常请换用 .md5 完整地址。"
        case .md5Mismatch(let expected, let actual):
            return "校验未通过（期望 \(expected)，实际 \(actual)）。已保留内置源，可稍后重试。"
        }
    }
}

/// 完整订阅地址管理：三格式兼容 + MD5 校验 + 部署 + 状态持久化（PRD S01/S02）。
final class SubscriptionManager: ObservableObject {

    static let shared = SubscriptionManager()

    @Published var state: SubscriptionState

    private let stateKey = "catflix_subscription_state"
    private let modeKey = "catflix_source_mode"

    private init() {
        if let data = UserDefaults.standard.data(forKey: stateKey),
           let decoded = try? JSONDecoder().decode(SubscriptionState.self, from: data) {
            state = decoded
        } else {
            state = SubscriptionState()
        }
    }

    /// 当前源模式（NodeRunner.deployRuntime 读取，避免循环依赖）。
    var currentSourceMode: SourceMode {
        let raw = UserDefaults.standard.string(forKey: modeKey) ?? ""
        return SourceMode(rawValue: raw) ?? state.mode
    }

    // MARK: - 分类

    /// 根据地址形态分类：.md5 直链 / index.js 直链 / JSON 订阅。
    static func classify(address: String) -> SubscriptionDescriptor? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }

        let lowered = trimmed.lowercased()
        if lowered.hasSuffix(".md5") {
            let jsString = String(trimmed.dropLast(4)) // 去掉 .md5
            return SubscriptionDescriptor(kind: .md5,
                                          md5URL: URL(string: trimmed),
                                          jsURL: URL(string: jsString),
                                          jsonURL: nil)
        }
        if lowered.hasSuffix(".js") {
            return SubscriptionDescriptor(kind: .js,
                                          md5URL: URL(string: trimmed + ".md5"),
                                          jsURL: url,
                                          jsonURL: nil)
        }
        // 其余按 JSON 订阅处理（可能无扩展名 / .json 订阅地址）。
        return SubscriptionDescriptor(kind: .json, md5URL: nil, jsURL: nil, jsonURL: url)
    }

    // MARK: - 刷新

    /// 下载 → 校验 → 部署。任何失败都保留内置源，写入中文错误。
    @MainActor
    func refresh(address: String) async {
        guard let descriptor = Self.classify(address: address) else {
            updateState { s in
                s.address = address
                s.status = .failed
                s.errorMessage = SubscriptionError.invalidAddress.errorDescription ?? ""
            }
            log("订阅地址无效：\(address)", level: .warn)
            return
        }

        state.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        state.status = .verifying
        state.errorMessage = ""
        persist()
        log("开始刷新订阅：\(descriptor.kind)", level: .info)

        do {
            switch descriptor.kind {
            case .json:
                try await refreshJSON(url: descriptor.jsonURL!)
            case .md5:
                try await refreshScript(md5URL: descriptor.md5URL, jsURL: descriptor.jsURL, requireMD5: true)
            case .js:
                try await refreshScript(md5URL: descriptor.md5URL, jsURL: descriptor.jsURL, requireMD5: false)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            updateState { s in
                s.status = .failed
                s.errorMessage = message
            }
            log("订阅刷新失败：\(message)", level: .error)
        }
    }

    /// JSON 订阅：复用 SourceManager.parseSources 加入源列表。不改变引擎 sourceMode。
    private func refreshJSON(url: URL) async throws {
        let (data, response) = try await Net.session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SubscriptionError.downloadFailed("服务器返回异常状态")
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        let sources = try SourceManager.parseSources(from: text)
        guard !sources.isEmpty else { throw SubscriptionError.invalidAddress }
        await MainActor.run {
            SourceManager.shared.addSources(sources)
        }
        updateState { s in
            s.status = .success
            s.mode = .builtin
            s.lastUpdate = Date()
            s.errorMessage = ""
            s.expectedMD5 = ""
            s.actualMD5 = ""
        }
        log("JSON 订阅导入成功，共 \(sources.count) 个源", level: .info)
    }

    /// 脚本订阅（.md5 / index.js）：下载 → 校验 → 原子替换 index.js → 标记 subscription。
    private func refreshScript(md5URL: URL?, jsURL: URL?, requireMD5: Bool) async throws {
        guard let jsURL = jsURL else { throw SubscriptionError.invalidAddress }

        // 1) 期望 MD5（.md5 直链必须；index.js 直链尝试同路径 .md5）
        var expected: String? = nil
        if let murl = md5URL {
            do {
                let (mdata, mresp) = try await Net.session.data(from: murl)
                if let mh = mresp as? HTTPURLResponse, (200..<300).contains(mh.statusCode),
                   let raw = String(data: mdata, encoding: .utf8) {
                    // 取第一段 32 位十六进制
                    let hex = Self.firstMD5Hex(in: raw)
                    if hex != nil { expected = hex }
                }
            } catch {
                // index.js 直链场景：.md5 拉取失败按未校验处理
                if requireMD5 { throw SubscriptionError.downloadFailed("校验文件下载失败") }
            }
        }
        if requireMD5 && expected == nil {
            throw SubscriptionError.md5Missing
        }

        // 2) 下载 index.js
        let (data, response) = try await Net.session.data(from: jsURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SubscriptionError.downloadFailed("脚本下载返回异常状态")
        }
        guard !data.isEmpty else { throw SubscriptionError.downloadFailed("脚本内容为空") }

        // 3) 校验
        let actual = Self.md5Hex(data)
        if let expected = expected {
            guard expected.lowercased() == actual.lowercased() else {
                throw SubscriptionError.md5Mismatch(expected: expected, actual: actual)
            }
        }

        // 4) 部署（原子替换），并设置 sourceMode=subscription
        do {
            try NodeRunner.shared.replaceSource(data)
        } catch {
            throw SubscriptionError.downloadFailed("写入本地脚本失败：\(error.localizedDescription)")
        }
        UserDefaults.standard.set(SourceMode.subscription.rawValue, forKey: modeKey)

        updateState { s in
            s.status = .success
            s.mode = .subscription
            s.lastUpdate = Date()
            s.expectedMD5 = expected ?? ""
            s.actualMD5 = actual
            s.errorMessage = ""
        }
        log("脚本订阅部署成功（MD5=\(actual)），重启 App 后生效", level: .info)
    }

    /// 恢复内置默认源：删除订阅标记与文件，下次启动 deployRuntime 回退 bundle。
    func restoreBuiltin() {
        NodeRunner.shared.restoreBuiltinSource()
        UserDefaults.standard.set(SourceMode.builtin.rawValue, forKey: modeKey)
        updateState { s in
            s.status = .none
            s.mode = .builtin
            s.address = ""
            s.expectedMD5 = ""
            s.actualMD5 = ""
            s.errorMessage = ""
            s.lastUpdate = nil
        }
        log("已恢复内置默认源，重启 App 后生效", level: .info)
    }

    func isBuiltin() -> Bool { currentSourceMode == .builtin }

    // MARK: - 内部

    private func updateState(_ block: (inout SubscriptionState) -> Void) {
        var s = state
        block(&s)
        state = s
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: stateKey)
        }
    }

    private static func md5Hex(_ data: Data) -> String {
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02hhx", $0) }.joined()
    }

    /// 从校验文件内容里提取第一段 32 位十六进制（容忍换行/空格/前后缀）。
    private static func firstMD5Hex(in text: String) -> String? {
        let pattern = "[0-9a-fA-F]{32}"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, options: [],
                                           range: NSRange(location: 0, length: (text as NSString).length)) else {
            return nil
        }
        return (text as NSString).substring(with: match.range)
    }

    private func log(_ message: String, level: LogLevel) {
        AppLogger.shared.log(level, message, screen: "设置", operation: "订阅")
    }
}
