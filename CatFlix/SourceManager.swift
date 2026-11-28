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

        // 异步加载 Node 猫源（Fastify 服务端型）的内置站点。
        // 这类源必须靠内嵌 Node.js 运行时才能跑，站点清单来自 /config。
        Task { await loadNodeSites() }
    }

    // 从 Node 猫源拉取站点列表并合并为预设源（缓存到 UserDefaults，离线也能显示）。
    func loadNodeSites() async {
        do {
            let sites = try await NodeCatClient.shared.fetchSites()
            guard !sites.isEmpty else { return }
            let nodeSources = sites.map { site in
                MaoSource(key: "node_\(site.key)",
                          name: site.name,
                          api: "node://\(site.key)|\(site.api)",
                          searchable: Int(site.searchable ?? 1),
                          isPreset: true)
            }
            await MainActor.run {
                // 移除旧的 Node 预设再加入新的（保留用户自定义源）
                var merged = self.sources.filter { !$0.key.hasPrefix("node_") }
                merged = nodeSources + merged
                self.sources = merged
                // 首次加载默认选中第一个可用站点
                if self.activeKey.isEmpty || self.activeKey.hasPrefix("node_") == false {
                    self.activeKey = nodeSources.first?.key ?? self.activeKey
                }
            }
        } catch {
            print("[SourceManager] Node 站点加载失败: \(error.localizedDescription)")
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

    // 内置苹果CMS v10 采集源（2026-11-28 实测可返回真实列表/详情/搜索数据）。
    // 资源站域名可能随时变更失效，可在「播放源」里自行添加/删除/切换。
    static func presetSources() -> [MaoSource] {
        let presets: [(String, String)] = [
            ("无尽资源", "https://api.wujinapi.com/api.php/provide/vod/"),
            ("光速资源", "https://api.guangsuapi.com/api.php/provide/vod/"),
            ("闪电资源", "http://sdzyapi.com/api.php/provide/vod/"),
            ("金鹰资源", "http://jyzyapi.com/api.php/provide/vod/"),
            ("红牛资源", "https://www.hongniuzy2.com/api.php/provide/vod/"),
            ("豪华资源", "https://hhzyapi.com/api.php/provide/vod/"),
            ("虎牙资源", "https://www.huyaapi.com/api.php/provide/vod/"),
            ("极速资源", "https://jszyapi.com/api.php/provide/vod/"),
            ("魔都资源", "https://caiji.moduapi.cc/api.php/provide/vod/"),
            ("天涯资源", "https://tyyszyapi.com/api.php/provide/vod/"),
            ("百度资源", "https://api.apibdzy.com/api.php/provide/vod/")
        ]
        return presets.enumerated().map { idx, item in
            MaoSource(key: "preset_cms_\(idx)",
                      name: item.0,
                      api: item.1,
                      searchable: 1,
                      isPreset: true)
        }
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
