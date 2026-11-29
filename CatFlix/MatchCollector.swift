import Foundation

/// 匹配资源收集器（v16 / T01）。
/// 只做「收集 / 去重 / 分组 / 排序 / 截断 / 超时 / 取消」，匹配算法复用
/// PlayBridgeService 的 candidateTitles / matchScore / searchPool / tier，**不重写打分**。
/// bridge() 保持原样供兼容；本类用于「列出全部匹配项」的新匹配资源页。
final class MatchCollector {

    // MARK: - 集中常量（真机可按体感调，不散落硬编码）

    /// 收集上限：控内存与列表长度（T1）。
    static let defaultLimit = 24
    /// 总硬超时（秒）：慢源拖累兜底，不会重现干转圈（T2）。
    static let defaultTimeout: TimeInterval = 15
    /// T3 快速充分：已完成 ≥12 对（前两批）。
    private static let fastEnoughPairs = 12
    /// T3 快速充分：已收集 ≥8 条。
    private static let fastEnoughEntries = 8
    /// T3 快速充分：不同来源 ≥3 个。
    private static let fastEnoughGroups = 3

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
    ///   - limit: 条目上限，默认 24。
    ///   - timeout: 总超时秒数，默认 15。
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

        let pool = bridge.searchPool(sources, onlyActive: false)
        let targets = Array(pool.prefix(bridge.maxSources))

        // 展开 (标题 × 源) 任务对；可信源已在 pool 前部。
        var pairs: [(title: String, source: MaoSource)] = []
        for title in candidates {
            for source in targets {
                pairs.append((title, source))
            }
        }

        // 去重：id = source.key::vod_id，同键只留 score 最高的一条。
        var bestByID: [String: MatchEntry] = [:]
        var completedPairs = 0
        var hitDeadline = false
        var wasCancelled = false

        searchLoop: for batchStart in stride(from: 0, to: pairs.count, by: bridge.concurrencyLimit) {
            // 每次批次边界检查取消 / 硬超时 / 上限 / T3。
            if Task.isCancelled { wasCancelled = true; break }
            if Date() >= deadline { hitDeadline = true; break }
            if bestByID.count >= limit { break }
            if isFastEnough(completedPairs: completedPairs,
                            entries: bestByID.count,
                            groups: Set(bestByID.values.map(\.groupKey)).count) {
                break
            }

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
                            let items = (try? await ApiService.search(source: source, keyword: title)) ?? []
                            let outcome = PlayBridgeService.SearchOutcome(
                                title: title, source: source, items: items
                            )
                            return BatchResult(outcome: outcome)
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

            completedPairs += batch.count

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
            if isFastEnough(completedPairs: completedPairs,
                            entries: bestByID.count,
                            groups: Set(bestByID.values.map(\.groupKey)).count) {
                break
            }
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
            collection.hint = "《\(media.displayName())》没找到匹配的猫源，试试用原名重试或换一个源"
        } else if truncated {
            collection.hint = "仅展示前 \(final.count) 条（共找到 \(beforeTruncate) 条）"
        } else {
            collection.hint = "找到 \(final.count) 条匹配资源，来自 \(orderedGroups.count) 个源"
        }
        return collection
    }

    // MARK: - 工具

    /// 源标签：去 `|`、`:`、`：`、空白后取前 8 字（如「多多|4K」→「多多4K」）。
    static func label(from name: String) -> String {
        let filtered = name.filter { character in
            character != "|" && character != ":" && character != "：" && !character.isWhitespace
        }
        return String(filtered.prefix(8))
    }

    /// T3 快速充分：覆盖足够对数 + 足够条数 + 足够来源数时立即返回。
    private static func isFastEnough(completedPairs: Int, entries: Int, groups: Int) -> Bool {
        completedPairs >= fastEnoughPairs
            && entries >= fastEnoughEntries
            && groups >= fastEnoughGroups
    }
}
