import Foundation

/// 桥接结果（K5）。
/// mapped TMDB 条目只用于展示；matched=true 时 item 为猫源真实条目，
/// 可安全进入既有 DetailView → PlayerPresenter 播放链路。
struct BridgeResult {
    var item: VideoItem?
    var source: MaoSource?
    var matched: Bool
    var hint: String
}

/// TMDB → 猫源桥接（K5 / P-02）。
/// 仅在用户显式点「播放」后调用；node 源会在此刻才懒加载 Node 引擎。
/// 标题按「中文名 → 去噪 → 原名 → 副标题」多轮匹配，跨源遍历所有 searchable 源。
final class PlayBridgeService {
    static let shared = PlayBridgeService()

    // 实测能出 m3u8 的节点白名单（与 SourceManager.defaultNodeKey 同款）。
    private let preferredNodeKeys = [
        "nodejs_appv7zhuijudaren", "nodejs_libvio", "nodejs_wogg"
    ]
    private let maxTitles = 4
    private let maxSources = 8

    private init() {}

    /// 规范化节点 key：剥离 SourceManager.applyNodeSites 加的 "node_" 前缀。
    /// 源 key 与白名单项都经此函数比较，兼容带/不带前缀两种形态，避免再次失配。
    private static func normalizedNodeKey(_ key: String) -> String {
        let prefix = "node_"
        return key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
    }

    /// onlyActive=true 时只搜索当前源（设置页开关，P1 可选）。
    func bridge(media: TmdbMedia,
                sources: [MaoSource],
                onlyActive: Bool = false) async -> BridgeResult {
        let candidates = candidateTitles(media)

        var pool = sources.filter { source in
            source.searchable == 1 && !isLowQualitySource(source.name)
        }
        if onlyActive, let active = SourceManager.shared.active {
            pool = pool.filter { $0.key == active.key }
        }
        // 非 node 源排在前面：优先用无需启动 Node 的源尝试，降低内存峰值触发面。
        pool.sort { lhs, rhs in
            if lhs.isNodeSource != rhs.isNodeSource { return !lhs.isNodeSource }
            return lhs.name < rhs.name
        }
        guard !pool.isEmpty else {
            return BridgeResult(
                item: nil,
                source: nil,
                matched: false,
                hint: "当前没有可搜索的猫源，请在「设置 → 源管理」添加播放源后重试"
            )
        }

        var best: (score: Int, item: VideoItem, source: MaoSource)?

        searchLoop: for title in candidates {
            for source in pool.prefix(maxSources) {
                let items: [VideoItem]
                do {
                    items = try await ApiService.search(source: source, keyword: title)
                } catch {
                    // 单个源失败不影响其他源与候选标题（fail-soft）。
                    continue
                }
                for item in items where !item.vod_name.isEmpty {
                    let base = matchScore(title, item.vod_name)
                    guard base > 0 else { continue }
                    let bareKey = Self.normalizedNodeKey(source.key)
                    let bonus = preferredNodeKeys.contains(where: {
                        Self.normalizedNodeKey($0) == bareKey
                    }) ? 10 : 0
                    let nodeBonus = source.isNodeSource ? 3 : 0
                    let total = base + bonus + nodeBonus
                    if let current = best {
                        if total > current.score {
                            best = (score: total, item: item, source: source)
                        }
                    } else {
                        best = (score: total, item: item, source: source)
                    }
                    // 完全命中且是可信节点，立即停止后续搜索。
                    if total >= 110 { break searchLoop }
                }
            }
        }

        guard let hit = best else {
            return BridgeResult(
                item: nil,
                source: nil,
                matched: false,
                hint: "《\(media.displayName())》在当前猫源里没搜到，可回到详情页用原名重试，或在「设置」里换一个源"
            )
        }
        return BridgeResult(
            item: hit.item,
            source: hit.source,
            matched: true,
            hint: "已匹配猫源条目：\(hit.item.vod_name)"
        )
    }

    /// 候选标题：中文名 → 去噪 → 原名 → 去噪 → 副标题前缀。
    func candidateTitles(_ media: TmdbMedia) -> [String] {
        var out: [String] = []

        func append(_ raw: String) {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !out.contains(value) else { return }
            out.append(value)
        }

        let display = media.displayName()
        append(display)
        append(cleaned(display))
        append(media.originalTitle)
        append(cleaned(media.originalTitle))

        // 副标题/别名：取「：」或 ":" 前的主标题。
        // 用 range(of:)（接受 String），避免 firstIndex(of:) 要求 Character 的类型不匹配。
        for separator in ["：", ":"] {
            if let range = display.range(of: separator) {
                append(String(display[..<range.lowerBound]))
            }
        }
        return Array(out.prefix(maxTitles))
    }

    /// 匹配打分：0 表示不匹配，100 为完全相等。
    func matchScore(_ title: String, _ candidate: String) -> Int {
        let a = normalized(title)
        let b = normalized(candidate)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 100 }

        let ca = normalized(cleaned(a))
        let cb = normalized(cleaned(b))
        if !ca.isEmpty, ca == cb { return 92 }
        if b.contains(a) { return 70 + min(a.count, 10) }
        if a.contains(b) { return 60 + min(b.count, 10) }
        if !ca.isEmpty, !cb.isEmpty, cb.contains(ca) { return 55 }
        return 0
    }

    // MARK: - 工具

    private func normalized(_ value: String) -> String {
        value.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    private func cleaned(_ value: String) -> String {
        var out = value
        let patterns = [
            "第[0-9一二三四五六七八九十百]+季",
            "[Ss]eason\\s*[0-9]+",
            "[（(][0-9]{4}[）)]",
            "第[0-9]+集"
        ]
        for pattern in patterns {
            out = out.replacingOccurrences(of: pattern,
                                           with: "",
                                           options: .regularExpression)
        }
        return out.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private func isLowQualitySource(_ name: String) -> Bool {
        ["豆瓣", "日期", "网盘"].contains { token in name.contains(token) }
    }
}
