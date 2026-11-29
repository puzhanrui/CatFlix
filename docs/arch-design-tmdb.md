# CatFlix 增量（TMDB 版）— 系统架构设计与任务分解

| 项目 | 内容 |
| --- | --- |
| 文档类型 | 系统架构设计 + 任务分解（架构师交付） |
| 上游输入 | `docs/prd-increment-tmdb.md`（许清楚） |
| 目标工程 | 现有 CatFlix（SwiftUI + XcodeGen + 内嵌 NodeMobile.framework v18.20.4） |
| 主理人 | 齐活林 |
| 架构师 | 高见远（Gao） |
| 目标平台 | iOS 15.0+（真机 15.3 / TrollStore 无签名），Swift 5.9 |
| 最高约束 | **稳定性第一**：启动期零崩溃，浏览零崩溃，播放链路不回退 |

---

## 1. 实现方案（Implementation Approach）

### 1.1 核心挑战与对策

| # | 挑战 | 对策 | 优先级 |
| --- | --- | --- | --- |
| C1 | v10 及以前闪退（最高） | 把首页数据源从猫源切到 TMDB，达成**启动期零 Node 触发**；保留 dlopen/link:false 加固 | P0 |
| C2 | TMDB 官方域名不通、仅代理可用 | `TmdbConfig` 集中可覆盖地址；`TmdbService` 统一走现有 `Net.session`（trust-all） | P0 |
| C3 | 图片代理单点 + 弱网 | 双图片域名回退 + `AsyncImage`/`CachedImage` 占位，失败不阻塞列表 | P0 |
| C4 | TMDB 条目 → 猫源 id 空间不同 | 桥接层按标题多轮搜索猫源，命中后复用既有 `DetailView → PlayerPresenter` 链路 | P0 |
| C5 | SwiftUI / UIKit present 冲突（历史崩点） | **单一 present 权威**：模态统一走 `SelectionManager.route`；播放器继续 UIKit 直 present | P0 |
| C6 | iOS 15.3 API 边界 | 仅用 iOS 15 API（`TabView`/`LazyVGrid`/`AsyncImage`），禁用 `NavigationStack`/`PresentationDetent` 等 | P0 |
| C7 | 新旧版本共存 | 新 Bundle ID + 小写显示名，`PRODUCT_NAME` 保持不变以免破坏构建脚本 | P0 |

### 1.2 框架选型

| 层 | 选型 | 理由 |
| --- | --- | --- |
| UI | SwiftUI（iOS 15 原生组件） | 沿用现有工程，零新增依赖；保持现有视觉风格 |
| 网络 | 现有 `Net.session`（trust-all URLSession） | 已验证可用，兼容代理证书；TMDB 直接复用 |
| 图片 | `AsyncImage` + 现有 `CachedImage` | 系统原生、异步、占位，无第三方 |
| 数据 | `Codable` + 宽容解码（沿用 `flexString` 模式） | 代理返回字段可能不稳，避免整页解析失败 |
| 播放 | 现有 `ApiService` + `NodeCatClient` + `PlayerPresenter` | 链路不改，仅新增桥接入口 |
| Node | NodeMobile.framework（dlopen 按需） | 用户要求不引入 MiraPlay 源码，保留猫源播放 |
| 配置 | `TmdbConfig`（单例 + UserDefaults 覆盖） | 代理失效可运行时替换，apikey 不散落 |

### 1.3 架构模式

- **MVVM 轻量版**：`Service`（无状态单例网络层）→ `View`（`@State` 驱动）→ `Model`（值类型 Codable）。不引入 Combine/第三方状态框架。
- **单一导航权威**：`SelectionManager.route`（`AppRoute` 枚举）是唯一的模态来源，所有跨页跳转收敛于此，避免多套 `sheet`/`fullScreenCover` 互撞。
- **桥接隔离**：TMDB 世界（`Tmdb*`）与猫源世界（`VideoItem`/`ApiService`）通过 `PlayBridgeService` 单向转换，边界清晰，互不影响稳定性。

---

## 2. 闪退根因分析（Root Cause，最高优先级）

### 2.1 结论摘要

> **最可能根因：首页 `DiscoverView` 在启动阶段就间接触发了 Node 引擎冷启动。** 冷启动加载 6.6MB 猫源 `index.js`（内含 Fastify + pino + undici + ajv + `worker_threads`），在 iOS 15.3 + TrollStore 环境下触发 **Jetsam 内存强杀** 或 **worker_threads 在自定义 V8 线程上崩溃**，且两者均不产生标准崩溃日志 → 表现为"打开一两秒闪退 / 首启必崩"。

### 2.2 隐藏触发链（关键证据）

现有 `SourceManager.load()` 已刻意**不在启动阶段拉起 Node**（注释明确，只读 `sites.json`）。但真正的触发点在首页：

| 步骤 | 代码位置 | 行为 |
| --- | --- | --- |
| 1 | `CatFlixApp` → `ContentView` 默认 tab=0 | 启动即进入 `DiscoverView` |
| 2 | `HomeView.swift:31-33` `.onAppear { if heroItems.isEmpty { Task { await load() } } }` | 首页出现即加载数据 |
| 3 | `HomeView.swift:249-261` `guard let source = sourceManager.active` → `ApiService.fetchList` | `active` 默认是 node 源（`SourceManager.defaultNodeKey` 选 `nodejs_*`） |
| 4 | `ApiService.swift:8-15` `if source.isNodeSource → NodeCatClient.shared.home()` | 分流到 Node 猫源 |
| 5 | `NodeCatClient.swift:112-116` `call() → ensureStarted()` | 触发 Node 启动 |
| 6 | `NodeRunner.swift:103-195` `deployRuntime` + `dlopen` + `node_start(argv[1]=index.js)` + `waitReady` 60s | **加载 6.6MB 猫源，占内存峰值** |

**结论**：PRD 期望的"启动期零 Node 触发"在当前代码中**并未实现**——首页一加载就启动 Node。这正是 v10"打开即闪退"的最合理路径。

### 2.3 候选根因排序

| 排名 | 根因 | 触发条件 | 证据 | 本版规避 |
| --- | --- | --- | --- | --- |
| 1 | **Jetsam 内存强杀** | 启动期/首播加载 6.6MB `index.js` + V8 heap + Fastify，峰值内存超 App 限额 | `NodeRunner` 注释、index.js 6.64MB、`engine-boot.js` 防巨型字符串注释 | 启动期零 Node；Node 仅点播放时启动 |
| 2 | **worker_threads 崩溃** | 猫源 pino transport 执行 `new Worker()` | index.js 内 `require("worker_threads")` 的 `Worker`/`isMainThread`/`MessageChannel`；`NodeRunner` 注释记载 v6-v8 因此崩 | P1 加固：`engine-boot.js` 屏蔽 Worker 构造；P0 靠"启动期零 Node + 仅播放触发"降低触发面 |
| 3 | **present 冲突** | SwiftUI `fullScreenCover`/`sheet` 与 UIKit `present` 叠加 | `ContentView:28` fullScreenCover、`HomeView:34` sheet；历史崩点注释（`PlayerPresenter`/`CatalogView`） | 单一 route 权威 + 播放器 UIKit 直 present + 关闭后再进详情 |
| 4 | **NODE_OPTIONS 指向失效** | 预加载脚本缺失 | `NodeRunner:153-162` 已做 `unsetenv` 兜底 | 现状已规避，保持 |

### 2.4 现状已做对、必须保留的加固

| 加固项 | 位置 | 作用 |
| --- | --- | --- |
| `link: false` + `embed: true` | `project.yml:40-45` | 避免 dyld 阶段加载 framework 导致签名校验闪退 |
| `dlopen` + `dlsym(node_start)` + 失败 fail-soft | `NodeRunner.swift:121-136` | framework 出问题只影响猫源，App 仍可打开 |
| Node 在后台线程 + 8MB stack | `NodeRunner.swift:117,188-190` | 不阻塞主线程、事件循环不被 stack 限制打断 |
| 不设 `--max-old-space-size=128` | `NodeRunner.swift:146-148` | 避免猫源加载即 OOM |
| `engine-boot.js` 输出限流 + `toJSON` 摘要 | `engine-boot.js` 全文 | 阻止 AxiosError/Pino 序列化巨型对象触发 Jetsam |
| `stdout/stderr` 重定向到沙盒文件 | `NodeRunner.swift:166-175` | fd 1/2 日志有界，可导出诊断 |
| 单一 route + UIKit 直 present + 延迟进详情 | `Store.swift:137`、`PlayerPresenter`、`CatalogView:206-215` | 规避 present 冲突 |

### 2.5 本版稳定性设计原则（清单，工程师必须逐条落实）

- **P-01** 启动期零 Node：`CatFlixApp` 启动 → 首页渲染全链路只用 `TmdbService`（`Net.session` HTTP），不得出现任何 `ApiService.fetchList`/`NodeCatClient`/`NodeRunner.ensureStarted` 调用。
- **P-02** Node 懒加载：仅在用户显式点"播放"且桥接命中猫源后启动；framework 加载失败 fail-soft，给中文提示，不崩、不白屏。
- **P-03** 保留全部 2.4 节加固项，不得回退；`project.yml` 的 `link:false` 不得改为 `true`。
- **P-04** 单一 present 权威：详情/搜索/播放统一由 `SelectionManager.route` 驱动；播放器继续 `PlayerPresenter` UIKit 直 present；同一时刻禁止 SwiftUI 模态与 UIKit present 叠加。
- **P-05** 先关再开：从任何模态页进入下一模态/播放前，先 `dismiss` 当前页并等待转场结束（沿用 `DispatchQueue.main.asyncAfter 0.45s` 模式）。
- **P-06** 所有网络请求设 timeout；失败/超时/解析异常一律降级为占位 + 重试，禁止空白页；解码全程宽容字段，禁止强制解包。
- **P-07** 列表用 `LazyVGrid`/`ScrollView` + 图片异步缓存，快速滚动不解码大图；图片有占位与失败态。
- **P-08** iOS 15 API 边界 + Swift 5.9；新增代码不得引入 iOS 16+ 符号。
- **P-09** 配置集中：apikey/baseURL/图片域名只在 `TmdbConfig` 定义，可 UserDefaults 覆盖，禁止散落硬编码。

---

## 3. 文件列表（File List）

> 路径相对工程根 `CatFlix/`。**新增 6 个、修改 10 个、文档 3 个**。

### 3.1 新增文件

| 文件 | 职责 | 关联任务 |
| --- | --- | --- |
| `CatFlix/TmdbConfig.swift` | 集中配置：apiKey / apiBase / imageBase / 备用域名 / language / UserDefaults 覆盖键 | T01 |
| `CatFlix/TmdbModels.swift` | TMDB 数据模型：条目/详情/演职员/类型 + 宽容解码 + `→ VideoItem` 映射 | T01 |
| `CatFlix/TmdbService.swift` | TMDB 网络层：栏目/详情/搜索接口 + 图片 URL 构造 + 失败降级（`Net.session`） | T02 |
| `CatFlix/TmdbImage.swift` | 图片 URL 构造与双域名回退、占位视图（`backdropURL`/`posterURL`/`TmdbPoster`） | T02 |
| `CatFlix/TmdbDetailView.swift` | TMDB 详情页：背景/海报/评分/简介/类型/演职员 + 播放/追剧按钮 | T03 |
| `CatFlix/PlayBridgeService.swift` | TMDB → 猫源桥接：标题多轮匹配、跨源搜索、命中返回 `VideoItem` | T04 |

### 3.2 修改文件

| 文件 | 改动要点 | 关联任务 |
| --- | --- | --- |
| `project.yml` | `PRODUCT_BUNDLE_IDENTIFIER` → `com.catflix.catflix`；`PRODUCT_NAME` 保持 `CatFlix` | T01 |
| `CatFlix/Info.plist` | `CFBundleDisplayName` → `catflix`；版本号建议 bump（待确认） | T01 |
| `CatFlix/HomeView.swift` | `DiscoverView` 数据源改为 TMDB 栏目 + 轮播；移除启动期 `ApiService.fetchList` | T03 |
| `CatFlix/SearchView.swift` | 搜索源改为 `TmdbService.search`（P1 保留猫源搜索为兜底可选） | T03 |
| `CatFlix/Theme.swift` | `PosterCard` / `InfoTag` 增评分角标与 TMDB 适配重载 | T03 |
| `CatFlix/DetailView.swift` | 增加"桥接命中/未命中"提示入口；播放前 present 收敛校验 | T04 |
| `CatFlix/Store.swift` | `AppRoute` 增加 `.tmdbDetail(TmdbMedia)`；`LibraryEntry` 增 TMDB 元数据可选字段 | T04 |
| `CatFlix/ContentView.swift` | `routeView` 支持 `.tmdbDetail`；保持单一 route + present 收敛加固 | T04 |
| `CatFlix/CalendarView.swift` | 「我在追的」TMDB 元数据补全 + 日历"已追"标识（P1） | T05 |
| `CatFlix/NodeRunner.swift` | 启动诊断增强；可选 Worker 防护注入点（P1） | T05 |
| `CatFlix/nodejs-project/engine-boot.js` | 可选：屏蔽 `worker_threads.Worker` 构造（P1，需真机验证） | T05 |

### 3.3 文档

| 文件 | 说明 |
| --- | --- |
| `docs/arch-design-tmdb.md` | 本文档（主交付） |
| `docs/class-diagram.mermaid` | 类图（本文第 5 节导出） |
| `docs/sequence-diagram.mermaid` | 时序图（本文第 6 节导出） |

---

## 4. 数据结构与接口（Data Structures & Interfaces）

### 4.1 类图（Mermaid classDiagram）

```mermaid
classDiagram
    class TmdbConfig {
        +String apiKey
        +String apiBase
        +String imageBase
        +String imageFallbackBase
        +String language
        +static shared
        +String resolvedAPIBase()$
        +String resolvedImageBase()$
        +setOverride(key, value)$
    }

    class TmdbMedia {
        +Int id
        +String mediaType
        +String title
        +String originalTitle
        +String overview
        +String posterPath
        +String backdropPath
        +Double voteAverage
        +Int voteCount
        +String releaseDate
        +[Int] genreIds
        +Bool isMovie()
        +String displayName()
        +String year()
    }

    class TmdbDetail {
        +TmdbMedia base
        +[TmdbGenre] genres
        +Int runtime
        +Int numberOfSeasons
        +Int numberOfEpisodes
        +String status
        +[TmdbCredit] credits
    }

    class TmdbCredit {
        +Int id
        +String name
        +String character
        +String job
        +String profilePath
        +Int order
    }

    class TmdbGenre {
        +Int id
        +String name
    }

    class TmdbService {
        +static shared
        -URLSession session
        +fetchNowPlaying(page) async TmdbMedia
        +fetchPopularMovies(page) async TmdbMedia
        +fetchPopularTV(page) async TmdbMedia
        +fetchTopRated(page) async TmdbMedia
        +fetchDetail(media) async TmdbDetail
        +search(query) async TmdbMedia
        +posterURL(path, size) URL
        +backdropURL(path, size) URL
        -request(path, query) async Data
    }

    class TmdbImage {
        +posterURL(path, size)$ URL
        +backdropURL(path, size)$ URL
        +TmdbPoster(view)$
    }

    class PlayBridgeService {
        +static shared
        +bridge(media, sources, onlyActive) async BridgeResult
        -candidateTitles(media) String
        -matchScore(title, candidate) Int
    }

    class BridgeResult {
        +VideoItem item
        +MaoSource source
        +Bool matched
        +String hint
    }

    class VideoItem {
        +String vod_id
        +String vod_name
        +String vod_pic
        +String vod_remarks
        +String type_name
        +String vod_year
    }

    class ApiService {
        +search(source, keyword, page) async VideoItem$
        +fetchList(source, typeId, page) async$
        +resolvePlayGroups(source, id) async$
    }

    class NodeRunner {
        +static shared
        +ensureStarted() async Bool
        +diagnosticLog() String
    }

    class SelectionManager {
        +AppRoute route
        +selectedItem
        +showSearch
        +playback
    }

    class LibraryStore {
        +[LibraryEntry] favorites
        +[LibraryEntry] watchlist
        +[HistoryEntry] history
        +toggleFavorite(item, sourceKey)
        +toggleWatchlist(item, sourceKey)
    }

    TmdbDetail "1" *-- "n" TmdbCredit
    TmdbDetail "1" *-- "n" TmdbGenre
    TmdbDetail --> TmdbMedia : wraps
    TmdbService ..> TmdbConfig : reads
    TmdbService ..> TmdbMedia : decodes
    TmdbService ..> TmdbDetail : decodes
    TmdbImage ..> TmdbConfig : reads
    PlayBridgeService ..> TmdbDetail : input
    PlayBridgeService ..> ApiService : search via
    PlayBridgeService --> BridgeResult : returns
    BridgeResult --> VideoItem : contains
    ApiService ..> NodeRunner : lazy start on play
    SelectionManager --> ContentView : drives route
    LibraryStore --> VideoItem : stores
    TmdbMedia ..> VideoItem : mapped to (display only)
```

### 4.2 关键接口定义（语义，不含实现）

| 类/枚举 | 接口 | 语义与约定 |
| --- | --- | --- |
| `TmdbConfig` | `apiKey` / `apiBase` / `imageBase` / `imageFallbackBase` | 默认写死 PRD 给定值；`UserDefaults` 同名键可覆盖；读时优先覆盖值 |
| `TmdbService` | `fetchNowPlaying/PopularMovies/PopularTV/TopRated(page)` | GET `{apiBase}/movie\|tv/{endpoint}?api_key=&language=zh-CN&page=`；失败抛 `TmdbError` |
| `TmdbService` | `fetchDetail(media)` | GET `/{movie\|tv}/{id}?append_to_response=credits`；无网络时返回缓存/占位 |
| `TmdbService` | `search(query)` | GET `/search/multi?query=&language=zh-CN`；过滤非 movie/tv |
| `TmdbService` | `posterURL/backdropURL` | `{imageBase}/{size}{path}`，`path` 为空返回 nil 由占位兜底 |
| `PlayBridgeService` | `bridge(media, sources, onlyActive)` | 见 §6.2 匹配策略；返回 `BridgeResult` |
| `AppRoute`（扩展） | `.tmdbDetail(TmdbMedia)` | 新增枚举 case；`id` 用 `tmdb-\(mediaType)-\(id)` 保证唯一 |
| `LibraryEntry`（扩展） | `tmdbId: Int?` / `tmdbMediaType: String?` | 可选字段，向后兼容旧 `UserDefaults` 数据（新 Bundle ID 本就独立沙盒） |

### 4.3 模型映射规则

| TMDB 字段 | 映射目标（`VideoItem`，仅用于海报墙展示） | 说明 |
| --- | --- | --- |
| `title`/`name` | `vod_name` | 中文优先（`TmdbConfig.language=zh-CN`） |
| `poster_path` | `vod_pic` | 拼完整图片 URL |
| `vote_average` | `vod_remarks` | 形如 `★ 8.7`，作为卡片角标 |
| `release_date`/`first_air_date` | `vod_year` | 截取前 4 位 |
| `genre_ids` → `genres` | `type_name` | 详情接口取类型名，列表可用占位 |

> **注意**：映射出的 `VideoItem` 只用于 UI 展示，**禁止**直接传入猫源 `DetailView`/`ApiService`；进入播放必须经 `PlayBridgeService` 换成真实猫源条目。

---

## 5. 程序调用流程（Program Call Flow）

### 5.1 启动 → TMDB 首页（零 Node）

```mermaid
sequenceDiagram
    participant App as CatFlixApp
    participant CV as ContentView
    participant DV as DiscoverView
    participant TS as TmdbService
    participant TI as TmdbImage
    participant Net as Net.session
    Note over App,Net: 启动期全程不调用 ApiService / NodeRunner
    App->>CV: 渲染（tab=0）
    CV->>DV: onAppear
    DV->>TS: fetchNowPlaying / PopularMovies / PopularTV / TopRated (并发)
    TS->>Net: GET apiBase/... ?api_key&language=zh-CN
    Net-->>TS: Data
    TS-->>DV: [TmdbMedia]（失败则抛 TmdbError）
    DV->>TI: posterURL/backdropURL 构造
    TI-->>DV: URL（双域名回退）
    DV->>DV: 渲染轮播 + 海报墙 / 失败占位 + 重试
```

### 5.2 TMDB 详情 → 猫源播放桥接（核心链路）

```mermaid
sequenceDiagram
    participant U as 用户
    participant DV as DiscoverView
    participant TD as TmdbDetailView
    participant CB as ContentView(route)
    participant PB as PlayBridgeService
    participant TS as TmdbService
    participant AS as ApiService
    participant NR as NodeRunner
    participant PV as PlayerPresenter
    U->>DV: 点击海报条目
    DV->>CB: selection.route = .tmdbDetail(media)
    CB->>TD: fullScreenCover 呈现详情
    TD->>TS: fetchDetail(media) 补全评分/简介/演职员
    TS-->>TD: TmdbDetail
    U->>TD: 点「播放」
    TD->>PB: bridge(media, sources, onlyActive=false)
    PB->>PB: candidateTitles: 中文名→原名→去后缀别名
    loop 每个候选标题 × 每个启用源
        PB->>AS: search(source, keyword)
        AS->>NR: （若 node 源）ensureStarted → 懒加载 Node
        NR-->>AS: ready / fail-soft
        AS-->>PB: [VideoItem]
    end
    alt 命中
        PB-->>TD: BridgeResult(matched=true, item, source)
        TD->>CB: dismiss 详情 → 设 active source → selection.selectedItem = item
        CB->>PV: DetailView 点集数 → present(url)
        PV->>PV: UIKit 直 present（转场冲突重试）
    else 未命中
        PB-->>TD: BridgeResult(matched=false, hint)
        TD->>U: 中文提示「未找到可用播放源」+ 原名重试/返回
    end
```

### 5.3 追剧日历（与播放解耦）

```mermaid
sequenceDiagram
    participant U as 用户
    participant Cal as CalendarView
    participant CS as CalendarService
    participant LS as LibraryStore
    participant TS as TmdbService
    U->>Cal: 进入日历 tab
    Cal->>CS: fetch() B站时间线
    CS-->>Cal: [CalDay]
    Cal->>LS: 读取 watchlist + favorites
    LS-->>Cal: [LibraryEntry]
    Cal->>TS: （P1）按 tmdbId 补全海报/评分，失败跳过
    TS-->>Cal: 元数据 / 占位
    Cal->>Cal: 标题匹配 → 标注「已追」；失败态可重试
```

---

## 6. 关键设计细节

### 6.1 TMDB 首页栏目映射

| 栏目（PRD F03） | TMDB 端点 | 展示 |
| --- | --- | --- |
| 正在热映 | `movie/now_playing` | 横向海报墙 + 轮播取前 6 条 backdrop |
| 热门电影 | `movie/popular` | 横向海报墙 |
| 热门剧集 | `tv/popular` | 横向海报墙 |
| 高分榜/趋势 | `movie/top_rated`（可切 `trending/all/week`） | 横向海报墙，评分角标突出 |

- 轮播：`TabView` + `PageTabViewStyle`（保留现有实现），数据源改为 TMDB `backdrop_path` 拼完整 URL。
- "更多"按钮：P1 可指向分类网格页；P0 可暂隐藏，避免遗留猫源 `CatalogView` 触发 Node。
- 降级：任一栏目失败只隐藏该栏目 + 显示重试，不影响其他栏目（逐栏目独立 `@State`）。

### 6.2 标题匹配策略（PlayBridgeService）

| 轮次 | 候选标题来源 | 匹配规则 |
| --- | --- | --- |
| 1 | `displayName()`（中文名） | 完全相等 > 包含 |
| 2 | 中文名去噪：去「第X季/Season X/（年份）/空格标点」 | 包含 |
| 3 | `originalTitle`（原名/英文） | 完全相等 > 包含 |
| 4 | 别名/副标题（若有） | 包含 |

- 跨源：默认遍历所有 `searchable=1` 且名称不含「豆瓣/日期/网盘」的源；`onlyActive=true` 时仅当前源（设置页开关，P1）。
- 命中选择：`matchScore` 排序，完全匹配优先；优先 `isNodeSource` 中实测可出 m3u8 的站（`defaultNodeKey` 同款白名单）。
- 未命中：`BridgeResult(matched=false, hint="《xxx》在当前猫源里没搜到，可尝试原名重试或换源")`，禁止空白。

### 6.3 改名与 Bundle ID（具体值）

| 位置 | 字段 | 现状 | 目标值 | 说明 |
| --- | --- | --- | --- | --- |
| `project.yml` | `PRODUCT_BUNDLE_IDENTIFIER` | `com.catflix.app` | **`com.catflix.catflix`** | 新 Bundle ID，与旧版共存（PRD 建议值，待主理人确认） |
| `project.yml` | `PRODUCT_NAME` | `CatFlix` | **保持 `CatFlix`** | ⚠️ 不改！scheme / archive / `.app` / `.ipa` 名与构建脚本均依赖它 |
| `project.yml` | `options.bundleIdPrefix` | `com.catflix` | 保持 | 被显式 `PRODUCT_BUNDLE_IDENTIFIER` 覆盖，无需改 |
| `Info.plist` | `CFBundleDisplayName` | `RexCat` | **`catflix`**（小写） | 桌面显示名 |
| `Info.plist` | `CFBundleName` | `$(PRODUCT_NAME)` | 保持 | 内部 bundle 名，避免产物名变化 |
| `Info.plist` | `CFBundleIdentifier` | `$(PRODUCT_BUNDLE_IDENTIFIER)` | 保持变量引用 | 只需改 `project.yml` 一处即两处一致 |
| `Info.plist` | `CFBundleShortVersionString` | `1.4` | 建议 `2.0`（待确认） | 标识大版本切换 |
| `Info.plist` | `CFBundleVersion` | `14` | 建议 `20`（待确认） | 构建号 |
| `.github/workflows/build-ipa.yml` | 全部 | — | **不改** | 产物名 `CatFlix.ipa`、scheme `CatFlix` 因 `PRODUCT_NAME` 未变而保持有效 |

> ✅ 构建一致性：`CFBundleIdentifier = $(PRODUCT_BUNDLE_IDENTIFIER)` 从 `project.yml` 注入，因此 Bundle ID 只改一处；`PRODUCT_NAME` 不动保证 `xcodebuild -scheme CatFlix` 与 `CatFlix.ipa` 产物名不变，远端构建无需调整。

### 6.4 apikey 与配置管理

| 键 | 默认值 | UserDefaults 覆盖键 | 用途 |
| --- | --- | --- | --- |
| apiKey | `7507cde1025c02b8cf583894e7b30cc4` | `catflix_tmdb_apikey` | 请求鉴权 |
| apiBase | `https://api.tmdb.org/3` | `catflix_tmdb_apibase` | API 代理（失效可换） |
| imageBase | `https://images.tmdb.org/t/p` | `catflix_tmdb_imagebase` | 主图片代理 |
| imageFallback | `https://image.tmdb.org/t/p` | `catflix_tmdb_imagefallback` | 备用图片域名 |
| language | `zh-CN` | 固定 | 中文返回 |

- 读取优先级：`UserDefaults` 覆盖值 > 默认值。`SettingsView` 可加"接口配置"入口（P1）便于代理失效时替换。
- apikey 只在 `TmdbConfig` 出现一次，其他文件不得硬编码。

### 6.5 追剧日历增强（P1，S03/S04）

- 数据源保留 B站时间线（`CalendarService` 不动），确保不与播放链路耦合。
- "我在追的"以 `LibraryStore.watchlist + favorites` 本地清单为主；给 `LibraryEntry` 加可选 `tmdbId`/`tmdbMediaType`，由 `TmdbService` 异步补全标题/海报/评分，补全失败沿用已有猫源图。
- 日历条目按标题匹配本地清单，命中显示「已追」角标；空态/失败态提供重试。
- 明确不做 TMDB watchlist（账号授权），与 PRD 待确认问题 2 的默认建议一致。

---

## 7. 任务分解（Task Decomposition）

### 7.1 依赖包（Required Packages）

**无新增第三方依赖。** 全部使用系统框架与工程内嵌组件：

| 依赖 | 类型 | 说明 |
| --- | --- | --- |
| SwiftUI / Foundation | iOS 系统 | UI 与网络基础 |
| `Net.session` | 工程内 | trust-all URLSession，TMDB 复用 |
| NodeMobile.framework (v18.20.4) | 工程内嵌 | 保留，仅播放时按需加载 |
| XcodeGen / GitHub Actions | 构建工具 | 现状不变 |

### 7.2 任务列表（按依赖顺序）

| 任务 | 名称 | 源文件（新增🆕/修改✏️） | 依赖 | 优先级 |
| --- | --- | --- | --- | --- |
| **T01** | 配置与身份基础设施 | 🆕`TmdbConfig.swift`、🆕`TmdbModels.swift`、✏️`project.yml`、✏️`Info.plist` | — | P0 |
| **T02** | TMDB 数据层 | 🆕`TmdbService.swift`、🆕`TmdbImage.swift`（含映射扩展） | T01 | P0 |
| **T03** | TMDB 首页 / 详情 / 搜索 UI | ✏️`HomeView.swift`、🆕`TmdbDetailView.swift`、✏️`SearchView.swift`、✏️`Theme.swift` | T02 | P0 |
| **T04** | 播放桥接与导航收敛 | 🆕`PlayBridgeService.swift`、✏️`Store.swift`、✏️`ContentView.swift`、✏️`DetailView.swift` | T02, T03 | P0 |
| **T05** | 稳定性加固 + 日历增强 | ✏️`CalendarView.swift`、✏️`NodeRunner.swift`、✏️`engine-boot.js` | T01 | P1 |

### 7.3 任务详情

#### T01 — 配置与身份基础设施（P0）
- **要点**：建立 `TmdbConfig`（配置集中 + 覆盖）、`TmdbModels`（宽容解码 + `→VideoItem` 映射）；完成改名与 Bundle ID（§6.3），`PRODUCT_NAME` 不动。
- **验收**：`xcodegen generate` + `xcodebuild` 通过；产物 `CatFlix.ipa` 可安装；桌面显示 `catflix`；与旧版共存。
- **文件**：4 个（新增 2 / 修改 2）。

#### T02 — TMDB 数据层（P0）
- **要点**：`TmdbService` 封装 4 栏目 + 详情 + 搜索，全部走 `Net.session`；`TmdbImage` 图片 URL 与双域名回退；失败抛 `TmdbError` 不崩。
- **验收**：代理可用时各栏目返回中文数据；图片双域名可回退；超时/坏数据不崩溃。
- **文件**：2 个新增（映射扩展并入 `TmdbModels.swift` 或 `TmdbImage.swift`，由工程师就近放置）。
- **依赖**：T01。

#### T03 — TMDB 首页 / 详情 / 搜索 UI（P0）
- **要点**：`DiscoverView` 数据源切 TMDB（启动期不再调 `ApiService`）；轮播 + 4 栏目 + 逐栏目降级；新增 `TmdbDetailView`；`SearchView` 切 TMDB 搜索（P1）；复用现有 `BackdropImage`/`PosterCard`/`InfoTag`/`EmptyStateView`，加评分角标。
- **验收**：冷启动首页全 TMDB、无 Node；快速滚动不崩；点条目进 TMDB 详情；失败有占位+重试。
- **文件**：4 个（新增 1 / 修改 3）。
- **依赖**：T02。

#### T04 — 播放桥接与导航收敛（P0）
- **要点**：`PlayBridgeService` 标题多轮匹配 + 跨源搜索；`AppRoute` 加 `.tmdbDetail`；`ContentView` 单一 route + present 收敛；`DetailView` 桥接提示；命中走既有 `token → /play → m3u8 → PlayerPresenter`，未命中中文提示。
- **验收**：中/英文标题均能命中；搜不到有中文提示不白屏；不出现 present 冲突闪退。
- **文件**：4 个（新增 1 / 修改 3）。
- **依赖**：T02, T03。

#### T05 — 稳定性加固 + 日历增强（P1）
- **要点**：日历"已追"标识 + TMDB 元数据补全（失败跳过）；`NodeRunner` 诊断增强；可选 `engine-boot.js` 屏蔽 `worker_threads.Worker`（**必须真机 A/B 验证，不通过则回退**）。
- **验收**：日历加载/失败态正常；播放链路不回退；加固项不引入新崩溃。
- **文件**：3 个（均修改）。
- **依赖**：T01（可与 T02–T04 并行开发）。

> 任务粒度说明：T02 仅 2 个新增文件，映射扩展就近并入 T01 的 `TmdbModels.swift`，故 T02 实际改动文件数 ≥3（含 `TmdbModels.swift` 补映射）。其余任务均 ≥3 文件。

### 7.4 任务依赖图

```mermaid
graph TD
    T01[T01 配置与身份基础设施 P0] --> T02[T02 TMDB 数据层 P0]
    T01 --> T05[T05 稳定性加固+日历 P1]
    T02 --> T03[T03 TMDB 首页/详情/搜索 UI P0]
    T02 --> T04[T04 播放桥接与导航收敛 P0]
    T03 --> T04
    style T01 fill:#ffe0e0,stroke:#c00
    style T02 fill:#ffe8d0,stroke:#e60
    style T03 fill:#fff4d0,stroke:#c90
    style T04 fill:#e0f0ff,stroke:#06c
    style T05 fill:#e8ffe8,stroke:#0a0
```

> 关键路径：T01 → T02 → T03 → T04。T05 仅依赖 T01，可并行，不阻塞 P0 主线。

---

## 8. 共享知识（Shared Knowledge，跨文件约定）

| # | 约定 |
| --- | --- |
| K1 | 所有 TMDB 网络请求走 `Net.session`，禁止 `URLSession.shared`（证书链问题）。 |
| K2 | apikey / baseURL / 图片域名只在 `TmdbConfig` 定义；读取一律经 `resolved*Base()`，支持覆盖。 |
| K3 | 所有网络失败 → 占位 + 重试，禁止空白页；解码用 `flexString` 式宽容字段，禁止强解包/强转。 |
| K4 | 图片 URL 一律经 `TmdbImage`（含双域名回退）；`path` 为空 → 占位图。 |
| K5 | TMDB 映射出的 `VideoItem` 仅供展示；进入猫源详情/播放必须经 `PlayBridgeService` 换真实条目。 |
| K6 | 模态跳转唯一入口是 `SelectionManager.route`；播放器用 `PlayerPresenter` UIKit 直 present；禁止叠加 SwiftUI 模态。 |
| K7 | 从模态页进下一页/播放前先 `dismiss` 并等待 ~0.45s 转场（沿用现有模式）。 |
| K8 | 启动期（首页 tab）禁止任何 `ApiService.fetchList`/`NodeCatClient`/`NodeRunner` 调用；Node 仅播放时懒加载。 |
| K9 | `PRODUCT_NAME` 恒为 `CatFlix`；Bundle ID 只在 `project.yml` 改；构建脚本/workflow 不动。 |
| K10 | iOS 15 API 边界 + Swift 5.9；日期用 ISO/时间戳；列表用 `LazyVGrid`；新 Bundle ID 独立沙盒，旧数据不迁移。 |

---

## 9. 待明确事项（Anything UNCLEAR / 需主理人拍板）

| # | 事项 | 架构师建议 | 影响 |
| --- | --- | --- | --- |
| Q1 | 新 Bundle ID 具体值 | 采用 `com.catflix.catflix`（PRD 建议） | 影响安装共存，改后不可随意变 |
| Q2 | 版本号是否 bump | `CFBundleShortVersionString=2.0`、`CFBundleVersion=20` | 便于区分 v10 与新版 |
| Q3 | "我在追的"数据源 | 本地清单 + TMDB 元数据补全，不做 TMDB watchlist | 与 PRD 默认一致，降低不稳定面 |
| Q4 | 桥接跨源范围 | 默认遍历所有可用源；是否加"仅当前源"开关（P1） | 影响命中率与启动 Node 次数 |
| Q5 | 首页栏目顺序与"更多" | 热映→热门电影→热门剧集→高分榜；P0 隐藏"更多"避免触发猫源 `CatalogView` | 影响首屏观感与稳定性 |
| Q6 | 旧版数据迁移 | 不迁移（新 Bundle ID 独立沙盒） | 与 PRD 默认一致 |
| Q7 | 接口配置 UI | `SettingsView` 是否加 apikey/baseURL 编辑入口（P1） | 代理失效时能否现场替换 |
| Q8 | worker_threads 加固（P1） | 真机 A/B 验证后再决定是否保留 `engine-boot.js` 屏蔽逻辑 | 干预猫源内部，验证不通过则回退 |
| Q9 | 高分榜数据源 | `movie/top_rated` 还是 `trending/all/week` | 影响栏目内容多样性 |
