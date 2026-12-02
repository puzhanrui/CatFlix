import Foundation

/// 关键词搜索的增量进度快照（值类型）。
/// - entries: 当前已排序、按源限额并截断的结果快照。
/// - searchedSiteCount: 已成功响应的源数（含空结果）。
/// - totalSiteCount: 本次实际进入搜索池的源数。
/// - finished: 本次搜索即将返回时为 true；此前每源完成回调一次 false。
/// 字段均为值类型；标 `@unchecked Sendable` 以便在并发回调 / 主线程 Task 间安全传递。
struct SearchProgress: @unchecked Sendable {
    let entries: [MatchEntry]
    let searchedSiteCount: Int
    let totalSiteCount: Int
    let finished: Bool
}

/// 进程内搜索失败冷却表：search 抛错（403 / 超时 / 路由缺失）的源 60 秒内不再进入搜索池。
/// - 只被 MatchCollector 的搜索遍历使用，与详情 / 播放链路完全隔离；
///   用户点某源播放时仍走该源 /detail /play，不受冷却影响。
/// - 成功（含空结果）清除失败记录；60 秒到点自动恢复，绝不永久拉黑。
/// - NSLock 保护字典，保证 withTaskGroup 并发读写的线程安全。
/// - v58 B11：曾短暂加入「200 空结果」冷却，因全局单例会污染 media 路径池过滤，
///   且 keyword 路径 <8 兜底使其每轮失效，已移除；冷却只表达真实错误。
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

    /// search 抛错即视为失败（403 / 超时 / 路由缺失），记录失败时刻。
    func markFailure(_ key: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        failedAt[key] = now
    }

    /// search 成功（含空结果）清除失败记录。
    func clear(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        failedAt[key] = nil
    }

    /// 引擎路由自愈 / 换源成功后清空冷却，让源立即恢复参与搜索。
    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        failedAt.removeAll()
    }
}

/// v57：单批搜索内「引擎路由未注册」404 的并发安全计数器。
/// 多源 fan-out 同时命中 Route not found 说明是引擎路由层整体失效（非单源故障），
/// 达到阈值后触发一次主脚本自愈重载，避免整批 404 被误判为「每个源都没结果」。
private final class RouteMissCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func bump() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// 匹配资源收集器（v16 / T01）。
/// 只做「收集 / 去重 / 分组 / 排序 / 截断 / 超时 / 取消」，匹配算法复用
/// PlayBridgeService 的 candidateTitles / matchScore / searchPool / tier，**不重写打分**。
/// bridge() 保持原样供兼容；本类用于「列出全部匹配项」的新匹配资源页。
final class MatchCollector {

    // MARK: - 集中常量（真机可按体感调，不散落硬编码）

    /// media / 匹配资源页路径的收集上限（v50：240→1200）。
    /// v60：保持 1200 不动——collect(media:) 与 PlayBridgeService.collectMatches 共用它；
    /// 关键词搜索改用独立 keywordDefaultLimit，确保 media 路径零改动。
    static let defaultLimit = 1200
    /// v60：关键词搜索专用全局上限 1200→2000。
    /// 依据：v60 准入从硬过滤改为软降权后「全展示」，kstore 93 站中 45 站非空，
    /// 每源上限提到 60 后理论 45×60=2700 条；即便按 MiraPlay 真机实测 1031 条，
    /// 旧 1200 也仅余 17% 余量，源稍多即触发全局截断，与「结果数量大幅上去」目标冲突。
    /// 上调到 2000 给足余量（2000 > 1031，且 perSourceLimit×入池源数常态 <2000），
    /// 仅作用于 keyword 路径，media 路径的 defaultLimit 不受影响。
    static let keywordDefaultLimit = 2000
    /// 单个源最多贡献的条目数（按分数取 top-N，非先到先得）。
    /// v50：3→20；v60：20→60，对齐 MiraPlay 单源角标实测可达 63。
    static let perSourceLimit = 60
    /// 单源临时候选池上限，控内存；排序阶段再截到 perSourceLimit。
    /// v50：8→24；v60：24→72，必须 ≥ perSourceLimit 才能取满 top-60。
    static let perSourceBucketCap = 72
    /// 全局预算（秒）：仅作诊断语义，不再触发任何 deadline 取消。
    /// 单源生命周期由搜索专用会话 Net.searchSession 的 20s 请求超时独立掌控
    /// （v51：10s→20s，正片源 / 网盘 / 直链类慢源 10s 内常来不及返回就被冷却，
    ///  只剩秒回无关内容的直播源灌满结果；详情 / 播放仍走 Net.session 的长超时）。
    static let defaultTimeout: TimeInterval = 30

    /// v60：不通过关键词准入条目的排序惩罚分。
    /// 必须远大于单条满分上限（matchScore 100 + preferred 10 + node 3 = 113），
    /// 确保不相关条目即使 matchScore 很高（公共前缀弱匹配）也稳定排在通过准入的正片之后。
    /// 只作用于 collect(keyword:) 的 score，media 路径完全不引用。
    static let inadmissiblePenalty = 200

    /// v33 新增：透传搜索的逐源累加器。子任务只回传纯值 `SearchOutcome?`，
    /// 由 group body（非 @Sendable）串行写入本引用容器；用 `@unchecked Sendable`
    /// 引用类型规避「捕获 var 并在并发代码修改」的 Swift 5.9 编译风险。
    private final class KeywordAccumulator: @unchecked Sendable {
        var buckets: [String: [MatchEntry]] = [:]
        var fallbackByKey: [String: MatchEntry] = [:]
        var searchedSiteKeys: Set<String> = []
        var searchedSiteCount: Int = 0
        let batchID: UInt64

        init(batchID: UInt64) { self.batchID = batchID }
    }

    /// 批级任务结果（collect(media:) 专用，v33 未改动该链路）：
    /// 哨兵的 outcome 为 nil（批级 deadline 到点）。keyword 搜索链路已不再使用。
    private struct BatchResult: @unchecked Sendable {
        let outcome: PlayBridgeService.SearchOutcome?
    }

    private init() {}

    /// v58：换源成功后清空搜索冷却，避免旧源的失败 / 空结果状态影响新源搜索。
    static func resetSearchCooldown() {
        SearchCooldown.shared.clearAll()
    }

    /// 收集全部匹配项。无副作用；每次调用独立 deadline。
    /// 检查 Task.isCancelled 后返回已收集部分（不抛错）；打分在 group 外串行，无共享可变状态。
    ///
    /// - Parameters:
    ///   - media: TMDB 展示条目（仅提取标题，不进播放链路）。
    ///   - sources: 全量猫源。
    ///   - limit: 条目上限，默认 1200（v50，与 collect(keyword:) 共用集中常量）。
    ///   - timeout: 总超时秒数，默认 30（仅诊断用）。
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
    /// 与 collect(media:) 共享批并发 / 哨兵 deadline / 取消 / 上限策略；
    /// 关键词搜索复用 matchScore 打分 + SearchRanking 资讯降权，并按源分桶取 top-N，
    /// 避免单个灌水源占满全局名额。同名影片跨源全部保留（entry.id 语义不变）。
    /// 只在订阅模式下遍历订阅 /config 返回的 searchable node 站点；JSCore 路线已废弃，
    /// .js 源不参与，因此不会再抛「加载爬虫失败：未找到导出的 spider」而整页无结果。
    ///
    /// - Parameters:
    ///   - keyword: 用户输入的搜索词。
    ///   - sources: 全量猫源（内部只取订阅 node 站点）。
    ///   - limit: 结果上限，默认 2000（v60 keywordDefaultLimit；软降权全展示后给足余量）。
    ///   - timeout: 全局预算秒数，默认 30（仅诊断用，不再触发取消）。
    ///   - perSourceLimit: 单个源最多贡献几条，默认 60（v60，对齐 MiraPlay 单源角标）。
    ///   - progress: 每源完成后回调一次 SearchProgress（结果快照 + 已响应源数 /
    ///     总源数 / 是否结束）；函数返回前再回调一次 finished=true。
    ///     只传值类型，线程切换由调用方负责。
    /// - Returns: 透传入桶、资讯降权、准入软降权、按源限额排序并截断的 MatchEntry 列表（携带命中源）。
    static func collect(keyword: String,
                        sources: [MaoSource],
                        limit: Int = keywordDefaultLimit,
                        timeout: TimeInterval = defaultTimeout,
                        perSourceLimit: Int = MatchCollector.perSourceLimit,
                        progress: ((SearchProgress) -> Void)? = nil,
                        allowSelfHeal: Bool = true) async -> [MatchEntry] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            progress?(SearchProgress(entries: [], searchedSiteCount: 0,
                                     totalSiteCount: 0, finished: true))
            return []
        }

        // 用户要求：废除内置站点，订阅脚本是唯一猫源。内置模式无源可搜，直接空结果。
        guard !SubscriptionManager.shared.isBuiltin() else {
            progress?(SearchProgress(entries: [], searchedSiteCount: 0,
                                     totalSiteCount: 0, finished: true))
            return []
        }

        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        let bridge = PlayBridgeService.shared

        // searchPool 已过滤 searchable / 低质源；订阅模式下所有 node 源同 tier，
        // 内置白名单不再造成偏移，排序退化为 pool 位次 + 名称。
        // 失败冷却的源（403 / 超时）暂时跳过，60 秒后自动恢复尝试。
        // 显式硬化：配置站点即使混进 sources 也绝不进入关键词搜索池。
        let allNodeSources = bridge.searchPool(sources, onlyActive: false)
            .filter { $0.isNodeSource && $0.searchable == 1 && !$0.isConfigSite }
        let cooled = allNodeSources.filter { !SearchCooldown.shared.isCooling($0.key) }
        // v32：冷却过滤后剩余源不足 8 个时，忽略冷却重新用全量 node 源，
        // 避免连续搜索时 403/超时源冷却导致「越搜越少」，只剩 1-2 个源。
        let pool = cooled.count < 8 ? allNodeSources : cooled
        guard !pool.isEmpty else {
            progress?(SearchProgress(entries: [], searchedSiteCount: 0,
                                     totalSiteCount: 0, finished: true))
            return []
        }

        // v33：逐源累加器（引用类型），group body 内串行写入，规避并发捕获 var 编译风险。
        let acc = KeywordAccumulator(batchID: UInt64(Date().timeIntervalSince1970 * 1000))
        // v57：路由层失效计数（并发安全），用于区分「整批引擎路由缺失」与「个别源失败」。
        let routeMisses = RouteMissCounter()

        // v50 透传式搜索：一次性 fan-out 全部源，无分批 / 无哨兵 / 无 cancelAll。
        // 每源按搜索会话 Net.searchSession 的 20s 请求超时独立生死（v51：10s→20s）；
        // group.next() 按完成顺序接收，快源先入桶先上屏，慢源后到不丢。
        // deadline 只用于停止继续接收，不 cancel 在途源；速度体验靠逐源增量 progress +
        // 「全部 X/Y」反馈解决，不靠砍超时。
        await withTaskGroup(of: PlayBridgeService.SearchOutcome?.self) { group in
            for source in pool {
                group.addTask {
                    do {
                        let items = try await ApiService.search(source: source, keyword: trimmed)
                        // 成功（含 200 空 list）即清失败冷却；空结果不入冷却表，
                        // 避免全局单例状态污染 media 路径（B11）。
                        SearchCooldown.shared.clear(source.key)
                        return PlayBridgeService.SearchOutcome(
                            title: trimmed, source: source, items: items
                        )
                    } catch {
                        // 只有该源真实失败（403/超时/路由缺失）才冷却；绝无批级取消误伤。
                        if !Task.isCancelled { SearchCooldown.shared.markFailure(source.key) }
                        // v57：路由层未注册的 404 单独计数，达到阈值触发引擎自愈。
                        if NodeError.isRouteNotFound(error) { routeMisses.bump() }
                        return nil
                    }
                }
            }

            // 逐源接收：每收到一个源立即入桶 + 回调一次增量快照。
            while let maybe = await group.next() {
                if Date() >= deadline { break }   // 仅停止接收，绝不 cancelAll
                guard let outcome = maybe else { continue }
                acc.searchedSiteKeys.insert(outcome.source.key)
                acc.searchedSiteCount += 1
                Self.ingest(outcome: outcome, into: acc, keyword: trimmed,
                            bridge: bridge, perSourceBucketCap: Self.perSourceBucketCap)
                // 真正增量：每源完成即回快照（快源 <3s 即上屏），finished=false。
                progress?(SearchProgress(
                    entries: Self.rankedKeywordEntries(acc.buckets,
                                                       fallback: acc.fallbackByKey,
                                                       perSourceLimit: perSourceLimit,
                                                       limit: limit),
                    searchedSiteCount: acc.searchedSiteCount,
                    totalSiteCount: pool.count,
                    finished: false
                ))
            }
        }

        // v57：引擎路由层整体失效自愈。
        // 冷启动后脚本可能只注册 /config 而未建全 /spider 路由（Safe Mode 同理），
        // 整批源同时 404 Route not found；此时 reload 重新 bootstrap 主脚本重建路由，
        // 再用新 /config 清单重试一次。allowSelfHeal=false 阻断递归循环。
        if allowSelfHeal, !Task.isCancelled, routeMisses.value >= max(5, pool.count / 2) {
            let recovered = await NodeRunner.shared.reloadCurrentScript()
            if recovered.ok {
                let freshCount = await SubscriptionManager.shared.refreshSitesFromEngine()
                if freshCount > 0 {
                    SearchCooldown.shared.clearAll()
                    let freshSources = await MainActor.run { SourceManager.shared.sources }
                    AppLogger.shared.log(.info,
                                         "搜索自愈：路由重建成功，用 \(freshCount) 个站点重试",
                                         screen: "搜索", operation: "searchSelfHeal")
                    return await Self.collect(keyword: keyword,
                                              sources: freshSources,
                                              limit: limit,
                                              timeout: timeout,
                                              perSourceLimit: perSourceLimit,
                                              progress: progress,
                                              allowSelfHeal: false)
                }
            }
            AppLogger.shared.log(.warn, "搜索自愈失败：引擎路由未恢复，返回本轮已收集结果",
                                 screen: "搜索", operation: "searchSelfHeal")
        }

        let final = Self.rankedKeywordEntries(acc.buckets,
                                              fallback: acc.fallbackByKey,
                                              perSourceLimit: perSourceLimit,
                                              limit: limit)
        // 函数返回前补一次 finished=true：页面据此切成「已搜完 Y 个源 · 共 N 条结果」。
        progress?(SearchProgress(entries: final,
                                 searchedSiteCount: acc.searchedSiteCount,
                                 totalSiteCount: pool.count,
                                 finished: true))
        return final
    }

    /// v51→v60：把单个源的结果透传入桶（先判准入、再软降权、再分桶）。
    /// v51 曾用 isKeywordAdmissible 做硬门槛（防虎牙直播垃圾灌首屏）；v60 按用户
    /// 「尽量全展示，对齐 MiraPlay」决策改为软降权：不通过的条目也入桶，只在 score 上
    /// 施加 inadmissiblePenalty 排在正片之后，从源头避免重蹈 v50「垃圾灌满首屏」覆辙。
    /// 判定函数本体与 PlayBridgeService.matchScore 均一字未改；按源分桶 top-N 不变。
    private static func ingest(outcome: PlayBridgeService.SearchOutcome,
                               into acc: KeywordAccumulator,
                               keyword: String,
                               bridge: PlayBridgeService,
                               perSourceBucketCap: Int) {
        let bonus = PlayBridgeService.isPreferredNode(outcome.source) ? 10 : 0
        let nodeBonus = outcome.source.isNodeSource ? 3 : 0
        let label = Self.label(from: outcome.source.name)

        for item in outcome.items where !item.vod_name.isEmpty {
            let nameKey = item.vod_name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nameKey.isEmpty else { continue }

            // v60：准入从「硬过滤」改为「软降权」——对齐 MiraPlay「有啥展示啥」。
            // v51 的 isKeywordAdmissible 判定本体保留，但结果不再用于 continue：
            // 不通过的条目仍入桶（结果总数不再因准入减少），只施加 inadmissiblePenalty
            // 稳定排在通过准入的正片之后，避免重蹈 v50「直播垃圾灌满首屏」覆辙。
            // 纯公共前缀不算命中（见 isKeywordAdmissible），判定逻辑一字未改。
            let admissible = Self.isKeywordAdmissible(keyword: keyword, candidate: item.vod_name)
            let admissionPenalty = admissible ? 0 : Self.inadmissiblePenalty

            // matchScore 只用于同组内排序，绝不作为准入（红线，本体不动）。
            let rankingHint = bridge.matchScore(keyword, item.vod_name)  // 0...100，仅排序用
            let rawScore = rankingHint + bonus + nodeBonus
            let fallback = MatchEntry(source: outcome.source,
                                      item: item,
                                      score: max(1, rawScore - admissionPenalty),
                                      sourceLabel: label,
                                      groupKey: outcome.source.key)
            // 保底取该源最高分候选（v60：含准入惩罚），防止整源被排序挤出后消失。
            if let current = acc.fallbackByKey[fallback.groupKey] {
                if fallback.score > current.score { acc.fallbackByKey[fallback.groupKey] = fallback }
            } else {
                acc.fallbackByKey[fallback.groupKey] = fallback
            }

            // v50：资讯类不再硬删（旧 continue 是「结果少」的次因），改为额外降权 30 分。
            // v60：叠加 admissionPenalty——不通过准入 +200，稳定排在通过准入的正片之后；
            // 条目本身保留（全展示），惩罚只进排序键。SearchRanking 工具本身不动。
            let penalty = SearchRanking.penalty(title: item.vod_name,
                                                remarks: item.vod_remarks)
            let infoPenalty = SearchRanking.isHardFiltered(title: item.vod_name,
                                                           remarks: item.vod_remarks) ? 30 : 0
            let score = max(1, rawScore - penalty - infoPenalty - admissionPenalty)
            let entry = MatchEntry(source: outcome.source,
                                   item: item,
                                   score: score,
                                   sourceLabel: label,
                                   groupKey: outcome.source.key)

            // 分桶内按 entry.id 去重（source.key::vod_id），同源同 id 留高分。
            var bucket = acc.buckets[entry.groupKey] ?? []
            if let index = bucket.firstIndex(where: { $0.id == entry.id }) {
                if bucket[index].score >= score { continue }
                bucket[index] = entry
            } else {
                bucket.append(entry)
            }
            // 临时候选池只留分数最高的 perSourceBucketCap 条，控内存。
            if bucket.count > perSourceBucketCap {
                bucket.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.item.vod_name < rhs.item.vod_name
                }
                bucket = Array(bucket.prefix(perSourceBucketCap))
            }
            acc.buckets[entry.groupKey] = bucket
        }
    }

    // MARK: - 工具

    /// v59：关键词搜索专用站点分层（仅排序，media 路径 bridge() 不调用，零跨页面影响）。
    ///
    /// 实测依据（2026-12-02 harness 全站搜索，两关键词交叉验证）：
    /// - kstore 93 站搜「斗破苍穹」45 站非空，其中 19 个影视正片源（4K/秒播/动漫/采集），
    ///   26 个非影视噪音源（音乐 30 条 / 听书 20 条 / 教育课堂 42 条 / B站合集 42 条 /
    ///   短剧漫剧 / 直播 / 电台）返回条数更多、片名又高度含关键词，排序时挤占正片源首屏；
    ///   「庆余年」同样模式（B站解说 42 条 + 音乐 30 条）。
    /// - douer 60 站仅 4 站非空，其中 3 站返回站点默认首页（与关键词无关，准入已挡）。
    ///
    /// 这里只给噪音源加 2 档排序惩罚使正片源排前；不剔除任何结果、不改 v51 准入、
    /// 不改 matchScore、不改 fan-out。虎牙直播等条目本来就被准入挡掉，不会回流。
    private static func keywordSiteRank(_ name: String) -> Int {
        let nonVideoTokens = ["音乐", "听书", "电台", "戏曲", "课堂", "教育",
                              "合集", "歌曲", "短剧", "漫剧", "短漫", "直播", "新闻"]
        return nonVideoTokens.contains { name.contains($0) } ? 2 : 0
    }

    /// 关键词搜索的统一排序与截断（v50 分桶版）：
    /// 每源取 top-N（极端空桶时用保底 1 条）→ 桶间 tier↑/组最高分↓/标签↑ →
    /// 桶内 score↓/片名↑ → 全局 prefix(limit)。progress 快照与最终返回共用。
    private static func rankedKeywordEntries(_ buckets: [String: [MatchEntry]],
                                             fallback: [String: MatchEntry],
                                             perSourceLimit: Int,
                                             limit: Int) -> [MatchEntry] {
        // key 集合必须并入 fallback：纯资讯源的候选全被硬过滤时 buckets 里没有该源，
        // 只遍历 buckets 会让保底分支永远不可达，导致整源消失。
        var allKeys = Set(buckets.keys)
        allKeys.formUnion(fallback.keys)

        var effective: [String: [MatchEntry]] = [:]
        for key in allKeys {
            let entries = buckets[key] ?? []
            let sorted = entries.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.item.vod_name < rhs.item.vod_name
            }
            let top = Array(sorted.prefix(max(0, perSourceLimit)))
            if top.isEmpty, let backup = fallback[key] {
                // 保底条目在打分循环中已按未罚分最高分写入。
                effective[key] = [backup]
            } else if !top.isEmpty {
                effective[key] = top
            }
        }

        func meta(_ key: String) -> (tier: Int, score: Int, label: String) {
            guard let first = effective[key]?.first else { return (Int.max, 0, key) }
            // v59：影视正片源优先，非影视噪音源（音乐/听书/教育/B站合集/短剧/直播）排后。
            // 惩罚只进排序键，不改条目、不剔除，故准入 / matchScore / fan-out 全部原样。
            let rankedTier = PlayBridgeService.tier(first.source)
                + Self.keywordSiteRank(first.source.name)
            return (rankedTier, first.score, first.sourceLabel)
        }
        let orderedKeys = effective.keys.sorted { lhs, rhs in
            let a = meta(lhs)
            let b = meta(rhs)
            if a.tier != b.tier { return a.tier < b.tier }
            if a.score != b.score { return a.score > b.score }
            if a.label != b.label { return a.label < b.label }
            // 完全同分同标签时以 source.key 收口，保证 progress 快照与最终返回顺序一致。
            return lhs < rhs
        }

        var ranked: [MatchEntry] = []
        for key in orderedKeys {
            let rows = (effective[key] ?? []).sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.item.vod_name < rhs.item.vod_name
            }
            ranked.append(contentsOf: rows)
        }
        return Array(ranked.prefix(max(0, limit)))
    }

    // MARK: - 关键词准入（v51 P0 回归修复）

    /// 关键词搜索专用准入判定，**MatchCollector 私有**。
    ///
    /// 设计红线：不改 PlayBridgeService.matchScore（详情页 bridge 播放链路依赖它的
    /// 「公共前缀」弱匹配）。matchScore 含公共前缀兜底，会把「欢迎来龙餐馆」与
    /// 「欢迎来到黑猫」判成相关（公共前缀「欢迎来」3 字 → 48 分），搜索准入必须更严。
    ///
    /// 归一化会去掉空白 / 标点 / 常见虚词「到、的、了、之」，
    /// 使用户搜「欢迎来到龙餐馆」与正片「欢迎来龙餐馆」视为同一核心词而命中。
    ///
    /// 命中规则（满足其一即准入）：
    ///   1. a == b；
    ///   2. a.contains(b) / b.contains(a)；
    ///   3. 长度 ≥ 3 的核心词相互包含（去掉季 / 集 / 年份 / 画质后缀后再判包含）。
    /// 明确不做公共前缀兜底：纯公共前缀不算命中。
    ///
    /// - Parameters:
    ///   - keyword: 用户搜索词。
    ///   - candidate: 条目片名（vod_name）。
    /// - Returns: true 表示条目与关键词相关；false 表示不相关。
    ///   v60 起 false 不再丢弃条目——判定结果改作排序信号，不相关条目照常入桶、
    ///   仅施加 inadmissiblePenalty 排在正片之后（全展示，且正片仍优先）。
    private static func isKeywordAdmissible(keyword: String, candidate: String) -> Bool {
        let a = normalizedForAdmission(keyword)
        let b = normalizedForAdmission(candidate)
        guard !a.isEmpty, !b.isEmpty else { return false }

        // 规则 1：归一化后完全相等。
        if a == b { return true }
        // 规则 2：双向包含（关键词是片名的前缀或子串，或反之）。
        if a.contains(b) || b.contains(a) { return true }

        // 规则 3：长度 ≥ 3 的核心词相互包含，覆盖片名带季 / 集 / 年份 / 画质后缀的变体。
        // 只做「包含」，绝不退回公共前缀匹配。
        let coreA = coreForAdmission(a)
        let coreB = coreForAdmission(b)
        if coreA.count >= 3, coreB.contains(coreA) { return true }
        if coreB.count >= 3, coreA.contains(coreB) { return true }

        return false
    }

    /// 准入归一化：小写化 → 去空白 / 标点（保留中日韩文字与数字）→ 去虚词「到、的、了、之」。
    /// `CharacterSet.alphanumerics` 覆盖 Unicode 字母数字，中文汉字会被保留。
    private static func normalizedForAdmission(_ value: String) -> String {
        let noPunctuation = value.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
        var result = noPunctuation
        for particle in ["到", "的", "了", "之"] {
            result = result.replacingOccurrences(of: particle, with: "")
        }
        return result
    }

    /// 提取核心词：在已归一化字符串上去掉季 / 集 / 年份 / 画质等修饰后缀，
    /// 供「长度 ≥ 3 核心词相互包含」规则使用（如「钢铁侠第二季」→「钢铁侠」）。
    private static func coreForAdmission(_ normalized: String) -> String {
        var core = normalized
        let patterns = [
            "第[0-9一二三四五六七八九十百]+季",
            "第[0-9]+集",
            "season[0-9]+",
            "(19|20)[0-9]{2}",
            "完整版", "高清", "超清", "蓝光", "4k", "1080p", "720p", "2160p"
        ]
        for pattern in patterns {
            core = core.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return core
    }

    /// 源标签：去 `|`、`:`、`：`、空白及包裹括号后取前 6 字（v51：8→6）。
    /// 括号前缀（如「(盘)多多」「[直]荐片20」「「盘」多多」）只去括号符号、保留角标字与源名，
    /// 避免前缀占位导致有效名字被截掉、只剩一个「直」/「盘」（如「(直)荐片20」→「直荐片20」）。
    static func label(from name: String) -> String {
        let filtered = name.filter { character in
            character != "|" && character != ":" && character != "：" && !character.isWhitespace
        }
        let brackets: [Character] = ["(", ")", "（", "）", "[", "]", "【", "】", "「", "」", "〈", "〉"]
        let withoutBrackets = filtered.filter { !brackets.contains($0) }
        return String(withoutBrackets.prefix(6))
    }
}
