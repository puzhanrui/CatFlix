# CatFlix 架构设计：首页模式（豆瓣首页 / TMDB 首页）切换

| 项目 | 内容 |
| --- | --- |
| 文档类型 | 增量系统架构设计 + 任务分解 |
| 输入 PRD | `docs/prd-home-mode.md` |
| 拍板决策 | Q1=方案A（激活源「豆瓣\|首页」站点 + NodeCatClient.home/category）；Q2=@AppStorage 持久化但冷启动仍先 TMDB 骨架、Node 延迟；Q3=三 tab 全做；Q4=豆瓣态隐藏「全部/电影/剧集」 |
| 目标平台 | iOS 15.3+ / TrollStore / SwiftUI + UIKit，Bundle ID `com.catflix.catflix` |
| 架构师 | 高见远（Gao） |
| 范围 | 仅新增独立文件 + `HomeView.swift` 最小入口接线；不改播放/搜索/订阅/配置中心 |

---

## 1. 实现方案概述 + 框架选型

### 1.1 核心难点与对策

| 难点 | 对策 |
| --- | --- |
| `HomeView.swift` 文件头红线：启动期唯一数据源 `TmdbService`，全文件不得出现 `ApiService.fetchList / NodeCatClient / NodeRunner.ensureStarted` | 所有 Node 调用收敛到**新建独立文件** `DoubanHomeView.swift` / `DoubanHomeViewModel.swift`；`HomeView.swift` 只做「Menu 内容 + @AppStorage 状态 + 条件渲染容器 + .task 状态同步」 |
| Q2 持久化与启动红线冲突（若记住豆瓣态而冷启动直接进豆瓣会启动 Node） | 引入**双态**：`@AppStorage` 存「目标态」、`@State effectiveMode` 恒从 `.tmdb` 起；首屏 TMDB 骨架可交互后才把目标态同步到 `effectiveMode`，再实例化豆瓣视图 |
| 按 name 容错找到「豆瓣\|首页」站点 | 从 `SourceManager.sources`（订阅导入时已从 `/config` 原样原序转成 `MaoSource`）按 `name` 含「豆瓣」匹配；全角/半角 `｜` 归一化，优先精确名、其次含「首页」、最后任意含「豆瓣」 |
| 三 tab 的 cateId 不能硬编码 | 用 `home(site:)` 返回的 `[VodClass]` 按 `type_name` 关键词映射出 `type_id`；取不到则降级走 `home(site:)` 默认列表 |
| 点开条目不能新造播放逻辑 | 复用 `VideoItem` → `selection.commit(.detail(item), for: serial)` → `AppRoute.detail` → `DetailView`，与 `SearchView`/`CatalogView` 完全同链路 |
| 覆盖安装兼容 | 新增独立 `@AppStorage` key，不触碰既有 `catflix_*` / `selectedTabV3`；XcodeGen 按目录 glob 自动纳入新 `.swift`，`project.yml` 零改动 |

### 1.2 框架选型（不引入任何新依赖）

- **UI**：SwiftUI（`Menu` / `TabView` / `ScrollView` / `.task` / `@AppStorage` / `@StateObject`），iOS 15.3 原生可用；`.onChange` 保持单参数闭包写法。
- **状态**：`@AppStorage`（持久化目标模式）+ `@State`（首屏生效模式）+ `@StateObject`（豆瓣视图模型）+ 既有 `SelectionManager` 单一 present 权威。
- **网络/引擎**：复用 `NodeCatClient`（`fetchSites` / `home` / `category`）、`ApiService.fetchList`、`NodeRunner.ensureStarted`、`SourceManager.setActive`；无新增网络层。
- **架构模式**：MVVM（View 只渲染，`DoubanHomeViewModel` 承担懒加载、tab 切换、分页与错误态）。

### 1.3 红线边界论证（关键）

在 `HomeView.swift` 的 `categoryMenu` 内新增菜单项**不算违反红线**，理由：

1. 新增内容仅为 SwiftUI `Menu`/`Button`/`Text`/`Image` 视图树 + 一个 `@AppStorage` 绑定 + 一个 `@State` 延迟同步，编译后仍不产生任何 `ApiService.fetchList / NodeCatClient / NodeRunner.ensureStarted` 符号引用；
2. 条件渲染 `DoubanHomeView()` 只是视图构造器调用，Node 启动发生在该新文件内部，不在红线文件文本中；
3. `effectiveMode` 初值恒为 `.tmdb`，首帧 `body` 必然走 TMDB 分支，`load()` 仍只调 `TmdbService` ——「启动期唯一数据源 TmdbService」成立；
4. 静态检查口径：对 `HomeView.swift` 全文 grep 三个违禁符号，结果必须为空。

---

## 2. 文件清单

| 相对路径 | 状态 | 职责 |
| --- | --- | --- |
| `CatFlix/HomeView.swift` | **修改（最小）** | ① 新增 `@AppStorage("catflix_home_mode_v1") storedMode` 与 `@State effectiveMode`；② `categoryMenu` 顶部加「首页模式」分组（豆瓣首页 / TMDB 首页互斥勾选）；③ Q4：豆瓣态下用 `if effectiveMode == .tmdb` 包住「全部/电影/剧集」ForEach；④ 主体条件渲染 `DoubanHomeView()` 与原 TMDB 内容；⑤ `.task` 延迟同步模式。**不出现任何 Node/ApiService 调用。** |
| `CatFlix/DoubanHomeMode.swift` | **新增** | `enum HomeMode: String`、`enum DoubanTab: String`（三 tab + 关键词表）、存储 key 常量。纯数据定义，无 Node 调用。 |
| `CatFlix/DoubanSiteResolver.swift` | **新增** | 站点匹配（`MaoSource` / `NodeCatClient.Site` 按 name 容错查找）+ 分类映射（`[VodClass]` → cateId，含降级）。纯逻辑，可单测。 |
| `CatFlix/DoubanHomeViewModel.swift` | **新增** | `ObservableObject`：懒加载编排（`ensureStarted` → `fetchSites` 降级 → `home` 取 classes → `category` 拉列表）、tab 切换、分页、错误/重试。**所有 `NodeRunner.ensureStarted` / `NodeCatClient` 调用集中于此文件与 `DoubanHomeView.swift`。** |
| `CatFlix/DoubanHomeView.swift` | **新增** | 豆瓣态视图：顶部模式胶囊由外部 `HomeView` 提供，本文件负责三 tab 条、海报流、加载/空态/错误态、下拉刷新；点开条目走 `selection.commit(.detail(item), for: serial)`。内部 `.task` 触发 ViewModel 懒加载。 |
| `CatFlix/DoubanPosterCard.swift` | **新增** | 豆瓣风格海报卡片：`VideoItem` → 海报 + 片名 + `vod_remarks`/`vod_year` 角标，纯 UI，无数据职责。 |
| `CatFlix/project.yml` | **零改动（核对）** | `sources: path: CatFlix` 目录 glob 自动纳入新增 `.swift`，无需登记；无新依赖。 |
| `CatFlix/ContentView.swift` | **零改动** | tab0 仍为 `DiscoverView()`；`AppRoute.detail` 路由已存在。 |
| `CatFlix/NodeCatClient.swift` / `ApiService.swift` / `Models.swift` / `SourceManager.swift` / `Store.swift` / `DetailView.swift` / `PlayerPresenter.swift` / `CatFlixApp.swift` / `SubscriptionManager.swift` | **零改动** | 全部复用现有接口与链路。 |

### HomeView.swift 最小改动范围（逐项白名单）

```swift
// ① 状态（仅此两行状态声明）
@AppStorage("catflix_home_mode_v1") private var storedMode: HomeMode = .tmdb
@State private var effectiveMode: HomeMode = .tmdb   // 冷启动恒 .tmdb

// ② categoryMenu 内新增（Q4：原分类项在豆瓣态隐藏）
Menu {
    Section("首页模式") {
        Button { storedMode = .douban; effectiveMode = .douban } label {
            Text("豆瓣首页"); if effectiveMode == .douban { Image(systemName: "checkmark") }
        }
        Button { storedMode = .tmdb; effectiveMode = .tmdb } label {
            Text("TMDB 首页"); if effectiveMode == .tmdb { Image(systemName: "checkmark") }
        }
    }
    if effectiveMode == .tmdb {
        ForEach(categories, id: \.self) { ... }   // 原逻辑原样保留
    }
} label { /* 胶囊文案按 effectiveMode 显示 TMDB / 豆瓣 */ }

// ③ 主体条件渲染
if effectiveMode == .douban { DoubanHomeView() } else { /* 原 TMDB 内容不动 */ }

// ④ 首屏可交互后同步持久化态（无 Node 符号）
.task {
    try? await Task.sleep(nanoseconds: 400_000_000)
    if storedMode != effectiveMode { effectiveMode = storedMode }
}
```

---

## 3. 数据结构与接口（Mermaid classDiagram）

### 3.1 模式 / tab / 存储约定

| 项 | 值 |
| --- | --- |
| `@AppStorage` key | `catflix_home_mode_v1`（值 `tmdb` / `douban`；带版本后缀避免语义变迁污染） |
| 默认态 | `tmdb`（覆盖安装后旧用户首启默认 TMDB，不触发 Node） |
| `HomeMode` | `enum HomeMode: String { case tmdb, douban }` |
| `DoubanTab` | `hot`（热门电影）、`latest`（最新电影）、`top250`（豆瓣 Top250） |
| tab→关键词 | hot: `["热门电影","热门"]`；latest: `["最新电影","最新"]`；top250: `["Top250","TOP250","豆瓣250","250"]`（大小写不敏感） |
| 站点匹配 | `name` 归一化全角 `｜`→半角 `|` 后：`== "豆瓣\|首页"` > 含「首页」> 含「豆瓣」；过滤 `isNodeSource`、`searchable != 0`、name 含「配置」；**保持 `/config` 原序取首个** |

### 3.2 类图

```mermaid
classDiagram
    class HomeMode {
        <<enumeration>>
        tmdb
        douban
    }

    class DoubanTab {
        <<enumeration>>
        hot
        latest
        top250
        +String displayName
        +[String] keywords
    }

    class DoubanSiteResolver {
        <<struct>>
        +matchDoubanSource(in sources: [MaoSource]) MaoSource?
        +matchDoubanSite(in sites: [NodeCatClient.Site]) NodeCatClient.Site?
        +resolveCateID(in classes: [VodClass]?, for tab: DoubanTab) String?
        +normalizedName(_ raw: String) String
    }

    class DoubanHomeViewModel {
        <<class, ObservableObject>>
        +[VideoItem] items
        +[VodClass] classes
        +DoubanTab currentTab
        +Bool isLoading
        +String? errorMessage
        +Int page
        +loadIfNeeded() async
        +selectTab(_ tab: DoubanTab) async
        +loadMore() async
        +retry() async
        -ensureSite() async
        -fetchList(cateID: String?, page: Int) async
    }

    class DiscoverView {
        <<struct, View>>
        +HomeMode storedMode
        +HomeMode effectiveMode
        +categoryMenu View
        +content View
        +syncModeAfterFirstFrame() async
    }

    class DoubanHomeView {
        <<struct, View>>
        +DoubanHomeViewModel viewModel
        +SelectionManager selection
        +tabBar View
        +posterGrid View
        +openDetail(_ item: VideoItem)
    }

    class DoubanPosterCard {
        <<struct, View>>
        +VideoItem item
    }

    class MaoSource {
        <<struct, 既有>>
        +String key
        +String name
        +Bool isNodeSource
        +(key, apiPath)? nodeSite
    }
    class VodClass {
        <<struct, 既有>>
        +String type_id
        +String type_name
    }
    class VideoItem {
        <<struct, 既有>>
        +String vod_id
        +String vod_name
        +String vod_pic
    }
    class NodeCatClient {
        <<class, 既有, 单例>>
        +fetchSites() async throws [Site]
        +home(site:) async throws (items, classes)
        +category(site:cateId:page:) async throws (items, classes)
    }
    class NodeRunner {
        <<class, 既有, 单例>>
        +ensureStarted() async Bool
    }
    class SourceManager {
        <<class, 既有, 单例>>
        +[MaoSource] sources
        +MaoSource? active
        +setActive(_ key: String)
    }
    class SelectionManager {
        <<class, 既有, ObservableObject>>
        +commit(_ route: AppRoute?, for serial: UInt64)
    }
    class DetailView {
        <<struct, 既有, View>>
        +VideoItem item
    }

    DiscoverView --> DoubanHomeView : effectiveMode == .douban 条件渲染
    DiscoverView ..> HomeMode : @AppStorage + @State
    DoubanHomeView --> DoubanHomeViewModel : @StateObject
    DoubanHomeView --> DoubanPosterCard : ForEach
    DoubanHomeView --> SelectionManager : commit(.detail(item))
    SelectionManager --> DetailView : AppRoute.detail
    DoubanHomeViewModel --> DoubanSiteResolver : 站点匹配 / 分类映射
    DoubanHomeViewModel --> NodeRunner : ensureStarted (懒加载)
    DoubanHomeViewModel --> NodeCatClient : fetchSites / home / category
    DoubanHomeViewModel --> SourceManager : setActive (详情同源)
    DoubanSiteResolver ..> MaoSource
    DoubanSiteResolver ..> VodClass
    DoubanSiteResolver ..> DoubanTab
    NodeCatClient ..> VideoItem
    DoubanPosterCard ..> VideoItem
```

### 3.3 站点匹配与分类映射伪代码

```swift
// DoubanSiteResolver —— 优先用 SourceManager.sources（订阅导入时已从 /config 原样原序生成）
func matchDoubanSource(in sources: [MaoSource]) -> MaoSource? {
    let candidates = sources.filter {
        $0.isNodeSource && $0.searchable != 0 &&
        !$0.name.contains("配置") &&
        normalizedName($0.name).localizedCaseInsensitiveContains("豆瓣")
    }
    return candidates.first { normalizedName($0.name) == "豆瓣|首页" }
        ?? candidates.first { $0.name.contains("首页") }
        ?? candidates.first                      // 容错：任意含「豆瓣」即可
}

// 降级：sources 无匹配时（如 searchable=0 被过滤 / 订阅未加载完），在新文件内 fetchSites
func matchDoubanSite(in sites: [NodeCatClient.Site]) -> NodeCatClient.Site? {
    // 同一归一化 + 同一优先级顺序
}

func resolveCateID(in classes: [VodClass]?, for tab: DoubanTab) -> String? {
    guard let classes else { return nil }
    for keyword in tab.keywords {                // 按优先级逐个匹配 type_name
        if let hit = classes.first(where: {
            $0.type_name.localizedCaseInsensitiveContains(keyword)
        }) { return hit.type_id }
    }
    return nil                                   // 降级：用 home(site:) 默认列表
}
```

**列表加载策略**（`DoubanHomeViewModel.fetchList`）：
1. `ensureSite()`：`matchDoubanSource` → 命中则 `sourceManager.setActive(source.key)`（保证 `DetailView.sourceKey` 与列表同源）；未命中则 `await NodeRunner.shared.ensureStarted()` → `NodeCatClient.shared.fetchSites()` → `matchDoubanSite`。两者都未命中 → 空态「当前源未提供豆瓣站点，请检查订阅 /config」，**不内置兜底数据**。
2. 首次进 tab：先 `home(site:)` 拿 `classes` 与默认 `items` → `resolveCateID` → 若命中 `cateID` 再 `category(site:cateId:page:1)` 覆盖列表；未命中则直接用 home 的 items。
3. tab 切换 / 下拉刷新 / 分页：复用已解析的 `classes` 与 `cateID`，仅调 `category(site:cateId:page:)`；失败保留旧数据 + 可重试提示。

---

## 4. 程序调用流程（Mermaid sequenceDiagram）

```mermaid
sequenceDiagram
    autonumber
    actor U as 用户
    participant SV as DiscoverView (HomeView.swift 红线)
    participant UD as UserDefaults @AppStorage
    participant TMDB as TmdbService
    participant DV as DoubanHomeView (新文件)
    participant VM as DoubanHomeViewModel (新文件)
    participant SR as DoubanSiteResolver (新文件)
    participant SM as SourceManager
    participant NR as NodeRunner
    participant NC as NodeCatClient
    participant SEL as SelectionManager
    participant DT as DetailView

    Note over SV,TMDB: 冷启动：effectiveMode 恒 .tmdb，启动期唯一数据源 TmdbService
    U->>SV: 打开 App / tab0
    SV->>TMDB: load() fetchNowPlaying 等四路并发
    TMDB-->>SV: feeds / heroItems
    SV-->>U: 渲染 TMDB 骨架与海报墙
    SV->>UD: .task 延迟 0.4s 读取 catflix_home_mode_v1
    UD-->>SV: 上次目标态 (默认 tmdb)
    alt 上次为 douban
        SV->>SV: effectiveMode = .douban (首屏可交互后)
        Note over SV,NR: 此刻才实例化豆瓣视图，Node 仍未被本功能启动
    end

    U->>SV: 点右上角胶囊 → 选「豆瓣首页」
    SV->>UD: storedMode = .douban
    SV->>SV: effectiveMode = .douban (即时切换)
    SV->>DV: 条件渲染 DoubanHomeView()

    Note over DV,NC: 懒加载起点：仅在豆瓣视图出现后触发
    DV->>VM: .task { loadIfNeeded() }
    VM->>SM: 读 sources
    VM->>SR: matchDoubanSource(in: sources)
    alt sources 命中「豆瓣|首页」
        SR-->>VM: MaoSource
        VM->>SM: setActive(source.key) (详情同源)
    else 未命中
        VM->>NR: await ensureStarted()
        NR-->>VM: ready
        VM->>NC: fetchSites()
        NC-->>VM: [Site]
        VM->>SR: matchDoubanSite(in: sites)
        SR-->>VM: Site (或 nil → 空态)
    end

    VM->>NC: home(site:) 取 classes + 默认 items
    NC-->>VM: (items, [VodClass])
    VM->>SR: resolveCateID(classes, for: currentTab)
    SR-->>VM: cateID (或 nil → 降级 home 列表)
    opt cateID 命中
        VM->>NC: category(site, cateId, page:1)
        NC-->>VM: items
    end
    VM-->>DV: @Published items / classes
    DV-->>U: 渲染三 tab + 豆瓣海报流

    U->>DV: 点某张海报
    DV->>SEL: let serial = nextNavigationSerial(); commit(.detail(item), for: serial)
    SEL-->>DT: ContentView.routeView(.detail(item))
    Note over DT: 沿用既有详情 → token → /play → m3u8 链路，零新增播放逻辑
    DT-->>U: 详情页 / 播放器
```

---

## 5. 任务列表（有序，按实现顺序）

> 约束：≤5 个任务；每任务列出「主责文件」与「涉及/核对文件（零改动，勿误改）」；依赖尽量收敛到 T01。

| Task ID | 任务名称 | 主责文件（新增/修改） | 涉及/核对文件（零改动） | 依赖 | 优先级 |
| --- | --- | --- | --- | --- | --- |
| **T01** | 模式基础设施与入口接线 | `DoubanHomeMode.swift`（新增：HomeMode / DoubanTab / key）、`HomeView.swift`（修改：状态 + 模式菜单 + Q4 隐藏 + 条件渲染 + .task 同步） | `project.yml`（核对 glob 纳入）、`ContentView.swift`（核对 tab0 不变） | 无 | P0 |
| **T02** | 站点容错匹配与 tab 分类映射 | `DoubanSiteResolver.swift`（新增）、`DoubanHomeMode.swift`（补全 keywords 表）、`DoubanPosterCard.swift`（新增，供 T04 复用） | `Models.swift`（复用 MaoSource/VodClass/VideoItem）、`SourceManager.swift`（只读 sources） | T01 | P0 |
| **T03** | 豆瓣列表数据层（懒加载 / 三 tab / 分页） | `DoubanHomeViewModel.swift`（新增：ensureStarted → fetchSites 降级 → home → category）、`DoubanSiteResolver.swift`（接入调用） | `NodeCatClient.swift`、`ApiService.swift`、`NodeRunner.swift`（均只读复用，零改动） | T01, T02 | P0 |
| **T04** | 豆瓣视图与详情链路接线 | `DoubanHomeView.swift`（新增：tab 条 + 海报流 + 空/错/刷新 + openDetail）、`DoubanPosterCard.swift`（完善 UI） | `Store.swift`、`DetailView.swift`、`PlayerPresenter.swift`（复用 AppRoute.detail，零改动） | T01, T02, T03 | P0 |
| **T05** | 红线静态核验与覆盖安装联调 | `HomeView.swift`（红线核验，不改代码）、`DoubanHomeView.swift`（联调修正） | `CatFlixApp.swift`（既有 5s prewarm 行为核对）、`SubscriptionManager.swift`（覆盖安装 /config 源核对） | T01–T04 | P0 |

### 任务执行要点

- **T01**：`effectiveMode` 初值必须 `.tmdb`；`.task` 延迟同步只写状态，禁止出现三个违禁符号；Q4 用 `if effectiveMode == .tmdb` 包住分类 ForEach。
- **T02**：匹配必须保持 `/config` 原序取首个，禁止内置/重排站点；全角 `｜` 归一化；分类映射取不到返回 nil 由上层降级。
- **T03**：Node 启动只在此新文件发生；`home` 只用于首次取 classes 与降级；三 tab 命中 cateID 后统一走 `category`。
- **T04**：点开用 `selection.nextNavigationSerial()` + `commit(.detail(item), for: serial)`，不得自造 route 或播放器。
- **T05**：`grep -E 'ApiService.fetchList|NodeCatClient|NodeRunner.ensureStarted' HomeView.swift` 结果为空；覆盖安装验证订阅 / 配置中心 / `/config` 站点无损。

### 任务依赖图

```mermaid
graph LR
    T01[T01 模式基础设施与入口接线] --> T02[T02 站点匹配与分类映射]
    T01 --> T03[T03 豆瓣列表数据层]
    T02 --> T03
    T01 --> T04[T04 豆瓣视图与详情接线]
    T02 --> T04
    T03 --> T04
    T01 --> T05[T05 红线核验与覆盖安装联调]
    T02 --> T05
    T03 --> T05
    T04 --> T05
```

---

## 6. 依赖包列表

**无新增第三方依赖。** 全部复用现有工程能力：SwiftUI / Foundation / async-await、`NodeMobile.xcframework`（既有 embed、`link: false`）、`project.yml` 无需改动。

---

## 7. 共享知识 / 跨文件约定

1. **状态 key 命名**：`catflix_home_mode_v1`（`String`，`tmdb`/`douban`），默认 `tmdb`；不得复用/改写 `catflix_tmdb_enabled`、`catflix_source_mode`、`catflix_active_key`、`catflix_user_sources`、`selectedTabV3`、`appearanceMode`。
2. **红线边界**：`HomeView.swift` 内只可有 `@AppStorage`/`@State`、`Menu` 内容、`if` 条件渲染、`.task` 状态同步；三个违禁符号（`ApiService.fetchList`、`NodeCatClient`、`NodeRunner.ensureStarted`）全文零出现。`DoubanHomeView()` 只是视图构造，不算 Node 调用。
3. **启动期约束**：`effectiveMode` 恒以 `.tmdb` 起步；即使持久化为豆瓣，也先渲染 TMDB 骨架，`.task` 延迟后才切态。既有 `CatFlixApp.schedulePrewarm`（首屏 5s）是 App 级既有行为，**本次不新增、不修改任何启动期 Node 调用**。
4. **站点匹配容错规则**：`name` 含「豆瓣」即可；全角 `｜`→半角 `|` 归一化；精确「豆瓣|首页」> 含「首页」> 任意含「豆瓣」；过滤 `isNodeSource && searchable != 0 && !name.contains("配置")`；保持 `/config` 原序、不内置、不重排；未命中显示空态而非兜底数据。
5. **详情同源**：`DetailView.sourceKey` 取 `sourceManager.active?.key`，故命中豆瓣 `MaoSource` 后必须 `setActive(source.key)`，使列表与详情/播放落在同一源；点开统一 `nextNavigationSerial()` → `commit(.detail(item))`。
6. **缓存/失败策略**：豆瓣列表失败保留旧数据 + 重试提示，不清空；`home` 结果可用于 tab 降级；不写本地持久化快照（与 TMDB `HomeFeedSnapshot` 隔离）。
7. **iOS 15.3 兼容**：`.onChange` 用单参数闭包；`@AppStorage` 枚举需 `RawRepresentable String`；避免 `@unknown` / `iOS 16+` API。
8. **覆盖安装兼容**：新 key 独立、旧值缺失回落 tmdb；`project.yml` 目录 glob 自动纳入新文件；不触碰订阅脚本部署、md5 链接、`/config` 注入链；QA 需覆盖「升级后订阅 / 配置中心 / 站点原样无损」。

---

## 8. 待明确事项

| # | 事项 | 影响 / 建议 |
| --- | --- | --- |
| 1 | 「豆瓣\|首页」站点的 `searchable` 是否可能为 0？现有 `fetchSites()` 与订阅导入都过滤 `searchable != 0`，会导致该站点无法进入 `SourceManager.sources` 且降级 `fetchSites` 也取不到 | 需提供一份真实 `/config` 样本；若为 0，需新增「不过滤的原始 sites 读取」入口（会触碰 `NodeCatClient`，须评估是否算红线外改动） |
| 2 | 进入豆瓣态是否自动 `setActive` 到首个豆瓣站点？用户手动切到非豆瓣源后，列表与详情是否仍锁定豆瓣站点 | 建议：进入豆瓣态自动切一次；之后随用户 sourceMenu 选择走，详情与列表保持同源（本设计按此实现） |
| 3 | 三 tab 的 `type_name` 实际文案（热门电影 / 最新电影 / 豆瓣 Top250 与站点 `class` 名称是否一致） | 关键词映射已做容错兜底，但需用真实站点 `class` 列表校准关键词表 |
| 4 | 降级分支（`sources` 无豆瓣站点）下 `setActive` 无法生效，详情页会退回第一个源 | 是否需要在这一分支禁止点开详情，或临时构造 `MaoSource` 并加入列表？需主理人拍板 |
| 5 | 延迟切态时长（当前设计 0.4s）是否可接受，是否改为复用既有 5s prewarm 时机 | 涉及「冷启动先 TMDB 骨架」的体验红线，建议 QA 实机确认无闪跳 |
| 6 | H10（下拉刷新/分页）为 P1，本设计已含基础分页与刷新；H11/H12（记住 tab、海报样式微调）是否纳入本次 | 当前按 Q3 三 tab 全做 + 基础刷新实现，H11/H12 暂不纳入 |

---

> 本设计仅描述架构与任务分解，不含实现代码；工程师按 T01→T05 顺序逐条落地。
