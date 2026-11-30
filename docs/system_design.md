# CatFlix 增量需求设计：搜索资讯治理 / 历史统计卡移除 / TMDB 数据源开关

- 架构师：高见远（Gao）
- 范围：3 项用户明确需求（需求①为核心 bug）
- 工程：`/root/.codebuddy/artifact/2f8a7d30-9c21-4f0b-1d83-824277772000/CatFlix`
- 技术栈约束：iOS 15.3 / Swift 5.9 / SwiftUI + UIKit / TrollStore / XcodeGen
- 交付性质：**仅设计 + 任务分解，不含代码改动**

## 0. 边界核对（已逐条确认）

| 边界 | 本设计处理方式 |
|---|---|
| 不改播放链路（DetailView / PlayResolver / PlayerPresenter / HLSProxyServer / SecureHLSLoader / NodeCatClient.playURL / parsePlayHeaders / ApiService / NodeRunner / SubscriptionManager） | 全部不出现在改动文件清单中 |
| 不改 `PlayBridgeService.bridge()` 及现有方法 | 只改同文件内 `enum SearchRanking` 的内部实现与词表 |
| `collect(keyword:) -> [MatchEntry]` / `collect(media:) -> MatchCollection` 返回类型不变 | 不改签名；`MatchCollector.swift` 仅列为「核对」，无需改动 |
| 不内置站点，猫源仍来自订阅 /config | 未涉及源注入 |
| iOS 15.3 / Swift 5.9，不用 iOS 16+ API | 仅用 `@AppStorage`、`NSRegularExpression`、`Task`、`onChange`（iOS 14/15 可用） |
| 不改 `project.yml` / `nodejs-project/**` | 未涉及 |
| 不改 Node 引擎架构 | 并发初始化 / CA 证书仅列为后续可选优化（见 §1.4） |

---

## 1. 实现方案

### 1.1 需求①（核心 bug）：搜索结果全是短视频资讯

#### 1.1.1 根因复核（已读码确认，与主理人定位一致）

`PlayBridgeService.swift:283`：

```
let pattern = #"^(\d{1,2}):([0-5]\d)(?::([0-5]\d))?$"#
```

第二段 `([0-5]\d)` 强制秒为两位。`2:1`、`4:0`、`1:1`、`27:7` 全部匹配失败 → `seconds(from:)` 返回 `nil` → `isHardFiltered`（第 329 行 `guard let ... else { return false }`）直接放行，`penalty`（第 321 行）也不加时长罚分。

`MatchCollector.swift:410-415` 是唯一调用点（关键词搜索链路），`collect(media:)` 完全不经过 `SearchRanking`。因此修复影响面**仅限搜索页「猫源」tab 的关键词搜索**，不触碰桥接/播放链路。

#### 1.1.2 正则方案（推荐：单个统一正则，最小 diff）

**新正则常量**（替换第 283 行）：

```
^(\d{1,2}):([0-5]?\d)(?::([0-5]?\d))?$
```

关键差异：`[0-5]\d` → `[0-5]?\d`（秒/分位允许 1~2 位，十位 0-5）。

- 组 1 `\d{1,2}`：两段时为「分」，三段时为「时」
- 组 2 `[0-5]?\d`：两段时为「秒」，三段时为「分」
- 组 3 `[0-5]?\d`（可选）：三段时为「秒」；`if let third = group(3)` 的既有换算逻辑（第 294-297 行）**一行不用改**

现有 `episodeMarkers` 守卫（第 281 行）保留，`更新至12集` 等仍返回 `nil`。

**验证结果**（已用同语法正则实跑）：

| 输入 | 解析 | 说明 |
|---|---|---|
| `2:1` | 121s | 单秒位，`<600` 且命中资讯词 → 可硬过滤 |
| `4:0` | 240s | 同上 |
| `27:7` | 1627s | 时长阈值拦不住，靠资讯词降权 |
| `1:1` | 61s | `<180` → 弱资讯词也可硬过滤 |
| `10:26` | 626s | 与现网行为一致，`>600` 不罚时长 |
| `2:11:08` | 7868s | 三段回归正确，正片不误杀 |
| `27:07` | 1627s | 两位秒兼容性保持 |
| `1:60` / `100:1` / `更新至12集` | nil | 非法秒/超范围/剧集标记仍拒绝 |

> 备注：`2:1:5` 这类「三段单数字」会解析为 2h1m5s（7265s），语义无歧义（按冒号数区分），且不会落入短时长过滤，风险可忽略。

#### 1.1.3 词表扩充（第 269-274 行 `strongInfoWords`）

在现有 35 词基础上新增：`造势`、`映前`、`补课`、`周边`、`预热`、`物料`。

- 覆盖截图样例：`为《复仇者联盟5》电影造势`（造势）、`映前补课-EP01`（映前/补课）、`【漫威时间】中动玩具`（已在表的「玩具」）、`《复仇者联盟5：毁灭日》新预告`（已在表的「预告」）。
- 不加"Movie/电影"之类泛词，避免误伤正片。
- `weakInfoWords`（第 275 行）与 `hasWeakInfo` 的「新」前缀逻辑**保持不变**——"官方/独家/新"是正片高频词，扩充会误杀。

#### 1.1.4 阈值建议：**不调整**

`shortClipSeconds = 600`、`veryShortSeconds = 180`、`maxPenalty = 80`、`weakMatchScore = 55` 全部保留。

判断与理由：

1. **主因是解析失败而非阈值太松**。先修解析，让既有双信号规则真正生效，再观察体感，避免一次改两个变量。
2. **降低 600s 阈值会误杀短剧/动画/番外**，违反用户"宁可多降权少硬过滤"的保守原则。
3. **`10:26` / `27:7` 的残留是有意接受的**：>600s 的长资讯视频无法靠时长硬过滤，只能靠 `strongInfoWords` 加 30 分罚分降权（排名下沉但不消失）。这比放宽阈值安全得多。
4. **已有整源保底机制**：`MatchCollector.swift:317-318` 的 `fallbackByKey` + `460-482` 的 `rankedKeywordEntries` 保证某源候选被全硬过滤时仍留 1 条，不会整源消失，误杀风险在列表层已被兜住。

#### 1.1.5 关于「时长短 + 任一资讯词放宽硬过滤」的评估 —— **建议本轮不采用**

- `weakInfoWords` 含 `官方 / 独家 / 抢先 / 先看 / 发布 / 新`，其中「新」是前缀匹配（`hasWeakInfo` 第 314-315 行）。正片名如《新警察故事》《独家记忆》会直接命中，放宽后必然误杀。
- 当前 `penalty()` 已对弱资讯词加 10 分、强资讯词加 30 分，配合时长罚分 40 分，排序层面已能显著下沉资讯条目。
- 结论：先交付正则 + 词表修复，若真机仍有明显残留，再单独评估"短时长 + 强资讯词但无时长解析"的窄口径方案（见 §6 待明确事项 Q3）。

---

### 1.2 需求②：删除历史页「本周观看」统计卡

#### 1.2.1 方案：整卡移除，保留共享格式化器

**删除清单**（`LibraryView.swift`，已 grep 确认引用范围）：

| 行号 | 符号 | 处理 | 依据 |
|---|---|---|---|
| 27 | `statsCard` 调用 | 删 | 两 Tab 共用，用户要求删除 |
| 61-102 | `private var statsCard` | 删 | 仅被 27 行调用 |
| 104-113 | `statNumber(_:unit:)` | 删 | 仅被 statsCard 的 75-76 行调用 |
| 263-270 | `weekCounts` | 删 | 仅被 statsCard / weekTotal 使用 |
| 272 | `weekTotal` | 删 | 仅被 statsCard 使用 |
| 274-277 | `uniqueTitlesThisWeek` | 删 | 仅被 statsCard 使用 |
| 279-282 | `weekRangeText` | 删 | 仅被 statsCard 使用 |
| 284-289 | `weekdayFormatter` | 删 | 仅被 weekdaySymbols 使用 |
| 291-296 | `weekdaySymbols` | 删 | 仅被 statsCard 使用 |
| 298-300 | `barHeight(_:)` | 删 | 仅被 statsCard 使用 |

**必须保留**：

| 行号 | 符号 | 理由 |
|---|---|---|
| 16-20 | `dateFormatter` | 除 `weekRangeText`（将删）外，**仍被 `historySection` 第 201 行** `dateFormatter.string(from: entry.date)` 使用，删除会编译失败 |
| 7 | `showClearHistoryConfirm` | 被历史页清空按钮与 alert（171-178 行）使用 |
| 44-59 | `header` | 保留 |

**顺带文案修正（低风险，建议）**：第 51 行历史页副标题 `"最近看过的内容与观看时长统计"` 中的"观看时长统计"随卡片一并消失，改为 `"最近看过的内容与观看记录"`，避免文案与界面不符。收藏页文案不变。

> 注：其他文件（`HistoryContinueSection.swift:11`、`PlayerHubView.swift:10`）各自持有独立 `dateFormatter`，互不影响。

---

### 1.3 需求③：设置里增加 TMDB 数据接口开关

#### 1.3.1 核心决策：集中读取 + 网络层兜底 + UI 层最小联动

采用**三层防线**，避免"把所有 TMDB 代码删掉"的高风险做法：

1. **配置层**：`TmdbConfig` 提供唯一读取入口 `isEnabled`，默认 `true`。
2. **网络层兜底**：`TmdbService.request(_:query:)`（第 105 行）入口加 `guard TmdbConfig.isEnabled else { throw TmdbError.disabled }`。一处拦截所有 TMDB 请求（首页 4 栏目 + 单栏目重试 + 搜索 + 详情 + 日历元数据补全），对未来新增调用点也自动生效。
3. **UI 层联动**：仅改必要展示逻辑 —— 首页友好空态、搜索强制猫源、日历跳过补全、详情防御。TMDB 相关 View / Service / 路由 / 缓存代码**全部保留**，重新打开开关即可恢复，零删代码。

#### 1.3.2 联动范围梳理（已 grep 全工程，精确到文件/行号）

| 位置 | 当前数据源 | 关闭后策略 | 具体改动 |
|---|---|---|---|
| `SettingsView.swift:77-89` TMDB 卡片 | — | 增加 Toggle | 卡片内加一行开关；"接口配置"入口**保留**（否则无法在关闭态修配置） |
| `TmdbService.swift:105-128` `request` | TMDB HTTP | 统一拦截 | 首行 guard；`TmdbModels.swift:41-55` 加 `case disabled` + 文案 |
| `HomeView.swift:249-318` `load(force:)` | `TmdbService` 4 并发（277-280 行） | **显示友好空态** | 方法开头 guard，清空 feeds/hero、置 `errorMessage`、直接 return，不发请求 |
| `HomeView.swift:74-96` `content` | 依赖 heroItems | 空态文案区分"已关闭" | `title/message` 按 `tmdbEnabled` 分支；`buttonTitle: nil` 隐藏"重新加载" |
| `HomeView.swift:330-361` `reloadSection` | `TmdbService` | 静默返回 | 开头 `guard tmdbEnabled else { return }` |
| `HomeView.swift:242-247` `openDetail` | 跳 `.matchResources`（猫源） | **不改** | 关闭后无 TMDB 卡片，入口不可达；即便从旧状态触发也只走猫源，安全 |
| `SearchView.swift:27-43` body / `86-96` scopePicker | TMDB / 猫源两个 tab | **隐藏整个 Picker，强制猫源** | body 第 34 行改为 `if tmdbEnabled { scopePicker }` |
| `SearchView.swift:178-240` `runSearch` | 第 193/199 行按 scope 分支 | 防御性强制猫源 | 第 193 行改为 `let isTmdbScope = tmdbEnabled && scope == .tmdb` |
| `SearchView.swift:167-176` `clearResults` | — | 关闭时清空旧 TMDB 结果 | `.onChange(of: tmdbEnabled)` 中 `scope = .mao; clearResults()` |
| `SearchView.swift:243-246` `openTmdbDetail` | 提交 `.tmdbDetail` | 不改（入口已隐藏） | 可选加 `guard tmdbEnabled else { return }` 作纵深防御 |
| `TmdbDetailView.swift:290-304` `loadDetail` | `TmdbService.fetchDetail` | 网络层已拦截，展示关闭文案 | `catch` 中对 `TmdbError.disabled` 显示"TMDB 数据源已关闭"；或 `loadDetail` 开头 guard |
| `ContentView.swift:73-74` `.tmdbDetail` 路由 | 模态承载 | **不改** | 仅展示层，无独立网络行为；保留避免历史路由崩溃 |
| `CalendarView.swift:308-328` `load` / `336-359` `enrichTMDBMeta` | **主数据是 B 站番剧接口（429 行）**，仅元数据补全用 TMDB（347 行） | **日历完全可用**，`enrichTMDBMeta` 跳过 | 第 337 行开头加 `guard TmdbConfig.isEnabled else { return }`；`trackedShowCard` 自动回退本地标题/猫源海报（257/268 行） |
| `CalendarView.swift:285-304` `openShow` | `ApiService.search` 猫源 | **不改** | 与 TMDB 无关 |
| `TmdbImage` / 图片展示 | TMDB CDN | **不改** | 图片属展示层，非"数据源"；关闭后首页不再产生新 TMDB 卡片，改动会破坏收藏页海报 |

#### 1.3.3 关闭后用户体验（最小可用标准）

- **不崩**：所有 TMDB 请求被 guard 拦截并转成可展示错误/空态。
- **搜索可用**：搜索页只剩「猫源」tab，走现有 `MatchCollector.collect(keyword:)` 全链路（需求①的修复在此生效）。
- **首页友好空态**：标题「TMDB 已关闭」，说明「可在 设置 → TMDB 数据 重新开启；也可以直接用「搜索」页的猫源 tab 找片」，无重试按钮。
- **缓存不删**：`CacheStore` 中的首页快照**保留不清**，重新开启后下次进入首页立即恢复秒显，无需重新下载。
- **日历不受影响**：追剧日历与"我在追的"仍完整可用，仅少了评分/中文名补全。

#### 1.3.4 状态同步方式

- `SettingsView` 用 `@AppStorage("catflix_tmdb_enabled")` 绑定 Toggle（唯一可写点）。
- `HomeView` / `SearchView` 也用 `@AppStorage` 读取同一 key，并加 `.onChange(of:)`：
  - Home：切换后 `Task { await load(force: true) }`（关闭时走空态分支，开启时正常拉取）
  - Search：关闭时 `scope = .mao; clearResults()`
- 非视图层（`TmdbService` / `CalendarView` / `TmdbDetailView`）直接读 `TmdbConfig.isEnabled`，无需绑定。

> 实现提示：`@AppStorage` 可直接写 `@AppStorage(TmdbConfig.enabledKey)`；若 Xcode 15 编译器要求字面量，改为 `@AppStorage("catflix_tmdb_enabled")` 并保持与常量完全一致（见 §5 共享知识）。

#### 1.3.5 默认行为与刷新语义

- 默认 `true`（老用户升级后行为不变）。
- 开关即时生效，无需重启；首页/搜索切回对应 tab 即刷新。
- `TmdbConfig.clearAllOverrides()`（第 59-65 行）**不清除**该开关——"恢复默认配置"只重置 apikey/代理，不应偷偷把用户关闭的数据源重新打开。

---

### 1.4 后续可选优化（本轮不做，仅备注）

1. **每源独立初始化锁并发 init**：别催了的做法，可缩短 92 源场景下"每批等最慢源"的累计耗时；需改 Node 引擎架构，风险高。
2. **certifi CA bundle**：解决 iOS 系统证书读取差异；同样属于 Python/Node 引擎层改造。
3. 本轮两项修复与这两条正交，可独立排期。

---

## 2. 文件列表

路径均相对工程根 `CatFlix/`。`主改` = 必须修改；`核对` = 确认兼容性，原则上不动。

| # | 文件（相对路径） | 类型 | 改动要点 |
|---|---|---|---|
| 1 | `CatFlix/PlayBridgeService.swift` | 主改 | 仅 `enum SearchRanking`：第 283 行正则改为 `[0-5]?\d`；第 269-274 行 `strongInfoWords` 增 6 词；补充注释。`bridge()` 及所有现有方法零改动 |
| 2 | `CatFlix/MatchCollector.swift` | 核对 | 确认 393-395 / 410-415 / 317-318 / 460-482 逻辑无需调整；两个 `collect` 签名与返回类型不变 |
| 3 | `CatFlix/Models.swift` | 核对 | 第 79 行 `vod_remarks: String?` 语义确认，无需改动 |
| 4 | `CatFlix/LibraryView.swift` | 主改 | 删除 `statsCard` 调用 + 定义 + 9 个专属辅助符号；保留 `dateFormatter`；历史页副标题微调 |
| 5 | `CatFlix/TmdbConfig.swift` | 主改 | 新增 `enabledKey` 常量与 `static var isEnabled` 读取（默认 true）；`clearAllOverrides()` 不变 |
| 6 | `CatFlix/TmdbModels.swift` | 主改 | `TmdbError` 新增 `case disabled` 与错误文案 |
| 7 | `CatFlix/TmdbService.swift` | 主改 | `request(_:query:)` 首行加 `guard TmdbConfig.isEnabled else { throw TmdbError.disabled }` |
| 8 | `CatFlix/SettingsView.swift` | 主改 | TMDB 卡片加 `@AppStorage` Toggle + 开关说明行；"接口配置"入口保留 |
| 9 | `CatFlix/HomeView.swift` | 主改 | `@AppStorage` + `.onChange`；`load`/`reloadSection` guard；`content` 关闭态文案 |
| 10 | `CatFlix/SearchView.swift` | 主改 | `@AppStorage` + `.onChange`；隐藏 scopePicker；`runSearch` 强制猫源 |
| 11 | `CatFlix/TmdbDetailView.swift` | 主改（小） | `loadDetail` 对 `TmdbError.disabled` 给关闭态文案，避免显示"接口返回 xxx"误导 |
| 12 | `CatFlix/CalendarView.swift` | 主改（小） | `enrichTMDBMeta()` 开头 `guard TmdbConfig.isEnabled else { return }`；主日历链路不动 |
| 13 | `CatFlix/ContentView.swift` | 核对 | 路由无需改动，确认 `.tmdbDetail` / `.matchResources` / `.calendar` 保持可用 |
| 14 | `CatFlix/Theme.swift` | 核对 | `EmptyStateView`（401-406 行）`buttonTitle` 为可选，支持关闭态隐藏按钮 |
| 15 | `project.yml` / `nodejs-project/**` / 播放链路全部文件 | 禁止改 | — |

---

## 3. 数据结构与接口

### 3.1 `TmdbConfig` 新增接口（`CatFlix/TmdbConfig.swift`）

```swift
// 新增常量（与 OverrideKey 并列，语义不同：这是开关，不是接口覆盖）
static let enabledKey = "catflix_tmdb_enabled"

// 静态读取入口（默认 true）
static var isEnabled: Bool {
    get {
        guard UserDefaults.standard.object(forKey: enabledKey) != nil else { return true }
        return UserDefaults.standard.bool(forKey: enabledKey)
    }
}
```

**为什么用 `object(forKey:) != nil` 判空**：`UserDefaults.bool(forKey:)` 在 key 不存在时返回 `false`，若直接返回会导致"老用户升级后 TMDB 默认关闭"。必须显式区分"未设置"与"显式 false"。

### 3.2 Toggle 绑定（`CatFlix/SettingsView.swift`）

```swift
@AppStorage(TmdbConfig.enabledKey) private var tmdbEnabled = true
// Toggle("", isOn: $tmdbEnabled).labelsHidden()
```

`HomeView` / `SearchView` 用同样声明读取（可写但本视图不写），配合 `.onChange(of: tmdbEnabled)` 联动。

### 3.3 正则常量（`CatFlix/PlayBridgeService.swift`，`SearchRanking` 内部）

```swift
// 建议提取为 private static let durationPattern，便于单测与注释
private static let durationPattern = #"^(\d{1,2}):([0-5]?\d)(?::([0-5]?\d))?$"#
```

`seconds(from:)` 保留 `episodeMarkers` 守卫与 `group(1..3)` 取值逻辑，仅替换 pattern 来源。

### 3.4 类图

```mermaid
classDiagram
    class TmdbConfig {
        +static let shared
        +static let enabledKey : String
        +static var isEnabled : Bool
        +static func resolvedAPIKey() String
        +static func resolvedAPIBase() String
        +static func setOverride(key:value)
        +static func clearAllOverrides()
    }
    class TmdbError {
        <<enum>>
        +badURL
        +http(Int)
        +decoding
        +noData
        +disabled
    }
    class TmdbService {
        +static let shared
        +fetchNowPlaying(page) async
        +fetchPopularMovies(page) async
        +fetchPopularTV(page) async
        +fetchTopRated(page) async
        +search(query) async
        +fetchDetail(media) async
        -request(path:query) async
    }
    class SettingsView {
        -@AppStorage tmdbEnabled : Bool
        +body
    }
    class DiscoverView {
        -@AppStorage tmdbEnabled : Bool
        -feeds : [Feed]
        -heroItems : [TmdbMedia]
        -load(force:) async
        -reloadSection(id) async
    }
    class SearchView {
        -@AppStorage tmdbEnabled : Bool
        -scope : Scope
        -runSearch()
        -clearResults()
    }
    class TmdbDetailView {
        -loadDetail() async
    }
    class CalendarView {
        -load() async
        -enrichTMDBMeta() async
    }
    class CalendarService {
        +fetch() async
    }
    class MatchCollector {
        +collect(keyword:sources:...) [MatchEntry]
        +collect(media:sources:...) MatchCollection
    }
    class SearchRanking {
        +static let weakMatchScore : Int
        +static let shortClipSeconds : TimeInterval
        +static let veryShortSeconds : TimeInterval
        -static let durationPattern : String
        -static let strongInfoWords : [String]
        +static func seconds(from:) TimeInterval?
        +static func penalty(title:remarks:) Int
        +static func isHardFiltered(title:remarks:) Bool
    }
    class LibraryView {
        -dateFormatter : DateFormatter
        +body
    }

    TmdbService ..> TmdbConfig : isEnabled / resolved*
    TmdbService ..> TmdbError : throws disabled
    SettingsView ..> TmdbConfig : enabledKey + @AppStorage
    DiscoverView ..> TmdbService : 关闭时拦截
    DiscoverView ..> TmdbConfig : @AppStorage
    SearchView ..> TmdbService : TMDB tab（关闭时隐藏）
    SearchView ..> MatchCollector : 猫源 tab（关闭后唯一）
    SearchView ..> TmdbConfig : @AppStorage
    TmdbDetailView ..> TmdbService : 详情（可关闭态）
    CalendarView ..> CalendarService : 主数据（B站，不受影响）
    CalendarView ..> TmdbService : 元数据补全（关闭时跳过）
    CalendarView ..> TmdbConfig : isEnabled
    MatchCollector ..> SearchRanking : 硬过滤 + 罚分
```

### 3.5 时序图

```mermaid
sequenceDiagram
    actor U as 用户
    participant SV as SearchView
    participant MC as MatchCollector
    participant SR as SearchRanking
    participant API as ApiService(猫源)
    participant ST as SettingsView
    participant CFG as TmdbConfig / UserDefaults
    participant TS as TmdbService
    participant DV as DiscoverView
    participant CV as CalendarView

    Note over U,SR: 需求① 关键词搜索资讯治理
    U->>SV: 输入「复仇者联盟5」并搜索
    SV->>MC: collect(keyword:, sources:, progress:)
    MC->>API: 并发 search（订阅 node 源）
    API-->>MC: items（vod_name / vod_remarks）
    loop 每条 item
        MC->>SR: isHardFiltered(title, remarks)
        SR->>SR: seconds(from:) 新正则解析 M:S / M:SS / H:MM:SS
        SR-->>MC: true（如 2:1 + 造势）→ continue
        MC->>SR: penalty(title, remarks)
        SR-->>MC: 罚分（时长 40 + 强资讯 30）
        MC->>MC: score = max(1, rawScore - penalty)，按源分桶取 top-N
    end
    MC-->>SV: [MatchEntry]（资讯下沉，正片保底 1 条/源）
    SV-->>U: 分组结果列表

    Note over U,CFG: 需求③ 关闭 TMDB 数据源
    U->>ST: Toggle「启用 TMDB 数据源」关闭
    ST->>CFG: @AppStorage 写入 catflix_tmdb_enabled = false
    ST-->>U: 开关立即更新

    U->>DV: 切到「视频」tab
    DV->>CFG: @AppStorage 读取 false
    DV->>DV: load(force:) guard → 清空 feeds/hero，置关闭态文案，return
    Note over DV,TS: 不调用 fetchNowPlaying / fetchPopular* / fetchTopRated
    DV-->>U: 空态「TMDB 已关闭」+ 引导去搜索猫源

    U->>SV: 切到「搜索」tab
    SV->>CFG: @AppStorage 读取 false
    SV->>SV: 隐藏 scopePicker，scope = .mao，clearResults()
    SV->>TS: 不调用 search()
    U->>SV: 搜索关键词
    SV->>MC: collect(keyword:) → 猫源结果（复用需求①治理）

    U->>CV: 打开追剧日历
    CV->>CV: CalendarService.fetch()（B站，正常）
    CV->>CFG: isEnabled == false
    CV->>CV: enrichTMDBMeta() 跳过，沿用本地标题/猫源海报
    CV-->>U: 日历完整可用

    Note over TS,CFG: 兜底：任何遗漏的 TMDB 调用
    TS->>CFG: request() 内 guard isEnabled
    TS-->>TS: throw TmdbError.disabled（不发出网络请求）
```

---

## 4. 任务列表（有序，T01→T03）

> 本次为**存量工程增量**：无新增配置文件、无新依赖、无新 Target，因此不适用"首个任务必须是项目基础设施"的绿地规则；三个任务按依赖关系与风险排序，可由一名工程师一次性实现。

### T01 — 搜索资讯短视频过滤修复（需求①，P0）

- **依赖**：无
- **主改文件**：`CatFlix/PlayBridgeService.swift`
- **核对文件**：`CatFlix/MatchCollector.swift`、`CatFlix/Models.swift`
- **工作内容**：
  1. 提取 `SearchRanking.durationPattern = #"^(\d{1,2}):([0-5]?\d)(?::([0-5]?\d))?$"#`，`seconds(from:)` 改用它；`episodeMarkers` 守卫与三段换算逻辑不动。
  2. `strongInfoWords` 增加 `造势 / 映前 / 补课 / 周边 / 预热 / 物料`。
  3. 阈值常量（600 / 180 / 80 / 55）**保持不变**；`isHardFiltered` / `penalty` 逻辑不动。
  4. 核对 `MatchCollector.swift` 的 393-395 / 410-415 / 317-318 / 460-482，确认无需改动；`collect` 两个签名与返回类型不变。
- **验收标准**：
  - `2:1 → 121s`、`4:0 → 240s`、`27:7 → 1627s`、`1:1 → 61s`、`10:26 → 626s`、`2:11:08 → 7868s`
  - `更新至12集`、`1:60`、`100:1` 仍返回 nil
  - 搜「复仇者联盟5」时资讯条目被硬过滤或显著降权；每源至少保留 1 条保底，正片/短剧/动画不整源消失
  - `bridge()` 行为与两个 `collect` 返回类型完全不变

### T02 — 历史页统计卡移除（需求②，P1）

- **依赖**：无（可与 T01 并行，建议紧随其后）
- **主改文件**：`CatFlix/LibraryView.swift`
- **核对文件**：`CatFlix/Theme.swift`、`CatFlix/HistoryContinueSection.swift`
- **工作内容**：
  1. 删除 body 第 27 行 `statsCard` 调用。
  2. 删除 `statsCard`（61-102）、`statNumber`（104-113）、`weekCounts`（263-270）、`weekTotal`（272）、`uniqueTitlesThisWeek`（274-277）、`weekRangeText`（279-282）、`weekdayFormatter`（284-289）、`weekdaySymbols`（291-296）、`barHeight`（298-300）。
  3. **保留** `dateFormatter`（16-20），仍被 `historySection` 第 201 行使用。
  4. 历史页副标题改为「最近看过的内容与观看记录」。
- **验收标准**：收藏页与历史页均不再出现「本周观看」卡片；历史列表日期仍正常显示；工程编译通过，无未使用符号警告导致的错误。

### T03 — TMDB 数据源开关与联动（需求③，P1）

- **依赖**：T01、T02 均非强依赖，但建议最后实现（改动面最大，便于独立验证）
- **主改文件**：
  - `CatFlix/TmdbConfig.swift`
  - `CatFlix/TmdbModels.swift`
  - `CatFlix/TmdbService.swift`
  - `CatFlix/SettingsView.swift`
  - `CatFlix/HomeView.swift`
  - `CatFlix/SearchView.swift`
  - `CatFlix/TmdbDetailView.swift`
  - `CatFlix/CalendarView.swift`
- **核对文件**：`CatFlix/ContentView.swift`、`CatFlix/Theme.swift`
- **工作内容**：按 §1.3.2 表格逐点实施；网络层 guard 优先，UI 联动随后；TMDB 代码只拦截不删除。
- **验收标准**：
  - 首次安装默认开启，老用户升级后行为不变
  - 关闭后：首页显示「TMDB 已关闭」空态且无 TMDB 请求；搜索仅「猫源」tab 且搜索正常；追剧日历完整可用；点进遗留 TMDB 详情不崩、显示关闭文案
  - 重新开启后：切回首页自动恢复并秒显缓存，搜索 TMDB tab 回归
  - `clearAllOverrides()` 不影响开关状态
  - 播放链路零改动，项目.yml / Node 引擎零改动

### 任务依赖图

```mermaid
graph LR
    T01["T01 搜索资讯治理 (P0)<br/>PlayBridgeService / MatchCollector / Models"]
    T02["T02 历史统计卡移除 (P1)<br/>LibraryView / Theme"]
    T03["T03 TMDB 开关与联动 (P1)<br/>TmdbConfig / TmdbService / Settings / Home / Search / Detail / Calendar"]
    T01 --> T03
    T02 --> T03
```

> 依赖说明：T03 不修改 T01/T02 的文件，技术上可并行；标记为依赖是为了让工程师**先验证前两项**，避免三个需求的问题叠加时难以定位回归。

### 依赖包

**无新增第三方依赖**。全部使用系统框架：SwiftUI / Foundation / UIKit；现有 `@AppStorage`、`NSRegularExpression`、`Task`、`URLSession` 均在 iOS 15.3 可用。

---

## 5. 共享知识（跨文件约定）

1. **开关 key 唯一**：`"catflix_tmdb_enabled"`，`TmdbConfig.enabledKey` 为唯一常量定义处；所有 `@AppStorage` 必须与之逐字一致。
2. **默认值必须为 true**：`TmdbConfig.isEnabled` 用 `object(forKey:) != nil` 区分"未设置"与 false；禁止直接 `bool(forKey:)` 返回。
3. **写入点唯一**：只有 `SettingsView` 的 Toggle 写该 key；其他视图只读 + `.onChange`。
4. **错误文案**：`TmdbError.disabled.errorDescription = "TMDB 数据源已关闭"`；首页空态文案统一为标题「TMDB 已关闭」，说明「可在 设置 → TMDB 数据 重新开启，也可以直接用「搜索」页的猫源 tab 找片」。
5. **关闭不等于删除**：TMDB View / Service / 路由 / `CacheStore` 快照全部保留；`clearAllOverrides()` 不碰开关；不主动清首页缓存。
6. **图片不拦截**：`TmdbImage` 不改，收藏页/日历已有海报继续可用。
7. **搜索层面**：`SearchRanking` 只服务 `collect(keyword:)`；`collect(media:)` 与 `bridge()` 不得引入资讯过滤，避免影响播放匹配。
8. **正则语义**：`[0-5]?\d` 允许 1~2 位秒/分（0-59）；按冒号数量区分 `M:S` 与 `H:MM:SS`；剧集标记守卫保持不变。
9. **保守原则**：不调整任何阈值；"时长明显短 + 弱资讯词"只降权不硬过滤；依赖 `fallbackByKey` 防止整源消失。
10. **可见性**：`SearchRanking` 内部新增常量用 `private static`，对外 API 签名不变。

---

## 6. 待明确事项（需主理人拍板，含建议默认值）

| # | 事项 | 我的建议默认值 | 理由 / 影响 |
|---|---|---|---|
| Q1 | TMDB 开关默认状态 | **开启（true）** | 老用户升级后体验不变；关闭是用户主动选择 |
| Q2 | 关闭后首页策略：空态 vs 保留缓存旧内容 | **友好空态（缓存保留不清）** | 用户主动关闭数据源后继续展示 TMDB 内容与意图矛盾；缓存保留使重开后秒显 |
| Q3 | 是否采用"时长短 + 任一资讯词放宽硬过滤" | **本轮不采用** | 弱词表含「官方/独家/新」，误杀正片风险高；建议先看正则修复后的真机效果，再评估"短时长 + 强资讯词"窄口径 |
| Q4 | `strongInfoWords` 是否采用建议的 6 词（造势/映前/补课/周边/预热/物料） | **采用 6 词** | 均为资讯语义强词，正片标题命中概率极低；若主理人更保守可只取用户点名的 4 词 |
| Q5 | 搜索页关闭后是"隐藏整个 Picker"还是"仅隐藏 TMDB 一段" | **隐藏整个 Picker** | 仅剩一个选项时 Segmented 控件无意义，隐藏更干净 |
| Q6 | 关闭后「接口配置」入口是否一并隐藏 | **保留** | 关闭态下用户仍可能需要改代理/API；隐藏会造成配置死锁 |
| Q7 | 历史页副标题文案是否同步修改 | **同步改为「最近看过的内容与观看记录」** | 删除"时长统计"后原文案与界面不符；风险极低 |
| Q8 | 是否在 `TmdbService.request` 加网络层 guard | **加** | 一处拦截所有调用点（含未来新增），成本低、兜底价值高；若主理人希望严格限制改动文件，可退化为仅在 4 个 UI 入口 guard |
| Q9 | 三段 `H:MM:SS` 是否也允许单数字（如 `2:1:5`） | **允许** | 按冒号数区分语义，无歧义；解析为 7265s，不会落入短时长过滤 |
| Q10 | 是否需要在本轮为正则补单元测试 | **不新增 Test Target** | `project.yml` 禁止改动；用 §T01 验收表中的样例在真机/调试面板手工验证 |
