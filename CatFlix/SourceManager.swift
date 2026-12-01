import Foundation
import SwiftUI

enum SourceParseError: LocalizedError {
    case empty
    case invalidFormat

    var errorDescription: String? {
        switch self {
        case .empty: return "内容为空"
        case .invalidFormat: return "无法识别猫源格式。支持 JSON、.js / .js.md5 地址、苹果CMS 接口地址。"
        }
    }
}

// 管理用户自行添加 / 订阅导入的猫源（持久化到 UserDefaults）。
// 用户要求：不内置任何站点，订阅脚本是唯一猫源；站点清单只来自订阅 /config。
final class SourceManager: ObservableObject {
    static let shared = SourceManager()

    @Published var sources: [MaoSource] = []
    @Published var activeKey: String = ""

    private let userSourcesKey = "catflix_user_sources"
    private let activeKeyKey = "catflix_active_key"

    init() { load() }

    var active: MaoSource? {
        sources.first(where: { $0.key == activeKey }) ?? sources.first
    }

    func load() {
        let presets = Self.presetSources()
        let user = loadUserSources()
        sources = presets + user
        // 覆盖安装后清理历史残留的 JSCore 坏源：此类源无法播放且会污染匹配资源页日志。
        let before = sources.count
        sources.removeAll { $0.isJSSource }
        let removed = before - sources.count
        let saved = UserDefaults.standard.string(forKey: activeKeyKey)
        if let saved = saved, sources.contains(where: { $0.key == saved }),
           !(sources.first(where: { $0.key == saved })?.isConfigSite ?? true) {
            activeKey = saved
        } else {
            activeKey = firstActivatableKey(in: sources)
        }
        if removed > 0 {
            UserDefaults.standard.set(activeKey, forKey: activeKeyKey)
            saveUserSources()
        }
        // 不再从 bundle sites.json 注入内置站点：订阅脚本是唯一猫源。
        // 站点清单由 SubscriptionManager 的补偿入口从 /config 拉取并 replaceAllSources。
    }

    /// 替换语义：整体换成新源列表（不保留旧的内置 / 缓存站点）。
    /// 全量站点里配置站点可能排第一（baseset 常在前面），激活源必须跳过它，
    /// 否则首页会把配置页当视频源，播放异常。
    func replaceAllSources(_ newSources: [MaoSource]) {
        sources = newSources
        activeKey = firstActivatableKey(in: newSources)
        UserDefaults.standard.set(activeKey, forKey: activeKeyKey)
        saveUserSources()
    }

    /// 统一的激活源选择：跳过配置站点；全是配置站点时才退到第一个（不为空）。
    private func firstActivatableKey(in sources: [MaoSource]) -> String {
        sources.first(where: { !$0.isConfigSite })?.key ?? sources.first?.key ?? ""
    }

    /// 清除所有废弃 JSCore 源（JSCore 路线已废弃：iOS15 不支持后行断言且无 spider 接口）。
    /// 若当前激活源被清掉，回落到第一个可用源并持久化。
    func purgeLegacyJSSources() {
        let before = sources.count
        sources.removeAll { $0.isJSSource }
        if !sources.contains(where: { $0.key == activeKey }) {
            activeKey = firstActivatableKey(in: sources)
            UserDefaults.standard.set(activeKey, forKey: activeKeyKey)
        }
        saveUserSources()
        if before != sources.count {
            AppLogger.shared.log(.info, "已清除 \(before - sources.count) 个废弃 JSCore 源",
                                 screen: "源管理", operation: "purgeLegacyJSSources")
        }
    }

    private func loadUserSources() -> [MaoSource] {
        guard let data = UserDefaults.standard.data(forKey: userSourcesKey),
              let decoded = try? JSONDecoder().decode([MaoSource].self, from: data) else {
            return []
        }
        return decoded.map { var s = $0; s.isPreset = false; return s }
    }

    func saveUserSources() {
        let user = sources.filter { !$0.isPreset }
        if let data = try? JSONEncoder().encode(user) {
            UserDefaults.standard.set(data, forKey: userSourcesKey)
        }
    }

    func setActive(_ key: String) {
        activeKey = key
        UserDefaults.standard.set(key, forKey: activeKeyKey)
    }

    func addSource(_ source: MaoSource) {
        guard !sources.contains(where: { $0.key == source.key }) else { return }
        var s = source
        s.isPreset = false
        sources.append(s)
        saveUserSources()
    }

    func addSources(_ newSources: [MaoSource]) {
        for source in newSources { addSource(source) }
    }

    func removeSource(_ source: MaoSource) {
        guard !source.isPreset else { return }
        sources.removeAll { $0.key == source.key }
        if activeKey == source.key {
            activeKey = firstActivatableKey(in: sources)
            UserDefaults.standard.set(activeKey, forKey: activeKeyKey)
        }
        saveUserSources()
    }

    // MARK: - 猫源解析

    static func parseSources(from text: String) throws -> [MaoSource] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SourceParseError.empty }

        if let single = source(fromAPIURL: trimmed) {
            return [single]
        }

        let data = Data(trimmed.utf8)
        if let array = try? JSONDecoder().decode([MaoSource].self, from: data) {
            return normalize(array)
        }
        if let single = try? JSONDecoder().decode(MaoSource.self, from: data) {
            return normalize([single])
        }

        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let list = object["sources"] as? [[String: Any]] {
                let parsed = list.compactMap { MaoSource(dict: $0) }
                if !parsed.isEmpty { return normalize(parsed) }
            }
            if let single = MaoSource(dict: object) {
                return normalize([single])
            }
        }

        throw SourceParseError.invalidFormat
    }

    // 从单个 URL 推断猫源。支持 .js / .js.md5 与苹果CMS v10 接口。
    static func source(fromAPIURL raw: String) -> MaoSource? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme,
              scheme.hasPrefix("http") else { return nil }

        let lowered = trimmed.lowercased()
        let isJS = lowered.hasSuffix(".js") || lowered.hasSuffix(".js.md5")
        let isCMS = lowered.contains("api.php/provide/vod")
        guard isJS || isCMS else { return nil }

        let host = url.host ?? "猫源"
        let last = (url.lastPathComponent as NSString).deletingPathExtension
        let name = isJS ? "\(host) · \(last)" : host
        let key = "\(host)-\(url.path)-\(isJS ? "js" : "json")"
        return MaoSource(key: key, name: name, api: trimmed, searchable: 1, isPreset: false)
    }

    static func fetchSubscription(from raw: String) async throws -> [MaoSource] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { throw SourceParseError.invalidFormat }
        let (data, response) = try await Net.session.data(from: url)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw SourceParseError.invalidFormat
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        return try parseSources(from: text)
    }

    private static func normalize(_ input: [MaoSource]) -> [MaoSource] {
        input.compactMap { source in
            var s = source
            guard !s.api.isEmpty else { return nil }
            if s.key.isEmpty { s.key = UUID().uuidString }
            if s.name.isEmpty { s.name = URL(string: s.api)?.host ?? "猫源" }
            s.isPreset = false
            return s
        }
    }

    // 不内置任何站点：订阅脚本是唯一猫源，站内站点全部由订阅 /config 动态导入。
    static func presetSources() -> [MaoSource] { [] }

}

private extension MaoSource {
    init?(dict: [String: Any]) {
        guard let api = dict["api"] as? String, !api.isEmpty else { return nil }
        let key = (dict["key"] as? String) ?? UUID().uuidString
        let name = (dict["name"] as? String) ?? (URL(string: api)?.host ?? "猫源")
        let searchable: Int
        if let value = dict["searchable"] as? Int {
            searchable = value
        } else if let value = dict["searchable"] as? String, let int = Int(value) {
            searchable = int
        } else {
            searchable = 1
        }
        self.init(key: key, name: name, api: api, searchable: searchable, isPreset: false)
    }
}
