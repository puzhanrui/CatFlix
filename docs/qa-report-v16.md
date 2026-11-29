# QA 审查报告 — v16（匹配资源列表页 + 底部导航重构）

| 项目 | 内容 |
| --- | --- |
| 文档类型 | QA 严格审查（**12 文件逐文件编译期拦截** + 逻辑审查 + 零回归核验） |
| 测试人 | 严过关（Yan，QA 工程师） |
| 被测改动 | 12 文件：新增 3（MatchCollector 240行 / MatchResourcesView 333行 / MatchResourceRow 86行）+ 修改 9（Models / PlayBridgeService / Store / ContentView / TmdbDetailView / HomeView / LibraryView / PlayerHubView / Theme），+298/-139 |
| 设计/PRD | `docs/arch-design-matchpage-nav.md`、`docs/prd-increment-matchpage-nav.md` |
| 测试环境 | Linux 沙箱（**无 Swift/XcodeGen/真机**，纯静态审查） |
| 测试轮次 | 第 1 轮 |
| **路由判定** | **ROUTE: NoOne**（编译期无阻断错误，可立即发 CI 构建；2 项非阻断观察列遗留） |

> **给主理人的一句话**：本轮逐文件严格审查，**编译期未发现确定性错误**——并发（`withTaskGroup`/哨兵/`@unchecked Sendable`）、memberwise init 可见性、新增类型引用、AppRoute 新 case 全 switch、`if case .xxx? = route` 模式、iOS15 API 全部闭合。历史 4 类编译坑无复现。**可立即构建，不必再等修改。** 仅列 2 项非阻断观察（Sendable 严格模式告警风险、换源数量不变不重载）供后续优化。

---

## 1. 新增文件逐行编译审查

### 1.1 MatchCollector.swift（并发核心）

| # | 检查项 | 代码 | Swift 5.9 核对 | 结论 |
| --- | --- | --- | --- | --- |
| 1 | `withTaskGroup` 语法 | `await withTaskGroup(of: BatchResult.self) { group in ... }` | `BatchResult: @unchecked Sendable` 满足 `ChildTaskResult: Sendable` **硬约束**；body 闭包返回 `[SearchOutcome?]`，与标注 `let outcomes: [PlayBridgeService.SearchOutcome?]` 一致 | ✅ |
| 2 | `group.addTask {}` 返回类型 | 闭包内构造 `BatchResult(outcome: outcome)` | 子任务返回 `BatchResult`，与 `of:` 一致；`ApiService.search(source: MaoSource, keyword: String, page:Int=1) async throws -> [VideoItem]`（ApiService.swift:57）参数标签/类型匹配，`try? await` + `?? []` 得 `[VideoItem]` | ✅ |
| 3 | 哨兵 sleep 类型 | `Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))` | `remaining` 为 `TimeInterval`(Double)，乘 1e9 后 `UInt64(Double)` 显式构造合法；`remaining = max(0, timeIntervalSinceNow)` 保证非负，另有 `if remaining > 0` 守卫 | ✅ |
| 4 | `group.next()` / `cancelAll()` | `while let result = await group.next() { if result.outcome == nil { group.cancelAll(); break }; collected.append(result.outcome) }` | `next()`→`BatchResult?`，`while let` 解包合法；`cancelAll()` 为 TaskGroup 实例方法，body 内调用合法；`Optional == nil` 比较合法 | ✅ |
| 5 | **memberwise init 可见性** | `PlayBridgeService.SearchOutcome(title:source:items:)` 从外部构造 | `SearchOutcome` 本轮由 `private` 提升为 `internal`，3 字段均 `let`（internal）；struct memberwise init 默认 internal → **同 module（App target）外部可构造** | ✅ 关键通过 |
| 6 | `progress` 闭包 | `progress: ((Int) -> Void)? = nil`，调用 `progress?(bestByID.count)` | 非逃逸可选闭包，函数体内同步多次调用合法，无需 `@escaping` | ✅ |
| 7 | key path | `Set(bestByID.values.map(\.groupKey)).count` | `bestByID.values` 为 `Dictionary.Values`（Sequence），`.map(\.groupKey)` key path 合法，`String` Hashable → `Set` 合法 | ✅ |
| 8 | `MatchEntry(...)` 构造 | 5 参数 `source/item/score/sourceLabel/groupKey` | 与 Models.swift `MatchEntry` **5 个存储属性一一对应**；`id` 为计算属性不进 memberwise init → 合法 | ✅ |
| 9 | `MatchCollection()` 空构造 + 逐字段赋值 | `var collection = MatchCollection()` 后赋 `entries/truncated/duration/sourceCount/hint` | 显式 `init() {}`，5 属性全 `var` 带默认值 → 合法 | ✅ |
| 10 | `self` 用法 | 全 `static` 方法（collect/label/isFastEnough）+ `private init(){}` | 无实例方法调用 `self` 问题；`Self.label(...)`/`Self.xxx` 静态引用合法 | ✅ |
| 11 | 复用成员可见性 | `bridge.candidateTitles/searchPool/matchScore/maxSources/concurrencyLimit`、`PlayBridgeService.isPreferredNode/tier` | diff 确认全部由 `private` 提升为 `internal`（`static let`/`let`/`func`/`static func`），跨文件访问闭合 | ✅ |
| 12 | iOS15 / 历史坑 | `stride`/`prefix`/`compactMap` 等 | 无 iOS16+ API；无 Character/String 混用；`.map(\.groupKey)` 用 key path 规避元组歧义 | ✅ |

> **保守提示（非阻断）**：`group.addTask` 闭包捕获 `source: MaoSource`（struct+Codable+Hashable，**未显式 Sendable**）。本项目 `SWIFT_VERSION: 5.9`、未开 `SWIFT_STRICT_CONCURRENCY=complete`/warnings-as-errors → minimal 模式**仅告警、不导致构建失败**（与 v15 同类）。若 CI 额外加严格并发 flag 才需处理，建议后续给 `MaoSource`/`VideoItem` 补 `: Sendable`。

### 1.2 MatchResourcesView.swift

| # | 检查项 | 结论 |
| --- | --- | --- |
| 1 | `Task<Void, Never>` + `loadTask = Task { ... }` | ✅ Task 闭包末句 `await MainActor.run {...}` 返回 Void，推断 `Task<Void, Never>`，与 `@State var loadTask` 类型匹配 |
| 2 | `Task.isCancelled` / `await MainActor.run` | ✅ Swift 5.5+/iOS15 合法；`guard !Task.isCancelled else { return }` 在 Task 闭包内合法 |
| 3 | `progress` 闭包捕获 `state` | ✅ `let state = loadState`（`MatchLoadState` ObservableObject class 实例），闭包捕获引用合法；`DispatchQueue.main.async { state.foundCount = count }` 合法 |
| 4 | `@StateObject` + `@State` 并存 | ✅ `loadState`/`loadTask`/`preferOriginal`/`filterGroupKey`/`showSources` 独立声明，无冲突 |
| 5 | `.onChange(of:) { _ in }` | ✅ **iOS15 单参闭包**；全工程 `SearchView:98`、`CatFlixApp:36` 均为单参，写法一致（双参是 iOS17） |
| 6 | `.sheet(isPresented:) { SourcesView() }` | ✅ iOS15 写法，`SourcesView` 存在（SourcesView.swift:3） |
| 7 | `ForEach(visibleGroups)` / `ForEach(allGroups)` | ✅ `MatchGroup: Identifiable`（`id = key`），`private` 类型仅文件内使用，合法 |
| 8 | `filterChip` 显式 return | ✅ `private func ... -> some View` 内 `return Button {...} label: {...}` 显式返回合法；`filterGroupKey == key`（两个 `String?`）Optional 相等比较合法 |
| 9 | `EmptyStateView(...){...}` 尾随闭包 | ✅ 核对定义（Theme.swift:401）：`let systemImage/title/message`、`var buttonTitle: String? = nil`、`var action: (() -> Void)? = nil` —— 4 标签 + 尾随闭包匹配 `action`，签名逐项吻合 |
| 10 | `MatchResourceRow(entry:){ play(entry) }` | ✅ 核对定义：无显式 init，`let entry`/`var onTap: () -> Void` 合成 memberwise init，尾随闭包匹配 `onTap` |
| 11 | 日志/看门狗打点 | ✅ `AppLogger.setScreen(_:)`（AppLogger.swift:89）、`AppLogger.log`、`WatchdogSnapshot.mark(.playTapped,...)` 签名匹配 |
| 12 | iOS15 API | ✅ `AsyncImage`/`.foregroundStyle`/`NavigationView`规避/`CircularProgressViewStyle` 均 iOS15 合规 |

### 1.3 MatchResourceRow.swift

- 构造与字段：`entry.item.vod_name/vod_pic/vod_remarks`（VideoItem 字段存在，`vod_remarks` 为 `String?`，`if let` 合法）✅
- `SourceChip(text:)`（Theme.swift:381 新增，`let text: String`）✅
- `AsyncImage(url: URL(string: ...)) { phase in switch ... }`：`.success/.failure/default` 覆盖 `AsyncImagePhase` 全 case，iOS15 ✅
- AppTheme 符号 `stroke/cardFill/accent/ink/secondary/placeholder` 全部存在（Theme.swift:58-72）✅

---

## 2. 修改文件编译审查

| 文件 | 审查项 | 结论 |
| --- | --- | --- |
| **Models.swift** | `MatchEntry: Identifiable, Hashable`（5 字段全 Hashable，合成 OK）；`MatchCollection`（纯值类型、无 Codable，`init(){}` + 默认值）；`LibraryMode: Equatable`（无关联值，合成 OK）；`grouped() -> [(String,[MatchEntry])]` | ✅ 无新增 CodingKeys，无 Codable 隐患 |
| **Store.swift** | `AppRoute` 新 case `.matchResources(TmdbMedia)`/`.calendar`，`id` switch 全覆盖（6 case）；`matchMedia`/`showCalendar` getter 用 `if case .xxx(let v)? = route`（`route: AppRoute?`，`?` 后缀匹配 Optional.some）✅；setter `newValue.map{...}` / `else if case .calendar? = route { route=nil }` 合法 | ✅ |
| **ContentView.swift** | `bottomBarHeight/bottomTabBar/floatingSearch(geo:)` 接受 `GeometryProxy`，`56 + geo.safeAreaInsets.bottom`（Int 字面量隐式转 CGFloat）✅；`tabs` 元组数组 `ForEach(Array(tabs.enumerated()), id:\.offset){ index, item in }` 元组解构合法（原写法同款）；`item.icon/item.title` 命名元组访问 ✅；`case .matchResources/.calendar` 已加入 switch（全 6 case）；`.foregroundStyle(AppTheme.secondary)` iOS15 ShapeStyle ✅；`.fullScreenCover(item: Binding(...))` ✅ | ✅ |
| **HomeView.swift** | DiscoverView 已注入 `@EnvironmentObject var selection`（第7行），`selection.showCalendar = true` 合法；日历按钮仅设 route，**无 ApiService/NodeRunner 调用** | ✅ |
| **LibraryView.swift** | 自定义 `init(mode: LibraryMode = .favorites)`：带默认值属性 `mode`/`dateFormatter` 自动初始化，`@EnvironmentObject` 包装属性无需显式赋值（SwiftUI 标准写法）✅；`switch mode` 覆盖 `LibraryMode` 全部 2 case；旧 `LibraryView()` 因默认参数仍编译（全工程仅 ContentView 两处带参调用）✅ | ✅ |
| **Theme.swift** | `SourceChip` 新组件用 `AppTheme.pink`（存在），dynamic 色板闭包未改；`EmptyStateView` 未改 | ✅ |
| **TmdbDetailView.swift** | `play()` 改为非 async、移除 `@MainActor`；Button action `play()` 纯调用（line104，无 `await`）✅；删除的 `isBridging/bridgeMessage` 无残留引用（grep 确认）；`sel.matchMedia = target` setter 存在 | ✅ |
| **PlayerHubView.swift** | 仅标题文案「播放器」→「资源」，无符号改动 | ✅ |

### 通用检查

| 项 | 结论 |
| --- | --- |
| Optional / Character-String（历史坑） | ✅ `if case .xxx? = route` 模式规范；无 `firstIndex(of:)` 传 Character；无 `String?→String` 强塞 |
| 方法签名改动调用点同步 | ✅ `play()`（单调用点纯调用）、`LibraryView(mode:)`（2 处）、`MatchEntry(...)`（1 处）全同步 |
| iOS16+ API 越界 | ✅ 全工程 grep 无 `NavigationStack`/`ContentUnavailableView`/`presentationDetents`/双参 onChange |
| AppRoute switch 覆盖 | ✅ `ContentView.routeView` 覆盖全部 6 case；`Store.id` 全覆盖 |

---

## 3. 逻辑正确性审查

| 模块 | 检查项 | 结论 |
| --- | --- | --- |
| 匹配页流程 | 点播放→dismiss→0.45s→`matchMedia`→`.matchResources` | ✅ `TmdbDetailView.play()` 与 v15 同款"先关再开"；`sel.matchMedia` setter 置 `route=.matchResources` |
| | 点条目→dismiss→0.45s→`setActive`→`.detail` | ✅ `MatchResourcesView.play(entry)`：`sm.setActive(sourceKey)` + `sel.selectedItem = item`；**已确认 `selectedItem` setter 置 `route=.detail($0)`**（Store.swift:179），进入真实猫源详情，非播放器 |
| | header 透传链路 | ✅ `DetailView`/`PlayResolver`/`PlayBridgeService`/`PlayerPresenter`/`SecureHLSLoader` 本轮 git diff 未触碰（下方零回归） |
| 提前结束三触发 | 取消/超时/上限/T3 | ✅ 批边界 + 批后双重检查 `Task.isCancelled`/`Date()>=deadline`/`bestByID.count>=limit`/`isFastEnough`（12对+8条+3源）；哨兵批级竞速到点 `cancelAll()` 收口，不会干转圈 |
| 去重/分组/排序 | 键 `source.key::vod_id`；分组 `groupKey=source.key` | ✅ 同键留最高分；组排序 tier→maxScore降序→label升序，组内 score降序→片名升序；截断保留可信源在前 |
| 空态/重试/换源/取消 | | ✅ emptyView +「用原名重试」(`preferOriginal` 提到最前)；换源 sheet + `onChange` 重载；加载中「取消返回」→ `closePage()` 先 cancel Task 再 dismiss |
| 底部导航五 tab | 视频/收藏/历史/资源/设置 | ✅ ContentView switch 0-4 映射正确；`selectedTabV2` 新 key 避免旧索引错位 |
| 日历入口 | DiscoverView 顶部按钮 | ✅ 仅设 `showCalendar=true`→`route=.calendar`，ContentView 包 ZStack + 关闭按钮 |
| 悬浮搜索 | bottomTrailing 定位 | ✅ `selection.showSearch=true`，位于 ZStack 层不随内容滚动 |
| 首页零 Node | DiscoverView/HomeView 无 Node 调用 | ✅ grep 确认 v16 改动仅加日历按钮（设 route），无 `ApiService.fetchList`/`NodeCatClient`/`NodeRunner.ensureStarted` |

> **非阻断观察 OBS-1**：`.onChange(of: sourceManager.sources.count)` 仅监听源**数量**变化。若"换源"是**编辑现有源但数量不变**（如改 URL），不会触发重载，列表保留旧结果。属 P1 最小实现取舍，主流程（增删源）不受影响。
> **非阻断观察 OBS-2**：`.onAppear` 无条件 `startLoad`，与 `.onChange` 可能在视图出现瞬间触发两次 `startLoad`；但 `startLoad` 首句 `loadTask?.cancel()` 会取消前者，无重复结果或野指针回调。

---

## 4. 零回归核验（git diff --stat / --name-only）

改动范围 = 12 文件（9 修改 + 3 新增）+ docs（untracked，不参与编译）。以下要求零回归文件**均未改动**：

| 文件 | 结果 |
| --- | --- |
| NodeRunner.swift / engine-boot.js | ✅ 未改 |
| DetailView.swift（猫源详情）/ PlayResolver.swift | ✅ 未改（注：改的是 TmdbDetailView.swift，预期内） |
| PlayerPresenter.swift / SecureHLSLoader.swift | ✅ 未改（header 透传链路完好） |
| Logging/（AppLogger/CrashReporter/WatchdogSnapshot/LogExporter/LogCenterView） | ✅ 未改 |
| Subscription/ | ✅ 未改 |
| ApiService.swift / Net.swift | ✅ 未改 |
| project.yml / Info.plist | ✅ 未改（Bundle ID/版本/显示名/resources/sources 稳定） |

---

## 5. 遗留风险

| # | 风险 | 等级 | 说明 |
| --- | --- | --- | --- |
| R-1 | `MaoSource`/`VideoItem` 非 Sendable 捕获 | 低 | §1.1 #12 保守提示，Swift 5.9 minimal 模式仅告警；若 CI 加严格并发 flag 会告警（非错误）。建议后续补 `: Sendable` |
| R-2 | 换源数量不变时不重载（OBS-1） | 低 | 编辑现有源 URL 后匹配页不自动刷新，可点刷新按钮手动重跑 |
| R-3 | 真机编译未实测 | 高 | Linux 无 Xcode；本轮编译期逐项闭合、信心高，但 12 文件大改务必 CI 先编译 |
| R-4 | 并发匹配真机体感未验证 | 中 | 8s/15s 超时、哨兵提前收口、匹配列表命中率需真机确认（v14 桥接转圈已改页） |
| R-5 | 深色模式新页（匹配页/TabBar）回归 | 中 | SourceChip/EmptyStateView/悬浮搜索用 AppTheme 动态色，需真机逐屏确认 |

---

## 6. 路由判定

```
ROUTE: NoOne
```

**依据**：本轮 12 文件逐文件严格审查，**编译期未发现确定性错误**——并发三件套（`withTaskGroup`/哨兵 sleep/`@unchecked Sendable`）、memberwise init 可见性提升、新增类型引用闭合、AppRoute 全 switch、`if case .xxx? = route` 模式、iOS15 API、历史 4 类编译坑（Character/String、String?→String、Codable、init self 顺序）均无问题；零回归核验通过，header 透传/Node 加载/订阅/日志/Bundle 配置全部未触碰。**可直接进入 CI 构建（第 2 轮真机回归）。** R-1/R-2 为非阻断优化项，不耽误构建；真机体感与深色回归留待 IPA 交付后验证。
