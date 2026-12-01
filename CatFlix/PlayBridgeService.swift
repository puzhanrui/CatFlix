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

    // 内置站点白名单：仅在 builtin 模式用于打分偏移。
    // 订阅模式下所有站点来自订阅脚本 /config，其 key 与本白名单无关，
    // 一律视为首选（同 tier、同 bonus），不再因内置白名单误降权。
    static let preferredNodeKeys = [
        "nodejs_appv7zhuijudaren", "nodejs_libvio", "nodejs_wogg"
    ]
    let maxTitles = 4
    let maxSources = 12
    /// 并发搜索上限：92 个源时 12 并发约 8 批（原 6 并发需 16 批），
    /// 减少「每批等最慢源」的累计耗时；仍避免无限并发拉高内存峰值。
    let concurrencyLimit = 12

    /// 单条搜索结果（task group 只返回纯值，不共享可变状态）。
    /// 所有字段均为值类型，标记 @unchecked Sendable 以适配 withTaskGroup 的子任务返回约束。
    /// v16：由 private 提升为 internal，供 MatchCollector 复用同一结果类型。
    struct SearchOutcome: @unchecked Sendable {
        let title: String
        let source: MaoSource
        let items: [VideoItem]
    }

    private init() {}

    /// 规范化节点 key：剥离历史 "node_" 前缀，兼容旧持久化形态。
    static func normalizedNodeKey(_ key: String) -> String {
        let prefix = "node_"
        return key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
    }

    /// 是否可信 node 白名单源（剥前缀比较）。
    /// 订阅模式：/config 返回的 key 与内置白名单无关，一律返回 true（中性、不误降权）。
    static func isPreferredNode(_ source: MaoSource) -> Bool {
        guard source.isNodeSource else { return false }
        guard SubscriptionManager.shared.isBuiltin() else { return true }
        let bare = normalizedNodeKey(source.key)
        return preferredNodeKeys.contains { normalizedNodeKey($0) == bare }
    }

    /// 源优先级：可信 node=0 → 其他 node=1 → 非 node=2。
    /// 订阅模式下所有 node 源 isPreferredNode 均为 true，故同为 0（中性化）。
    static func tier(_ source: MaoSource) -> Int {
        guard source.isNodeSource else { return 2 }
        return isPreferredNode(source) ? 0 : 1
    }

    /// 搜索源池（v16 从 bridge() 抽出，过滤与排序规则逐字一致）：
    /// 可信/订阅 node 源在前 → 其他 node 源 → 非 node 源；同 tier 按 name 升序。
    func searchPool(_ sources: [MaoSource], onlyActive: Bool = false) -> [MaoSource] {
        var pool = sources.filter { source in
            source.searchable == 1
                && !source.isConfigSite
                && !isLowQualitySource(source.name)
        }
        if onlyActive, let active = SourceManager.shared.active {
            pool = pool.filter { $0.key == active.key }
        }
        pool.sort { lhs, rhs in
            let lt = Self.tier(lhs)
            let rt = Self.tier(rhs)
            if lt != rt { return lt < rt }
            return lhs.name < rhs.name
        }
        return pool
    }

    /// onlyActive=true 时只搜索当前源（设置页开关，P1 可选）。
    /// 命中即停逻辑保持 v15 原样（base>=92 立刻 break searchLoop）。
    func bridge(media: TmdbMedia,
                sources: [MaoSource],
                onlyActive: Bool = false) async -> BridgeResult {
        let candidates = candidateTitles(media)

        let pool = searchPool(sources, onlyActive: onlyActive)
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
                    let bonus = Self.isPreferredNode(outcome.source) ? 10 : 0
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

    /// v16 门面：转调 MatchCollector 收集全部匹配项；bridge() 签名/行为不变。
    /// onlyActive 固定 false；progress 用于页面「已找到 N 条」滚动提示。
    func collectMatches(media: TmdbMedia,
                        sources: [MaoSource],
                        limit: Int = MatchCollector.defaultLimit,
                        timeout: TimeInterval = MatchCollector.defaultTimeout,
                        progress: ((Int) -> Void)? = nil) async -> MatchCollection {
        await MatchCollector.collect(
            media: media,
            sources: sources,
            limit: limit,
            timeout: timeout,
            preferOriginal: false,
            progress: progress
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
    /// v32：在高置信规则之后追加「核心词双向包含 + 公共前缀」弱匹配，
    /// 修复「斗破苍穹年番」vs「斗破苍穹第三季 / 斗破苍穹4K」等变体返回 0 的问题。
    /// 注意：这里放松的是「片名匹配」，资讯治理（SearchRanking）完全不动。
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
        // 核心词包含（带最小长度门槛，避免 1-2 字核心词误匹配）。
        if !ca.isEmpty, ca.count >= 3, cb.contains(ca) { return 55 }
        if !cb.isEmpty, cb.count >= 3, ca.contains(cb) { return 50 + min(cb.count, 10) }
        // 公共前缀兜底：覆盖「斗破苍穹年番」vs「斗破苍穹4K」这类后缀变体。
        let prefix = commonPrefixCount(ca, cb)
        if prefix >= 3 { return 45 + min(prefix, 10) }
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

    /// 两个字符串的最长公共前缀长度（按 Character 计，兼容中文）。
    private func commonPrefixCount(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        for (left, right) in zip(lhs, rhs) {
            guard left == right else { break }
            count += 1
        }
        return count
    }

    private func isLowQualitySource(_ name: String) -> Bool {
        ["豆瓣", "日期", "网盘"].contains { token in name.contains(token) }
    }
}

// MARK: - 搜索质量治理（独立工具，现有方法零改动）

/// 关键词搜索的资讯 / 短视频降权规则（v28）。
/// 只被 MatchCollector.collect(keyword:) 调用，与 bridge() 的命中即停语义无关。
enum SearchRanking {
    static let weakMatchScore: Int = 45
    static let shortClipSeconds: TimeInterval = 600
    static let veryShortSeconds: TimeInterval = 180
    static let maxPenalty: Int = 80

    /// 剧集标记：命中即不解析时长，防止「更新至12集」被误判成 12 秒短片。
    private static let episodeMarkers = ["集", "季", "更新至", "全", "完结", "期"]

    private static let strongInfoWords = [
        "预告", "海报", "花絮", "幕后", "解说", "评测", "测评", "点评", "盘点",
        "混剪", "剪辑", "片段", "纯享", "开箱", "手办", "模型", "玩具", "剧透",
        "定档", "立项", "票房", "新闻", "资讯", "曝光", "杀青", "采访", "彩蛋",
        "封面", "先导", "特辑", "榜单", "排行", "mv", "top10", "hot toys", "ign",
        "造势", "映前", "补课", "周边", "预热", "物料"
    ]
    private static let weakInfoWords = ["官方", "独家", "抢先", "先看", "发布"]

    /// 时长正则（v29 核心修复）：秒/分位由 `[0-5]\d` 放宽为 `[0-5]?\d`，
    /// 兼容 `2:1` / `4:0` / `1:1` 这类单秒位资讯时长；三段 H:MM:SS 同样放宽。
    /// 剧集标记守卫与换算逻辑保持不变，bridge() 及所有现有方法零改动。
    private static let durationPattern = #"^(\d{1,2}):([0-5]?\d)(?::([0-5]?\d))?$"#

    /// 严格 M:S / M:SS / H:M:S / H:MM:SS 才解析为秒；剧集标记与其他格式一律返回 nil。
    /// v29：秒/分位放宽为 1~2 位，修复单秒位资讯时长解析失败导致硬过滤 / 罚分失效。
    static func seconds(from remarks: String?) -> TimeInterval? {
        guard let text = remarks?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        guard !episodeMarkers.contains(where: { text.contains($0) }) else { return nil }

        guard let regex = try? NSRegularExpression(pattern: durationPattern),
              let match = regex.firstMatch(in: text,
                                           range: NSRange(text.startIndex..., in: text))
        else { return nil }

        func group(_ index: Int) -> Double? {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            return Double(String(text[range]))
        }
        guard let first = group(1), let second = group(2) else { return nil }
        if let third = group(3) {
            // 三段为 H:MM:SS：组1=小时、组2=分、组3=秒。
            return first * 3600 + second * 60 + third
        }
        // 两段为 M:SS / MM:SS：组1=分、组2=秒。
        return first * 60 + second
    }

    private static func containsAny(_ text: String, tokens: [String]) -> Bool {
        let lower = text.lowercased()
        return tokens.contains { lower.contains($0) }
    }

    private static func hasStrongInfo(_ title: String) -> Bool {
        containsAny(title, tokens: strongInfoWords)
    }

    private static func hasWeakInfo(_ title: String) -> Bool {
        if containsAny(title, tokens: weakInfoWords) { return true }
        // 「新」只在独立成词或作前缀时算弱资讯，避免误伤「全新 / 创新」类正片标题。
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "新" || trimmed.hasPrefix("新")
    }

    /// 资讯 / 短片段罚分，范围 0...maxPenalty。
    static func penalty(title: String, remarks: String?) -> Int {
        var value = 0
        if let seconds = seconds(from: remarks), seconds < shortClipSeconds { value += 40 }
        if hasStrongInfo(title) { value += 30 }
        if hasWeakInfo(title) { value += 10 }
        return min(maxPenalty, value)
    }

    /// 只有「双信号叠加」才硬过滤；单信号仅降权，避免误杀短剧与动画。
    static func isHardFiltered(title: String, remarks: String?) -> Bool {
        guard let seconds = seconds(from: remarks) else { return false }
        let strong = hasStrongInfo(title)
        let anyInfo = strong || hasWeakInfo(title)
        if seconds < shortClipSeconds && strong { return true }
        if seconds < veryShortSeconds && anyInfo { return true }
        return false
    }
}
