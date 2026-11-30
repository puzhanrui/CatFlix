# CatFlix v33 搜索架构重构设计 —— 「透传式搜索」

> 架构师：高见远（Gao） · 版本：v33 · 目标平台：iOS 15.3 / Swift 5.9
> 上游：主理人提供的三份真机证据（别催了源码 / MiraPlay 符号 / 我方逐行代码审计）
> 本文对应图：`docs/class-diagram-search-v33.mermaid`、`docs/sequence-diagram-search-v33.mermaid`

---

## 0. TL;DR（设计总纲）

**一句话**：停止在客户端「二次打分 + 过滤 + 批级 cancelAll」，改为照抄别催了/米拉的**透传式搜索** —— 源站蜘蛛已经按关键词搜好了，客户端只做三件事：**并发转发、逐源增量上屏、资讯治理**。

| # | 真凶（现状） | v33 改法 | 证据来源 |
|---|---|---|---|
| 1 | 二次片名过滤 `guard base >= 45`（MatchCollector:398-399） | **删除该 guard**。源站返回即展示，matchScore 降级为「组内排序信号」，绝不参与准入 | 别催了 `runner.py:196-198` 零二次过滤 |
| 2 | 批级哨兵 `cancelAll(); break`（MatchCollector:361-375） | **删除哨兵 + cancelAll**，改 `group.next()` 逐源接收、逐源入桶、逐源回调 | 米拉 `searchBatchLock` / 每源独立 Worker |
| 3 | engine-boot.js `globalThis.setTimeout` hook（路径A，失效且误伤） | **删除路径A**，保留路径B 但不依赖；超时改由 URLSession 每源独立 12s | 主理人结论：静态绑定绕过 globalThis |
| 4（新发现） | `limit=80 / perSourceLimit=6` → 只能显示约 13 个源 | **limit=240 / perSourceLimit=3 / 全并发** → 几十个源全覆盖 | 本次代码审计第 5 节 |

**边界红线（零改动）**：`PlayBridgeService.matchScore` 本体、`bridge()`、播放链路全部文件、猫源 `index.js`、`project.yml`、不内置猫源。

---

# Part A · 系统设计

## 1. 实现思路（Implementation Approach）

### 1.1 核心难点判断

难点**不在**「如何匹配得更准」，而在「**客户端少做什么**」。6 轮反馈的根因是我们在客户端重复了源站蜘蛛已经做过的匹配工作，并用脆弱的并发/超时机制把本来正确的结果丢弃。

### 1.2 三份证据的架构映射

| 参考对象 | 它的做法（证据） | CatFlix v33 对应实现 |
|---|---|---|
| **别催了** | `runner.py:196-198` 逐源调 `searchContent`，`data['list']=wrap(...)` 后**直接返回**，客户端零二次片名过滤 | 删除 `guard base >= weakMatchScore`，源站返回的每个 item 都入桶 |
| **别催了** | `runner.py:93-108` 每源独立初始化锁，源之间可同时 init | 去掉批级串行等待，所有源一次性进 task group 并发 |
| **别催了** | `spider.py:35` timeout=5s，交给各源脚本 | 单源超时下沉到 `NodeCatClient.search` 的 URLRequest（12s），每源独立 |
| **MiraPlay** | 每源独立 Worker 线程，startupTimeout 30s / probeTimeout 9s，完全隔离 | 每个源是独立 `group.addTask`；单源超时只放弃该源，不 cancel 其他源 |
| **MiraPlay** | `_searchedSiteCount` / `searchedSiteKeys` / `searchBatchID` | `KeywordAccumulator` 增加 `searchedSiteCount` / `searchedSiteKeys` / `batchID`，用于「已搜 X/N 源」进度 |
| **MiraPlay** | 增量、快源先出 | `group.next()` 每收到一源立即 `progress?(snapshot)` |

### 1.3 架构模式

- **模式**：Fan-out / Fan-in 的透传聚合器（Passthrough Aggregator）+ 共享累加器（Accumulator）。
- **并发原语**：Swift Structured Concurrency（`withTaskGroup` + `group.next()`），iOS 15.3 原生支持。
- **状态隔离**：子任务只返回纯值 `SearchOutcome?`；每源完成由 group body（非 `@Sendable`，可安全改累加器）串行写入 `@unchecked Sendable` 引用容器，杜绝数据竞争。
- **不再使用**：批级 sleep 哨兵、批级 `cancelAll`、全局 `setTimeout` hook。

### 1.4 关键取舍：为什么不改 `matchScore`

`PlayBridgeService.matchScore` 同时被**播放链路的 `bridge()`**（命中即停）和搜索链路共用。用户明确「播放链路零改动」。因此：

- ✅ 只在 `MatchCollector.swift` 删除对 `matchScore` 的 **guard 调用**；
- ❌ 不改 `matchScore` 的实现、阈值、`SearchRanking` 任何字段。

这样搜索变宽松，而 `bridge()` 的 TMDB→猫源匹配行为**字节级不变**。

---

## 2. 现状逐行确认（审计结论）

### 2.1 真凶 1 —— 二次片名过滤（主凶）

`MatchCollector.swift:397-399`：
```swift
let base = bridge.matchScore(trimmed, item.vod_name)
guard base >= SearchRanking.weakMatchScore else { continue }   // weakMatchScore = 45
```
- 源站 `/spider/{key}/3/search` 已返回 200（Node 日志证实，0.3~3s），但变体片名（「斗破苍穹第三季」「斗破苍穹4K」「斗破」）打分 <45 被砍。
- v32 已加双向包含 + 公共前缀弱匹配（matchScore:223-230），但**门槛 45 仍把 2 字核心词和弱变体挡在门外**。
- 结论：**打分再怎么放松都是错的direction**。正确做法是去掉准入。

### 2.2 真凶 2 —— 批级 cancelAll 连锁

`MatchCollector.swift:361-375`：
```swift
group.addTask {
    if remaining > 0 { try? await Task.sleep(nanoseconds: UInt64(remaining*1_000_000_000)) }
    return BatchResult(outcome: nil)      // 哨兵
}
while let result = await group.next() {
    if result.outcome == nil {
        group.cancelAll()                  // ← 谁先到（含 deadline）就团灭整批
        break
    }
    collected.append(result.outcome)
}
```
- 慢源拖到 deadline → 哨兵先返回 → `cancelAll()` → 该批**所有在途源结果全部丢弃** → 日志 4 连发「已取消」。
- 且 `catch` 里 `if !Task.isCancelled { markFailure }` 会把被 cancel 的源豁免冷却，但结果已经丢了。
- 结论：批级竞速模型本身是错的。每源的生死应由该源自己决定。

### 2.3 真凶 3 —— 失效的超时 hook

`engine-boot.js:639-683`：hook `globalThis.setTimeout`，用 `AXIOS_TIMEOUT_DELAYS` 白名单把 15s 放大到 30s。
- 真机日志仍 `timeout of 15000ms exceeded` → pkg 打包时 axios 的 `setTimeout` 被静态绑定，绕过被改写的 globalThis。
- 白名单放大整千毫秒定时器有误伤风险（源站自己的 1000/5000ms 轮询/退避定时器被误放大）。
- 结论：删除路径A。

### 2.4 隐藏真凶 4 —— 结果数上限把「多源」变成「十几源」

`MatchCollector.swift:52-56` + `rankedKeywordEntries(:511)`：
```swift
static let defaultLimit = 80
static let perSourceLimit = 6
...
return Array(ranked.prefix(max(0, limit)))   // 桶间排序后全局截断
```
- 桶间按 tier/组最高分排序，每源先取 6 条 → 全局前 80 条只够装 **≈13 个源**（80÷6）。
- 所以即使修好真凶 1/2，用户要的「几十个源里含搜索词的都显示」仍**达不到**。
- 结论：必须同时调大 `limit`、调小 `perSourceLimit`，并改全并发。

---

## 3. 文件清单（File List）

| 路径 | 改动类型 | 说明 |
|---|---|---|
| `CatFlix/MatchCollector.swift` | **主改** | 透传入桶、删哨兵/cancelAll、`group.next()` 增量、累加器、limit/perSourceLimit、全并发 |
| `CatFlix/NodeCatClient.swift` | 小改 | `search()` 超时 32s → 12s（仅 search，play/detail/config 保持 8s） |
| `CatFlix/PlayBridgeService.swift` | 常量审查 | **matchScore 与 bridge() 零改动**；`concurrencyLimit` 语义复核（可保留） |
| `CatFlix/SearchView.swift` | 接线确认 | progress 代次保护已正确，微调 loading 收起条件（空快照不提前收） |
| `CatFlix/MatchGroupedResultsView.swift` | 可选微调 | 折叠阈值 `collapseThreshold` 6 → 8，让更多源出现在筛选栏 |
| `CatFlix/nodejs-project/engine-boot.js` | 清理 | 删除路径A `globalThis.setTimeout` hook 及相关常量/日志；保留路径B |
| `docs/arch-design-search-v33.md` | 新增 | 本文档 |
| `docs/class-diagram-search-v33.mermaid` | 新增 | 类图 |
| `docs/sequence-diagram-search-v33.mermaid` | 新增 | 时序图 |

**明确不改**：`DetailView` / `PlayResolver` / `PlayerPresenter` / `HLSProxyServer` / `SecureHLSLoader` / `NodeRunner` / `SubscriptionManager` / `ApiService`（除 search 转发保持原样）/ `NodeCatClient.playURL` / 猫源 `index.js` / `project.yml`。

---

## 4. 数据结构与接口（Data Structures and Interfaces）

见 `docs/class-diagram-search-v33.mermaid`。核心新增/变更类型：

```swift
/// v33 新增：逐源累加器。子任务只回传纯值，group body（非 @Sendable）串行写入本容器，
/// 用引用类型规避「捕获 var 并在并发代码修改」的 Swift 5.9 编译风险。
private final class KeywordAccumulator: @unchecked Sendable {
    var buckets: [String: [MatchEntry]] = [:]        // groupKey -> 该源候选（桶内 top-N）
    var fallbackByKey: [String: MatchEntry] = [:]    // 全被资讯硬过滤时保底 1 条
    var searchedSiteKeys: Set<String> = []           // 已收到结果的源（对齐 MiraPlay searchedSiteKeys）
    var searchedSiteCount: Int = 0                   // 已搜源数（对齐 MiraPlay _searchedSiteCount）
    let batchID: UInt64                              // 对齐 MiraPlay searchBatchID（诊断用）
}
```

```swift
/// v33：删除哨兵类型 BatchResult（不再需要 outcome=nil 的哨兵语义）。
/// 子任务直接返回 SearchOutcome?（nil = 该源失败，不污染结果）。
```

接口签名保持不变（对 SearchView 零破坏）：
```swift
static func collect(keyword:sources:limit:timeout:perSourceLimit:progress:) async -> [MatchEntry]
```

---

## 5. 改动详解（A–F）

### A. 二次片名过滤 —— 删除门槛，透传入桶

**改法**（`MatchCollector.swift`，原 397-399 行）：

```swift
// ===== v32（删除）=====
// let base = bridge.matchScore(trimmed, item.vod_name)
// guard base >= SearchRanking.weakMatchScore else { continue }

// ===== v33（透传）=====
// 源站蜘蛛已按 kw 搜索，返回即相关；客户端不再做二次片名准入。
// matchScore 仅作为「同组内排序信号」，分数低也照常入桶，只是排后面。
let rankingHint = bridge.matchScore(trimmed, item.vod_name)   // 0...100，仅排序用
let rawScore = rankingHint + bonus + nodeBonus
```

其余逻辑（fallback、isHardFiltered、penalty、分桶去重）**原样保留**，只是准入永不因片名分数 `continue`。

**保留的最小 guard**：`!item.vod_name.isEmpty`（空片名无法展示，非「匹配过滤」）。

**权衡 —— 去掉会不会引入不相关结果？**
- 源站蜘蛛的 `searchContent(keyword)` 本身就是关键词检索，返回基本相关（别催了/米拉直接全展示也无怨言）。
- 少量宽松源可能返回弱相关项，但：① 用户本次硬要求「结果全」优先；② 资讯治理仍拦预告/短片；③ 同组内精确匹配因 `rankingHint` 更高自然排前，弱相关沉底；④ 用户可按源筛选。
- 结论：**净收益远大于风险**，这是照抄别催了的核心。

**为什么不用「宽松子串包含」替代？**
用户给的备选是「包含斗破苍穹 / 包含斗破即可」。但这需要客户端再定义「核心子串怎么切、长度几」，又回到堆砌匹配规则的老路（v32 正是这么做的，仍不够）。**透传 = 根本不需要定义**。既然两个参考 App 都不做，我们也不做。

---

### B. 修 cancelAll 连锁 —— 逐源生命周期 + 逐源接收

**改法**（`MatchCollector.swift`，原 324-451 行整段重写并发模型）：

```swift
let acc = KeywordAccumulator(batchID: ...)              // 累加器在 group 外创建
let gate = ConcurrencyGate(limit: bridge.concurrencyLimit) // 可选并发闸门，见下

// v33：一次性 fan-out 全部源；删除 stride 分批 + 哨兵 + cancelAll。
await withTaskGroup(of: PlayBridgeService.SearchOutcome?.self) { group in
    for source in pool {
        group.addTask {
            await gate.acquire()                        // 软并发上限（可选）
            defer { await gate.release() }
            do {
                let items = try await ApiService.search(source: source, keyword: trimmed)
                SearchCooldown.shared.clear(source.key)
                return PlayBridgeService.SearchOutcome(title: trimmed, source: source, items: items)
            } catch {
                // 只有该源真实失败（403/超时）才冷却；绝无批级取消误伤。
                if !Task.isCancelled { SearchCooldown.shared.markFailure(source.key) }
                return nil
            }
        }
    }

    // ★ 逐源接收：快源先到先入桶、先上屏；慢源后到不丢；无哨兵、无 cancelAll。
    while let maybe = await group.next() {
        guard let outcome = maybe else { continue }
        acc.searchedSiteKeys.insert(outcome.source.key)
        acc.searchedSiteCount += 1
        Self.ingest(outcome: outcome, into: acc, bridge: bridge, ...)
        // 每源完成即回调增量快照（对齐 MiraPlay 增量 / 别催了逐源展示）
        progress?(Self.rankedKeywordEntries(acc.buckets,
                                            fallback: acc.fallbackByKey,
                                            perSourceLimit: perSourceLimit,
                                            limit: limit))
    }
}
```

**关键点（Swift 语义，iOS 15.3/Swift 5.9 兼容）**：
1. `withTaskGroup` 的 body 闭包**不是** `@Sendable`（它是 `(inout TaskGroup) async -> R`），因此捕获并修改 `acc` 这个 `let` 引用对象的属性**合法**（修改对象属性 ≠ 修改捕获的 var）。当前代码在 body 内 `var collected` append 已证明此模式可行。
2. `group.next()` **按完成顺序**逐个返回，这是「快源先出」的原生机制，无需任何自定义排序。
3. 单源失败返回 `nil`，只放弃该源；**不存在任何 `cancelAll`**，日志不再刷「已取消」。
4. 不再需要 `BatchResult` 哨兵包装类型、`remaining` 秒 sleep、`hitDeadline` 链。

**并发闸门 `ConcurrencyGate`（可选，默认 limit=32）**：Swift 5.9 无原生 async semaphore，用 actor + `CheckedContinuation`（iOS 15.3 可用）实现滑动名额交接：

```swift
private actor ConcurrencyGate {
    private var inFlight = 0
    private let limit: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { self.limit = max(1, limit) }
    func acquire() async {
        if inFlight < limit { inFlight += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if !waiters.isEmpty { waiters.removeFirst().resume() }  // 名额交接，inFlight 不变
        else { inFlight -= 1 }
    }
}
```
- 若 `pool.count <= 32`，闸门实际不阻塞 = 全并发；92 源时约 3 波，每波受单源 12s 超时约束，整体约 10–20s 全部出齐。
- 不想要闸门的极简版：直接删掉 `gate.acquire/release` 两行，全并发（别催了就是全并发几十源，Node 单 event loop 扛 92 个出站 HTTP 异步 I/O 无压力）。

**`deadline` 处理**：删除原 34s 全局 deadline 与 `hitDeadline` 收口。单源 12s 已是兜底；若保留，仅用于 `progress` 文案「搜索超时，已展示先到的结果」，不再触发任何取消。

---

### C. 增量显示 —— 确认并强化 progress 机制

**现状确认**：`SearchView.swift:217-228` 的 progress 回调链是**正确的**：
```swift
progress: { snapshot in
    Task { @MainActor in
        guard serial == searchSerial else { return }   // 代次保护，挡旧词迟到回调 ✓
        maoResults = snapshot
        if !snapshot.isEmpty { isLoading = false }     // 首个结果到达即收起 loading ✓
    }
}
```
`MatchGroupedResultsView` 用 `collection.entries` 驱动分组，快照替换即刷新，`onChange(of: count)` 重置筛选。

**问题**：现状 progress 是**每批后**调用（`MatchCollector:446-450`），批内要等整批收齐。经 B 改造后，progress 移到 `group.next()` 循环内，**每源完成即回调** → 真正增量。

**SearchView 微调（P2，非必须）**：
- `if !snapshot.isEmpty { isLoading = false }` 保留；建议增加一个「搜索进行中」轻状态给 `MatchGroupedResultsView.progressText`，显示「已搜 \(searchedSiteCount)/\(pool.count) 源」，对齐米拉 `_searchedSiteCount`。可作为后续小迭代，本轮不改也能用。
- 空快照时不提前收 loading（现状已满足）。

---

### D. 超时策略 —— 删失效 hook，超时下沉到每源

**明确建议（三选一，推荐第 1 项）**：

1. **【推荐】删除路径A，保留路径B，超时由客户端掌控**
   - `engine-boot.js:639-683`：删除整个 `globalThis.setTimeout` hook 块；同时删除/收敛相关符号 `CATFLIX_GLOBAL_TIMER_GUARD`、`AXIOS_TIMEOUT_DELAYS`、`catflixGlobalTimerState`、`catflixGlobalTimerLiftCount` 及第 686-688 行日志中的 `globalTimer=...` 字段。
   - 路径B（`ClientRequest/Socket.prototype.setTimeout` floor 30s，**629-637 行**）**保留**：它走 Node 原生原型，对未打包源及详情/播放链路慢请求有兜底价值，且无误伤记录。但**搜索不再依赖它**。
   - `NodeCatClient.swift:68-73`：`search()` 的 `timeout: 32` → **`timeout: 12`**（URLSession 原生、每源独立）。play/detail/config 的 8s 默认值不动。
   - 效果：单源最多 12s 自行超时放弃，快源 0.3–3s 先出；不再有 15s axios error 刷屏；整体因全并发 + 增量而快速出结果。

2. 【备选】单源超时设 15s（用户原话「接受单源 15s」）：只改 `timeout: 15`，其余同第 1 项。

3. 【P2 增强，本轮不做】每源 task 内嵌 12s 软超时 race（照抄米拉 probeTimeout 9s），防 URLSession 卡死：
   ```swift
   let outcome = await withTaskGroup(of: SearchOutcome?.self) { g in
       g.addTask { /* 真实请求 */ }
       g.addTask { try? await Task.sleep(nanoseconds: 12_000_000_000); return nil }
       let first = await g.next()
       g.cancelAll()   // 只取消本源内层 race，不影响其他源
       return first ?? nil
   }
   ```
   默认不做：URLSession 的 `timeoutInterval` 已足够，避免增加复杂度。

**为什么彻底放弃 hook**：主理人结论明确「不要再依赖这个 hook，本轮要么彻底放弃」。路径A 已被实证失效且有误伤风险，删除是净收益；路径B 保留但不作为搜索时效依赖。

---

### E. 多源全量 —— 上限重配 + 全并发

**问题回顾**：`limit=80 / perSourceLimit=6` → 全局只显示 ≈13 源，达不到「几十个源」。

**改法**（`MatchCollector.swift` 集中常量，注释同步更新）：

```swift
static let defaultLimit = 240          // 80 → 240：覆盖 92 源 × ~2-3 条
static let perSourceLimit = 3          // 6 → 3：用户要「源全」不是「单源条数多」
static let perSourceBucketCap = 8      // 18 → 8：配合 perSourceLimit，控内存
static let defaultTimeout: TimeInterval = 30  // 仅诊断用，不再触发取消
```

配套：
- **全并发**（B 节）：一次性 fan-out 全部 `pool` 源，`concurrencyLimit`（`PlayBridgeService:29`，默认 12）作为**软闸门上限**建议提升到 **32**。若不想动 PlayBridgeService，可在 `collect(keyword:)` 内用局部常量 `let gateLimit = 32` 覆盖，避免改到播放链路共享文件。
- `pool` 来源（`MatchCollector:304-310`）：`searchPool(...).filter { $0.isNodeSource }` + 冷却过滤 + 「冷却后不足 8 源则忽略冷却」的兜底，**原样保留**（已能覆盖全量 node 源）。
- 排序 `rankedKeywordEntries` 分桶逻辑**保留**（每源 top-3 → 桶间 tier/分/标签排序 → 桶内分/片名排序 → 全局 prefix(240)）。240 足够让所有命中源至少露出 2–3 条。

**UI 侧**：`MatchGroupedResultsView.collapseThreshold` 6 → 8（可选），横向筛选栏可点任一源，折叠不影响「结果全」，仅影响默认展开数。

**预期效果**：搜「斗破苍穹年番」，凡源站返回含「斗破苍穹/斗破/年番/第N季/4K」变体的源，均入桶并展示；快源 0.3s 起陆续上屏，慢源最迟 12s。

---

### F. 保留项 —— 资讯治理不动，播放链路不动

**保留（防预告灌水）**：`SearchRanking` 全部字段与方法 —— `weakMatchScore`、`shortClipSeconds`、`veryShortSeconds`、`maxPenalty`、`episodeMarkers`、`strongInfoWords`、`weakInfoWords`、`durationPattern`、`seconds()`、`penalty()`、`isHardFiltered()`。**一行不改**。

- 说明：`weakMatchScore=45` 虽然不再被 `collect(keyword:)` 用作准入，但保留字段，避免影响其他潜在引用与 `bridge()` 语义。
- 去掉片名过滤后资讯项可能变多 → 资讯治理**更要保留**，不能放松。
- 双信号硬过滤（`isHardFiltered`：短时长 + 强资讯词）已足够温和，单信号只降权不删，无需再放宽；`fallbackByKey` 保底 1 条确保资讯源不整源消失 —— 全部保留。

**零改动清单（再次确认）**：`PlayBridgeService.matchScore` 本体、`bridge()`、`SearchRanking` 全部、`ApiService` 非 search 部分、`NodeCatClient.playURL`、所有播放/详情/HLS 文件、猫源 `index.js`、`project.yml`。

---

## 6. 程序调用流程（Program Call Flow）

见 `docs/sequence-diagram-search-v33.mermaid`。主流程：

1. 用户输入 → `SearchView.runSearch()` 升 `searchSerial`、取消上一轮 Task。
2. `MatchCollector.collect(keyword:)` 归一化关键词 → `searchPool` 全量 node 源 + 冷却过滤 → 建 `KeywordAccumulator`。
3. `withTaskGroup` fan-out 全部源 → 每源 `ApiService.search` → `NodeCatClient.search`（12s 超时）→ Node `/spider/{key}/3/search`。
4. 每源完成 → `group.next()` 收到 → 入桶（透传，无片名准入；资讯治理照常）→ `progress?` 回主线程 → 列表增长。
5. 全部源收齐（或各自超时）→ 返回 `rankedKeywordEntries` 最终快照 → `SearchView` 定稿。

---

## 7. 风险与边界 / 未决项（Anything UNCLEAR）

| 风险 | 等级 | 缓解 |
|---|---|---|
| 全并发 92 源打爆 Node 单进程 | 中 | 默认 `ConcurrencyGate(limit:32)`；如需更保守调到 16 |
| 去掉片名过滤后弱相关项变多 | 低 | 排序信号 + 资讯治理 + 按源筛选；用户本轮明确「全」优先 |
| URLSession 12s 超时后 axios 仍在跑 | 低 | 结果被丢弃、不污染；连接由 URLSession cancel 释放 |
| 删除路径A 后个别打包源超时变短 | 低 | 主理人实证路径A 本就失效；路径B 仍兜底；且 12s  wholesale 比原先 15s error 更早 |
| `limit=240` 列表内存/滚动 | 低 | `LazyVStack` 懒加载；`perSourceBucketCap=8` 控候选池 |
| 增量快照频繁替换导致筛选被重置 | 低 | `onChange(of: count)` 重置是可接受行为；用户搜索期不常切筛选 |
| Swift 5.9 并发检查 | 低 | 累加器用 `@unchecked Sendable` 引用类型；body 内改对象属性合法 |

**未决（需工程师真机验证后定）**：
- 单源超时 12s vs 15s：先用 12s，若慢源误伤明显改 15s（仅一个常量）。
- 并发闸门 32 vs 全并发：真机看 Node 引擎 CPU/内存与出齐时间再定。
- `weakMatchScore` 字段是否彻底删除：本设计保留（零风险），可由后续清理任务处理。

---

# Part B · 任务分解

## 8. 依赖包（Required Packages）

**无新增第三方依赖**。全部使用系统框架：
- `SwiftUI` / `Foundation` / `Swift Concurrency`（`withTaskGroup`、`actor`、`CheckedContinuation`，均 iOS 15.3+）
- Node 侧仅删除代码，不新增包。

## 9. 任务列表（按依赖排序）

> 说明：本次为聚焦重构，可改核心文件仅 5 个。任务按「内核 / 展示 / Node 侧」三层分组，每个任务列出**主改文件 + 连带审查文件**（含明确不改的边界文件作为回归检查项）。

### T01（P0）搜索并发内核重构 —— 依赖：无
- **主改**：`CatFlix/MatchCollector.swift`
  - 删除二次片名 guard（A）；删除哨兵/`cancelAll`/`BatchResult`（B）；`group.next()` 逐源入桶 + 逐源 progress（B/C）；新增 `KeywordAccumulator` + 可选 `ConcurrencyGate`（§4/§5B）；全并发 fan-out（E）；`limit=240/perSourceLimit=3/perSourceBucketCap=8/defaultTimeout=30`（E）。
- **连带**：`CatFlix/PlayBridgeService.swift`（**审查**：确认 `matchScore`/`bridge()`/`SearchRanking` 零改动；`concurrencyLimit` 语义复核，建议局部覆盖为 32 而不改共享文件）；`docs/class-diagram-search-v33.mermaid`（同步累加器/闸门/删除哨兵关系）。
- **验收**：编译通过；`collect(keyword:)` 无 `cancelAll`、无 `guard base >=`、无 `BatchResult`。

### T02（P0）单源超时下沉 —— 依赖：无（可与 T01 并行）
- **主改**：`CatFlix/NodeCatClient.swift`
  - `search()` 的 `call(..., timeout: 32)` → `timeout: 12`（仅 search；play/detail/config 的 8s 不动）。
- **连带**：`CatFlix/ApiService.swift`（审查：search 转发保持原样，非 search 方法零改动）；`docs/sequence-diagram-search-v33.mermaid`（同步单源 12s 超时与逐源失败时序）。
- **验收**：单源超时 12s；非 search 接口超时仍 8s。

### T03（P1）展示层增量接线与 Node hook 清理 —— 依赖：T01
- **主改**：`CatFlix/SearchView.swift`（确认 progress 代次保护与增量刷新；「已搜 X/N 源」文案可选）、`CatFlix/nodejs-project/engine-boot.js`（删除路径A hook 及相关符号/日志，保留路径B）。
- **连带**：`CatFlix/MatchGroupedResultsView.swift`（`collapseThreshold` 6→8 可选）、`docs/arch-design-search-v33.md`（同步实现差异）。
- **验收**：删除 `globalThis.setTimeout` hook；真机日志无「已取消」刷屏、无 15s error 刷屏；快源 <3s 上屏。

### T04（P1）真机验证与回归 —— 依赖：T01、T02、T03
- **主改**：验证清单（本文 §12）+ 回归用例执行。
- **连带**：全部「零改动」文件做 git diff 确认无变更。
- **验收**：见 §12。

## 10. 共享知识（Shared Knowledge）

- 所有搜索结果来自源站蜘蛛，`MatchCollector` **只转发 + 资讯治理**，不再二次片名准入。
- 单源生命周期独立：失败返回 `nil` 只弃该源；**全链路禁止 `group.cancelAll()`**（搜索模块内）。
- 打分仅排序：`matchScore` 越小越沉底，但**永不因分数丢弃条目**。
- 并发写共享状态统一走 `KeywordAccumulator`（`@unchecked Sendable` 引用类型），子任务只回传纯值。
- 资讯治理（`SearchRanking`）与播放链路（`bridge()` / `matchScore` 本体）**任何情况下不改**。
- 超时口径：搜索单源 12s；detail/play/config 8s；Node 路径B floor 30s 仅兜底、不依赖。
- 删除路径A 后，`engine-boot.js` 的 shim  installed 日志需同步去掉 `globalTimer=` 字段，避免诊断误导。

## 11. 任务依赖图

```mermaid
graph LR
    T01[T01 并发内核重构<br/>MatchCollector.swift] --> T03[T03 展示接线 + Node hook 清理]
    T02[T02 单源超时下沉<br/>NodeCatClient.swift] --> T04
    T03 --> T04[T04 真机验证与回归]
    T01 --> T04
```

## 12. 验证清单（Verification）

**功能（搜「斗破苍穹年番」）**：
- [ ] 展示包含「斗破苍穹 / 斗破 / 年番 / 第N季 / 4K」变体片名的条目（不再被 45 分门槛砍掉）。
- [ ] 命中源数量 ≫ 13（目标几十个源，受 `limit=240/perSourceLimit=3` 保障）。
- [ ] 快源 <3s 起陆续上屏，列表持续增长（增量生效）。

**日志**：
- [ ] 日志**无**「已取消」批量刷屏（无批级 `cancelAll`）。
- [ ] 日志**无** `timeout of 15000ms exceeded` 刷屏（单源 12s 先到）。

**回归**：
- [ ] `git diff` 确认播放链路、`matchScore`、`bridge()`、`SearchRanking`、`index.js`、`project.yml` **零变更**。
- [ ] 点任一搜索结果 → 切源 → 详情 → 播放正常（播放链路未受影响）。
- [ ] 空词/换词/切页：代次保护挡住旧词迟到回调，无串台。
- [ ] 资讯治理仍生效：预告/短时长条目被降权或硬过滤，未灌水。

---

> 交付给工程师：以本文 §5（A–F）+ §9（T01–T04）为实现依据；图见两个 `.mermaid` 文件。如有真机数据（出齐时间、误伤率）回流，按 §7 的未决项微调常量即可，不必回炉架构。
