# CatFlix 真机热重载翻车 — 底层修复架构方案（listenWaiter 误判 / 就绪检测 / 状态机 / 不误删源）

> 架构师：高见远（Gao） · 版本 v1.0 · 日期 2026-12-01
> 事实来源：**2026-12-01 真机日志（唯一事实）** + 逐行源码核对。沙箱无 Swift/Xcode，本文只做静态设计与代码级证据链，不含实现代码。
> 上游：`docs/arch-source-swap-fix.md`（v48 热重载设计意图）。本文**不推翻 v48 架构选型**（进程内热重载仍是正确的唯一解），只修复其"就绪检测与状态机"落地缺陷。

---

## 0. 结论先行（给主理人 / 用户）

**一句话定性：脚本其实每次都成功监听了 19788（`Registered spiders: 68` + 三条 `Server listening at`），是"检测机制"在误判——它等的信号（可被捕获的 `listening` 事件 + `/health`、`/` 路由）恰好都是这个订阅源不提供的。修检测，不修脚本。**

| 编号 | 主理人研判 | 验证结论 |
|---|---|---|
| 核心矛盾 | listen 成功但 waiter 判超时，是检测 Bug 非脚本问题 | ✅ **完全成立**，日志闭环铁证 |
| A 包裹丢失 / extractListenPort 不匹配 | 疑似根因 | ⚠️ **部分成立但非主因**：包裹在原型上不会因清 cache 丢失；但"清 cache 0 项"证明缓存/模块状态与预期不符，需重构 |
| B extractListenPort 取不到端口 | 疑似根因 | ✅ **列为高概率候选**，但"不依赖精确根因"的方案才是交付重点 |
| C 豆儿源首次 health 超时 | 独立老问题 | 🔴 **推翻"启动慢"假设**：真因是探针打 `/health`、`/` 均 404；与 B 同源，本轮一并修 |
| D 状态机错乱 | engineState 与 nodeLaunchGuard 不一致 | ✅ **完全成立**，`failed→idle→starting` 与进程常驻两条路径交叉执行，且提前 commit 违反不变量 |
| E 误删源 | 某失败分支自动删源 | ⚠️ **修正**：代码上删源**只有**用户点"恢复内置"一个入口，无自动分支；但按钮语义误导 + 反复失败诱导用户点击，是次生灾害的真实触发链 |
| F generation 恒 0 | reload 从未成功 | ✅ 成立，属结果非原因，修复检测后自然递增 |

**交付承诺（用户红线）**：不改 index.js 一个字节、不内置猫源、不建配置中心、配置页 WebView 透传、覆盖安装保留数据。**任何失败路径都不删已部署源**——这是本文最高优先级不变量。

---

# Part A：系统设计

## 1. 实现方案（Implementation Approach）

### 1.1 技术难点

1. **_detection 与 _service 解耦**：就绪判据必须从"脚本内部信号"改为"外部可观测的 HTTP 事实"。
2. **两种猫源形态统一**：老源自启动 Fastify、豆儿源导出 `start()` 由 hostBridge 调起，两者必须用同一个探针判定。
3. **进程事实 vs 状态机事实**：一个 Node 进程级真相（控制端点可达）必须成为唯一分支依据。
4. **回滚失败的坏状态**：内存进程可能无可用 server，但磁盘上永远有 confirmed-good 脚本，必须据此兜底。

### 1.2 必答 A — listenWaiter 误判的真正根因

#### 决定性证据链（代码级）

| 日志铁证 | 对应代码 | 推论 |
|---|---|---|
| `Registered spiders: 68` + `Server listening at http://127.0.0.1:19788`（另含 `10.210.17.234`、`198.18.0.1` 三条）+ `Server listening on http://127.0.0.1:19788` | 脚本被 `Module._load(scriptPath,null,true)` 重新执行并成功 `listen(19788)` | **脚本起来了**，服务在 19788 上真实存在 |
| `热重载失败：... source server did not listen within 5000ms` | `createListenWaiter()` L762-774 的 5s `setTimeout` → `reject`；`resolveListenWaiter()` L776-783 **从未被调用** | 检测信号断链，与脚本是否 listen 无关 |
| 回滚同样报 `回滚失败: source server did not listen within 5000ms`，且回滚时脚本再次打印监听成功 | 回滚走 `bootstrapScript(pkg/index.js)` L895-912，**同一个 waiter 机制** | **系统性失效**，非偶发竞态、非特定源问题 |
| `bootstrap 清 cache 0 项`（每次都是 0） | `clearScriptRequireCache()` L876-889：`key.indexOf(home)===0 && !preservedCacheKeys.has(key)` 无命中 | 缓存/模块状态重置与 v48 设计假设不符 |

#### 根因结论

**直接根因：`resolveListenWaiter()` 依赖的 `bound.once('listening', …)`（L826）从未在"真实监听的那个 server"上挂成功。** 三个候选（按概率排序）：

- **A1（最高）`extractListenPort(args) === sourcePort` 判定失败**。L747-754 只识别 `number` 或 `{port:number}`；Fastify 在 nodejs-mobile 上的 `listen` 实参形态（对象携带 host/port、或由 `catServerFactory` 包装后参数变形）若使首参不匹配，`if` 分支整体跳过，`once('listening')` 不挂 → waiter 只能等 5s 超时。**三地址监听 + "on"/"at" 两套日志格式，提示存在多个监听入口/参数形态，与该候选吻合。**
- **A2 `listening` 事件时序**。L820 先 `Reflect.apply(originalListen,…)` 再 `once('listening')`（L826）；若某 listen 形态同步 emit（`handle`/`fd`/已绑定 socket），once 挂上时事件已过。
- **A3 缓存重置失效**。"清 cache 0 项"表明 `preservedCacheKeys`（L723，在 `--require` 阶段快照）与 reload 时 `require.cache` 实际键空间不一致；`__CATFLIX_STARTED__` 门控与 hostBridge 模块状态可能未按预期重置。它不直接阻止 listen，但会让 reload 行为不可预测。

**为何不纠缠精确根因**：A1/A2/A3 的共同点是——都依赖"脚本内部.listen 事件可被 engine-boot 捕获"这一脆弱假设。改为**外部主动探针**后，三者同时失效无关、一次性根治。故本文交付不依赖在 A1/A2/A3 中选定其一。

> 补充：Swift 侧 `waitReady()` 另有一套**同源检测失效**——探针打 `/health`（L449）与 `/`（`isRootReady` L499），而日志大量 `Route GET:/health not found`、`Route GET:/ not found`（Fastify 404）。这套失效解释了必答 E，见 §1.6。

### 1.3 必答 B — 稳健的就绪检测方案（核心交付）

#### 设计决策：放弃被动 `listening` 事件，改为"主动 HTTP 探针 + 实例代号校验"

**单一就绪判据**：`GET http://127.0.0.1:19788/config` 返回
① statusCode == 200，② 响应头 `X-CatFlix-Instance-Tag` == 本次期望 tag，③ body 为合法 JSON（轻量校验，不强制非空）。
选 `/config` 的理由：它是**所有订阅源必有的路由**（App 站点列表本就靠它），日志期间站点列表可用证明其存在；而 `/health`、`/` 对订阅源均 404。

#### 放在 JS 侧还是 Swift 侧

| 维度 | JS 侧（engine-boot 控制端点内） | Swift 侧（`waitReady`） |
|---|---|---|
| 与 reload 判定耦合 | ✅ 同进程，bootstrap 后即可探，探到即回 200+generation | 需等 reload 端点返回后二次往返 |
| tag 校验 | ✅ 直接读 `process.env.CATFLIX_INSTANCE_TAG`（L915 `currentHotTag()`） | 从 `currentInstanceTag` 读，但需 HTTP 往返 |
| 冷启动也需判就绪 | 冷启动 engine-boot 也预装，可探 | ✅ 现有 `waitReady` 就是冷启动判据 |
| 结论 | **主判据放 JS 侧**（`probeSourceReady()`），reload 成功与否由它说了算 | **保留并改造 Swift `waitReady`**：`/health`→`/config` 兜底，作为冷启动与"reload 后二次确认"的统一判据 |

**两层都用同一探针函数语义**：JS 侧 `probeSourceReady()` 与 Swift 侧 `isConfigReady(expectedTag:)` 判据一致（200 + tag 匹配 + JSON），避免两套标准再次分叉。

#### instanceTag 一致性（已验证可用）

- `installInstanceTagHeader()` L461-483 包裹全局 `http.ServerResponse.writeHead`，所有 19788 响应（含 404、含 `/config`）自动注入 `X-CatFlix-Instance-Tag`。
- 热重载**不重新执行 engine-boot.js**（模块已缓存且 `globalThis.__CATFLIX_HOT_RELOAD__` 幂等 L1017），L463 闭包里的 `tag` 与 env 中的 tag 均不变 → reload 后 tag 恒定。
- ⚠️ **注意点**：`sendControlJSON`（L918-927）在 `setHeader` 后 `res.writeHead(status)`，会走包裹被注入 tag；探针读 19788 的 `/config` 也走同一包裹。代次与进程同一性可同时校验。

#### 超时时长建议

| 参数 | 现值 | 建议值 | 依据 |
|---|---|---|---|
| JS 主动探针总超时 | 5s（`SOURCE_LISTEN_TIMEOUT_MS`） | **12s**（60 × 200ms 轮询） | 加载 6.6–11MB 脚本 + 注册 68 spider + 三地址监听，在 iOS 15.3 arm64 上冷/二次加载可能逼近 5s；12s 留 ~2.4x 余量 |
| Swift `reload()` 端点超时 | 15s（L603） | **20s** | 需包住 12s 探针 + `closeSourceServers` 2s + 序列化开销 |
| Swift `waitReady` 冷启动 | 60s（120×500ms） | **保持 60s**，但探针路由改 `/config` | 首次豆儿源 66s 超时是路由错（见 E）非时长不足；改路由后大概率数秒命中 |

> 日志聚合乱序说明：11:52:10 reload → 11:52:20 报错的 10s 与 5s 超时不符，含 `close` 2s + 聚合延迟；故以"脚本确实 listen 成功却仍报超时"为定性依据，不纠结精确毫秒。

#### 关键不变量

- 探针"探到"= 19788 **真的在服务且是本次进程** → 才允许 generation+1、才允许 Swift commit。
- 探针**永不**因"没看到 listening 事件"而失败，只因"HTTP 事实不成立"而失败。

### 1.4 必答 C — 状态机一致性修复

#### 错乱链条（精确还原）

```
11:51:20 豆儿源 /health 超时 → engineState = .failed      （performStart L287-290）
         但 nodeLaunchGuard = true（首次 node_start 真调过，进程常驻 19789）

11:52:10 用户提交新源 → refreshScript 读 engineState == .failed
         → 判定"引擎未运行"→ 走第6步冷启动分支 L544
         → commitScript() 打印"已提交新脚本到 pkg/index.js"（L668）★违反"成功确认前不覆盖主脚本"
         → resetForSourceSwap() 打印"换源后探针 state=idle"（L299/L309）
         → ensureStarted() → performStart：alreadyLaunched = nodeLaunchGuard = true
         → 打印"node_start 已调用过…改用控制端点 reload"（L247）→ 又走 reload 分支
```

**根因**：两个事实源分叉——`refreshScript` 用 `engineState`（Swift 状态机）选分支，`performStart` 用 `nodeLaunchGuard`（进程事实）选分支。二者可同时成立（state=failed 但进程活着），导致**冷启动与 reload 路径交叉执行**，且提前 commit。

#### 修复：统一事实源 = 控制端点可达性（进程级真相）

1. 新增 `NodeRunner.isControlAlive() async -> Bool`：`GET controlBaseURL/__catflix_ping`，短超时（1s），判 `ok==true && tag==currentInstanceTag`。控制端点在 reload/回滚期间**永不关闭**（L1027-1038），是可靠的"进程心跳"。
2. `refreshScript` 只保留**一条确定路径**：
   - `await isControlAlive() == true` → **唯一走热重载**：`stage(next)` → `reload(staged)` → `ok` 才 `commit`。**无论 engineState 是 failed/starting/ready 都走这条**（进程活着就能 reload）。
   - `== false` → 冷启动：进程确实死了，才 `commit` → `ensureStarted`（真正的 node_start）。
3. `performStart` 以 `isControlAlive()` 取代 `nodeLaunchGuard` 作为主判据（`nodeLaunchGuard` 降级为"尝试cold start 的前置标记"兜底）；进程活着 → reload，进程死了 → node_start。二者不再可能分叉。
4. `resetForSourceSwap()` 收窄：仅在"已确认控制端点不可达"的冷启动路径调用；禁止在进程活着时把 state 设 idle 再诱导 ensureStarted 误入 reload。
5. **恢复不变量**：`commitScript` 严格只出现在 reload 返回 `ok:true` 之后，或进程已死的冷启动路径。

### 1.5 必答 D — 绝不再误删源

#### 事实澄清（修正主理人 E 研判）

逐行核对：`removeSourceScript`/`restoreBuiltinSource()`（L694-698）的**唯一调用点**是 `SubscriptionManager.restoreBuiltin()`（L618-635），而它的**唯一 UI 入口**是 `SubscriptionView` 的 `restoreButton`（L297-299，当前文案"恢复内置"）。**没有任何失败分支会自动删源**。步骤11 是用户在反复失败后手动点了这个按钮——按钮文案"恢复内置"语义误导（用户以为=修复），是次生灾害的真实触发链。

#### 修复清单（最高优先级不变量）

1. **失败分支零删源**：`refreshScript` 所有 `catch`/`guard result.ok==false` 分支只允许 `discardStagedScript()`（删 staging），**绝不**触碰主 `pkg/index.js`、源列表、mode。当前代码已大致如此（L448/L488 只 discard），补防御性断言与集中注释锁定。
2. **UI 护栏**：`restoreButton` 文案 "恢复内置" → **"清除订阅"**，且点击后弹二次确认（"将删除已订阅脚本，App 将暂无视频源，确定清除？"）。删源只能由这次显式确认触发。
3. **主脚本 = confirmed-good**：强化"commit 只在成功确认后"（配合 C 的修复，消除冷启动分支提前 commit）。
4. **回滚失败兜底（本次日志真实发生）**——engine-boot `processReloadRequest` catch（L964-976）当前回滚 `bootstrap(pkg/index.js)` 失败后只打日志、直接回 500，19788 无服务 → 引擎进入坏状态。修复：
   - **重试**：fallback bootstrap 失败则间隔 500ms 重试 2 次；
   - **Safe Mode**：仍失败则 `startSafeServer()` —— engine-boot 创建一个最小 HTTP server 监听 19788，仅提供 `/config`（返回 `{"video":{"sites":[]}}`）、`/health`（`{"ok":true}`）、其余 404；经 writeHead 包裹自动带 tag；**保证 19788 永远有可控响应**。
   - **Swift 配合**：收到 `ok:false` 时**不拉 /config、不 replaceAllSources**（避免 Safe Mode 的空站点清空用户列表），保留旧源列表与 UI，诚实提示"新源加载失败，已保持当前源不变；可重新提交或稍后再试"。
   - **磁盘兜底**：主 `index.js` 从未被覆盖 → 下次冷启动（覆盖安装/重开）必加载 confirmed-good 脚本，自动脱离 Safe Mode。

### 1.6 必答 E — 豆儿源首次 health 超时

#### 根因判断（推翻"启动慢"）

- 时间：11:50:14 部署 → 11:51:20 超时，恰为 Swift `waitReady` 120×500ms = 60s 走满 + 开销。
- 日志：`Route GET:/health not found`、`Route GET:/ not found`（Fastify 404）。
- 代码：`waitReady` 首选 `/health`（L449-477），兜底 `isRootReady` 打 `/`（L498-508，且要求 statusCode==200）。**订阅源不提供这两个路由**→ 404 → 永不判就绪 → 60s 超时。
- **不是启动慢**：日志显示脚本已 `Registered spiders: 68` + 监听 19788。
- **与 B 同源**：都是"探针打错路由"。

#### 是否本轮修

**本轮必须修，且零额外成本**：修复 B 时把 Swift `waitReady` 的兜底从 `/` 改为 `/config`（保留 `/health` 首选以兼容个别有该路由的源），E 自动解决。
- 改动点：`isRootReady` → `isConfigReady`（路径 `/config`，判据 200 + tag 匹配 + JSON 合法）。
- 风险与回退：`/config` 返回较大 JSON，轮询开销可控（启动期有限次、只判 status+header 不解析 body）。若真机发现豆儿源 `/config` 路径不同，保留 `/health` 首选 + 详细日志（打印实际命中的路由与状态码），下一轮微调，**不改热重载主逻辑**。

---

## 2. 文件清单（File List）

| 路径（相对工程根） | 类型 | 改动摘要 |
|---|---|---|
| `CatFlix/nodejs-project/engine-boot.js` | JS | ① 新增 `probeSourceReady()` 主动探针替代 `listenWaiter`；② `bootstrapScript` 改 await 探针；③ `processReloadRequest` 回滚重试 + `startSafeServer()`；④ `/__catflix_ping` 返回 tag/generation/state；⑤ 探针诊断日志 |
| `CatFlix/NodeRunner.swift` | Swift | ① 新增 `isControlAlive()`；② `reload` 超时 15→20s；③ `waitReady` 兜底 `/`→`/config`（`isConfigReady`）；④ `performStart` 用 `isControlAlive` 取代 `nodeLaunchGuard` 主判据；⑤ `resetForSourceSwap` 收窄 |
| `CatFlix/Subscription/SubscriptionManager.swift` | Swift | ① `refreshScript` 统一以 `isControlAlive` 分叉（消除状态机错乱）；② commit 只在 reload ok 后；③ 失败分支零删源 + 防御断言；④ 失败提示文案 |
| `CatFlix/Subscription/SubscriptionView.swift` | Swift | "恢复内置"→"清除订阅" + 二次确认弹窗 |
| `CatFlix/CatFlixApp.swift` | Swift | 预热/启动补偿路径改用统一就绪判据（验证项） |
| `CatFlix/Net.swift` | Swift | 探针用的短超时 session/请求构造（可复用现有 `Net.session`，验证项） |
| `CatFlix/Logging/WatchdogSnapshot.swift` | Swift | 就绪阶段快照新增探针命中路由/状态码（可观测） |
| `CatFlixTests/SourceSwapTests.swift` | 测试 | 新增/扩展：探针 mock（200+tag / 404 / 无 tag）、回滚失败 Safe Mode、状态机错乱回归、删源护栏单测 |
| `docs/arch-hotreload-detection-fix.md` | 文档 | 本文 + 验收记录 |

> 猫源 `CatFlix/nodejs-project/source/index.js`（11428313 bytes 老源 / 订阅脚本）**一个字节不改**；配置页仍是源自带 WebView 透传。

---

## 3. 数据结构与接口（Data Structures and Interfaces）

见 `docs/hotreload-class-diagram.mermaid`（同内容内嵌于 §4）。

## 4. 类图（Class Diagram）

```mermaid
classDiagram
    class NodeRunner {
        +static port: Int = 19788
        +static controlPort: Int = 19789
        +baseURL: String
        +controlBaseURL: String
        +state: NodeRunnerState
        -nodeLaunchGuard: Bool
        -currentInstanceTag: String
        -_reloadGeneration: UInt64
        +isControlAlive() async Bool
        +waitReady() async Bool
        -isConfigReady(expectedTag: String) async Bool
        +reload(scriptPath: String, generation: UInt64) async ReloadResult
        +performStart() async Bool
        +resetForSourceSwap() async
        +stageScript(Data) throws
        +commitScript() throws
        +discardStagedScript()
        +restoreBuiltinSource()
    }
    class NodeRunnerState {
        <<enumeration>>
        idle
        starting
        ready
        failed
    }
    class ReloadResult {
        +ok: Bool
        +generation: UInt64
        +instanceTag: String
        +state: String
        +error: String?
    }
    class SubscriptionManager {
        -reloadInFlight: Bool
        +refresh(address: String) async
        -refreshScript(md5URL, jsURL, requireMD5) async throws
        +restoreBuiltin()
    }
    class SubscriptionView {
        -restoreButton: some View
        -confirmClear: Bool
    }
    class engineBoot {
        <<JavaScript --require>>
        +installAll()
        +installInstanceTagHeader()
        +installHostBridge()
        +installHotReload()
        +probeSourceReady(timeoutMs) Promise~bool~
        +bootstrapScript(scriptPath) Promise
        +processReloadRequest(res, raw) Promise
        +startSafeServer() http.Server
        -closeSourceServers() Promise
        -clearScriptRequireCache() int
        -currentHotTag() String
        +generation: Int
    }
    class SourceProbe {
        <<new: JS+Swift 同判据>>
        +path: String = "/config"
        +requireStatus200: Bool
        +requireTagMatch: Bool
        +requireValidJSON: Bool
        +intervalMs: Int = 200
        +timeoutMs: Int = 12000
    }
    class NodeCatClient {
        +fetchAllSites() async throws [Site]
    }
    class SourceManager {
        +sources: [MaoSource]
        +replaceAllSources([MaoSource])
        +setActive(String)
    }

    NodeRunner "1" --> "1" engineBoot : 控制端点19789 + --require
    NodeRunner ..> ReloadResult : returns
    NodeRunner --> SourceProbe : isConfigReady 判据
    engineBoot --> SourceProbe : probeSourceReady 判据
    SubscriptionManager --> NodeRunner : isControlAlive / reload / commit
    SubscriptionManager --> NodeCatClient : fetchAllSites
    SubscriptionManager --> SourceManager : replaceAllSources
    SubscriptionManager --> NodeRunnerState : engineState(不再用于分叉)
    SubscriptionManager ..> SubscriptionView : restoreBuiltin(仅显式确认)
    engineBoot ..> SourceManager : /config 提供站点
```

## 5. 程序调用时序（Program Call Flow）

见 `docs/hotreload-sequence-diagram.mermaid`（同内容内嵌于本节）。

```mermaid
sequenceDiagram
    autonumber
    participant U as 用户
    participant SM as SubscriptionManager
    participant NR as NodeRunner
    participant EB as engine-boot(控制端点19789)
    participant OLD as 旧猫源 server(19788)
    participant NEW as 新猫源 server(19788)

    U->>SM: 提交新 .js.md5 地址
    SM->>SM: 下载+MD5校验 → stageScript(index.next.js)
    SM->>NR: isControlAlive() GET /__catflix_ping
    alt 控制端点可达（进程活着）
        NR-->>SM: true
        Note over SM: 唯一路径：无论 engineState 是 failed/starting/ready
        SM->>NR: reload(index.next.js, generation)
        NR->>EB: POST /__catflix_reload
        EB->>OLD: closeSourceServers() + destroy sockets
        EB->>EB: bootstrapScript(next)：清cache→解冻→Module._load
        NEW->>EB: Fastify listen(19788)（三地址）
        loop 主动探针 200ms 直到 12s
            EB->>NEW: GET /config
            NEW-->>EB: 200 + X-CatFlix-Instance-Tag + JSON
        end
        EB->>EB: probeSourceReady=true → generation+1
        EB-->>NR: 200 {ok:true, generation, tag}
        NR->>NEW: waitReady() GET /config + tag 校验（二次确认）
        SM->>NR: commitScript()（next 原子覆盖 index.js）
        SM->>SM: fetchAllSites + replaceAllSources + setActive
        SM-->>U: 已切换到新源（无需重启）
    else 控制端点不可达（进程真死）
        NR-->>SM: false
        SM->>NR: commitScript() → ensureStarted() 冷启动 node_start
        NR->>NEW: waitReady() GET /config + tag（不再打 /health、/）
        SM-->>U: 冷启动换源完成
    end

    Note over EB,SM: —— 失败与回滚 ——
    alt probe 12s 未命中 / bootstrap 抛错
        EB->>EB: 回滚 bootstrap(index.js) 重试2次
        alt 回滚成功
            EB-->>NR: 500 {ok:false, state:"rolled_back", error}
        else 回滚也失败
            EB->>EB: startSafeServer() 监听19788(仅/config,/health)+tag
            EB-->>NR: 500 {ok:false, state:"safe_mode", error}
        end
        NR-->>SM: ok:false
        SM->>SM: discardStagedScript()（绝不删主index.js/源列表）
        SM-->>U: 新源加载失败，已保持当前源不变
    end

    Note over U,SM: —— 删源仅显式确认 ——
    U->>SM: 点击「清除订阅」→ 二次确认「确定」
    SM->>NR: restoreBuiltinSource() 删 index.js + 停引擎
```

## 6. 不明确之处与假设（Anything UNCLEAR）

| 项 | 假设 / 需真机确认 |
|---|---|
| A1/A2/A3 精确根因 | 日志足以证明"检测失效"，不足以在三者中唯一选定；本方案不依赖选定结果 |
| `/config` 路由可用性 | 假设老源与豆儿源均注册 `/config`（换源后站点列表曾成功加载，侧面证明）；需真机确认豆儿源首次也能在 12s 内响应 `/config` |
| Safe Mode 端口占用 | `startSafeServer()` 绑定 19788 前旧 server 已被 `closeSourceServers()` 关闭；若仍有残留监听，需先强制 close（复用 2s 强推） |
| `isControlAlive` 超时 1s | 控制端点为本地回环且 reload 期间不阻塞事件循环；1s 足够；真机若偶发超时可调 2s |
| 探针 `/config` body 校验 | 建议只判 JSON 合法，不判非空（避免空站点源误判失败）；空站点由 Swift 层 `fetchAllSites` 单独处理 |
| 豆儿源 `start()` 幂等 | `__CATFLIX_STARTED__=false` 解冻门控沿用 v48；若源自身拒绝二次 start，则由 12s 探针失败诚实报错，不再误删源 |

---

# Part B：任务分解

## 7. 依赖包（Required Packages）

**无新增第三方依赖。** 全部使用现有栈：
- `NodeMobile.framework`（nodejs-mobile，node v18.20.4 arm64）
- 猫源自带 Fastify（脚本内，不改）
- SwiftUI / UIKit / Foundation（iOS 15.3）

## 8. 任务列表（按依赖排序，共 4 个任务）

| Task ID | 任务名 | 源文件（≥3） | 依赖 | 优先级 |
|---|---|---|---|---|
| **T01** | 项目基础设施：就绪检测内核（主动探针 + 回滚 Safe Mode + 状态心跳） | `engine-boot.js`、`NodeRunner.swift`、新增 `SourceProbe` 判据常量（JS 常量段 + Swift `Net` 探针封装） | — | P0 |
| **T02** | 状态机统一与换源路径收敛 | `SubscriptionManager.swift`、`NodeRunner.swift`、`CatFlixApp.swift` | T01 | P0 |
| **T03** | 不误删源护栏与 UI 确认 | `SubscriptionView.swift`、`SubscriptionManager.swift`、`models/SubscriptionState` 提示文案、`WatchdogSnapshot.swift` | T01 | P0 |
| **T04** | 可观测、单测与真机回归验收 | `SourceSwapTests.swift`、`engine-boot.js`（诊断日志）、`docs/arch-hotreload-detection-fix.md`（验收记录） | T02, T03 | P1 |

> 每任务 ≥3 文件；配置文件/入口内核收敛在 T01；依赖链最深 2 层（T01→T02/T03→T04），无线性长链。

**T01 要点**：`probeSourceReady()`（12s/200ms，GET `/config` + tag + JSON）；`bootstrapScript` 改 await 探针；`listenWaiter` 逻辑保留但**不再作为唯一判据**；`processReloadRequest` 回滚重试 + `startSafeServer()`；`/__catflix_ping` 增 state 字段；Swift `isControlAlive()` + `reload` 20s + `waitReady` 改 `/config`。

**T02 要点**：`refreshScript` 以 `isControlAlive` 单一分叉；commit 严格后置；`performStart` 用 `isControlAlive` 取代 `nodeLaunchGuard` 主判据；`resetForSourceSwap` 收窄；消除交叉路径。

**T03 要点**：失败分支零删源 + 断言；"恢复内置"→"清除订阅"+二次确认；Safe Mode 下不换源列表；诚实提示文案。

**T04 要点**：单测覆盖探针三种响应 / 回滚 Safe Mode / 状态机回归 / 删源护栏；真机验证老源+豆儿源两形态、12s 超时、覆盖安装、iOS 15.3；确认 `/config` 路由与 tag 注入。

## 9. 共享知识（Shared Knowledge）

- **单一就绪判据**：`GET /config` → 200 + `X-CatFlix-Instance-Tag` 匹配 + JSON 合法。JS 侧 `probeSourceReady` 与 Swift 侧 `isConfigReady` **同判据**，禁止再分叉出 `/health`、`/` 作为就绪依据（保留 `/health` 仅作首选兼容，不得作为唯一判据）。
- **两个代数正交**：`instanceTag`（进程代数，热重载中恒定）；`reloadGeneration`（进程内换源代数，探针成功后 +1）。
- **端口分工**：19788 业务（`/config`、`/spider/*`）；19789 控制（`/__catflix_ping`、`/__catflix_reload`），reload/回滚期间**永不关闭**。
- **进程级真相**：`isControlAlive()`（控制端点 ping）= 判断"Node 进程是否活着"的唯一事实源；`engineState`、`nodeLaunchGuard` 不得再用于选分支。
- **最高不变量**：失败路径绝不删主 `pkg/index.js`、不清源列表；主脚本永远是上一个 confirmed-good；commit 只在成功确认后。
- **回滚失败兜底**：`startSafeServer()` 保证 19788 有可控响应；Swift 收到 `ok:false` 不拉 /config、不换列表；磁盘 confirmed-good 脚本保证冷启动可恢复。
- **日志/脱敏**：探针日志记录命中路由、状态码、generation、tag（前 8 位），不记 Cookie/凭证（沿用 `LogRedactor`）。
- **用户红线**：不改 index.js、不内置源、不建配置中心、配置页 WebView 透传、覆盖安装保留数据。

## 10. 任务依赖图（Task Dependency Graph）

```mermaid
graph TD
    T01["T01 就绪检测内核<br/>engine-boot + NodeRunner + SourceProbe"] --> T02["T02 状态机统一与换源收敛<br/>SubscriptionManager + NodeRunner + App"]
    T01 --> T03["T03 不误删源护栏 + UI 确认<br/>SubscriptionView + SubscriptionManager + Snapshot"]
    T02 --> T04["T04 可观测 + 单测 + 真机回归<br/>SourceSwapTests + engine-boot + 文档"]
    T03 --> T04
```

## 11. 验收标准（Definition of Done）

1. 提交订阅 → 不发 `listening` 事件也可成功换源：日志出现 `probeSourceReady=true` + `热重载成功 generation=N`，站点列表当场切换，无需重启。
2. `/health`、`/` 404 的源（豆儿源/老源）首次冷启动不再 60s 超时：`waitReady` 通过 `/config` + tag 在 ≤12s 判就绪。
3. 复现本次日志场景（reload 失败 + 回滚失败）：出现 `state:"safe_mode"`，19788 有 `/config` 响应，**主 index.js 与源列表均未变**，UI 提示诚实。
4. 反复失败后**任何路径都不删源**：全局搜索确认 `restoreBuiltinSource()` 仅由带二次确认的"清除订阅"按钮触发。
5. 状态机不再错乱：`engineState=.failed` 但进程活着时，refreshScript 只走 reload 一条路径，不再提前 commit。
6. 覆盖安装数据保留，冷启动加载 confirmed-good 脚本；iOS 15.3（TrollStore）编译运行通过，无 OOM / EADDRINUSE。
