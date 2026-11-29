# QA 测试报告 — CatFlix TMDB 版

| 项目 | 内容 |
| --- | --- |
| 文档类型 | QA 验证报告（接口实测 + 静态审查 + 构建配置核验） |
| 测试人 | 严过关（Yan，QA 工程师） |
| 被测版本 | TMDB 版（新增 6 / 修改 12，工程师寇豆码 IS_PASS:YES） |
| 最高验收标准 | **稳定性第一**：启动期零 Node、浏览零崩溃、播放链路不回退 |
| 测试环境 | Linux 沙箱（curl + Python 实测接口；无 Swift/XcodeGen 工具链，无法真机运行） |
| 测试轮次 | 第 1 轮（未进入第 2 轮） |
| **路由判定** | **ROUTE: Engineer**（发现 1 个源码 Bug，P1 命中率，不影响 P0 稳定性） |

> 说明：真机闪退/播放验证须在 IPA 交付后由用户完成。本报告职责为**构建前拦截**：接口字段一致性、编译期隐患、稳定性原则落实、构建配置一致性。

---

## 1. TMDB 接口与数据解析验证（实测）

全部使用 `api_key=7507cde1025c02b8cf583894e7b30cc4&language=zh-CN` 实测，均 **HTTP 200**。

### 1.1 接口验证结果表

| # | 接口 | HTTP | 条数 | 关键字段实测 | 结论 |
| --- | --- | --- | --- | --- | --- |
| 1 | `movie/now_playing?page=1` | 200 | 20 | `id,title,original_title,poster_path,backdrop_path,vote_average,vote_count,release_date,genre_ids,overview,adult,popularity,video,softcore` | ✅ |
| 2 | `movie/popular?page=1` | 200 | 20 | 同上（样例：钢铁侠 id=1726） | ✅ |
| 3 | `tv/popular?page=1` | 200 | 20 | `id,name,original_name,first_air_date,poster_path,backdrop_path,vote_average,vote_count,genre_ids,overview,origin_country`（**无 title/release_date**） | ✅ |
| 4 | `movie/top_rated?page=1` | 200 | 20 | 同电影字段（样例：蝙蝠侠 id=1560520，vote_average 9.078） | ✅ |
| 5 | `search/multi?query=流浪地球` | 200 | 7 | 含 `media_type`（movie/tv/person）、`title`/`name`、`release_date`/`first_air_date`、海报等 | ✅ |
| 6 | `movie/1300968?append_to_response=credits` | 200 | 1 | `genres:[{id,name}]`、`runtime`、`status`、`credits.cast`(91)/`credits.crew`(116)、`vote_*`、`overview` | ✅ |
| 7 | 图片 `images.tmdb.org/t/p/w500{poster_path}` | 200 | — | `image/jpeg`，149246 bytes | ✅ |
| 8 | 图片 `images.tmdb.org/t/p/w780{backdrop_path}` | 200 | — | `image/jpeg`，120717 bytes | ✅ |
| 9 | 备用域名 `image.tmdb.org/t/p/w500{...}` | 200 | — | `image/jpeg`，149246 bytes（回退可用） | ✅ |

### 1.2 字段映射一致性核对（实测 JSON ↔ `TmdbModels.swift`）

| 接口字段 | 模型属性 / CodingKey | 解码方式 | 一致性 |
| --- | --- | --- | --- |
| `id` | `id` | `flexInt` | ✅ |
| `title` / `name` | `title`（title 空则回退 `name`） | `flexString` | ✅ 兼容电影 `title` 与剧集 `name` |
| `original_title` / `original_name` | `originalTitle`（回退 `originalName`） | `flexString` | ✅ |
| `poster_path` | `posterPath = "poster_path"` | `flexString` | ✅ |
| `backdrop_path` | `backdropPath = "backdrop_path"` | `flexString` | ✅ |
| `vote_average` | `voteAverage = "vote_average"` | `flexDouble` | ✅ 实测为 number（7.7/9.078） |
| `vote_count` | `voteCount = "vote_count"` | `flexInt` | ✅ |
| `release_date` / `first_air_date` | `releaseDate`（回退 `firstAirDate`） | `flexString` | ✅ 剧集走 `first_air_date` |
| `genre_ids` | `genreIds = "genre_ids"` | `flexIntArray` | ✅ |
| `overview` | `overview` | `flexString` | ✅ |
| `genres[].id/name` | `TmdbGenre.id/name` | `flexInt`/`flexString` | ✅ 实测中文类型名（科幻/动作/冒险） |
| `credits.cast/crew` | `CreditsPayload.cast/crew → TmdbCredit` | `try?` 宽容 | ✅ |
| `credits[].id/name/character/job/profile_path/order` | `TmdbCredit` 同名字段 | `flex*` | ✅ 全部存在；crew 的 `character=null`、cast 的 `job=null` 由 `flexString` 安全转 `""` |
| `runtime` / `status` | 同名 | `try? decode ?? 0/""` | ✅ 实测存在 |
| `number_of_seasons` / `number_of_episodes` | 同名 | `try? decode ?? 0` | ✅ 电影详情无此字段，`?? 0` 兜底，UI 以 `>0` 隐藏 |
| `media_type`（仅 search/multi 有） | `mediaType = "media_type"` | `flexString` + 兜底 | ✅ 列表无此字段时用 `first_air_date` 兜底判 movie/tv，服务层再按端点覆盖 |

> 代理额外返回 `softcore` 字段，模型未声明，Codable 自动忽略未知键，**不影响解析**。

**结论：接口字段与 `TmdbModels.swift` 的 CodingKeys/解码字段全部一致，无需修改模型。** 图片 URL 拼接规则 `\(base)/\(size)\(path)` 与实测 URL 一致，主备域名均可用。

---

## 2. 静态代码审查发现

### 2.1 源码 Bug（需工程师修复）

#### BUG-1：PlayBridgeService 可信节点白名单永远匹配不上（P1，命中率/体验）

- **文件/行号**：`CatFlix/PlayBridgeService.swift:20-22`（`preferredNodeKeys` 定义）、`:68`（`bonus` 计算）
- **问题描述**：
  - `preferredNodeKeys = ["nodejs_appv7zhuijudaren", "nodejs_libvio", "nodejs_wogg"]` 用的是**无前缀** key；
  - 而 `ApiService.search` 传入的 `source` 来自 `SourceManager.sources`，其 key 由 `SourceManager.applyNodeSites`（`SourceManager.swift:70`）构造为 `"node_\(site.key)"`，即实际 key 为 `node_nodejs_wogg` 等**带 `node_` 前缀**的值（已核对 `sites.json` 中 3 个白名单站均存在，原始 key 确为 `nodejs_wogg` 等）；
  - 因此第 68 行 `preferredNodeKeys.contains(source.key)` **恒为 false**，`bonus` 永远为 0。
- **实际 vs 预期**：预期优先选中实测能出 m3u8 的白名单站（设计文档 §6.2，注释也写明"可信节点立即停止"）；实际白名单加权失效，多源完全匹配时可能无法优先命中可播放站，降低命中率。
- **影响等级**：**P1**（命中率/体验）。**不影响 P0 稳定性**：不导致崩溃、不影响启动期零 Node、不影响编译。`SourceManager.defaultNodeKey`（`SourceManager.swift:86-89`）存在**同款无前缀白名单**问题（既有代码），工程师新增本文件时沿用了该模式。
- **建议修法**（二选一）：
  - 在比较处剥前缀：`:68` 改为
    `let bareKey = source.key.hasPrefix("node_") ? String(source.key.dropFirst(5)) : source.key`
    `let bonus = preferredNodeKeys.contains(bareKey) ? 10 : 0`
  - 或将白名单常量直接写为带前缀值：`"node_nodejs_appv7zhuijudaren"` 等。
  - 若一并修 `defaultNodeKey`，需同步把 `:86` 的 preferred 改为带前缀（或比较时剥前缀），两处保持一致。

### 2.2 测试代码 Bug

无。本次为 Swift/iOS 工程，Linux 无 Swift 工具链与 XCTest 运行环境，未编写自动化测试代码；采用接口实测 + 静态审查替代。

### 2.3 设计问题 / 需真机验证事项（非 Bug，不阻塞构建）

| # | 事项 | 说明 |
| --- | --- | --- |
| D-1 | 中文标题去噪归一化 | `PlayBridgeService.normalized()` 用 `CharacterSet.alphanumerics.inverted` 分割。中文汉字属 Unicode Letter 类别通常被保留，但**中英文标题命中率（S05）必须在真机 A/B 验证**；纯符号/数字混合标题表现建议实测。 |
| D-2 | 桥接跨源会触发 Node | `PlayBridgeService.bridge` 遍历所有 `searchable` 源（含 node 源），`ApiService.search` 对 node 源会 `ensureStarted()`。这符合 P-02「点播放后才启动 Node」，**启动期零 Node 不受影响**；但首次点播放可能触发 Node 冷启动，属预期内存峰值点，真机需关注。 |
| D-3 | 首页"我在追的"角标 | `HomeView` 轮播中"我在追的"为展示型标签，点击整卡进入详情；追剧切换在详情页完成。属 P1 交互取舍，非缺陷。 |

### 2.4 稳定性原则核验（P-01~P-09）

| 原则 | 核验结果 | 证据 |
| --- | --- | --- |
| P-01 启动期零 Node | ✅ 通过 | `HomeView`/`ContentView`/`CatFlixApp` 启动路径只走 `TmdbService`/`SourceManager.load()`（纯文件读 sites.json）。全局 grep：`ApiService.fetchList`/`NodeCatClient`/`NodeRunner` 在首页三文件中**零调用**；`SearchView` 的 `ApiService.search` 仅在用户显式选「猫源」页签搜索时触发。 |
| P-02 Node 懒加载 + fail-soft | ✅ 通过 | Node 仅在 `ApiService.search/detail/resolvePlayGroups` 命中 node 源时触发；`NodeRunner.ensureStarted` 中 dlopen/dlsym 失败仅记日志返回 false，不崩。 |
| P-03 保留加固项 | ✅ 通过 | `project.yml` `link:false`、`embed:true`；`NodeRunner` dlopen/dlsym、后台线程 8MB stack、不设 `--max-old-space-size`、fd 重定向均保留。 |
| P-04 单一 present 权威 | ✅ 通过 | `AppRoute` 新增 `.tmdbDetail`，`ContentView.routeView` 与 `Store.AppRoute.id` 两处 switch **全覆盖 4 个 case**；详情/搜索统一由 `selection.route` 驱动；播放器走 `PlayerPresenter` UIKit 直 present。 |
| P-05 先关再开 0.45s | ✅ 通过 | `TmdbDetailView.play()`、`SearchView.openTmdbDetail/openMaoDetail`、`DetailView.play()` 均在 dismiss/设 route 前用 `DispatchQueue.main.asyncAfter(0.45s)`。 |
| P-06 timeout + 失败降级 | ✅ 通过 | `TmdbService.request` 设 `timeoutInterval=20` + `Net.session` 30/60s；失败抛 `TmdbError`（可捕获）；`MediaList`/`DetailPayload`/`CreditsPayload` 与 `flex*` 全程宽容解码，**无强制解包/强转**；首页逐栏目独立 `@State` 降级 + 重试。 |
| P-07 列表/图片异步 | ✅ 通过 | `ScrollView`+`LazyVGrid`+`AsyncImage`/`TmdbRemoteImage`（双域名回退、占位、失败态）。 |
| P-08 iOS 15 API 边界 | ✅ 通过 | 全局排查无 `NavigationStack`/`presentationDetents`/`ContentUnavailableView` 等 iOS16+ API；仅出现 `.foregroundStyle`、`.submitLabel`（均 iOS 15+）；Swift 5.9。 |
| P-09 配置集中 | ✅ 通过 | apikey 全局仅 `TmdbConfig.swift:14` 一处硬编码（grep 确认）；baseURL/图片域名集中于 `TmdbConfig`，支持 UserDefaults 覆盖（`SettingsView` 提供配置入口）。 |

---

## 3. 构建配置一致性核验

| 检查项 | 结果 | 说明 |
| --- | --- | --- |
| Bundle ID 两处一致 | ✅ | `project.yml` 显式 `PRODUCT_BUNDLE_IDENTIFIER: com.catflix.catflix`；`Info.plist` 用 `$(PRODUCT_BUNDLE_IDENTIFIER)` 变量引用，**改一处即两处生效**。 |
| 显示名 catflix | ✅ | `Info.plist CFBundleDisplayName = catflix`（小写）。 |
| 版本 2.0 / 20 | ✅ | `CFBundleShortVersionString=2.0`、`CFBundleVersion=20`。 |
| PRODUCT_NAME 未变 | ✅ | `project.yml PRODUCT_NAME: CatFlix`，保证 scheme/archive/`CatFlix.ipa` 产物名不变。 |
| build-ipa.yml 未改 | ✅ | scheme `CatFlix`、产物 `CatFlix.ipa`、artifact 名均与 `PRODUCT_NAME` 一致，无需调整。 |
| build-local.sh 一致 | ✅ | 同样使用 `-scheme CatFlix` 与 `CatFlix.ipa`，与上面一致。 |
| framework embed/link | ✅ | `embed:true` + `link:false` + `codeSign:false` 加固保留；`FRAMEWORK_SEARCH_PATHS` 与 `LD_RUNPATH_SEARCH_PATHS` 完整。 |
| resources 声明 | ✅ | `index.js`/`engine-boot.js`/`sites.json` 3 项显式声明未破坏，与 `NodeRunner`/`SourceManager` 的查找路径匹配。 |
| 新增 swift 自动包含 | ✅ | `sources: - path: CatFlix` 且 `excludes` 仅 `Info.plist`/`*.md`，6 个新增 `.swift` 会被 XcodeGen 自动纳入，**无需手动列举**。 |
| deploymentTarget | ✅ | iOS 15.0（`project.yml` 两处 + `Info.plist MinimumOSVersion=15.0`），覆盖真机 15.3。 |

> 构建配置整体一致，**无阻断构建的问题**。Linux 无 XcodeGen/Xcode，无法执行 `xcodegen generate` + `xcodebuild` 实测，需由 CI/本地 Mac 构建确认编译通过（重点观察 BUG-1 修复是否引入编译错误）。

---

## 4. 路由判定

```
ROUTE: Engineer
```

**判定依据**：静态审查发现 1 个确凿的源码 Bug（BUG-1，`PlayBridgeService.swift:20-22,68`）——预期行为（优先可信节点）与实际行为（bonus 恒 0）不符，属源码逻辑错误，非测试代码问题、非设计取舍。按智能路由规则交工程师修复。

**严重性说明**：BUG-1 为 P1 命中率问题，**不阻断构建、不影响 P0 稳定性（启动期零 Node / 零崩溃 / 播放不回退）**。鉴于用户已折腾 10 版且情绪不佳、稳定性为最高标准，主理人可权衡：
- 若追求命中率最优 → 转工程师修 BUG-1 后进入第 2 轮回归（改动极小，风险低）；
- 若优先尽快交付稳定版 → 可将 BUG-1 记为遗留问题，本版照常构建交付（不影响稳定性验收）。

---

## 5. 遗留风险

| # | 风险 | 等级 | 备注 |
| --- | --- | --- | --- |
| R-1 | BUG-1 白名单加权失效，多源命中时可能非最优站 | P1 | 见 2.1；不影响稳定性 |
| R-2 | 真机闪退/播放未验证 | 阻断交付判定 | Linux 无法运行 iOS App，须 IPA 交付后用户完成连续启动/切换 20 次、快速滚动、点播放全链路验证 |
| R-3 | 代理单点依赖 | P1 | `api.tmdb.org`/`images.tmdb.org` 为唯一数据源；已提供备用图片域名与配置入口，但 API 无自动切换；代理失效首页走占位+重试 |
| R-4 | 中文标题匹配命中率 | P1 | 见 D-1，需真机 A/B；未命中已有中文提示，不白屏不崩 |
| R-5 | 首次点播放触发 Node 冷启动 | P1 | 见 D-2，属设计预期；真机关注内存峰值与 Jetsam |
| R-6 | `xcodebuild` 编译未实测 | 阻断构建判定 | 无 Mac 工具链；需 CI 确认新增 6 文件参与编译且零错误 |

---

## 6. 测试结论摘要

- **接口验证**：9 项全部 HTTP 200；字段映射与模型**完全一致**，图片主备域名可用 → **PASS**
- **静态审查**：稳定性原则 P-01~P-09 **全部落实**；编译期签名/switch 覆盖/注入完整；发现 1 个 P1 源码 Bug（BUG-1）
- **构建配置**：Bundle ID、显示名、版本、产物名、framework、resources、sources 全部一致 → **PASS**
- **路由**：**ROUTE: Engineer**（BUG-1，可由主理人权衡是否本轮修复）
