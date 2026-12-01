# CatFlix 换源失效 & 配置站点缺失 — 底层架构修复方案

> 架构师：高见远（Gao） · 版本 v1.0 · 目标：对齐 MiraPlay「提交 md5 源 → 不重启 App → 站点列表立刻切换 + 新源自带配置入口」
>
> 本文只做设计，不含实现代码。所有结论均基于逐行源码核对，不推翻已确认的铁证。

---

## 0. 结论先行（给主理人/用户）

| 问题 | 根因（已确认） | 本次方案 | 用户可感知结果 |
|---|---|---|---|
| Bug 1 配置站点不显示 | `fetchSites()` 第 73 行 `filter { $0.searchable != 0 }` 把 `searchable=0` 的「配置\|中心」永久剔除 | 新增 `fetchAllSites()`，菜单/源列表走全量，搜索/播放/豆瓣继续走可搜索 | 左上角出现「配置\|中心」，点击打开脚本自带配置 WebView |
| Bug 2 换源没变化 | `refreshScript()` 418-461 行：引擎 5s 预热后恒为 `.ready` → 永远命中「只落盘 + 用旧引擎拉旧 /config + 提示重启」分支；`resetForSourceSwap()` 无法终止 `node_start` 线程 | **engine-boot.js 进程内热重载**（保留 node 进程，换脚本模块） | 提交后站点列表**当场变成新源**，无需杀进程、无需重启 App |

**选定方案：方案 1（engine-boot.js 层热重载），一行理由：nodejs-mobile 下"重启 Node 进程"= `process.exit()` = 杀掉整个 App，只有在同一 Node 进程里换 require 的脚本模块才能做到真正的不重启生效——这正是 MiraPlay 能做到的唯一合理解释。**

---

# Part A：系统设计

## 1. 实现方案（Implementation Approach）

### 1.1 硬约束分析：为什么方案 2 / 方案 3 不成立

| 候选 | 评估 | 结论 |
|---|---|---|
| **方案 2 双实例/换端口** | `node_start` 是 nodejs-mobile **单进程单运行时**入口（`dlopen` + `dlsym` + 阻塞线程）。再起一个实例要么 `dlopen` 第二份 framework（V8 双堆、内存翻倍，iOS 15.3 真机 OOM 高危），要么在旧进程未退时再 `node_start` → 与旧线程争抢全局状态。且"停旧进程"仍是 solve 不了的问题。`NodeRunner.port` 静态常量、`baseURL` 计算属性都要重构，`NodeCatClient`/所有视频请求都要跟着改端口 | ❌ 否决：风险高、收益为零 |
| **方案 3 软重启引擎（停引擎→再起）** | 源码 `resetForSourceSwap()` 注释已承认：`node_start` 同步阻塞在独立线程，`Task.cancel` **无法终止**；nodejs-mobile **没有 `node_stop`**。唯一能"停 Node"的手段是脚本内 `process.exit()`——那会把整个 iOS App 进程一起干掉，等同于用户手动杀 App，正是本次要消灭的体验 | ❌ 否决：nodejs-mobile 下不存在真正的软重启 |
| **方案 1 进程内热重载** | Node 进程活着，`node_start` 不调第二次；通过**清 require cache + 重新 require 新脚本**让新脚本的路由/服务替换旧服务。触发走 engine-boot 自建的**独立控制端口**，不碰猫源 19788。宿主桥接（`catServerFactory` / `root.__CATFLIX_STARTED__`）engine-boot 已完全掌控，两种猫源形态可在同一入口统一 | ✅ **选定** |

**关键洞察（为什么这是唯一正确解）**：MiraPlay 之所以能"填地址点提交、不退出 App、发现页立刻变"，不是因为它能重启 Node，而是因为它的 `engine-boot.js`（与 CatFlix 同源）在**同一个 Node 进程里完成了脚本模块替换**。CatFlix 的 engine-boot.js 已经具备实现这件事的**全部钩子**，只是没接上 `reload` 端点：

1. `installInstanceTagHeader()` 包裹 `http.ServerResponse.writeHead` —— 所有响应（含控制端点）天然带实例代号；
2. `installHostBridge()` 提供 `root.catServerFactory`（engine-boot 自建 `http.createServer`）—— **旧 server 可被登记与关闭**；
3. `installHostBridge()` 的 `Module._load` hook 用 `root.__CATFLIX_STARTED__` 门控 `start()` —— **重置该标志即可让新源重新 start()**，老源自启动则天然不需要；
4. 所有守护都是 Symbol 幂等 + fail-open —— 重复加载不会重复包裹原型，安全。

### 1.2 热重载架构（A 部分核心）

**总体思路：`node_start` 只启动一次；换源时"换掉 Node 里跑的那份脚本"，而不是"换掉 Node 进程"。**

```
Swift 订阅页                engine-boot.js(常驻 Node 进程)         猫源服务
   │                                │                            │
   │ 下载+MD5校验                    │                            │
   │ 写 pkg/index.next.js（暂存）    │                            │
   │ POST :19789/__catflix_reload ──▶│                            │
   │                                │ ① server.close()+断 socket │◀── 旧 server(19788)
   │                                │ ② 清 pkg/* 的 require.cache │
   │                                │ ③ __CATFLIX_STARTED__=false  │
   │                                │ ④ Module._load(next,main)   │
   │                                │    ├ 老源：自启动            │
   │                                │    └ 豆儿源：hook 调 start() │
   │                                │ ⑤ 等新 server listen(19788) │▶── 新 server(19788)
   │ ◀── {ok, generation+1, tag} ───│                            │
   │ GET /config（新引擎）──────────────────────────────────────▶│
   │ ◀── 新站点（含配置站点）──────────────────────────────────────│
   │ commit: index.next.js → index.js                            │
   │ replaceAllSources（全量）→ 首页菜单立即刷新                    │
```

#### 1.2.1 engine-boot.js 新增 `installHotReload()`（在 `installAll()` 中 `installHostBridge()` 之后安装）

| 子能力 | 实现要点 | 依赖的现有钩子 |
|---|---|---|
| **① 旧 server 登记 & 关闭** | 预加载时包裹 `net.Server.prototype.listen`：原样调用后把 `this` 记入 `sourceServers:Set`；在 `'connection'` 事件登记 socket 到 `liveSockets:Set`（`close` 时移除）。**控制端口 server 用引用排除**。旧 server 关闭 = 逐个 `server.close()` + 强制 `socket.destroy()`（规避 keep-alive 让 `close()` 挂起），2s 超时后强推 | `catServerFactory` 由 engine-boot 自建 `http.createServer`，必被 listen 包裹捕获；老源自启动 Fastify 也走 `net.Server.listen`，同样捕获 |
| **② require cache 失效** | 启动时快照"保留集"= `engine-boot.js` 自身 + Node 核心模块。reload 时遍历 `require.cache`，删除所有路径在 `pkg/`（nodeHome 下）且不在保留集的键。**模块 body 重新执行 → 新脚本生效** | 现有守护用 `Symbol.for` 幂等，重执行不重复包裹 |
| **③ 统一启动入口 `bootstrap(scriptPath)`** | 清 cache → `root.__CATFLIX_STARTED__ = false` → `Module._load(scriptPath, null, true)`。传 `isMain=true` 复用 `installHostBridge` 的 `bridgedLoad`：老源（无 `exports.start`）require 即自启动；豆儿源（`exports.start`）由 hook 自动 `start()`，注入同一套 `catServerFactory`/`catDartServerPort`/`messageToDart`。**两种形态零侵入统一，不改猫源脚本一个字节** | `installHostBridge` 的 `Module._load` hook + `__CATFLIX_STARTED__` |
| **④ 控制通道（独立端口）** | engine-boot 自建 `http.createServer` 监听 `CATFLIX_CONTROL_PORT`（Swift 写入环境，默认 19789）。路由：`POST /__catflix_reload`（body 含 `scriptPath`, `expectedGeneration`）、`GET /__catflix_ping`。控制 server 在 reload 中**永不关闭**，Swift 全程只连 19789，不改 `baseURL`。响应 header 除 `X-CatFlix-Instance-Tag` 外新增 `X-CatFlix-Reload-Generation` | `installInstanceTagHeader` 已包裹全局 `writeHead`，控制响应自动带 tag |
| **⑤ 就绪判定** | `bootstrap()` 时挂一次性 promise，由被包裹的 `listen` 在 19788 成功监听时 resolve；reload 端点等到该 promise 或超时（5s）才返回 | 同 ① 的 listen 包裹 |
| **⑥ generation** | 每次成功 reload 内存计数 +1；Swift 用它确认"这次 reload 确实完成"，避免拿到旧进程/旧响应 | 新增 |

**instanceTag 一致性**：同一 Node 进程、`engine-boot.js` 模块不重新执行 → `CATFLIX_INSTANCE_TAG` 环境变量与 `writeHead` 闭包里的 `tag` 都不变 → 热重载后所有 19788 响应**仍带原 tag**，Swift 现有 `waitReady()` 的代号校验逻辑完全不受影响。generation 是新增的"进程内换源代数"，与 instanceTag（进程代数）正交。

#### 1.2.2 Swift 侧改造

| 文件 | 改动 |
|---|---|
| `NodeRunner.swift` | 新增 `controlPort`（默认 19789）、`controlBaseURL`、`reload(scriptPath:generation:) async -> ReloadResult`（POST 到控制端点，15s 超时）、`reloadGeneration`；启动线程 `setenv("CATFLIX_CONTROL_PORT", ...)`；`resetForSourceSwap()` **仅保留给 idle/failed 的冷换源路径**，ready 分支不再调用 |
| `SubscriptionManager.swift` | `refreshScript()` 重写第 4-6 步：①`stageScript(data)` 写 `pkg/index.next.js`（**不再覆盖主 `index.js`**）；②`engineState==.ready/.starting` → `await NodeRunner.reload(nextPath)`；成功 → `commitScript()`（next 原子覆盖 index.js）+ `fetchAllSites()` + `replaceAllSources` + `needsRestart=false`；失败 → 删 staging、保留旧源、明确报错；③`idle/.failed` → commit 后走原冷启动流水线（无旧进程，安全） |
| `NodeCatClient.swift` | 新增 `fetchAllSites()`（全量）；`fetchSites()` 语义收窄为"可搜索站点"（见 B 部分） |

#### 1.2.3 完整调用时序（含失败回滚）

见 `docs/sequence-diagram.mermaid`（同内容内嵌于 §5）。

#### 1.2.4 失败回滚（必须做到"绝不谎称成功"）

| 失败点 | 回滚动作 | 用户提示 |
|---|---|---|
| staging 写失败 | 不动主脚本、不动源列表 | "脚本写入失败，请重试" |
| reload 端点超时/非 200 | engine-boot 内部已自动 rollback（见下）；Swift 删除 staging | "新源加载失败，已保持当前源不变" |
| bootstrap 抛错 / 19788 在 5s 内未监听 | engine-boot：关掉可能已部分启动的 server → 再次 `bootstrap(pkg/index.js)` 恢复旧源 → 返回 `{ok:false,error}` | 同上 |
| reload 成功但 `/config` 返回空 | Swift 仍 commit 脚本（新源已生效），但源列表回退为空并提示检查订阅 | "新源已加载但未返回站点" |
| 新源站点集合与旧源**完全相同**且 old MD5 未变（疑似重载未生效） | 对比 reload 前后 `/config` 的 key 集合 + 脚本 MD5；一致则判定重载未生效 → 回滚 staging + 旧源 | "该源未能热切换，已保持当前源"（诚实降级，仅针对异常源） |

**关键不变量**：主 `pkg/index.js` 在 reload **成功确认前绝不覆盖**；它是唯一的回滚基准。这让"覆盖安装 / reload 崩溃 / 杀进程"都能回到上一个可用脚本。

#### 1.2.5 覆盖安装 / iOS 15.3 兼容

- `nodeHome` 位于 Application Support，覆盖安装保留 → 主 `index.js`（最后成功提交版本）与 engine-boot.js 均在；下次冷启动加载主脚本，行为与热重载结果一致。
- 残留 `index.next.js` 无害（冷启动不读它）；`deployRuntime()` 可在冷启动时清理它（建议）。
- engine-boot 只用 Node 内置 API（`http`/`net`/`require.cache`/`Module._load`），不依赖 `closeAllConnections()` 等高版本 API；socket 手动登记 + destroy，兼容 nodejs-mobile 内置 Node 版本。
- Swift 侧不引入新框架、不用 `@unknown`、不用 iOS 16+ API；iOS 15.3 编译与运行安全。

#### 1.2.6 风险清单（按严重度）

| # | 风险 | 概率 | 影响 | 缓解 / 降级 |
|---|---|---|---|---|
| R1 | 猫源脚本有不可重入全局状态（定时器/单例未清理），reload 后行为异常 | 中 | 中 | 模块级状态随 require.cache 清理重建；残留 timer 打诊断日志；reload 后校验 `/config` key 集合，异常即回滚为旧源并诚实提示 |
| R2 | keep-alive 连接让 `server.close()` 挂起 | 中 | 中 | `'connection'` 登记 socket + `destroy()` + 2s 强推 |
| R3 | Fastify `app.close()` 未调用（插件/DB 未清理） | 低 | 低 | 主要资源（监听端口）已释放；已知限制，写入 Shared Knowledge |
| R4 | 控制端口 19789 被占用 | 低 | 中 | Swift 启动时探测，占用则取 19790 并写 `CATFLIX_CONTROL_PORT`；绑定失败 fail-open → 降级为提示（兜底） |
| R5 | 新脚本用 `__dirname` 拼绝对路径且依赖文件名 `index.js` | 低 | 中 | staging 文件与 `index.js` 同目录，相对依赖一致；异常由 R1 的校验捕获 |
| R6 | reload 期间用户重复点提交（并发） | 中 | 低 | `SubscriptionManager` 已有 single-flight 思路，reload 加串行锁；后到请求覆盖 staging 前先等待 |
| R7 | 豆儿源 `start()` 是异步且第二次调用有幂等保护（不会重新 listen） | 低 | 高 | `__CATFLIX_STARTED__=false` 解冻门控；若源自身幂等拒绝，则以 5s 未 listen 判失败 → 回滚（R1 路径） |

**最终降级路径**：热重载为默认且是本次交付目标；仅当真机验证出现 R1/R7 且无法缓解时，**对该特定源**保留"需重启 App"的诚实提示（不再伪装成全局方案失败）。控制通道整体不可用时（R4 兜底）才全局回退旧分支——这是安全网，不是交付结论。

### 1.3 配置站点显示方案（B 部分核心）

**决策：新增 `fetchAllSites()`（`/config` 全量，不过滤），`fetchSites()` 保留为"可搜索站点"读取口（内部过滤 `searchable != 0`）。** 理由：语义显式、搜索链路零改动、避免"忘了过滤"或"忘了放开"的两难。

| 层 | 数据源 | 是否含配置站点 | 说明 |
|---|---|---|---|
| 菜单 / 源列表 | `fetchAllSites()` → `SourceManager.sources` | ✅ 含 | `HomeView sourceMenu` 的 `ForEach(sourceManager.sources)`（103 行）自动出现「配置\|中心」 |
| 点击配置 | `HomeView.sourceRow`（124 行 `name.contains("配置")`） | ✅ 走通 | 站点进 `sources` 后 `commit(.sourceConfig)` 命中，打开脚本自带配置 WebView。**源码已确认链路存在，无需新增页面** |
| 搜索池 | `PlayBridgeService.searchPool`（68 行 `searchable == 1`） | ❌ 排除 | 配置站点 `searchable=0` 自动排除；建议加 `type != 3` 双保险 |
| 匹配采集 | `MatchCollector.collect`（319 行经 `searchPool`） | ❌ 排除 | 已间接过滤；补一道显式 `searchable == 1 && !name.contains("配置")` 硬化 |
| 豆瓣匹配 | `DoubanSiteResolver`（19-20 行已有 `searchable != 0 && !name.contains("配置")`） | ❌ 排除 | 现有代码已正确，确认不改即可 |
| 详情/播放 | `ApiService`/`DetailView` 主动按 `node://` 调具体站点 | ❌ 不会命中 | 配置站点不参与搜索/激活，不会被传入 |

**⚠️ 新增关键修复点（容易被漏掉）**：`SourceManager.replaceAllSources()` 现在把 `activeKey` 设为 `newSources.first?.key`。全量站点里配置站点可能排第一（`baseset` 常在前），**会把激活源设成配置站点，导致首页播放异常**。必须改为优先选第一个非配置站点：
`activeKey = newSources.first(where: { !$0.isConfigSite })?.key ?? newSources.first?.key ?? ""`。
在 `MaoSource` 增加 `isConfigSite`（`name.contains("配置") || key == "baseset" || type == 3`）。`SubscriptionManager` 的 3 处 `setActive(first.key)` 同步改为选第一个非配置站点。`SourcesView.swift`（77 行也 `ForEach(sources)`）点击时需同样跳过配置站点（或复用 `isConfigSite`）。

**`replaceAllSources` 全量调用点清单（换源后 Bug1 不复现的关键）**：

| 位置 | 当前 | 改为 |
|---|---|---|
| `SubscriptionManager.swift:430`（ready/热重载分支） | `fetchSites()` | `fetchAllSites()` |
| `SubscriptionManager.swift:478`（冷换源分支） | `fetchSites()` | `fetchAllSites()` |
| `SubscriptionManager.swift:569`（启动补偿） | `fetchSites()` | `fetchAllSites()` |
| 热重载成功新分支 | — | `fetchAllSites()` |
| `SubscriptionManager.swift:341`（JSON 订阅） | 用户源，非 `/config` | 保持不动 |

`ensureSubscriptionSourcesReady()` 的幂等判断（544 行 `contains(where: isNodeSource)`）在全量列表下仍成立（配置站点之外必有其他 node 源）；边界情况无需改。

---

## 2. 文件清单（File List）

| 路径 | 类型 | 改动 |
|---|---|---|
| `CatFlix/nodejs-project/engine-boot.js` | JS | 新增 `installHotReload()`：server 登记/关闭、require.cache 清理、`bootstrap()`、控制端口端点、generation；在 `installAll()` 尾部安装 |
| `CatFlix/NodeRunner.swift` | Swift | 新增控制端口、`reload()`、generation、环境变量注入；`resetForSourceSwap()` 收窄用途 |
| `CatFlix/NodeCatClient.swift` | Swift | 新增 `fetchAllSites()`；`fetchSites()` 语义收窄为可搜索站点 |
| `CatFlix/Subscription/SubscriptionManager.swift` | Swift | `refreshScript()` 热重载流水线 + 回滚；3 处 `fetchAllSites()` + `setActive` 跳过配置站点 |
| `CatFlix/SourceManager.swift` | Swift | `replaceAllSources` 激活源跳过配置站点 |
| `CatFlix/Models.swift` | Swift | `MaoSource.isConfigSite` 计算属性 |
| `CatFlix/PlayBridgeService.swift` | Swift | `searchPool` 增加 `type != 3` 双保险（可选硬化） |
| `CatFlix/MatchCollector.swift` | Swift | 补显式 `searchable == 1 && !isConfigSite` 硬化 |
| `CatFlix/HomeView.swift` | Swift | 确认 `sourceRow` 配置链路（无需改，验证项） |
| `CatFlix/SourcesView.swift` | Swift | 点击配置站点时跳过激活 |
| `CatFlix/CatFlixApp.swift` | Swift | 预热后 generation 初始化 / reload 状态同步（验证项） |
| `CatFlixTests/SourceSwapTests.swift` | 测试 | 新增：覆写 mock `/config`（含配置站点）、reload 回滚、激活源选择单测 |

## 3. 数据结构与接口（Data Structures and Interfaces）

见 `docs/class-diagram.mermaid`（同内容内嵌于 §4）。

## 4. 类图（Class Diagram）

```mermaid
classDiagram
    class NodeRunnerState {
        <<enumeration>>
        idle
        starting
        ready
        failed
    }

    class NodeRunner {
        +static port: Int = 19788
        +static controlPort: Int = 19789
        +baseURL: String
        +controlBaseURL: String
        +engineState: NodeRunnerState
        -currentInstanceTag: String
        -reloadGeneration: UInt64
        +ensureStarted() async Bool
        +startEngineThread(instanceTag: String)
        +reload(scriptPath: String, generation: UInt64) async ReloadResult
        +resetForSourceSwap() async
        +waitReady() async Bool
        +stageScript(_ data: Data) throws
        +commitScript() throws
    }

    class ReloadResult {
        +ok: Bool
        +generation: UInt64
        +instanceTag: String
        +error: String?
    }

    class NodeCatClient {
        +shared: NodeCatClient
        +fetchAllSites() async throws [Site]
        +fetchSites() async throws [Site]
        -post(path: String, body: [String:Any], method: String) async throws Data
        +call(site: Site, type: String, body: [String:Any]) async throws Data
    }

    class Site {
        +key: String
        +name: String
        +type: Int
        +api: String
        +searchable: Int?
        +filterable: Int?
        +id: String
    }

    class MaoSource {
        +key: String
        +name: String
        +api: String
        +searchable: Int
        +isPreset: Bool
        +isNodeSource: Bool
        +isConfigSite: Bool
        +nodeSite: (String, String)?
    }

    class SourceManager {
        +shared: SourceManager
        +sources: [MaoSource]
        +activeKey: String
        +replaceAllSources(_ newSources: [MaoSource])
        +setActive(_ key: String)
    }

    class SubscriptionManager {
        +shared: SubscriptionManager
        -state: SubscriptionState
        +refreshScript(md5URL: URL?, jsURL: URL?, requireMD5: Bool) async throws
        +ensureSubscriptionSourcesReady() async
        -stageScript(_ data: Data) throws
        -commitScript() throws
        -nodeSources(from sites: [Site]) [MaoSource]
    }

    class SubscriptionState {
        +needsRestart: Bool
        +userMessage: String
        +actualMD5: String
        +status: SubscriptionStatus
    }

    class engineBoot {
        <<JavaScript --require>>
        +installAll()
        +installInstanceTagHeader()
        +installHostBridge()
        +installHotReload()
        +bootstrap(scriptPath: String) Promise
        +closeSourceServers() Promise
        +clearScriptRequireCache()
        +controlServer: http.Server
        +sourceServers: Set
        +liveSockets: Set
        +reloadGeneration: Int
    }

    class PlayBridgeService {
        +searchPool(_ sources: [MaoSource], onlyActive: Bool) [MaoSource]
    }

    class DoubanSiteResolver {
        +resolve(from sources: [MaoSource]) [MaoSource]
    }

    NodeRunner "1" --> "1" engineBoot : dlopen/node_start + 控制端口 HTTP
    NodeRunner ..> ReloadResult : returns
    SubscriptionManager --> NodeRunner : stage/reload/commit
    SubscriptionManager --> NodeCatClient : fetchAllSites
    SubscriptionManager --> SourceManager : replaceAllSources
    SubscriptionManager *-- SubscriptionState
    NodeCatClient ..> Site : decodes from /config
    SourceManager "1" o-- "0..*" MaoSource
    PlayBridgeService ..> MaoSource : searchable==1 && !isConfigSite
    DoubanSiteResolver ..> MaoSource : searchable!=0 && !isConfigSite
    engineBoot ..> MaoSource : 新脚本经 /config 提供站点
```

## 5. 程序调用时序（Program Call Flow）

```mermaid
sequenceDiagram
    autonumber
    participant U as 用户
    participant SM as SubscriptionManager
    participant NR as NodeRunner
    participant EB as engine-boot.js(控制端口19789)
    participant OLD as 旧猫源 server(19788)
    participant NEW as 新猫源 server(19788)
    participant NC as NodeCatClient
    participant SMgr as SourceManager
    participant HV as HomeView

    U->>SM: 提交新 .js.md5 地址
    SM->>SM: 下载脚本 + MD5 校验
    SM->>NR: stageScript(data) → pkg/index.next.js（保留主 index.js）
    Note over NR: 引擎 state=ready（5s 预热后恒 ready）
    SM->>NR: reload(index.next.js, generation+1)
    NR->>EB: POST /__catflix_reload {scriptPath, expectedGeneration}

    rect rgb(245,245,245)
    Note over EB,OLD: engine-boot 进程内热重载（node 进程不重启）
    EB->>OLD: server.close() + destroy 全部 liveSockets
    EB->>EB: 删除 pkg/* 的 require.cache（保留 engine-boot/核心模块）
    EB->>EB: root.__CATFLIX_STARTED__ = false
    EB->>EB: Module._load(next, null, isMain=true)
    alt 老源（自启动 Fastify）
        EB->>NEW: require 即 listen(19788)
    else 豆儿源（exports.start）
        EB->>NEW: hostBridge hook 调 start(catServerFactory, catDartServerPort, messageToDart)
        NEW->>NEW: listen(19788)
    end
    EB->>EB: 等新 server listen 成功（5s 超时）
    end

    alt reload 成功
        EB-->>NR: 200 {ok:true, generation+1, tag} + X-CatFlix-Reload-Generation
        NR->>NC: fetchAllSites()
        NC->>NEW: GET /config
        NEW-->>NC: video.sites[]（含 searchable=0 的配置站点）
        SM->>NR: commitScript()（next 原子覆盖 index.js）
        SM->>SMgr: replaceAllSources(全量；active 跳过配置站点)
        SMgr-->>HV: @Published sources 刷新
        HV->>HV: sourceMenu 立即显示新源 + 「配置|中心」
        HV->>HV: 点击配置站点 → commit(.sourceConfig) → 打开配置 WebView
        SM-->>U: "已切换到新源；N 个站点"（needsRestart=false）
    else reload 失败 / 超时 / 新 /config 未生效
        EB->>EB: 关部分启动的 server → bootstrap(pkg/index.js) 恢复旧源
        EB-->>NR: {ok:false, error}
        SM->>SM: 删 staging，保留旧 index.js 与旧源列表
        SM-->>U: "新源加载失败，已保持当前源不变"
    end
```

**启动补偿时序**（覆盖安装 / 预热失败场景）：`CatFlixApp.prewarmIfIdle` → `NodeRunner.ensureStarted()`（idle/failed 才冷启动，加载主 index.js）→ `SubscriptionManager.ensureSubscriptionSourcesReady()` → `fetchAllSites()` → `replaceAllSources(全量)` → 配置站点出现。

## 6. 不明确之处与假设（Anything UNCLEAR）

| 项 | 假设 / 需真机确认 |
|---|---|
| nodejs-mobile 内置 Node 版本 | 假设 ≥ 12（`net.Server.prototype.listen` / `require.cache` / `Module._load` 均可用）；不用 `closeAllConnections()` 规避版本差异 |
| 控制端口 | 默认 19789，Swift 启动时探测占用并改号写 env；真机确认无系统占用 |
| 猫源是否持有非 HTTP 长连接资源 | 假设主要是 HTTP server（老源自启动 Fastify / 豆儿源经 host bridge）；DB/定时器残留列为 R1 风险并做校验兜底 |
| 配置站点 `api` 指向 | 假设为脚本自带的本地配置页路由（`/config` 同域）；点击由现有 `.sourceConfig` WebView 透传，真机确认 WebView 可加载 `127.0.0.1:19788` |
| MiraPlay 具体 reload 实现 | 无法读其源码；基于同源 engine-boot 与可观察行为推断为同进程模块替换，本方案按此对齐 |

---

# Part B：任务分解

## 7. 依赖包（Required Packages）

**无新增第三方依赖。** 全部使用现有栈：
- `NodeMobile.framework`（nodejs-mobile，已通过 `dlopen` 动态加载）
- 猫源自带 Fastify（脚本内，不改）
- SwiftUI / UIKit / Foundation（iOS 15.3 系统框架）

## 8. 任务列表（按依赖排序，共 4 个任务）

| Task ID | 任务名 | 源文件 | 依赖 | 优先级 |
|---|---|---|---|---|
| **T01** | **项目基础设施：热重载运行时内核** | `engine-boot.js`、`NodeRunner.swift`、新增 `CatFlix/EngineControl.swift`（控制端点客户端 + ReloadResult 类型） | — | P0 |
| **T02** | **换源流水线改造 + 回滚** | `SubscriptionManager.swift`、`SourceManager.swift`、`Models.swift`、`CatFlixApp.swift` | T01 | P0 |
| **T03** | **站点分层：配置站点显示 + 搜索隔离** | `NodeCatClient.swift`、`PlayBridgeService.swift`、`MatchCollector.swift`、`SourcesView.swift`、`HomeView.swift`（验证） | T01 | P0 |
| **T04** | **验证、降级兜底与覆盖安装回归** | 新增 `CatFlixTests/SourceSwapTests.swift`、`Subscription/SubscriptionView.swift`（提示文案）、`docs/arch-source-swap-fix.md`（验收记录） | T02, T03 | P1 |

> 每个任务 ≥3 个文件；配置文件/入口收敛在 T01；无超过 2 层的线性依赖链。

**T01 要点**：`installHotReload()`（server 登记/关闭、cache 清理、`bootstrap()`、控制端口、generation）+ Swift `NodeRunner.reload()` + 环境变量注入 + `resetForSourceSwap()` 收窄。

**T02 要点**：`refreshScript()` 改为 stage→reload→commit（或 idle 时 commit→冷启动）；失败回滚；`replaceAllSources` 三处换 `fetchAllSites()`；激活源跳过配置站点。

**T03 要点**：`fetchAllSites()` 全量；`fetchSites()` 收窄；搜索池/匹配/豆瓣维持 `searchable==1` 且 `!isConfigSite`；`DoubanSiteResolver` 现有逻辑确认即可。

**T04 要点**：单测（含配置站点的 `/config` mock、回滚、激活源选择）；真机验证老源/豆儿源两种形态、覆盖安装、iOS 15.3；R1/R7 降级验证。

## 9. 共享知识（Shared Knowledge）

- **两个"代数"正交**：`instanceTag`（Node 进程代数，env 注入、写响应头、`waitReady` 校验）在热重载中**不变**；`reloadGeneration`（进程内换源代数）每次 +1，用于确认 reload 完成。
- **端口分工**：19788 = 猫源业务（`/config`、`/spider/*`、`/health`）；19789（可探测改号）= engine-boot 控制端点（`POST /__catflix_reload`、`GET /__catflix_ping`）。Swift `baseURL` 始终指向 19788，**不改端口**。
- **主脚本是唯一回滚基准**：`pkg/index.js` 在 reload 成功确认前绝不覆盖；`pkg/index.next.js` 是 staging。
- **站点分层铁律**：菜单/源列表 = 全量（含 `searchable=0` 配置站点）；搜索/播放/豆瓣 = `searchable==1 && !isConfigSite`。任何新增消费方必须先声明自己属于哪一层。
- **配置站点判定**：`MaoSource.isConfigSite = name.contains("配置") || key == "baseset" || type == 3`；`HomeView.sourceRow` 现有 `name.contains("配置")` 链路保持不变。
- **激活源选择**：`replaceAllSources` 与 `setActive(first)` 都必须跳过配置站点，否则首页播放异常。
- **日志/脱敏**：错误提示与日志不得包含 Cookie / 凭证（沿用 `LogRedactor`）；reload 失败只写类型与 generation。
- **已知限制**：未调用 Fastify `app.close()`（只关底层 `http.Server`）；插件级清理属于 R3 低风险，记录不处理。

## 10. 任务依赖图（Task Dependency Graph）

```mermaid
graph TD
    T01["T01 热重载运行时内核<br/>engine-boot.js + NodeRunner + EngineControl"] --> T02["T02 换源流水线 + 回滚<br/>SubscriptionManager + SourceManager + Models + App"]
    T01 --> T03["T03 站点分层<br/>NodeCatClient + PlayBridge + MatchCollector + SourcesView"]
    T02 --> T04["T04 验证 + 降级 + 覆盖安装回归<br/>SourceSwapTests + SubscriptionView + 文档"]
    T03 --> T04
```

---

## 11. 验收标准（Definition of Done）

1. 在设置页提交新 `.js.md5` 地址 → **不杀进程、不重启 App**，发现页左上角站点列表立刻变成新源；新旧站点 key 集合不同。
2. 新源的「配置\|中心」出现在菜单，点击打开脚本自带配置 WebView，可填 cookie。
3. 搜索 / 豆瓣匹配 / 播放**不**把配置站点当视频源（无空结果、无异常请求）。
4. reload 失败（断网 / 坏脚本 / 模拟 timeout）→ 当前源与脚本保持不变，提示诚实，无"重启后生效"字样。
5. 覆盖安装后数据保留，冷启动加载最后成功提交的脚本，站点与配置入口仍在。
6. iOS 15.3 真机（TrollStore）编译运行通过，无 OOM、无 `EADDRINUSE`。
