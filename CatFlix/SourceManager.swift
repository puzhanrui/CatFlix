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

// 管理内置示例源 + 用户自行添加的猫源（持久化到 UserDefaults）。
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
        let saved = UserDefaults.standard.string(forKey: activeKeyKey)
        if let saved = saved, sources.contains(where: { $0.key == saved }) {
            activeKey = saved
        } else {
            activeKey = sources.first?.key ?? ""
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
            activeKey = sources.first?.key ?? ""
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
        let (data, response) = try await URLSession.shared.data(from: url)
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

    // 内置示例源。链接仅作格式演示，请到「播放源」里换成自己的地址。
    static func presetSources() -> [MaoSource] {
        return [
            MaoSource(key: "preset_example_cms",
                      name: "示例 · 苹果CMS接口",
                      api: "https://example.com/api.php/provide/vod",
                      searchable: 1,
                      isPreset: true),
            MaoSource(key: "preset_example_md5",
                      name: "示例 · MD5 JS（需客户端脚本）",
                      api: "https://9280.kstore.vip/cat/index.js.md5",
                      searchable: 1,
                      isPreset: true)
        ]
    }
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
