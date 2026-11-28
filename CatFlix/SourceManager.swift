import Foundation
import SwiftUI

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

    func removeSource(_ source: MaoSource) {
        guard !source.isPreset else { return }
        sources.removeAll { $0.key == source.key }
        if activeKey == source.key {
            activeKey = sources.first?.key ?? ""
        }
        saveUserSources()
    }

    // 内置示例源：链接会失效，请到「源管理」粘贴你自己的猫源 JSON。
    static func presetSources() -> [MaoSource] {
        return [
            MaoSource(key: "example_maoyuan",
                      name: "示例·请替换为你的猫源",
                      api: "https://example.com/api.php/provide/vod",
                      searchable: 1,
                      isPreset: true)
        ]
    }
}
