# CatFlix 增量 16 — 系统架构设计与任务分解（匹配资源列表页 / 底部导航重构）

| 项目 | 内容 |
| --- | --- |
| 文档类型 | 系统架构设计 + 任务分解（架构师交付） |
| 上游输入 | `docs/prd-increment-matchpage-nav.md`（许清楚）+ 主理人齐活林拍板结论（PRD §6） |
| 目标工程 | 现有 CatFlix（iOS 15.3 / TrollStore / SwiftUI + XcodeGen + 内嵌 NodeMobile.framework） |
| 架构师 | 高见远（Gao） |
| 本轮性质 | **交互改造，零回归是底线**；不重新设计稳定性、不处理构建产物 |
| 目标平台 | iOS 15.0+（真机 15.3），Swift 5.9；本地无 Mac 编译环境，改动须便于静态审查 |
| 硬约束 | v14 argv/`--require`、v15 并发+日志、v12 header 透传、首页零 Node、Bundle ID/显示名/版本、`link:false`、崩溃捕获、订阅机制、深色主题 |

> **已拍板，不再列为待确认**（PRD §6 逐条落地映射）：
> ① 日历入口并入「视频」Tab 顶部（不增第 6 Tab）→ 见 §4.2 / §2；
> ② 「资源」Tab 复用 `PlayerHubView` → 见 §4.2；
> ③ 图 4 顶部「牛二源 / TMDB」双胶囊下拉**本轮不做** → 见 §2.3（明确排除）；
> ④ 结果规则：来源分组 + 组内 score 降序 + 同`(源,条目ID)`去重、不同源全保留 → 见 §3.3；
> ⑤ 新 route `AppRoute.matchResources`（fullScreenCover，可返回）→ 见 §3.2 / §4.1；
> ⑥ 性能：保留并发+可信源优先，设收集上限与总超时，绝不退回干转圈 → 见 §5。

---

# Part A：系统设计

## 1. 实现方案（Implementation Approach）

### 1.1 核心挑战与对策

| # | 挑战 | 对策 | 优先级 |
| --- | --- | --- | --- |
| C1 | `bridge()` 当前只留 `best`，命中即停；要"列全部"又不能变慢 | **新增** `collectMatches()`，不改 `bridge()`；复用 v15 的标题/源池/打分/并发骨架，仅把"命中即停"换成"三触发提前结束 + 上限 24 + 硬超时 15s" | P0 |
| C2 | 慢源拖累整体，重试"干转圈"观感 | 批级 deadline 竞速（`withTaskGroup` + timeout 哨兵子任务）+ `cancelAll()`；页面取消时 `Task.cancel()`；上限 24 条 | P0 |
| C3 | 匹配页播放不能破坏 v12 header 透传（CDN 403） | 匹配页只负责"切 active 源 → 进 `.detail` 真实猫源条目"；`DetailView → PlayResolver → PlayerPresenter` 链路**一行不改** | P0 |
| C4 | 模态叠加崩点（K6/K7） | 全程**单一 route 权威**：先 `dismiss` 当前模态 → 0.45s 后设新 route；播放器仍 UIKit 直 present | P0 |
| C5 | 顶部 capsule 移除后顶部留白/安全区错乱 | 去掉 `.padding(.top,74)`，改用 `GeometryReader` 读 `safeAreaInsets.bottom` 给 TabBar 与内容分别留白；顶部仅保留各页自身 header | P0 |
| C6 | 「收藏 / 历史」共用 `LibraryView`，不能大改 | 给 `LibraryView` 加 `mode` 参数（默认 `.favorites`），按 mode 条件显示区块；现有调用点零改动 | P0 |
| C7 | 日历入口丢失 | `DiscoverView` 顶部加入口按钮 → `selection.route = .calendar`；`ContentView.routeView` 包装关闭按钮（日历原本无 dismiss） | P0 |
| C8 | 加载态可取消、空态可操作、无野指针回调 | 页内 `@State loadTask: Task<Void,Never>?`，`.onDisappear` 取消；延迟块只捕获 `SelectionManager`/`SourceManager` 引用，不捕获 `@State` | P0 |

### 1.2 框架选型

| 层 | 选型 | 理由 |
| --- | --- | --- |
| UI | SwiftUI（iOS 15 原生 `ScrollView`/`LazyVStack`/`Capsule`/`GeometryReader`） | 沿用现有工程，零新增依赖 |
| 导航 | `SelectionManager.route`（`AppRoute` 枚举）+ `fullScreenCover(item:)` | 单一 present 权威，规避 SwiftUI/UIKit 叠加 |
| 并发 | 结构化并发 `withTaskGroup` + `Task.cancel()` + 批级 timeout 哨兵 | 沿用 v15 提速策略，只加边界不加新框架 |
| 网络 | `ApiService.search` / `Net.session` | 不动网络层；Node 源仍按需懒加载 |
| 数据 | 值类型 `Codable`/`Identifiable`/`Hashable` | 任务组只回传纯值，无共享可变状态 |
| 主题 | `AppTheme` 色板 + `SoftCard`/`SectionHeader`/`EmptyStateView`/`InfoTag` | 深色协调，UI 组件复用，diff 小 |
| 配置 | XcodeGen `project.yml`；新增 `.swift` 由 `sources: path: CatFlix` 自动纳入 | **本轮不改 `project.yml` / `Info.plist`** |

### 1.3 架构模式

- **MVVM 轻量版**：`Service`（无状态单例/静态）→ `View`（`@State` 驱动）→ `Model`（值类型）。不引入 Combine/第三方状态框架。
- **采集器隔离**：新 `MatchCollector` 只做"收集 / 去重 / 排序 / 截断 / 超时"，与 `PlayBridgeService` 的匹配算法解耦；`bridge()` 保持原样，供兼容与既有调用点使用。
- **页面自加载**：`MatchResourcesView` 自身发起加载并持有可取消 Task；route 只携带 `TmdbMedia`，不携带大数组（避免 route id 膨胀与 stale 数据）。

---

## 2. 文件列表（File List）

> 路径相对工程根 `CatFlix/`。**新增 5 个（含 3 文档）、修改 9 个、基线核验 8 个（不改）**。

### 2.1 新增文件

| 文件 | 职责 | 关联任务 |
| --- | --- | --- |
| `CatFlix/MatchCollector.swift` 🆕 | 匹配收集器：分批并发、打分、去重、分组、排序、上限、deadline、取消；产出 `MatchCollection` | T01 |
| `CatFlix/MatchResourcesView.swift` 🆕 | 匹配资源页：页头 / 筛选 chip / 分组列表 / 空态 / 加载态 / 重试 / 换源 / 点条目即播 | T02 |
| `CatFlix/MatchResourceRow.swift` 🆕 | 匹配条目行 + 源标签 chip（图 3 观感），供匹配页复用 | T02 |
| `docs/arch-design-matchpage-nav.md` 🆕 | 本文档（主交付） | — |
| `docs/class-diagram-matchpage-nav.mermaid` / `docs/sequence-diagram-matchpage-nav.mermaid` 🆕 | 本文 §3.1 / §4.1 图导出（不覆盖既有 `class-diagram.mermaid` / `sequence-diagram.mermaid`） | — |

### 2.2 修改文件

| 文件 | 改动要点 | 关联任务 |
| --- | --- | --- |
| `CatFlix/Models.swift` ✏️ | 新增 `MatchEntry` / `MatchCollection` / `LibraryMode` 三个值类型/枚举；不改既有模型 | T01 |
| `CatFlix/PlayBridgeService.swift` ✏️ | 新增 `collectMatches(...)` 门面；抽出私用 `searchPool()` 供 `collectMatches` 与 `bridge` 共用（排序逐字一致）；**`bridge()` 的命中即停逻辑不动** | T01 |
| `CatFlix/Store.swift` ✏️ | `AppRoute` 加 `.matchResources(TmdbMedia)` / `.calendar`；`SelectionManager` 加 `matchMedia` / `showCalendar` 计算属性 | T01、T03 |
| `CatFlix/ContentView.swift` ✏️ | ① `routeView` 加两分支；② 顶部 capsule 整体移除 → 底部五 Tab + 悬浮搜索 | T03、T04 |
| `CatFlix/TmdbDetailView.swift` ✏️ | `play()` 由"桥接后自动进详情"改为"dismiss → 0.45s → `.matchResources`"；去掉按钮转圈表达 | T03 |
| `CatFlix/HomeView.swift` ✏️ | `DiscoverView` header 增加日历入口按钮（只设 route，不引入 Node） | T04 |
| `CatFlix/LibraryView.swift` ✏️ | 加 `mode: LibraryMode = .favorites` 参数，按 mode 条件显示收藏 / 历史区块 | T04 |
| `CatFlix/PlayerHubView.swift` ✏️ | 「资源」Tab 页头文案微调为"资源"（可选、纯文案）；其余逻辑不动 | T04 |
| `CatFlix/Theme.swift` ✏️ | 新增 `SourceChip`（红色系源标签，图 3 观感），复用 `AppTheme.chipFill`/`pink` | T02 |

### 2.3 基线核验（只读，禁止改动）

| 文件 | 核验点 |
| --- | --- |
| `project.yml` | `PRODUCT_BUNDLE_IDENTIFIER=com.catflix.catflix`、`PRODUCT_NAME=CatFlix`、`link:false`/`embed:true` 原样；新增 Swift 由 `sources` 自动纳入，无需改 yml |
| `Info.plist` | 显示名 `CatFlix`、版本 `2.0(20)` 原样 |
| `NodeRunner.swift` | `argv --require`、`NODE_OPTIONS` 空格路径处理、`dlopen` fail-soft 原样 |
| `engine-boot.js`（`nodejs-project/`） | 日志限长/清空原样，本轮不注入逻辑 |
| `DetailView.swift` / `PlayResolver.swift` / `PlayerPresenter.swift` / `SecureHLSLoader.swift` | header 透传、`blockedHeaderKeys` 排除法、`referer()`、0.45s present 延迟原样 |
| `ApiService.swift` / `Net.swift` | `search`/`resolvePlayGroups` 契约与 `Net.session` 超时（30s/60s）原样 |
| `Logging/`（AppLogger / WatchdogSnapshot / CrashReporter / LogRedactor） | 日志级别、512KB 轮转、脱敏、原子落盘原样；新代码只**调用**既有 API |
| `Subscription/` | 订阅机制原样，本轮不触碰 |

---

## 3. 数据结构与接口（Data Structures & Interfaces）

### 3.1 类图（Mermaid classDiagram）

```mermaid
classDiagram
    class MatchEntry {
        +MaoSource source
        +VideoItem item
        +Int score
        +String sourceLabel
        +String groupKey
        +String id
    }
    class MatchCollection {
        +[MatchEntry] entries
        +String hint
        +Bool truncated
        +TimeInterval duration
        +Int sourceCount
        +grouped() [(String,[MatchEntry])]
    }
    class MatchCollector {
        +Int defaultLimit$
        +TimeInterval defaultTimeout$
        +collect(media, sources, limit, timeout, preferOriginal) async MatchCollection$
        -buildPairs(candidates, pool)$
        -label(from: String) String$
        -deadlineReached(now) Bool$
    }
    class PlayBridgeService {
        +static shared
        +bridge(media, sources, onlyActive) async BridgeResult
        +collectMatches(media, sources, limit, timeout) async MatchCollection
        +candidateTitles(media) [String]
        +matchScore(title, candidate) Int
        -searchPool(sources, onlyActive) [MaoSource]
        -tier(source) Int
        -preferredNodeKeys [String]
        -concurrencyLimit Int
    }
    class BridgeResult {
        +VideoItem item
        +MaoSource source
        +Bool matched
        +String hint
    }
    class SearchOutcome {
        +String title
        +MaoSource source
        +[VideoItem] items
    }
    class MaoSource {
        +String key
        +String name
        +String api
        +Int searchable
        +Bool isNodeSource
        +nodeSite
    }
    class VideoItem {
        +String vod_id
        +String vod_name
        +String vod_pic
    }
    class TmdbMedia {
        +Int id
        +String mediaType
        +String originalTitle
        +displayName() String
    }
    class AppRoute {
        <<enum>>
        +detail(VideoItem)
        +tmdbDetail(TmdbMedia)
        +search
        +player(PlaybackSession)
        +matchResources(TmdbMedia)
        +calendar
        +id String
    }
    class SelectionManager {
        +AppRoute route
        +selectedItem
        +matchMedia
        +showCalendar
        +showSearch
        +playback
    }
    class MatchResourcesView {
        +TmdbMedia media
        -[MatchEntry] entries
        -Phase phase
        -Bool preferOriginal
        -String filterGroupKey
        -Task loadTask
        -Bool showSources
        +onAppear() load()
        +play(entry)
        +retry(original)
        +cancel()
    }
    class MatchResourceRow {
        +MatchEntry entry
        +onTap()
    }
    class ContentView {
        -Int tab
        +routeView(route) View
        +bottomTabBar() View
        +floatingSearch() View
    }
    class TmdbDetailView {
        +TmdbMedia media
        +play() async
    }
    class DetailView {
        +VideoItem item
        +play(episode)
    }
    class PlayerPresenter {
        +present(url, title, headers)$
    }
    class ApiService {
        +search(source, keyword, page) async VideoItem$
        +resolvePlayGroups(source, id) async$
    }
    class SourceManager {
        +[MaoSource] sources
        +MaoSource active
        +setActive(key)
    }
    class AppLogger {
        +static shared
        +log(level, message, screen, operation)
        +setScreen(name)
    }
    class WatchdogSnapshot {
        +static shared
        +mark(phase, operation, engineState)
    }
    class DiscoverView {
        +openCalendar()
    }
    class LibraryView {
        +LibraryMode mode
    }
    class PlayerHubView
    class CalendarView

    PlayBridgeService ..> MatchCollector : collectMatches delegates
    PlayBridgeService --> SearchOutcome : produces
    PlayBridgeService ..> ApiService : search via
    PlayBridgeService ..> SourceManager : reads sources
    MatchCollector --> MatchCollection : returns
    MatchCollector ..> PlayBridgeService : reuses scoring
    MatchCollection "1" *-- "n" MatchEntry
    MatchEntry --> MaoSource
    MatchEntry --> VideoItem
    MatchResourcesView --> MatchCollector : loads
    MatchResourcesView *-- MatchResourceRow
    MatchResourcesView --> SelectionManager : route
    MatchResourcesView --> SourceManager : setActive
    MatchResourcesView ..> AppLogger
    MatchResourcesView ..> WatchdogSnapshot
    SelectionManager --> AppRoute : drives
    ContentView --> SelectionManager : reads route
    ContentView --> MatchResourcesView : fullScreenCover
    ContentView --> CalendarView : fullScreenCover
    ContentView --> DiscoverView
    ContentView --> LibraryView
    ContentView --> PlayerHubView
    TmdbDetailView --> SelectionManager : route = matchResources
    DetailView --> PlayerPresenter : UIKit present
    DetailView ..> ApiService : resolvePlayGroups
    DiscoverView --> SelectionManager : route = calendar
```

### 3.2 关键接口语义（不含实现）

| 类/枚举 | 接口 | 语义与约定 |
| --- | --- | --- |
| `MatchEntry` | `source / item / score / sourceLabel / groupKey / id` | 值类型；`id = "\(source.key)::\(item.vod_id)"` 即去重键；`groupKey = source.key`；`sourceLabel` 由 `source.name` 去 `|`、`:`、空白后取前 8 字（如 `多多\|4K → 多多4K`） |
| `MatchCollection` | `entries / hint / truncated / duration / sourceCount / grouped()` | `grouped()` 返回 `[(groupKey, [MatchEntry])]`，组顺序见 §3.3；`truncated=true` 表示触达上限或超时（页面可提示"仅展示前 N 条"） |
| `MatchCollector.collect` | `(media, sources, limit=24, timeout=15, preferOriginal=false) async -> MatchCollection` | 无副作用；每次调用独立 `deadline`；检查 `Task.isCancelled` 后返回**已收集部分**（不抛错）；纯主线程外打分 |
| `PlayBridgeService.collectMatches` | `(media, sources, limit=24, timeout=15) async -> MatchCollection` | 薄门面：转调 `MatchCollector.collect`，`onlyActive` 固定 false；`bridge()` 保持原签名/原行为不变 |
| `PlayBridgeService.searchPool` | `(sources, onlyActive) -> [MaoSource]` | 从 `bridge()` 抽出，过滤与 tier 排序规则**逐字一致**（可信 node 白名单 → 其他 node → 其余；同 tier 按 `name` 升序），`bridge()` 改调用此函数但行为不变 |
| `AppRoute`（扩展） | `.matchResources(TmdbMedia)` / `.calendar` | `id` 分别为 `match-\(mediaType)-\(id)` / `calendar`；保证同一影片重复进入时 route 可区分 |
| `SelectionManager`（扩展） | `matchMedia` / `showCalendar` | `get` 用 `if case` 判 case；`set` 只写 `route`（单一权威）；清 nil 只清自己 case |
| `LibraryView`（扩展） | `init(mode: LibraryMode = .favorites)` | 旧调用 `LibraryView()` 零改动；`.favorites` 显示收藏+待看+统计，`.history` 显示历史+统计+类型分布 |
| `MatchResourcesView` | `init(media: TmdbMedia)` | 页内自动加载；`onDisappear` 必取消 Task；点条目见 §4.1 步骤 10 |

### 3.3 分组 / 去重 / 排序规则（对应已拍板④）

| 规则 | 定义 |
| --- | --- |
| 去重键 | `"\(source.key)::\(item.vod_id)"`；同键只保留**首次出现且 score 最高**的一条（打分在 group 外串行，天然可按 score 覆盖） |
| 不同源 | **全部保留**：即使 `vod_name`/`vod_id` 相同，只要 `source.key` 不同即各占一条 |
| 分组键 | `groupKey = source.key`（node 源即带 `node_` 前缀的稳定 key，不跨源合并） |
| 组顺序 | 可信 node 白名单 tier 0 → 其他 node tier 1 → 非 node tier 2；同 tier 按该组最高 score 降序；再按 `sourceLabel` 升序稳定 |
| 组内顺序 | `score` 降序；同分按 `vod_name` 升序稳定 |
| `score` 口径 | 沿用 v15：`base = matchScore(title, vod_name)` + 白名单 bonus 10 + node bonus 3；只收 `base > 0` 且 `vod_name` 非空 |
| 上限 | 全量排序、截断后返回前 24 条；组头计数按**截断后**实际条数显示，避免角标与可见数不符 |

---

## 4. 程序调用流程（Program Call Flow）

### 4.1 核心时序：点播放 → 匹配页 → 选源 → 播放

```mermaid
sequenceDiagram
    participant U as 用户
    participant TD as TmdbDetailView
    participant SEL as SelectionManager
    participant CV as ContentView
    participant MRV as MatchResourcesView
    participant MC as MatchCollector
    participant PB as PlayBridgeService
    participant AS as ApiService
    participant SM as SourceManager
    participant DV as DetailView
    participant PP as PlayerPresenter
    Note over U,PP: 全程单一 route 权威；header 透传链路一行不改
    U->>TD: 点「播放」
    TD->>TD: 瞬时防抖 + AppLogger/WatchdogSnapshot.mark(playTapped)
    TD->>CV: presentationMode.dismiss() 先关当前模态
    TD->>SEL: asyncAfter 0.45s route = .matchResources(media)
    CV->>MRV: fullScreenCover 呈现匹配页
    MRV->>MRV: onAppear setScreen(匹配资源) + 创建 loadTask
    MRV->>MC: collect(media, sources, limit=24, timeout=15) 异步
    MC->>PB: candidateTitles / searchPool / matchScore 复用
    loop 每批 concurrencyLimit=6（可信源在前）
        MC->>AS: search(source, keyword)
        AS-->>MC: [VideoItem]（node 源仍按需懒加载引擎）
        MC->>MC: 打分→去重→追加→查 deadline/上限/取消
    end
    MC-->>MRV: MatchCollection(entries, hint, truncated)
    alt entries 非空
        MRV->>U: 分组列表 + 源标签 chip + 筛选 chip
        U->>MRV: 点某条目
        MRV->>CV: 先 dismiss 匹配页
        MRV->>SM: asyncAfter 0.45s setActive(entry.source.key)
        MRV->>SEL: route = .detail(entry.item) 真实猫源条目
        CV->>DV: 呈现猫源详情
        DV->>AS: resolvePlayGroups → token/play → m3u8 + headers
        DV->>PP: asyncAfter 0.45s present(url, headers) 透传保持
    else entries 为空
        MRV->>U: 空态：中文提示 + 用原名重试 / 换源(SourcesView sheet)
    end
    opt 加载中点返回 / onDisappear
        U->>MRV: 系统返回或点返回
        MRV->>MC: loadTask.cancel() → 批级 cancelAll
        MRV->>CV: dismiss，无残留模态/无野指针回调
    end
```

### 4.2 导航 / 日历 / 搜索时序

```mermaid
sequenceDiagram
    participant U as 用户
    participant CV as ContentView
    participant DV as DiscoverView
    participant LV as LibraryView
    participant PH as PlayerHubView
    participant SEL as SelectionManager
    participant CAL as CalendarView
    participant SV as SearchView
    U->>CV: 点底部 Tab（视频/收藏/历史/资源/设置）
    CV->>CV: selectedTabV2 = index（withAnimation 0.2s）
    alt 视频
        CV->>DV: 呈现（顶部日历入口按钮）
        U->>DV: 点日历入口
        DV->>SEL: showCalendar = true → route = .calendar
        CV->>CAL: fullScreenCover（routeView 包装右上角关闭按钮）
        CAL->>SEL: 关闭 → route = nil
    else 收藏
        CV->>LV: LibraryView(mode: .favorites)
    else 历史
        CV->>LV: LibraryView(mode: .history)
    else 资源
        CV->>PH: PlayerHubView（原样复用）
    else 设置
        CV->>CV: SettingsView()
    end
    U->>CV: 点悬浮搜索按钮
    CV->>SEL: showSearch = true → route = .search
    CV->>SV: fullScreenCover 呈现搜索页
```

### 4.3 空态 / 重试 / 取消时序

```mermaid
sequenceDiagram
    participant U as 用户
    participant MRV as MatchResourcesView
    participant MC as MatchCollector
    participant SM as SourceManager
    participant SET as SourcesView(sheet)
    U->>MRV: 加载中点「取消/返回」
    MRV->>MC: Task.cancel()（返回已收集部分，不抛错）
    MRV->>MRV: onDisappear 再兜底 cancel，dismiss
    U->>MRV: 空态点「用原名重试」
    MRV->>MRV: preferOriginal = true；phase = .loading；旧 Task 先 cancel
    MRV->>MC: collect(preferOriginal: true)（原名候选提到最前）
    MC-->>MRV: 新 MatchCollection
    U->>MRV: 空态点「换源」
    MRV->>SET: sheet 呈现（复用既有 SourcesView）
    SET->>SM: 增改猫源
    MRV->>MRV: sheet dismiss → onChange(sources.count) 自动重跑 collect
```

---

## 5. 性能与超时策略（对应已拍板⑥）

### 5.1 保留 vs 新增

| 维度 | v15 `bridge()` | 本轮 `collectMatches()` | 是否回退 |
| --- | --- | --- | --- |
| 候选标题 | 中文名 → 去噪 → 原名 → 副标题，≤4 | 完全一致（重试时原名提前） | 否 |
| 源池 | `searchable==1` 且非低质（豆瓣/日期/网盘），`prefix(12)` | 一致（`searchPool()` 共用） | 否 |
| 可信源优先 | tier 0 白名单 → tier 1 其他 node → tier 2 其余 | 一致 | 否 |
| 并发 | `concurrencyLimit=6`，`withTaskGroup` 分批 | 一致（批级加 deadline 哨兵） | 否 |
| 打分 | `matchScore` + 白名单 10 + node 3，group 外串行 | 一致 | 否 |
| 命中策略 | `base>=92` 即 `break searchLoop`，只留 best | **改为收集全部合格项**，用三触发提前结束 | 是（有界） |
| 收集上限 | 无（1 条） | 24 条 | 新增 |
| 硬超时 | 无（依赖 `Net.session` 30s/60s） | 15s 总 deadline（批级竞速） | 新增 |
| 取消 | 无 | 页面消失/`onDisappear` 取消，返回部分结果 | 新增 |

### 5.2 提前结束三触发（任一满足即停止后续批次）

| 触发 | 条件 | 目的 |
| --- | --- | --- |
| T1 上限 | `entries.count >= 24` | 控内存与列表长度 |
| T2 硬超时 | `Date() >= start + 15s` | 慢源拖累兜底；不会重现 15 版干转圈 |
| T3 快速充分 | 已完成 ≥ 12 对（前两批，即主标题覆盖至多 12 源）**且** `entries.count >= 8` **且**不同 `groupKey` 数 ≥ 3 | 已能看到多个源的选择时立刻返回，不必跑完副标题轮次 |

> 补充：`preferOriginal=true` 时把原名候选提到最前，T3 的"前两批"仍按新顺序计算。

### 5.3 批级 deadline 实现要点（给工程师，非代码）

1. 每批 `withTaskGroup(of: SearchOutcome?.self)`：每个 `(title,source)` 一个搜索子任务（沿用 `try? await ApiService.search` 容错），另加**一个 timeout 哨兵子任务** `Task.sleep(剩余 deadline)` 后返回 `nil`。
2. `while let outcome = await group.next()` 逐条到达即打分/去重/追加；收到 `nil` 哨兵即 `break` 并 `group.cancelAll()`；T1/T2 同样 `cancelAll()`。
3. 组外串行打分（无共享可变状态，保持 v15 的数据竞争规避）。
4. 退出时无论是否有在途请求，只返回已收集条目（值类型，无野指针回调）。
5. 页面 `.onDisappear` 调 `loadTask?.cancel()`；`collect` 内在每次批次边界与每次追加后 `try Task.checkCancellation()`。

### 5.4 边界量化

- 最坏耗时 ≈ **15s + 单批尾延迟**（批大小 6，在途请求结果丢弃，不串行等待 40s×N）。
- 最坏内存 = 24 条 `MatchEntry` + 单批 6 份 `[VideoItem]`（沿用 v15 并发上限，不叠加）。
- `Net.session` 全局超时（30s/60s）**不改**；deadline 在更上层提前收口。

---

## 6. 零回归清单（逐条说明本轮如何保持）

| # | 既有能力 | 本轮保持方式 | 落点 |
| --- | --- | --- | --- |
| R1 | v14 `NodeRunner` argv `--require`、NODE_OPTIONS 空格路径处理 | `NodeRunner.swift` / `engine-boot.js` 列入基线核验，**不改一行**；新匹配页只经既有 `ApiService.search` 间接触发懒加载 | §2.3 / T05 |
| R2 | v15 并发搜多标题×多源、可信源优先、日志限长/清空 | `collectMatches` 复用同一 `searchPool`/tier/`concurrencyLimit=6`/打分；只加"收集+上限+超时"，不删提速路径；日志限长/清空逻辑不动 | §5.1 / T01 |
| R3 | v12 header 透传（CDN 403→200） | `MatchEntry.item` 是**猫源真实条目**；`DetailView.play`/`PlayResolver`/`PlayerPresenter`/`SecureHLSLoader` 一行不改；`setActive` 在设 `.detail` route **之前**完成 | §4.1 步骤 10 / K-M4 |
| R4 | 首页零 Node（启动不加载引擎） | `DiscoverView` 只加一个"设 route"的日历按钮，不引入 `ApiService`/`NodeCatClient`/`NodeRunner`；`CalendarView` 本身走 B站时间线 + 本地清单 | T04 / K-M6 |
| R5 | Bundle ID `com.catflix.catflix`、显示名 `CatFlix`、版本 2.0(20) | `project.yml` / `Info.plist` 不改；新增 `.swift` 由 XcodeGen `sources` 自动纳入 | §2.3 / T05 |
| R6 | `project.yml` `link:false` + `embed:true` | 不改；framework 仍由 `NodeRunner` 按需 `dlopen` | §2.3 |
| R7 | 崩溃捕获 / 看门狗快照 | `CrashReporter`/`WatchdogSnapshot` 不动；新页面 `onAppear` 用 `AppLogger.setScreen`、`play()` 沿用 `mark(.playTapped)`；加载取消后无残留模态/野指针回调 | K-M5 / K-M11 |
| R8 | 订阅机制 | `Subscription/` 目录整体不触碰，本轮不引入订阅校验分支 | §2.3 |
| R9 | 深色主题 | 所有新 UI 只用 `AppTheme.pageBackground/cardFill/ink/secondary/accent/pink/chipFill`；`SourceChip` 用现有色板派生，不硬编码颜色 | T02 / K-M7 |
| R10 | K6/K7 单一 present 权威、先关再开 | 所有模态切换 `dismiss → 0.45s → 设 route`；播放器继续 UIKit 直 present；禁止新增独立 `sheet/fullScreenCover` 状态（换源 sheet 例外，与 route 互不覆盖） | K-M1/K-M2 |

---

## 7. 待明确事项（Anything UNCLEAR）

> PRD §6 的 6 项已由主理人拍板（见本文档开头映射表），下列为**实现层**仍需拍板的小项；架构师给出建议默认值，工程师可按建议先实现，真机再校准。

| # | 事项 | 架构师建议 | 影响 |
| --- | --- | --- | --- |
| Q1 | 24 条 / 15s / T3 阈值（8 条 + 3 源 + 12 对）是否合适 | 先按此值实现，常量集中在 `MatchCollector`，真机按体感调，不散落硬编码 | 影响等待时长与列表丰富度 |
| Q2 | 「收藏」Tab 是否保留本周观看/类型分布统计 | 建议保留统计卡在两页共用，收藏页隐藏"观看历史"区块，历史页隐藏"收藏/待看"区块 | 影响 `LibraryView` 条件分支 |
| Q3 | 「资源」Tab 页头"播放器"→"资源" | 建议改文案（纯展示），若主理人认为应完全原样则回退这一行 | 影响一处文案 |
| Q4 | `@AppStorage("selectedTab")` 旧索引语义错位（旧 1=日历） | 建议改用新 key `selectedTabV2` 默认 0，避免老用户落到"收藏"页 | 影响首次升级落地页 |
| Q5 | 日历用 route（fullScreenCover）还是 sheet | 建议 route + `ContentView.routeView` 包装右上角关闭按钮（日历原本无 dismiss）；若真机觉得重，改 sheet 只需改 `DiscoverView` 一处 | 影响模态层级 |
| Q6 | `MatchResourcesView` 加载中是否显示"已找到 N 条"滚动更新 | 建议显示，强化"不是卡住"的心智（页内可见进度），但仅更新数字、不逐条动画 | 影响加载态观感 |
| Q7 | 同一影片同不同源出现同名条目 | 按拍板④全保留，组头显示来源名区分；确认无需按片名二次折叠 | 影响列表观感 |

---

# Part B：任务分解

## 8. 依赖包（Required Packages）

**无新增第三方依赖。**

| 依赖 | 类型 | 说明 |
| --- | --- | --- |
| SwiftUI / Foundation | iOS 系统 | UI 与基础类型 |
| Swift Concurrency（`withTaskGroup` / `Task`） | 系统 | 沿用 v15，加 deadline 与取消 |
| `ApiService` / `Net.session` | 工程内 | 搜索链路，不动 |
| NodeMobile.framework（`link:false` / `embed:true`） | 工程内嵌 | 保持按需 `dlopen` |
| XcodeGen | 构建 | `project.yml` 不改，新增文件自动纳入 |

## 9. 任务列表（按依赖顺序，共 5 个）

| 任务 | 名称 | 源文件（🆕新增 / ✏️修改 / 🔍核验不改） | 依赖 | 优先级 |
| --- | --- | --- | --- | --- |
| **T01** | 基础设施与匹配数据层 | 🆕`MatchCollector.swift`；✏️`Models.swift`、✏️`PlayBridgeService.swift`、✏️`Store.swift`；🔍`project.yml`、`Info.plist` | — | P0 |
| **T02** | 匹配资源页 UI | 🆕`MatchResourcesView.swift`、🆕`MatchResourceRow.swift`；✏️`Theme.swift` | T01 | P0 |
| **T03** | Route 与播放入口改造 | ✏️`TmdbDetailView.swift`、✏️`ContentView.swift`（routeView 分支）、✏️`Store.swift`（计算属性收尾） | T01、T02 | P0 |
| **T04** | 底部导航重构 | ✏️`ContentView.swift`（底部 TabBar）、✏️`HomeView.swift`、✏️`LibraryView.swift`、✏️`PlayerHubView.swift` | T03 | P0 |
| **T05** | 零回归核验与静态审查 | 🔍`NodeRunner.swift`、`engine-boot.js`、`DetailView.swift`、`PlayResolver.swift`、`PlayerPresenter.swift`、`SecureHLSLoader.swift`、`Logging/`、`Subscription/`；🆕`docs/qa-report-matchpage-nav.md`（可选） | T01–T04 | P0 |

> 说明：T03 与 T04 都改 `ContentView.swift`，故顺序执行以避免冲突；T01 已含配置基线核验，符合"基础设施先行"。

## 10. 任务详情

### T01 — 基础设施与匹配数据层（P0）
- **要点**：在 `Models.swift` 定义 `MatchEntry`/`MatchCollection`/`LibraryMode`；新建 `MatchCollector` 实现 §3.3 + §5 全部规则；`PlayBridgeService` 抽 `searchPool()` 并新增 `collectMatches()` 门面，**`bridge()` 命中即停逻辑保持不动**；`Store.swift` 加两个 route case 与计算属性；核验 `project.yml`/`Info.plist` 不动。
- **验收（静态）**：`bridge()` diff 仅"抽函数 + 调函数"；`collectMatches` 有 24/15s/T3 三处常量与 `Task.checkCancellation`；去重键与 groupKey 口径一致；新文件能被 XcodeGen 自动纳入。
- **文件**：6 个（新增 1 / 修改 3 / 核验 2）。

### T02 — 匹配资源页 UI（P0）
- **要点**：按 §5.1/§5.3 页内加载与取消；图 3 观感的分组列表 + `SourceChip`；P1 筛选 chip；空态两按钮（用原名重试 / 换源 sheet）；点条目按 §4.1 步骤 9–10 切源进 `.detail`；深色协调、小屏单行。
- **验收（静态）**：`onDisappear` 有 `cancel()`；`play()` 内有 `dismiss → 0.45s → setActive → route=.detail` 顺序；未出现新的 `fullScreenCover`/`sheet` 状态（换源 sheet 除外）；无硬编码颜色。
- **文件**：3 个（新增 2 / 修改 1）。依赖 T01。

### T03 — Route 与播放入口改造（P0）
- **要点**：`TmdbDetailView.play()` 删除桥接调用与转圈，改 `dismiss → 0.45s → route=.matchResources`；`ContentView.routeView` 加 `.matchResources` → `MatchResourcesView`、`.calendar` → 带关闭按钮的包装；`SelectionManager` 计算属性收尾。
- **验收（静态）**：详情页不再出现"正在匹配播放源…"；route id 唯一；所有跳转经 `selection.route`；日历包装有关闭入口。
- **文件**：3 个（均修改）。依赖 T01、T02。

### T04 — 底部导航重构（P0）
- **要点**：移除 `topCapsule` 与 `.padding(.top,74)`；`ZStack(alignment:.bottom)` + `GeometryReader` 读 `safeAreaInsets.bottom`；五 Tab（视频 `play.rectangle` / 收藏 `star` / 历史 `clock` / 资源 `folder` / 设置 `gearshape`）+ 悬浮搜索；`DiscoverView` 顶部日历入口；`LibraryView(mode:)` 拆分；`PlayerHubView` 文案微调。
- **验收（静态）**：五 Tab 单行不换行、选中态清晰；每屏顶部无空洞/遮挡；搜索按钮在 ZStack 层（不随滚动）；首页无 Node 调用；旧 `LibraryView()` 调用点仍编译。
- **文件**：4 个（均修改）。依赖 T03。

### T05 — 零回归核验与静态审查（P0）
- **要点**：对照 §6 逐条 grep/阅读核验，产出 `docs/qa-report-matchpage-nav.md`（可选，交 QA 真机补测）；重点确认 `link:false`、argv `--require`、header 透传、Bundle ID/显示名/版本、日志与订阅、`AppRoute` 单一权威。
- **验收（静态）**：§6 表格十项全部"保持"；无遗漏的新增硬编码配置；diff 聚焦、无大范围重写。
- **文件**：≥8 个（核验 8+ / 可选新增 1）。依赖 T01–T04。

## 11. 任务依赖图

```mermaid
graph TD
    T01[T01 基础设施与匹配数据层 P0] --> T02[T02 匹配资源页 UI P0]
    T01 --> T03[T03 Route 与播放入口 P0]
    T02 --> T03
    T03 --> T04[T04 底部导航重构 P0]
    T01 --> T05[T05 零回归核验 P0]
    T02 --> T05
    T03 --> T05
    T04 --> T05
    style T01 fill:#ffe0e0,stroke:#c00
    style T02 fill:#ffe8d0,stroke:#e60
    style T03 fill:#fff4d0,stroke:#c90
    style T04 fill:#e0f0ff,stroke:#06c
    style T05 fill:#e8ffe8,stroke:#0a0
```

> 关键路径：T01 → T02 → T03 → T04 → T05。T05 虽在末位，但 §6 的核验动作应随每个任务同步自审，T05 只做汇总确认。

---

## 12. 共享知识（Shared Knowledge，跨文件约定）

| # | 约定 |
| --- | --- |
| K-M1 | **单一 route 权威**：所有模态（detail / tmdbDetail / search / player / matchResources / calendar）只由 `SelectionManager.route` 驱动；禁止新增独立 `sheet/fullScreenCover` 状态。唯一例外："换源"用 `SourcesView` sheet（与 route 不互相覆盖）。 |
| K-M2 | **先关再开（K6/K7）**：任何"模态 → 下一模态/播放"都 `presentationMode.dismiss()` → `DispatchQueue.main.asyncAfter 0.45s` → 设新 route；播放器仍 `PlayerPresenter` UIKit 直 present。 |
| K-M3 | **真实条目原则**：`MatchEntry.item` 必须是猫源真实 `VideoItem`；禁止把 TMDB 映射出的 `VideoItem` 传给 `DetailView`/`PlayerPresenter`。 |
| K-M4 | **header 透传不可回退**：`DetailView.play`、`PlayResolver`、`PlayerPresenter`、`SecureHLSLoader` 一行不改；`setActive(entry.source.key)` 必须在设置 `.detail` route **之前**完成。 |
| K-M5 | **日志/看门狗**：新页面 `onAppear` 调 `AppLogger.shared.setScreen(...)` + `log(.info, ...)`；点播放沿用 `WatchdogSnapshot.shared.mark(.playTapped, ...)`；只调用既有 API，不新增级别、不改限长/清空/脱敏。 |
| K-M6 | **Node 懒加载**：首页与日历入口禁止任何 `ApiService.fetchList`/`NodeCatClient`/`NodeRunner.ensureStarted`；Node 只在匹配页收集时经 `ApiService.search` 按需触发。 |
| K-M7 | **主题**：新 UI 只用 `AppTheme` 色板与既有 `SoftCard`/`SectionHeader`/`EmptyStateView`/`InfoTag`；不硬编码 `UIColor`/`Color`；深色下 chip 与文字对比清晰。 |
| K-M8 | **iOS 15 / Swift 5.9 边界**：沿用 `presentationMode`（与既有代码一致），禁 `NavigationStack`/iOS 16+ API；`@AppStorage` key 用 `selectedTabV2`（Q4 建议）。 |
| K-M9 | **配置身份**：`PRODUCT_NAME` 恒为 `CatFlix`；Bundle ID 只在 `project.yml`（本轮不改）；`link:false`、`CFBundleDisplayName=CatFlix`、版本 `2.0(20)` 不动。 |
| K-M10 | **去重与标签口径**：去重键 `source.key::vod_id`；`groupKey=source.key`；`sourceLabel` = `source.name` 去 `|`/`:`/空白后前 8 字（如 `玩偶\|4K → 玩偶4K`）。 |
| K-M11 | **取消与延迟块**：加载中返回先 `loadTask?.cancel()` 再 dismiss；延迟块只捕获 `SelectionManager`/`SourceManager` 等环境对象引用，不捕获 `View` 的 `@State` 大对象；无野指针式回调。 |
| K-M12 | **静态审查友好**：改动聚焦、diff 可读；常量集中（`MatchCollector` 顶部），禁止散落硬编码；不重写既有稳定链路。 |
