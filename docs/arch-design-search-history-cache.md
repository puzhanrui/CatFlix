# CatFlix 增量需求架构设计：搜索质量治理 / 版本号 / 历史单条删除 / 首页缓存

> 架构师：高见远（Gao） · 版本基线：v27（commit `bfa41d7`） · 目标交付：v28
> 平台：iOS 15.3 / TrollStore / SwiftUI + UIKit / Swift 5.9 / XcodeGen
> 性质：**仅设计与任务分解，不改任何代码**。播放链路、bridge() 语义、订阅脚本部署路径均为硬边界，本设计不触碰。

---

## 0. 读码结论（与你的诊断对齐，补充三点）

| # | 你的诊断 | 读码复核 | 补充发现 |
|---|---------|---------|---------|
| 1 | `collect(keyword:)` 不打分，score 固定 `100 + preferred + nodeBonus` | ✅ 确认（MatchCollector.swift 382-384 行） | `collect(media:)`（182 行）是**有**打分的；两套逻辑不对称，正是本次要拉齐的点 |
| 2 | `defaultLimit=40` 全局上限被单源灌满 | ✅ 确认（53 行、319/394/407 行） | 超限判定在**写入时**触发 `break searchLoop`，即先到先得，越早返回的灌水源越占便宜 |
| 3 | `rankedKeywordEntries` 分数全等退化为片名排序 | ✅ 确认（413-423 行） | 分组组件 `MatchGroupedResultsView` 组顺序沿用 entries 顺序，所以**排序就是组顺序**，改排序即刻改变"哪个源排第一" |
| 4 | search 超时 5s，慢源大量超时进冷却 | ✅ 确认（NodeCatClient.swift 71 行） | 关键连锁：`MatchCollector.defaultTimeout=12`（57 行）是**全局预算**，单源改 8s 后 12s 只够 1~1.5 批；只改 search 不改总预算，反而更容易触发批级收口 |
| 5 | 403 / 证书过期 / 接口无效是源侧问题 | ✅ 确认（SearchCooldown 8-41 行已有 60s 冷却） | App 侧只需保留冷却跳过，不破解；本设计**不动冷却表** |

**三个补充结论（影响设计）**：

- **A. 搜索页已按源分组**：`SearchView.swift:131` 已用 `MatchGroupedResultsView(collection: MatchCollection(entries: maoResults))`。因此需求①"按源分组显示"**无需改 UI**，只需让 `MatchCollector` 返回"排序正确、每源限额"的条目即可。
- **B. 调用点签名兼容**：`collect(keyword:)` 只被 `SearchView.swift:217` 调用一次；新增可选参数带默认值即可做到调用点零改动，返回类型 `[MatchEntry]` 不变。
- **C. `Info.plist` 的 `CFBundleVersion` 仍是 20**（marketing 2.0），与 v27 不符。需求②的"build 号"要真正对齐 v28，必须**同时**改 plist 的 build number，否则读出来还是 20。

---

# Part A · 系统设计

## 1. 实现方案

### 1.1 需求① 搜索结果太少 / 被灌水（核心）

#### 1.1.1 关键决策一览

| 决策点 | 采用方案 | 理由 |
|-------|---------|------|
| 是否打分 | 复用 `PlayBridgeService.matchScore(keyword, vod_name)` | 用户要求复用；`bridge()` 与 `matchScore` 现有行为不变，仅在 `MatchCollector` 侧调用 |
| 弱匹配阈值 | `base >= 55` 才入候选 | 对应 matchScore 最低有效档"去噪后包含"；0/<55 必为无关条目，直接丢弃 |
| 短视频识别 | `vod_remarks` 时长 + 标题词表，**双信号才硬过滤、单信号只降权** | 避免误杀短剧/动画；这是"稳健优先"的核心 |
| 每源限额 | `perSourceLimit = 6`，**按源分桶取 top-N**（非先到先得） | 先到先得会让低分资讯占掉名额；分桶取高分才能真正"每源贡献最好的 6 条" |
| 全局上限 | `defaultLimit = 40 → 80` | 6 条/源 × 10 源 = 60，留余量；列表分组展示，80 条长度可接受 |
| 超时 | search `5 → 8s`，总预算 `12 → 20s` | 只改单源不改总预算无效（见 0 节补充 B）；20s 配合增量快照 + 60s 冷却表兜底体验 |
| 跨源去重 | 保持 `entry.id = source.key::vod_id` | 硬边界，不变 |
| 排序 | 组间：`tier → 组内最高分降序 → 源名升序`；组内：`score 降序 → 片名升序` | 与 `collect(media:)` 的 groupMeta 逻辑拉齐，正片高分源自然排前，B站资讯源沉底 |

#### 1.1.2 打分与降权的完整判定规则

**第一步：基础匹配分（复用现有方法，不改其行为）**

```
base = PlayBridgeService.shared.matchScore(keyword, item.vod_name)
if base < 55 { drop }   // 弱匹配过滤
```

`matchScore` 现有档位（读码 211-224 行）：100 完全相等 / 92 去噪相等 / `70+min(len,10)` 候选含关键词 / `60+min(len,10)` 关键词含候选 / 55 去噪包含 / 0 不匹配。阈值 55 保留所有"片名变体 + 年份/季号后缀"，同时砍掉完全无关结果。

**第二步：短视频/资讯信号识别（新工具 `SearchRanking`，放 `PlayBridgeService.swift` 的外部扩展或新文件，见 §2）**

信号一 · **时长**（只解析严格格式，避免把剧集备注误当时长）：

| 规则 | 判定 |
|------|------|
| `vod_remarks` 匹配 `^(\d{1,2}):([0-5]\d)(:([0-5]\d))?$`（M:SS / MM:SS / H:MM:SS） | 解析为秒数 `seconds` |
| 备注含 `集 / 季 / 更新至 / 全 / 完结 / 期` 等剧集标记 | **不解析时长**，`seconds = nil`，不触发任何短视频判定 |
| 其他格式（如 "★ 8.7"、"HD"、"国语"） | `seconds = nil`，不触发 |

> 这条是防误杀关键：真正的短剧/动画备注通常是"更新至12集""全24集"，绝不会被判为短视频。

信号二 · **标题关键词**（大小写不敏感，按词表分级）：

| 级别 | 词表（命中即记录） | 罚分 |
|------|------------------|------|
| 强资讯词 | 预告、海报、花絮、幕后、解说、评测、测评、点评、盘点、混剪、剪辑、片段、纯享、开箱、手办、模型、玩具、剧透、定档、立项、票房、新闻、资讯、曝光、杀青、采访、彩蛋、封面、先导、特辑、榜单、排行、MV、Top10、Hot Toys、IGN | −30 |
| 弱资讯词 | 官方、独家、抢先、先看、发布、新（作独立词/前缀时才算） | −10 |

**第三步：罚分与硬过滤**

```
penalty = min(80,
    (seconds != nil && seconds < 600 ? 40 : 0)   // 10 分钟以内 → 短片段
  + (命中强资讯词 ? 30 : 0)
  + (命中弱资讯词 ? 10 : 0)
)
score = base + preferredBonus(10) + nodeBonus(3) - penalty

// 硬过滤（drop），只在"双信号叠加"时触发：
if (seconds != nil && seconds < 600 && 命中强资讯词)      → drop
if (seconds != nil && seconds < 180 && 命中任一资讯词)    → drop   // 3 分钟以内几乎必非正片
```

对用户截图样本的验证：

| 样本标题 | 备注 | base | 信号 | 结果 |
|---------|------|------|------|------|
| 《复仇者联盟5》新海报发布 | 1:30 | 76（含） | 强词"海报"+"新"，90s | **drop**（双信号） |
| 【IGN】电影《复仇者联盟5》最… | 2:24 | 76 | 强词"IGN"，144s | **drop** |
| Hot Toys 1\|6 复仇者联盟5 | 3:16 | 76 | 强词"Hot Toys"，196s | drop（<600s + 强词） |
| 复仇者联盟5（正片，备注 HD/2:11:08） | 2:11:08 | 100/92 | 8030s > 600s，无词 | **保留，满分排前** |
| 某短剧"复仇者联盟5之XX 更新至12集" | 更新至12集 | 70 | 剧集标记→不解析时长 | **保留**（罚 0，正片的位置由 base 决定） |

**防误杀兜底（必须实现）**：对每个源，若该源有 `base>=55` 的候选但**全部被硬过滤**，则保留该源罚分最小（即原 score 最高）的 1 条。理由：宁可留 1 条资讯，也不能让一个源从结果里整源消失——用户的核心诉求是"看到所有能播正片的源"。

**第四步：每源限额（按源分桶，取 top-N）**

```
常量：perSourceLimit = 6，perSourceBucketCap = 18（临时池上限，控内存）

批循环中：
  bestByID[entry.id] 去重取高分          // 硬边界：id 语义不变
  buckets[groupKey].append(entry)       // 只存 top perSourceBucketCap（按 score 保留前 18）

排序阶段 rankedKeywordEntries() 改为：
  1) 每个 bucket 按 (score↓, 片名↑) 取前 perSourceLimit 条
  2) 桶间按 (tier↑, 桶内最高分↓, label↑) 排序
  3) 拍平 → 取全局 limit（80）
```

`progress` 快照与最终返回**共用同一个 `rankedKeywordEntries`**，保证逐批刷新时条目顺序不跳动（现有代码已遵循此原则，延续即可）。由于先按桶截断再全局截断，B站系最多贡献 6 条，其余 74 个名额留给真正的电影源。

**第五步：超时**

- `NodeCatClient.swift:71`：`timeout: 5 → 8`（只改 search，`post` 默认 8 与 `call` 详情/播放路径不动）。
- `MatchCollector.defaultTimeout`：`12 → 20`（全局预算）。20s ÷ 8s/批 ≈ 2.5 批 × 12 并发 = 30 个源有机会；配合 60s 冷却表，连续搜索会逐步把 403/超时源踢出池子，第二搜明显变快。这是对"不可能一次搜完 92 源"的务实取舍，已在 §6 列为待拍板项。

#### 1.1.3 不改的部分（硬边界复核）

- `PlayBridgeService.bridge()` 一行不动；`matchScore` / `candidateTitles` / `searchPool` / `tier` 行为不变。新增的 `SearchRanking` 是**独立工具**，只被 `MatchCollector` 调用。
- `collect(media:)` 的打分逻辑不动（它已经是正片友好的）。仅把它的 `defaultLimit` 引用改为新常量值即可（若用 static 常量自动生效）。
- `SearchCooldown` 不动；403 / `CERT_HAS_EXPIRED` / 无效地址仍走现有冷却跳过。
- 订阅脚本、`/config`、内置站点策略不动。

### 1.2 需求② 版本号读取真实值

- `SettingsView.swift:136` 由硬编码字符串改为计算属性：
  - `marketing = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"`
  - `build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"`
  - 展示格式：**`v2.0 (build 28)`**（marketing 从 bundle 读，build 从 bundle 读，格式固定）。
- `Info.plist`：`CFBundleVersion` 由 `20` 更新为 `28`（对应 v28 交付）；`CFBundleShortVersionString` 保持 `2.0`（如主理人决定升 2.1，见 §6）。
- 用私有计算属性内联在 `SettingsView`，**不新增文件**（改动最小）。

### 1.3 需求③ 历史记录左滑删除单条

- `Store.swift` 的 `LibraryStore` 新增方法：`func removeHistory(id: UUID)` → `history.removeAll { $0.id == id }`。`history` 的 `didSet { save() }` 自动持久化，无需额外写盘。用 `HistoryEntry.id`（UUID，`Models.swift:273`）而非 `vodId` 作键：历史是"每次播放一条"的语义，同一部剧可有多条进度记录，按 `vodId` 会误删一组。
- `LibraryView.swift:189` 的 `ForEach(library.history.prefix(12))` 行内容加 `.swipeActions(edge: .trailing, allowsFullSwipe: true)`，内含红色 `Button(role: .destructive)`，标题"删除"，调用上面的方法。iOS 15.0+ 原生支持，无需 fallback。
- 保留现有"清空"按钮 + 确认弹窗（156-178 行）不变。

### 1.4 需求④ 首页磁盘缓存 + 缓存管理

#### 1.4.1 关键决策

| 决策点 | 采用方案 | 理由 |
|-------|---------|------|
| 缓存目录 | `Caches/CatFlixHomeCache/home_feeds_v1.json` | 缓存属于"可重建"数据，系统可在存储紧张时清理，符合 Caches 语义；不污染 Documents（会进 iCloud/文件 App） |
| 有效期 | 12h（常量 `homeCacheTTL`） | 首页是"每日精选"，12h 足够新鲜；冷启动命中率高。24h 偏旧，见 §6 |
| 缓存载体 | 新建 `HomeFeedSnapshot: Codable` DTO，**不直接让私有 `Feed`  Codable** | `Feed` 含 `error` / `loading` 两个纯 UI 态，编码它们无意义且会让解码逻辑变脏。DTO 只存 `id/title/items`，读取时重建 UI 态 |
| 加载策略 | 缓存秒显 → 后台静默刷新 → 成功覆盖缓存、失败保留旧缓存 | 用户要"冷启秒显"；刷新失败绝不清空旧数据 |
| 刷新触发 | `onAppear` 走缓存优先；`.refreshable` 走强制刷新（忽略 TTL） | 与现有下拉刷新语义一致 |
| 缓存边界 | `CacheStore` **只管首页 TMDB 缓存** | 不碰 `JSManager.clearCache`、订阅脚本部署路径、源配置（硬边界 6） |

#### 1.4.2 `CacheStore` 职责（新文件）

单一入口，四个能力：写入快照 / 读取快照（含 TTL 校验，过期返回 nil 并删文件）/ 统计占用字节（格式化 MB 字符串）/ 清除。全部同步文件 IO（单个 JSON，通常 < 200KB，主线程调用可接受；若工程师担心卡顿，可把 size 统计放后台，见 §8 共享知识）。

#### 1.4.3 `DiscoverView.load()` 改造流程

1. `feeds = Feed.blankFeeds`，`errorMessage = nil`。
2. 若非强制刷新：`let snap = CacheStore.shared.loadHomeSnapshot()` → 命中则填充 `feeds[i].items`、`heroItems` 重建、`isLoading = false`（**秒显**，进度条不出现）。
3. 无论如何，进入后台刷新：`async let` 四栏目并发（现有逻辑）→ 成功的栏目覆盖 UI 且收集进新快照 → 失败的栏目保留旧 items/显示 error。
4. 只要**至少一个**栏目成功，就用新快照覆盖缓存（失败栏目沿用旧缓存 items，避免把好数据洗掉）；全部失败则不动缓存。
5. `reloadSection(_:)` 的单栏目重试同理：成功后把该栏目 items 写回缓存对应位置。

#### 1.4.4 设置页"存储"卡片

在"猫源"卡片之后新增一张 `SoftCard`：

- 标题"存储"。
- 一行只读信息：图标 `internaldrive`，标题"首页缓存"，detail = "当前占用 X.X MB · 12 小时自动更新"。
- 一行按钮：`settingRow(icon: "trash", title: "清除首页缓存", detail: "清除后首页下次加载会重建")`，点击弹确认框 → `CacheStore.shared.clearHomeCache()`。
- `@State private var homeCacheSize: String` 在 `.onAppear` 里刷新（清除后同步更新为 "0.0 MB"）。
- 与已有"清空 JS 缓存"**并列但语义分离**：JS 缓存管脚本，首页缓存管 TMDB 数据，两个 alert / 两个 `@State` 独立。

---

## 2. 文件列表

| # | 相对路径 | 类型 | 改动要点 |
|---|---------|------|---------|
| 1 | `CatFlix/MatchCollector.swift` | 改 | 新增 5 个常量；`collect(keyword:)` 增加打分/硬过滤/罚分/按源分桶 top-N/组间排序；`rankedKeywordEntries` 重写为分桶版；新增可选参数 `perSourceLimit`（默认常量）；调用点无需改 |
| 2 | `CatFlix/PlayBridgeService.swift` | 改（或承载新工具） | **不改任何现有方法**；文件尾追加 `enum SearchRanking`（时长解析 + 双级词表 + 罚分/硬过滤），内部静态常量集中 |
| 3 | `CatFlix/NodeCatClient.swift` | 改 | 仅第 71 行 `search` 的 `timeout: 5 → 8`；注释同步。`post`/`call` 默认 8s、详情/播放路径**不动** |
| 4 | `CatFlix/SettingsView.swift` | 改 | 版本号改读 Bundle（新增私有计算属性）；Info.plist build 展示；新增"存储"卡片 + 清除确认 alert + `@State homeCacheSize` |
| 5 | `CatFlix/Info.plist` | 改 | `CFBundleVersion` 20 → 28（marketing 保持 2.0，见 §6） |
| 6 | `CatFlix/LibraryView.swift` | 改 | `historySection` 的 ForEach 行加 `.swipeActions(edge: .trailing, allowsFullSwipe: true)` + 红色删除按钮 |
| 7 | `CatFlix/Store.swift` | 改 | `LibraryStore` 新增 `func removeHistory(id: UUID)` |
| 8 | `CatFlix/CacheStore.swift` | **新建** | 首页 TMDB 快照的写/读(TTL)/大小统计/清除。目录 `Caches/CatFlixHomeCache/`，文件 `home_feeds_v1.json` |
| 9 | `CatFlix/TmdbModels.swift` | 改 | 新增 `HomeFeedSnapshot: Codable`（含 `CachedFeed`），只编码 `id/title/items` |
| 10 | `CatFlix/HomeView.swift` | 改 | `Feed` 保持私有 UI struct（不加 Codable）；`load()` 改为缓存优先 + 后台刷新；`reloadSection` 成功后回写缓存；加 `force` 参数供 `.refreshable` 使用 |

**XcodeGen 确认**：`project.yml:30` 为 `sources: - path: CatFlix`，`CacheStore.swift` 只要放在 `CatFlix/` 目录即被自动纳入 target，**无需修改 project.yml**。已复核 `excludes` 仅含 `Info.plist` 与 `*.md`，不影响新 Swift 文件。

**明确不改的文件**（列出来防止工程师误动）：`DetailView.swift`、`PlayResolver.swift`、`PlayerPresenter.swift`、`HLSProxyServer.swift`、`SecureHLSLoader.swift`、`ApiService.swift`、`NodeRunner.swift`、`SubscriptionManager.swift`、`project.yml`、`CatFlix/nodejs-project/**`。

---

## 3. 数据结构与接口

完整类图见 `docs/class-diagram-search-history-cache.mermaid`。核心接口签名如下（**签名级设计，不含实现**）：

### 3.1 SearchRanking（新工具，纯静态）

```swift
enum SearchRanking {
    static let weakMatchScore: Int = 55
    static let shortClipSeconds: TimeInterval = 600
    static let veryShortSeconds: TimeInterval = 180
    static let maxPenalty: Int = 80

    static func seconds(from remarks: String?) -> TimeInterval?      // 严格 MM:SS，剧集标记返回 nil
    static func penalty(title: String, remarks: String?) -> Int      // 0...80
    static func isHardFiltered(title: String, remarks: String?) -> Bool
}
```

### 3.2 MatchCollector（新增/变更签名）

```swift
static let defaultLimit: Int = 80                 // 原 40
static let perSourceLimit: Int = 6                // 新
static let perSourceBucketCap: Int = 18           // 新
static let defaultTimeout: TimeInterval = 20      // 原 12

static func collect(keyword: String,
                    sources: [MaoSource],
                    limit: Int = defaultLimit,
                    timeout: TimeInterval = defaultTimeout,
                    perSourceLimit: Int = Self.perSourceLimit,   // 新增，带默认值 → 调用点零改动
                    progress: (([MatchEntry]) -> Void)? = nil) async -> [MatchEntry]
```

`collect(media:)` 签名不变；`entry.id = "\(source.key)::\(item.vod_id)"` 不变。

### 3.3 CacheStore（新文件）

```swift
final class CacheStore {
    static let shared = CacheStore()
    static let ttl: TimeInterval = 12 * 3600

    func saveHome(_ snapshot: HomeFeedSnapshot)
    func loadHome() -> HomeFeedSnapshot?        // 过期则删除并返回 nil
    func formattedHomeSize() -> String          // "X.X MB" / "0.0 MB"
    func clearHome()
}
```

### 3.4 HomeFeedSnapshot（新 DTO，放 TmdbModels.swift）

```swift
struct HomeFeedSnapshot: Codable {
    var savedAt: Date
    var feeds: [CachedFeed]
    struct CachedFeed: Codable {
        let id: String
        let title: String
        var items: [TmdbMedia]
    }
}
```

### 3.5 LibraryStore / LibraryView（新增）

```swift
// Store.swift
func removeHistory(id: UUID)                     // history.removeAll { $0.id == id }；didSet 自动落盘

// LibraryView.swift（View modifier，伪签名）
.swipeActions(edge: .trailing, allowsFullSwipe: true) {
    Button(role: .destructive) { library.removeHistory(id: entry.id) } label { ... }
}
```

### 3.6 关系要点

- `MatchCollector` **调用** `PlayBridgeService.matchScore` 与 `SearchRanking`，**不修改** `PlayBridgeService.bridge()`。
- `MatchEntry` / `MatchCollection` / `MatchGroup` 结构不变（硬边界 4）。
- `DiscoverView` ↔ `CacheStore` ↔ `HomeFeedSnapshot`（`TmdbMedia` 已是 Codable，直接复用）。
- `SettingsView` 同时依赖 `Bundle`（版本号）与 `CacheStore`（大小/清除），与 `JSManager.clearCache()` 并列独立。

---

## 4. 程序调用流程

完整时序图见 `docs/sequence-diagram-search-history-cache.mermaid`。三条主流程摘要：

**① 关键词搜索（含打分/降权/限额/增量）**

```
SearchView.runSearch()
  → MatchCollector.collect(keyword:sources:progress:)
      → searchPool + SearchCooldown 过滤
      → 批并发(12) → ApiService.search → NodeCatClient.search(timeout:8)
      → 成功 clear 冷却 / 抛错 markFailure（取消不算）
      → 串行打分：matchScore → <55 drop → SearchRanking.penalty/hardFilter
      → bestByID 去重 + buckets 分桶(top 18)
      → progress(rankedKeywordEntries())  // 每批快照，与最终同序
      → rankedKeywordEntries：每桶 top6 → 组间排序 → 全局 prefix(80)
  → SearchView 回主线程 → MatchGroupedResultsView 按组渲染（UI 零改动）
```

**② 首页缓存**

```
DiscoverView.onAppear
  → load(force:false)
      → CacheStore.loadHome()（TTL 内）→ 有：填 feeds/hero，isLoading=false（秒显）
      → async let ×4 TmdbService.fetch → 结果合并
      → 成功项写回 UI → 组新 snapshot → CacheStore.saveHome（覆盖）
      → 全失败：保留旧缓存与旧 UI，仅显示 error
  → .refreshable → load(force:true) 跳过缓存读取，刷新后覆盖
SettingsView.onAppear → CacheStore.formattedHomeSize()
SettingsView「清除首页缓存」→ alert 确认 → CacheStore.clearHome()
```

**③ 历史单条删除**

```
LibraryView.historySection swipe「删除」
  → LibraryStore.removeHistory(id: entry.id)
      → history.removeAll { $0.id == id }
      → didSet → save() → UserDefaults(rexcat_history)
  → @Published 驱动 ForEach 刷新；顶栏「清空」+ 确认弹窗保持原样
```

---

## 5. 待明确事项（需主理人/用户拍板）

| # | 事项 | 我的建议 | 影响 |
|---|------|---------|------|
| 1 | 全局 `limit` 取 **80** 还是 60 | 80 | 80 能覆盖 ~13 个源；60 只覆盖 10 个源。列表已分组，80 条可接受 |
| 2 | 总超时 `12 → 20s` 是否可接受 | 接受 20s | 只改 search 8s 而不改总预算，效果会被 12s 预算吃掉（见 0 节 B）；20s + 增量快照 + 冷却表是平衡点。若坚持 12s，则 search 建议维持 5s |
| 3 | "短时长(<600s)+强资讯词"**硬过滤**是否可接受 | 接受，但必须有"每源保底 1 条" | 不硬过滤则资讯仍会占名额；保底机制可兜住误杀 |
| 4 | marketing version 保持 `2.0` 还是升 `2.1` | 保持 2.0，只把 build 改 28 | 用户要的是"看到版本号对应 v28"，build 号足够；marketing 升级会牵动对外口径 |
| 5 | 缓存 TTL 12h 还是 24h | 12h | 首页是每日精选；24h 可能跨一整天的热映变化 |
| 6 | 缓存目录用 Caches 还是 Application Support | Caches | 缓存可重建，Caches 语义正确；Application Support 适合不可重建数据 |
| 7 | 每源保底 1 条会让纯资讯源留 1 条，是否接受 | 接受 | 这是"不丢源"与"不灌水"的必要折中 |
| 8 | 词表是否需要用户可配置 | 不做（本期） | 硬编码常量即可；真机若发现漏词，v29 再调，避免引入配置 UI 复杂度 |

---

# Part B · 任务分解

## 6. 依赖包

**无新增第三方依赖。** 全部使用系统框架：`Foundation`（FileManager/JSONEncoder/Bundle）、`SwiftUI`（swipeActions iOS 15.0+）、现有 `Net.session` / `TmdbService`。XcodeGen 工程配置无需改动。

## 7. 任务列表（按实现顺序，4 个任务）

### T01 · 基础设施与公共支撑层
- **优先级**：P0
- **依赖**：无
- **源文件**：
  - `CatFlix/Info.plist` —— `CFBundleVersion` → 28
  - `CatFlix/Models.swift` —— 新增 `HomeFeedSnapshot` + 内嵌 `CachedFeed`（Codable DTO）
  - `CatFlix/PlayBridgeService.swift` —— 文件尾追加 `enum SearchRanking`（时长解析 + 双级词表 + penalty + hardFilter + 常量），**现有方法零改动**
- **验收**：工程可编译；`SearchRanking` 对样例标题（海报/IGN/Hot Toys/更新至12集/2:11:08）判定符合 §1.1.2 表格；plist build=28。

### T02 · 搜索质量治理（需求①）
- **优先级**：P0
- **依赖**：T01
- **源文件**：
  - `CatFlix/MatchCollector.swift` —— 常量调整 + `collect(keyword:)` 打分/过滤/分桶 + `rankedKeywordEntries` 重写 + 新增 `perSourceLimit` 参数
  - `CatFlix/NodeCatClient.swift` —— 仅 search timeout 5→8
  - `CatFlix/SearchView.swift` —— **通常零改动**；仅在需要把进度文案从"已找到 N 条"改为"来自 M 个源 · N 条"时微调（可选，不阻塞）
- **验收**：搜"复仇者联盟5"，B站系合计 ≤ 6 条且排在真电影源之后；结果来自 ≥ 原数量的源；无播放链路回归（点任一结果可正常进 DetailView）。

### T03 · 首页磁盘缓存（需求④，数据+视图）
- **优先级**：P1
- **依赖**：T01
- **源文件**：
  - `CatFlix/CacheStore.swift`（新建）—— 写/读(TTL)/大小/清除
  - `CatFlix/HomeView.swift` —— `load(force:)` 缓存优先 + 后台刷新 + `reloadSection` 回写
  - `CatFlix/TmdbModels.swift` —— 若 T01 已放 DTO，此处复核 `TmdbMedia` Codable 往返无损（无需再改则跳过）
- **验收**：冷启动先显示缓存再刷新；飞行模式下首页仍显示旧缓存不空白；下拉刷新强制走网络。

### T04 · 设置页与历史交互（需求②③④的 UI 层）
- **优先级**：P1
- **依赖**：T01、T03
- **源文件**：
  - `CatFlix/SettingsView.swift` —— 版本号读 Bundle + "存储"卡片 + 清除缓存 alert
  - `CatFlix/LibraryView.swift` —— swipeActions 删除单条
  - `CatFlix/Store.swift` —— `LibraryStore.removeHistory(id:)`
- **验收**：设置页显示 `v2.0 (build 28)` 与缓存 MB；清除后 MB 归零且首页重建；历史左滑删除单条后其余条目与"清空"功能正常。

## 8. 共享知识（工程师必读）

1. **缓存约定**：目录 `<Caches>/CatFlixHomeCache/`，文件 `home_feeds_v1.json`；文件名带 `v1`，模型结构变更时升版本号即可天然失效旧缓存。`savedAt` 用 `Date`（JSONEncoder 默认 ISO8601 兼容解码）。TTL 12h，过期即删文件返回 nil。
2. **缓存边界**：`CacheStore` 只服务首页 TMDB 快照；**禁止**用它管 JS 脚本缓存、订阅 `/config`、猫源列表、历史/收藏（后者仍走 `UserDefaults`）。清除首页缓存**不影响**"刷新订阅/换源"逻辑。
3. **版本号格式**：固定 `v<CFBundleShortVersionString> (build <CFBundleVersion>)`，两值都从 `Bundle.main.object(forInfoDictionaryKey:)` 读，`as? String ?? "未知"` 兜底，禁止硬编码。
4. **历史删除键**：用 `HistoryEntry.id`（UUID），**不用** `vodId`（同一部剧多条进度会误删）。
5. **搜索阈值常量集中**：`weakMatchScore=55` / `shortClipSeconds=600` / `veryShortSeconds=180` / `maxPenalty=80` / `perSourceLimit=6` / `perSourceBucketCap=18` / `defaultLimit=80` / `defaultTimeout=20`，全部放 `MatchCollector` 或 `SearchRanking` 的 `static let`，禁止散落魔数。
6. **并发安全**：`MatchCollector` 的打分/过滤/分桶**只在 task group 外串行**执行；task group 内只返回 `SearchOutcome` 值类型。新增逻辑不得在 group 内捕获可变字典（现有注释已有此约束）。
7. **增量一致性**：`progress` 快照与最终返回必须调用同一个 `rankedKeywordEntries`，否则列表跳序。
8. **返回类型不变**：`collect(keyword:) -> [MatchEntry]`、`collect(media:) -> MatchCollection`；新参数一律带默认值，保证 `SearchView` / `MatchResourcesView` / `PlayBridgeService.collectMatches` 现有调用点零改动。
9. **XcodeGen**：新增 `.swift` 放 `CatFlix/` 即自动纳入，不改 `project.yml`；`Info.plist` 在 `excludes` 中，改它不需动 yml。
10. **iOS 15.3 兼容**：只用 `swipeActions`（15.0+）；不用 iOS 16+ 的 `Formatted` / `.task(id:)` / `ContentUnavailableView` 等 API。
11. **播放链路冻结**：`DetailView` / `PlayResolver` / `PlayerPresenter` / `HLSProxyServer` / `SecureHLSLoader` / `NodeCatClient.playURL` / `parsePlayHeaders` / header 透传**一行不动**；`bridge()` 命中即停语义不变。

## 9. 任务依赖图

```mermaid
graph LR
    T01["T01 基础设施与公共支撑<br/>Info.plist · Models.swift · PlayBridgeService.swift(SearchRanking)"]
    T02["T02 搜索质量治理<br/>MatchCollector · NodeCatClient · SearchView(可选)"]
    T03["T03 首页磁盘缓存<br/>CacheStore(新) · HomeView · TmdbModels(复核)"]
    T04["T04 设置页与历史交互<br/>SettingsView · LibraryView · Store"]
    T01 --> T02
    T01 --> T03
    T01 --> T04
    T03 --> T04
```

依赖设计意图：T02 与 T03 只依赖 T01，可并行开发；T04 只在"缓存大小显示"这一处依赖 T03，其余（版本号、历史删除）可先行。整体无长链。
