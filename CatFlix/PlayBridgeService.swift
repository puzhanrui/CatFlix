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
    private let maxSources = 12
    /// 并发搜索上限：避免同时发起过多请求拉高内存峰值。
    private let concurrencyLimit = 6

    /// 单条搜索结果（task group 只返回纯值，不共享可变状态）。
    /// 所有字段均为值类型，标记 @unchecked Sendable 以适配 withTaskGroup 的子任务返回约束。
    private struct SearchOutcome: @unchecked Sendable {
        let title: String
        let source: MaoSource
        let items: [VideoItem]
    }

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
        // 可信 node 白名单源优先（实测能出 m3u8），其次其他 node 源，最后非 node 源。
        // 原「非 node 优先」是错的：能播的恰是 node 源，被排到最后会拖慢命中。
        func tier(_ source: MaoSource) -> Int {
            guard source.isNodeSource else { return 2 }
            let bare = Self.normalizedNodeKey(source.key)
            return preferredNodeKeys.contains(where: { Self.normalizedNodeKey($0) == bare }) ? 0 : 1
        }
        pool.sort { lhs, rhs in
            let lt = tier(lhs)
            let rt = tier(rhs)
            if lt != rt { return lt < rt }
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
        // 展开所有 (标题 × 源) 任务对，分批并发执行；可信源已在 pool 前部。
        let targets = pool.prefix(maxSources)
        var pairs: [(title: String, source: MaoSource)] = []
        for title in candidates {
            for source in targets {
                pairs.append((title, source))
            }
        }

        searchLoop: for batchStart in stride(from: 0, to: pairs.count, by: concurrencyLimit) {
            let end = min(batchStart + concurrencyLimit, pairs.count)
            let batch = Array(pairs[batchStart..<end])

            // 组内只返回纯值元组，绝不共享 best —— 避免并发数据竞争。
            let outcomes = await withTaskGroup(of: SearchOutcome.self) { group in
                for pair in batch {
                    let title = pair.title
                    let source = pair.source
                    group.addTask {
                        let items = (try? await ApiService.search(source: source, keyword: title)) ?? []
                        return SearchOutcome(title: title, source: source, items: items)
                    }
                }
                var collected: [SearchOutcome] = []
                while let outcome = await group.next() {
                    collected.append(outcome)
                }
                return collected
            }

            // 打分只在主任务（group 外）进行，串行无竞争。
            for outcome in outcomes {
                for item in outcome.items where !item.vod_name.isEmpty {
                    let base = matchScore(outcome.title, item.vod_name)
                    guard base > 0 else { continue }
                    let bareKey = Self.normalizedNodeKey(outcome.source.key)
                    let bonus = preferredNodeKeys.contains(where: {
                        Self.normalizedNodeKey($0) == bareKey
                    }) ? 10 : 0
                    let nodeBonus = outcome.source.isNodeSource ? 3 : 0
                    let total = base + bonus + nodeBonus
                    if let current = best {
                        if total > current.score {
                            best = (score: total, item: item, source: outcome.source)
                        }
                    } else {
                        best = (score: total, item: item, source: outcome.source)
                    }
                    // 完全命中（标题规范化/去噪相等，base≥92）立刻停，不再搜索后续批次。
                    if base >= 92 { break searchLoop }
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
