import Foundation

/// 进程内搜索失败冷却表：search 抛错（403 / 超时）的源，60 秒内不再进入搜索池。
/// - 只被 MatchCollector 的搜索遍历使用，与详情 / 播放链路完全隔离；
///   用户点某源播放时仍走该源 /detail /play，不受冷却影响。
/// - 成功（含空结果）会清除失败记录；60 秒到点自动恢复，绝不永久拉黑。
/// - NSLock 保护字典，保证 withTaskGroup 并发读写的线程安全。
private final class SearchCooldown: @unchecked Sendable {
    static let shared = SearchCooldown()

    /// 冷却窗口（秒）：短时跳过，到点自动重试。
    private let window: TimeInterval = 60
    private let lock = NSLock()
    private var failedAt: [String: Date] = [:]

    /// 该源是否处于冷却期；已过期记录顺手清理，实现自动恢复。
    func isCooling(_ key: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let date = failedAt[key] else { return false }
        if now.timeIntervalSince(date) >= window {
            failedAt[key] = nil
            return false
        }
        return true
    }

    /// search 抛错即视为失败（403 / 超时），记录失败时刻。
    func markFailure(_ key: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        failedAt[key] = now
    }

    /// search 成功（含空结果）清除失败记录，与失败标记共同形成「连续失败」判定。
    func clear(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        failedAt[key] = nil
    }
}

/// 匹配资源收集器（v16 / T01）。
/// 只做「收集 / 去重 / 分组 / 排序 / 截断 / 超时 / 取消」，匹配算法复用
/// PlayBridgeService 的 candidateTitles / matchScore / searchPool / tier，**不重写打分**。
/// bridge() 保持原样供兼容；本类用于「列出全部匹配项」的新匹配资源页。
final class MatchCollector {

    // MARK: - 集中常量（真机可按体感调，不散落硬编码）

    /// 收集上限：控内存与列表长度（T1）。40 条可容纳更多源，避免 24 条
    /// 截断把靠后的源砍掉（用户核心诉求：一部片看到所有命中的源）。
    static let defaultLimit = 40
    /// 总硬超时（秒）：慢源拖累兜底，不再重现干转圈（T2）。
    /// 不再设「完成 N 源且 M 条」的提前收口门槛——并发批为 12，低门槛
    /// 等价于第一批就返回，剩余 80 个源永远搜不到。由 deadline + limit + 搜完收口。
    static let defaultTimeout: TimeInterval = 12

    /// 批级任务结果：哨兵的 outcome 为 nil（批级 deadline 到点）。
    /// 用包装类型规避 Optional<Optional<...>> 的解包歧义。
    private struct BatchResult: @unchecked Sendable {
        let outcome: PlayBridgeService.SearchOutcome?
    }

    private init() {}

    /// 收集全部匹配项。无副作用；每次调用独立 deadline。
    /// 检查 Task.isCancelled 后返回已收集部分（不抛错）；打分在 group 外串行，无共享可变状态。
    ///
    /// - Parameters:
    ///   - media: TMDB 展示条目（仅提取标题，不进播放链路）。
    ///   - sources: 全量猫源。
    ///   - limit: 条目上限，默认 40。
    ///   - timeout: 总超时秒数，默认 12。
    ///   - preferOriginal: 原名候选提到最前（「用原名重试」）。
    ///   - progress: 每批后回调当前已收集条数，供页面「已找到 N 条」提示。
    /// - Returns: MatchCollection（值类型，已分组排序并截断）。
    static func collect(media: TmdbMedia,
                        sources: [MaoSource],
                        limit: Int = defaultLimit,
                        timeout: TimeInterval = defaultTimeout,
                        preferOriginal: Bool = false,
                        progress: ((Int) -> Void)? = nil) async -> MatchCollection {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        let bridge = PlayBridgeService.shared

        // 候选标题：复用 v15 策略；重试时把原名提到最前并去重。
        var candidates = bridge.candidateTitles(media)
        if preferOriginal {
            let original = media.originalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !original.isEmpty {
                var reordered: [String] = []
                if !reordered.contains(original) { reordered.append(original) }
                for title in candidates where title != original { reordered.append(title) }
                candidates = reordered
            }
        }

        // 失败冷却：403 / 超时的源在 60 秒内跳过，避免每次都拖慢搜索；
        // 冷却只作用于搜索池，用户点某源播放时仍走该源 /detail /play。
        let pool = bridge.searchPool(sources, onlyActive: false)
            .filter { !SearchCooldown.shared.isCooling($0.key) }
        // 全量遍历（上限 60 控内存/请求量），不再受 bridge.maxSources=12 限制；
        // bridge() 的命中即停逻辑不受影响。
        let targets = Array(pool.prefix(min(pool.count, 60)))

        // 展开 (标题 × 源) 任务对；可信源已在 pool 前部。
        var pairs: [(title: String, source: MaoSource)] = []
        for title in candidates {
            for source in targets {
                pairs.append((title, source))
            }
        }

        // 去重：id = source.key::vod_id，同键只留 score 最高的一条。
        var bestByID: [String: MatchEntry] = [:]
        var hitDeadline = false
        var wasCancelled = false

        searchLoop: for batchStart in stride(from: 0, to: pairs.count, by: bridge.concurrencyLimit) {
            // 每次批次边界只检查取消 / 硬超时 / 上限，不再有提前收口门槛。
            if Task.isCancelled { wasCancelled = true; break }
            if Date() >= deadline { hitDeadline = true; break }
            if bestByID.count >= limit { break }

            let end = min(batchStart + bridge.concurrencyLimit, pairs.count)
            let batch = Array(pairs[batchStart..<end])
            let remaining = max(0, deadline.timeIntervalSinceNow)

            // 批级 deadline 竞速：搜索子任务 + 一个 sleep 哨兵（返回 outcome=nil）。
            let outcomes: [PlayBridgeService.SearchOutcome?] =
                await withTaskGroup(of: BatchResult.self) { group in
                    for pair in batch {
                        let title = pair.title
                        let source = pair.source
                        group.addTask {
                            do {
                                let items = try await ApiService.search(source: source, keyword: title)
                                // 成功（含空结果）不算失败，撤销可能的旧冷却记录。
                                SearchCooldown.shared.clear(source.key)
                                return BatchResult(outcome: PlayBridgeService.SearchOutcome(
                                    title: title, source: source, items: items
                                ))
                            } catch {
                                // 抛错即视为失败（403 / 超时），进入 60 秒冷却；
                                // 但批级 deadline 主动 cancelAll 造成的取消不算失败，避免误伤慢源。
                                if !Task.isCancelled {
                                    SearchCooldown.shared.markFailure(source.key)
                                }
                                return BatchResult(outcome: PlayBridgeService.SearchOutcome(
                                    title: title, source: source, items: []
                                ))
                            }
                        }
                    }
                    // 哨兵：剩余 deadline 到点即返回 nil，触发提前收口。
                    group.addTask {
                        if remaining > 0 {
                            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                        }
                        return BatchResult(outcome: nil)
                    }

                    var collected: [PlayBridgeService.SearchOutcome?] = []
                    while let result = await group.next() {
                        if result.outcome == nil {
                            // 哨兵到点：取消在途请求并收口；不在此处改外层变量
                            // （group body 可能按 @Sendable 检查，捕获可变变量有编译风险）。
                            group.cancelAll()
                            break
                        }
                        collected.append(result.outcome)
                    }
                    return collected
                }

            // 打分 / 去重只在 group 外串行进行，绝不共享可变状态。
            for outcome in outcomes {
                guard let outcome = outcome else { continue }
                for item in outcome.items where !item.vod_name.isEmpty {
                    let base = bridge.matchScore(outcome.title, item.vod_name)
                    guard base > 0 else { continue }
                    let bonus = PlayBridgeService.isPreferredNode(outcome.source) ? 10 : 0
                    let nodeBonus = outcome.source.isNodeSource ? 3 : 0
                    let score = base + bonus + nodeBonus
                    let entry = MatchEntry(
                        source: outcome.source,
                        item: item,
                        score: score,
                        sourceLabel: Self.label(from: outcome.source.name),
                        groupKey: outcome.source.key
                    )
                    if let current = bestByID[entry.id] {
                        if score > current.score { bestByID[entry.id] = entry }
                    } else {
                        bestByID[entry.id] = entry
                    }
                }
            }

            // 只更新数字，不做逐条动画；回调闭包只捕获值，页面侧负责切主线程。
            progress?(bestByID.count)

            if Task.isCancelled { wasCancelled = true; break }
            if Date() >= deadline { hitDeadline = true; break }
            if bestByID.count >= limit { break }
        }

        // 全量排序：先排组（tier → 组最高分降序 → 标签升序），再排组内（分数降序 → 片名升序）。
        var groupMeta: [String: (tier: Int, maxScore: Int, label: String)] = [:]
        for entry in bestByID.values {
            let key = entry.groupKey
            let tier = PlayBridgeService.tier(entry.source)
            if let meta = groupMeta[key] {
                groupMeta[key] = (
                    tier: min(meta.tier, tier),
                    maxScore: max(meta.maxScore, entry.score),
                    label: meta.label.isEmpty ? entry.sourceLabel : meta.label
                )
            } else {
                groupMeta[key] = (tier: tier, maxScore: entry.score, label: entry.sourceLabel)
            }
        }

        let orderedGroups = groupMeta.keys.sorted { lhs, rhs in
            guard let a = groupMeta[lhs], let b = groupMeta[rhs] else { return lhs < rhs }
            if a.tier != b.tier { return a.tier < b.tier }
            if a.maxScore != b.maxScore { return a.maxScore > b.maxScore }
            return a.label < b.label
        }

        var ordered: [MatchEntry] = []
        for key in orderedGroups {
            let group = bestByID.values
                .filter { $0.groupKey == key }
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.item.vod_name < rhs.item.vod_name
                }
            ordered.append(contentsOf: group)
        }

        let beforeTruncate = ordered.count
        let final = Array(ordered.prefix(max(0, limit)))
        let truncated = beforeTruncate > final.count || hitDeadline || wasCancelled
        progress?(final.count)

        var collection = MatchCollection()
        collection.entries = final
        collection.truncated = truncated
        collection.duration = Date().timeIntervalSince(start)
        collection.sourceCount = orderedGroups.count

        if final.isEmpty {
            collection.hint = "订阅猫源里没找到，试试用原名重试"
        } else if truncated {
            collection.hint = "仅展示前 \(final.count) 条（共找到 \(beforeTruncate) 条）"
        } else {
            collection.hint = "找到 \(final.count) 条匹配资源，来自 \(orderedGroups.count) 个源"
        }
        return collection
    }

    /// 纯关键词多源并发搜索（搜索页「猫源」标签专用，纯增量接口）。
    ///
    /// 与 collect(media:) 共享批并发 / 哨兵 deadline / 取消 / 上限策略，但不做 TMDB 打分：
    /// 源站已按关键词过滤，这里只做「同源按 source.key::vod_id 去重 + 源优先排序」。
    /// 同名影片跨源全部保留（用户要求：一部片要显示所有能搜到它的猫源）。
    /// 只在订阅模式下遍历订阅 /config 返回的 searchable node 站点；JSCore 路线已废弃，
    /// .js 源不参与，因此不会再抛「加载爬虫失败：未找到导出的 spider」而整页无结果。
    ///
    /// - Parameters:
    ///   - keyword: 用户输入的搜索词。
    ///   - sources: 全量猫源（内部只取订阅 node 站点）。
    ///   - limit: 结果上限，默认 40。
    ///   - timeout: 总硬超时秒数，默认 12。
    ///   - progress: 每批处理完后的结果快照（已排序、已截断）。只传值类型，
    ///     线程切换由调用方负责；nil 时行为与旧版完全一致。
    /// - Returns: 已去重、按源优先排序并截断的 MatchEntry 列表（携带命中源）。
    static func collect(keyword: String,
                        sources: [MaoSource],
                        limit: Int = defaultLimit,
                        timeout: TimeInterval = defaultTimeout,
                        progress: (([MatchEntry]) -> Void)? = nil) async -> [MatchEntry] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // 用户要求：废除内置站点，订阅脚本是唯一猫源。内置模式无源可搜，直接空结果。
        guard !SubscriptionManager.shared.isBuiltin() else { return [] }

        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        let bridge = PlayBridgeService.shared

        // searchPool 已过滤 searchable / 低质源；订阅模式下所有 node 源同 tier，
        // 内置白名单不再造成偏移，排序退化为 pool 位次 + 名称。
        // 失败冷却的源（403 / 超时）暂时跳过，60 秒后自动恢复尝试。
        let pool = bridge.searchPool(sources, onlyActive: false)
            .filter { $0.isNodeSource }
            .filter { !SearchCooldown.shared.isCooling($0.key) }
        guard !pool.isEmpty else { return [] }

        // 记录 pool 位次：仅用于批次内 outcomes 的确定性排序（可信源在前）。
        var rankByKey: [String: Int] = [:]
        for (index, source) in pool.enumerated() where rankByKey[source.key] == nil {
            rankByKey[source.key] = index
        }

        // 去重键 = MatchEntry.id（source.key::vod_id）：同一源内同 id 只留一条，
        // 跨源同名 / 同 vod_id 全部保留，避免一部片只剩 1~2 个源。
        var keptByID: [String: MatchEntry] = [:]

        searchLoop: for batchStart in stride(from: 0, to: pool.count, by: bridge.concurrencyLimit) {
            // 只由取消 / deadline / limit / 搜完全部源收口；不做「首批拿到几条就返回」，
            // 否则剩余源永远没机会命中（用户要求一部片显示所有能搜到的猫源）。
            if Task.isCancelled { break }
            if Date() >= deadline { break }
            if keptByID.count >= max(0, limit) { break }

            let end = min(batchStart + bridge.concurrencyLimit, pool.count)
            let batch = Array(pool[batchStart..<end])
            let remaining = max(0, deadline.timeIntervalSinceNow)

            // 与 collect(media:) 同款批级 deadline 竞速：慢源不会拖死整次搜索。
            let outcomes: [PlayBridgeService.SearchOutcome?] =
                await withTaskGroup(of: BatchResult.self) { group in
                    for source in batch {
                        group.addTask {
                            do {
                                let items = try await ApiService.search(source: source,
                                                                       keyword: trimmed)
                                SearchCooldown.shared.clear(source.key)
                                return BatchResult(outcome: PlayBridgeService.SearchOutcome(
                                    title: trimmed, source: source, items: items
                                ))
                            } catch {
                                // 批级 deadline 主动取消不算失败，只有真实 403 / 超时才冷却。
                                if !Task.isCancelled {
                                    SearchCooldown.shared.markFailure(source.key)
                                }
                                return BatchResult(outcome: PlayBridgeService.SearchOutcome(
                                    title: trimmed, source: source, items: []
                                ))
                            }
                        }
                    }
                    group.addTask {
                        if remaining > 0 {
                            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                        }
                        return BatchResult(outcome: nil)
                    }
                    var collected: [PlayBridgeService.SearchOutcome?] = []
                    while let result = await group.next() {
                        if result.outcome == nil {
                            group.cancelAll()
                            break
                        }
                        collected.append(result.outcome)
                    }
                    return collected
                }

            // task group 返回顺序不确定；先按 tier + pool 位次排好，再串行写入，
            // 使达到 limit 截断时优先保留更靠前的源（跨源同名不会被互相去重）。
            let ordered = outcomes.compactMap { $0 }.sorted { lhs, rhs in
                let lt = PlayBridgeService.tier(lhs.source)
                let rt = PlayBridgeService.tier(rhs.source)
                if lt != rt { return lt < rt }
                let li = rankByKey[lhs.source.key] ?? Int.max
                let ri = rankByKey[rhs.source.key] ?? Int.max
                return li < ri
            }

            for outcome in ordered {
                for item in outcome.items where !item.vod_name.isEmpty {
                    let nameKey = item.vod_name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !nameKey.isEmpty else { continue }

                    // 订阅源同 tier 同 bonus，不再因内置白名单误降权。
                    let score = 100
                        + (PlayBridgeService.isPreferredNode(outcome.source) ? 10 : 0)
                        + (outcome.source.isNodeSource ? 3 : 0)
                    let entry = MatchEntry(
                        source: outcome.source,
                        item: item,
                        score: score,
                        sourceLabel: Self.label(from: outcome.source.name),
                        groupKey: outcome.source.key
                    )
                    // entry.id = source.key::vod_id：同源同 id 覆盖，跨源不互相抵消。
                    keptByID[entry.id] = entry
                    if keptByID.count >= max(0, limit) {
                        progress?(Self.rankedKeywordEntries(keptByID, limit: limit))
                        break searchLoop
                    }
                }
            }

            // 增量快照：每批收口后回调，使用与最终返回完全一致的排序，
            // 保证列表逐批刷新时条目顺序不跳动。
            progress?(Self.rankedKeywordEntries(keptByID, limit: limit))
        }

        return Self.rankedKeywordEntries(keptByID, limit: limit)
    }

    // MARK: - 工具

    /// 关键词搜索的统一排序与截断：分数降序 → 片名升序 → 源 key 升序。
    /// 增量回调与最终返回共用，避免首屏快照与最终结果的顺序不一致。
    private static func rankedKeywordEntries(_ kept: [String: MatchEntry],
                                             limit: Int) -> [MatchEntry] {
        let ranked = kept.values.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.item.vod_name != rhs.item.vod_name {
                return lhs.item.vod_name < rhs.item.vod_name
            }
            return lhs.source.key < rhs.source.key
        }
        return Array(ranked.prefix(max(0, limit)))
    }

    /// 源标签：去 `|`、`:`、`：`、空白后取前 8 字（如「多多|4K」→「多多4K」）。
    static func label(from name: String) -> String {
        let filtered = name.filter { character in
            character != "|" && character != ":" && character != "：" && !character.isWhitespace
        }
        return String(filtered.prefix(8))
    }
}
