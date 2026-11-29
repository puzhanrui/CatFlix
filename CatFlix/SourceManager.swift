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

        // 站点清单来自内置 sites.json（从猫源 /config 固化），无需启动 Node 即可显示。
        // 关键：绝不在 App 启动阶段拉起 Node.js 运行时。移动端 Node + Fastify 猫源
        // 启动瞬间内存开销大，容易触发 Jetsam 被系统杀死且不留崩溃日志（表现为"打开
        // 一两秒闪退"）。Node 只在用户真正点进某个 node:// 源请求数据时按需启动。
        loadBundledNodeSites()
    }

    // 从 bundle 内的 sites.json 同步加载站点清单，纯文件读取，不触碰 Node。
    private func loadBundledNodeSites() {
        guard let url = Bundle.main.url(forResource: "sites", withExtension: "json",
                                        subdirectory: "nodejs-project"),
              let data = try? Data(contentsOf: url),
              let sites = try? JSONDecoder().decode([NodeCatClient.Site].self, from: data),
              !sites.isEmpty else {
            // 兼容资源被平铺到 bundle 根目录的情况
            guard let url = Bundle.main.url(forResource: "sites", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let sites = try? JSONDecoder().decode([NodeCatClient.Site].self, from: data),
                  !sites.isEmpty else { return }
            applyNodeSites(sites)
            return
        }
        applyNodeSites(sites)
    }

    private func applyNodeSites(_ sites: [NodeCatClient.Site]) {
        let nodeSources = sites.map { site in
            MaoSource(key: "node_\(site.key)",
                      name: site.name,
                      api: "node://\(site.key)|\(site.api)",
                      searchable: Int(site.searchable ?? 1),
                      isPreset: true)
        }
        var merged = self.sources.filter { !$0.key.hasPrefix("node_") }
        self.sources = nodeSources + merged
        if self.activeKey.isEmpty {
            self.activeKey = Self.defaultNodeKey(nodeSources)
        }
    }

    /// 规范化节点 key：剥离 applyNodeSites 加的 "node_" 前缀。
    /// 白名单项与站点 key 都经此函数比较，兼容带/不带前缀两种形态。
    private static func normalizedNodeKey(_ key: String) -> String {
        let prefix = "node_"
        return key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
    }

    // 默认不要落在「豆瓣|首页」「日期」这类榜单聚合站——它们的详情没有
    // 可播放直链，用户点进去只会看到"不能播放"。优先选实测能出 m3u8 的站。
    private static func defaultNodeKey(_ sites: [MaoSource]) -> String {
        let preferred = ["nodejs_appv7zhuijudaren", "nodejs_libvio", "nodejs_wogg"]
        for key in preferred {
            let bareKey = Self.normalizedNodeKey(key)
            if let hit = sites.first(where: { Self.normalizedNodeKey($0.key) == bareKey }) {
                return hit.key
            }
        }
        // 再退而求其次：名字里不含"豆瓣/日期/网盘"的第一个站
        if let ok = sites.first(where: { s in
            !["豆瓣", "日期", "网盘"].contains { token in s.name.contains(token) }
        }) { return ok.key }
        return sites.first?.key ?? ""
    }

    // 保留：按需刷新站点（设置里可手动触发，会启动 Node）。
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
                    self.activeKey = Self.defaultNodeKey(nodeSources)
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

    // 不内置任何 vod 采集源。用户只要猫源：站内站点全部来自内置 sites.json
    // （由猫源 /config 固化），用户也可在「源管理」自行添加自己的猫源地址。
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
