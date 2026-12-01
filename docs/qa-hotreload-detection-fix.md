# QA 验证报告 — 真机热重载翻车修复（就绪检测 / 状态机 / 不误删源 / 豆儿源 health 超时）

> QA：严过关（Yan） · 版本 v1.0 · 2026-12-01
> 环境事实：沙箱为 Linux，无 Swift/Xcode/TrollStore 真机。**未执行任何编译、iOS 单测或真机运行**；本报告只含可真实执行的静态核验、逻辑走查与 `node --check`。架构依据：`docs/arch-hotreload-detection-fix.md`。

## 0. 结论与路由

**智能路由判定：Engineer（源码存在 4 项问题，其中 1 项 P0 协议不一致、1 项 P1 状态机自取消竞态）。** 红线 5 项全部通过；新符号存在性全部通过；iOS 15.3 静态兼容通过。问题集中在 Swift 侧判据与任务竞态，源码修复后需重跑静态核验 + CI 编译 + 真机回归。

---

## 1. 红线静态核验（5/5 通过）

| # | 核验项 | 结果 | 证据 |
|---|---|---|---|
| ① | `} label {` 漏冒号 | ✅ 通过 | `grep -rnE '\} label \{' --include=*.swift .` 零命中；宽泛 `} label` 搜索命中 60+ 处均为合法 `} label: {`（SubscriptionView 104/182/234/316 等） |
| ② | `commitScript()` 仅 2 处且均在成功路径 | ✅ 通过 | 调用点 `SubscriptionManager.swift:530`（reload `result.ok` + 站点非 0 + 未生效判定后）、`:563`（`isControlAlive()==false` 冷启动路径）；定义 `NodeRunner.swift:731`。失败分支只有 `discardStagedScript()` |
| ③ | 删源唯一入口 + 二次确认 | ✅ 通过 | `restoreBuiltinSource()` 仅 `SubscriptionManager.swift:642` 调用；`restoreBuiltin()` 仅 `SubscriptionView.swift:67` 调用，位于 `.alert(isPresented: $showClearConfirm)` 的 `.destructive("确定清除")` 内（60-71），按钮 `:312-327` 文案「清除订阅」只置 `showClearConfirm=true`；`grep 恢复内置` 零命中；`replaceAllSources([])` 唯一在 `:645` 清除路径 |
| ④ | `node --check engine-boot.js` | ✅ 通过 | 命令退出码 0，输出 `NODE_CHECK_OK` |
| ⑤ | 猫源 `source/index.js` 未改动 | ✅ 通过 | `git diff --exit-code -- CatFlix/nodejs-project/source/index.js` 返回 0；`git status` 无该文件；md5 `d8e69da8c37a29afe50fdc8de9dbf268` |

---

## 2. JS 探针核验（engine-boot.js）

| 核验点 | 结果 | 证据 / 说明 |
|---|---|---|
| `probeSourceReady` 判据 | ✅ | `:969-999`：`status===200 && tagOK && sample.validJSON` 才 true；`while(true)` 到 `deadline` 必返 false，内部 `probeConfigOnce` 永不 reject，外层 `.catch` 亦返 false（`:1041-1045`） |
| `probeConfigOnce` | ✅ | `:917-965`：`http.request` 到 `127.0.0.1:sourcePort` + `SOURCE_PROBE_PATH=/config`；读 `res.headers['x-catflix-instance-tag']`；`timeout`→`req.destroy()`，由 `error/close/aborted/end` 经 `finish()` 单次归一收口 |
| 200ms×12s | ✅ | `:721-723` 常量；`:978` 单次 `Math.min(1500, remaining)`；`:997` 每轮 200ms；`:971` deadline 12s |
| `bootstrapScript` await 探针 | ✅ | `:1006-1046`：清 cache → `__CATFLIX_STARTED__=false` → `Module._load` → `probeSourceReady(timeout)`；`listenWaiter` 仅辅助日志（`:1011-1015`），`listeningResolved` 不参与 `return ready === true` |
| 回滚 2 次 + Safe Mode | ✅ | `:725-726,1176-1189`：`ROLLBACK_RETRY_COUNT=2` 即最多 3 次 bootstrap(fallback, 2000ms)、间隔 500ms；仍失败 `startSafeServer()` + `controlState='safe_mode'`（`:1193-1195`） |
| `startSafeServer` | ✅ | `:1090-1128`：先 `closeSourceServers()`（2s 强推）→ 仅 `/config`（空站点）与 `/health`，其余 404 → 绑 19788 失败 300ms 重试一次 → `registerSourceServer(server)` 供下次 reload 先关 |
| 控制端点 state | ✅ | `:1052-1059` `sendControlJSON` 统一注入 `state`；`:1213-1219` `/__catflix_ping` 返回 `ok/generation/tag/state`；reload 成功 200 `state:'ready'`（`:1169-1171`），失败 500 `state:'rolled_back'/'safe_mode'`（`:1197-1200`） |
| generation 只在 ready 后 +1 | ✅ | `:1161-1167`：探针 true 才 `reloadGeneration += 1`；回滚/失败路径 `+1` 不存在 |
| tag 注入 | ✅ | `:461-483` 包裹 `http.ServerResponse.writeHead` 注入 `X-CatFlix-Instance-Tag`；`/config` 与控制响应均走此包裹 |
| **tag fail-open 一致性** | ❌ | 见 **BUG-1**：JS 仅 `expectedTag` 为空才 fail-open（`:986`），Swift `SourceProbe.evaluate` 与实际 header 为空也 fail-open |

---

## 3. Swift 逻辑核验（最关键）

### 3.1 状态机不再分叉 — 部分通过，发现 BUG-2

- ✅ `refreshScript` 唯一分叉：`SubscriptionManager.swift:440-447` → `SourceSwapGuard.chooseReloadPath(controlAlive:)`（`SourceProbe.swift:53-55`），`engineState` 不参与；`hotSwap` 无论 failed/starting/ready 都热重载。
- ✅ `performStart` 主判据 `controlAlive || nodeLaunchGuard`（`NodeRunner.swift:236-242`），分叉日志可观测。
- ✅ reload 成功同步 `_state=.ready` + 自增 `startGeneration` + 清 `startTask`（`:688-699`），后续 `fetchAllSites()` 的 `ensureStarted()` 走 `.ready → waitReady()`，不再重入 `performStart → reload(主 index.js)`；交叉覆盖主路径已消除。
- ❌ **BUG-2**：reload 由 `performStart` 自己调用时作废的是**当前在途的 startTask（自身）**，导致 `performStart` 在 reload 已成功后仍返回 false。

### 3.2 fetchAllSitesIfReady — 通过

- `NodeCatClient.swift:78-81` 只 `post("/config")`，**不调 `ensureStarted()`**；`SubscriptionManager.swift:475` 用它读旧站点，在 `.failed` 但探针就绪时能直接拉到站点，不会误入冷启动。

### 3.3 waitReady 改 /config — 部分通过，发现 BUG-3

- ✅ `NodeRunner.swift:492-498` 每轮先 `/health`（404 快速失败）再 `isConfigReady` → `/config`；豆儿源双 404 不再空等。
- ✅ `isConfigReady`（`:512-538`）走 `Net.probeSession`，判据委托 `SourceProbe.evaluate`，合法 JSON 不强制非空；`WatchdogSnapshot.markProbe(route/status/tag前8位)` 真实落盘（`:523-533`）。
- ✅ `SourceProbe.isValidJSON` 用 `JSONSerialization.jsonObject`，空站点合法。
- ❌ **BUG-3**：无整体 deadline，120×500ms 外还需要每轮 3s 的 `/config` 超时，最坏 ~7 分钟，不符合架构「60s / ≤12s 判就绪」。

### 3.4 失败零删源 — 通过

- `hotSwap` 失败分支（`:485-493,499-504,506-513,520-525,531-537`）全部 `discardStagedScript()` + `markLoadFailed()`，不碰主脚本/列表/mode。
- `coldSwap` 失败（`:582-590,594-600,612-619`）仅改状态文案、保留旧源；Safe Mode 空站点 `mayReplaceSources` 拦截（`:594,699`）。
- `performSourcesCompensation` 0 站点不替换（`:699-703`）。

### 3.5 回滚一致性 — 基本一致，发现 BUG-4 风险

- ✅ Swift 收到 `ok:false`（含 `state=safe_mode`）在 `hotSwap:485-493` 直接 return，**不拉 /config、不 replaceAllSources**；状态文案显式告知「主脚本与源列表均未变」。
- ✅ 即使补偿路径误拉 Safe Mode `/config`，空站点被 `mayReplaceSources` 拦截，不会清空列表。
- ⚠️ **BUG-4**：JS 失败路径最坏耗时超过 Swift `reload()` 的 20s 超时（见下），Swift 可能先超时、拿不到 `state=safe_mode`。

### 3.6 覆盖安装 — 通过

- `SourceProbe` 为新增类型，无 UserDefaults key 迁移；`WatchdogState` 新字段用 `decodeIfPresent` 兜底（`WatchdogSnapshot.swift:41-50`）；`SubscriptionState` 自定义解码兼容旧字段；`deployRuntime` 订阅模式跳过 bundle 覆盖（`NodeRunner.swift:565-583`）；`index.js` 零改动。

---

## 4. 新符号存在性 + iOS 15.3 兼容（通过）

- `Net.probeSession` **存在**：`Net.swift:41-48`（ephemeral，request 3s / resource 5s），被 `NodeRunner.swift:519,633` 引用。
- `WatchdogSnapshot.markProbe(route:statusCode:tag:)` **存在**：`WatchdogSnapshot.swift:106-114`，被 `NodeRunner.swift:523,531` 引用。
- `SourceProbe.path / evaluate / isValidJSON` **存在**：`SourceProbe.swift:14,22-45`；`SourceSwapGuard.chooseReloadPath / mayReplaceSources / mayClearSubscription` **存在**：`:53-65`，且均被真实调用（SubscriptionManager 441/506/594/699、SubscriptionView 66），非仅注释。
- `ReloadResult.state` 可解码：`NodeRunner.swift:33,59`；`fetchAllSitesIfReady` 存在：`NodeCatClient.swift:78`。
- iOS 15.3：全仓 `@unknown` 零命中（仅注释提及）；`project.yml:5-13` deploymentTarget 15.0；变更文件未见 NavigationStack / ContentUnavailableView / `onChange(of:,_:)` 等 iOS16+ API；`@AppStorage` 枚举 `DoubanHomeMode` 为 String RawRepresentable；`} label:` 冒号齐全。
- **测试 target 说明**：`project.yml` 只定义 `CatFlix` application target，无 test target；CI（`.github/workflows/build-ipa.yml`）只 `xcodegen generate` + `xcodebuild archive`，**不会编译 `CatFlixTests/SourceSwapTests.swift`**，因此不影响 CI 成败；但这些单测当前也**不会执行**，需显式说明并另行挂 target 才有回归价值。

---

## 5. Bug 列表（路由 Engineer）

### BUG-1【P0】JS / Swift 探针 tag fail-open 语义不一致，可能误判旧进程

- 位置：`engine-boot.js:985-987` vs `SourceProbe.swift:32-34`、`NodeRunner.swift:477-484,645`
- 现象：JS `tagOK = !expectedTag || sample.tag === expectedTag`，期望 tag 非空但响应无 tag 时**拒绝**；Swift `expectedTag.isEmpty || actualTag.isEmpty` 时**接受**，`isControlAlive` 同样在 `actualTag.isEmpty` 时返回 true。架构 §1.3/§9 要求「JS/Swift 同判据」。
- 风险：旧进程/旧版 engine-boot（不注入 header）仍占 19788 时，`isControlAlive=true` + `isConfigReady=true`，Swift 会把旧进程当本次进程，冷启动误判 ready、或走热重载打到旧引擎。
- 建议：Swift 统一为「仅当 expectedTag 为空才 fail-open；expectedTag 非空时 actualTag 必须严格相等」；同步修正 `SourceSwapTests.swift:119-124` 的 fail-open 断言。

### BUG-2【P1】reload 成功时取消自身 startTask，performStart 返回 false

- 位置：`NodeRunner.swift:259`（performStart 内调 reload）、`:694-699`（reload 内 `pendingStart?.cancel()` + `startGeneration &+= 1`）、`:287-291`（generation 不等 return false）、`:469`（waitReady 检查 `Task.isCancelled`）
- 现象：`ensureStarted` 在 `.failed` 且心跳存活时创建 T1 → T1 调 `reload(entryPath)` → reload 把 T1 当「在途旧启动」取消并自增 generation → `waitReady()` 立即因取消返回 false → `guard generation == startGeneration` 失败 → `performStart` 返回 false，尽管 `_state` 已被置 `.ready`、脚本已重载成功。
- 风险：`performSourcesCompensation:691-695` / `coldSwap:581-590` 收到 false 后跳过 `/config`，站点列表不刷新或误标「引擎未就绪」；这是新的状态机分叉残留。
- 建议：reload 内仅取消**非当前**的 startTask（例如 `performStart` 的已启动分支改用不取消的 reload 重载入口，或成功分支直接 return true 并跳过 waitReady / generation 校验）。

### BUG-3【P2】waitReady 无绝对 deadline，最坏远超 60s

- 位置：`NodeRunner.swift:468-505`（120 次循环 + 每次 500ms sleep），`:516`（单次 `/config` timeout=3s），`:473`（`/health` 走 30s 的 `Net.session`）
- 现象：`/config` 连接建立但无响应时每轮耗 3s，120 轮约 360s+；`/health` 挂起时每轮可达 30s。
- 风险：真机坏源场景出现数分钟无反馈，与架构「冷启动 60s / ≤12s 命中」不符。
- 建议：在循环外设 `deadline = Date().addingTimeInterval(60)`，每轮开头 `if Date() > deadline { return false }`；`/health` 改用 `Net.probeSession` 或显式 1~3s 超时。

### BUG-4【P2】失败路径 JS 耗时可能超过 Swift reload 20s 超时

- 位置：`engine-boot.js:1160-1195`（1×12s 新探针 + 最多 3×2s 回滚探针 + 4×2s `closeSourceServers` + 2×500ms 退避） vs `NodeRunner.swift:664`（`request.timeoutInterval = 20`）
- 现象：最坏 ~27s，Swift 可能先超时并返回 `state=""` 的通用错误，拿不到 `rolled_back/safe_mode`；引擎随后仍进入 Safe Mode。
- 风险：不删源、不清列表（护栏仍在），但「诚实提示/可观测 state」失效；用户立刻重试会撞 `reloadInProgress=409`。
- 建议：Swift reload 超时提到 30s，或压缩回滚预算（回滚探针 1.5s / close 1s），并把 409 映射为友好提示。

---

## 6. 真机必测项（CI 编译 + TrollStore 覆盖安装后执行）

1. 老源首次冷启动：`/health` 有 200，仍走统一判据，12s 内 ready。
2. 豆儿源首次冷启动：`/health`、`/` 双 404，靠 `/config`+tag 在 ≤12s 就绪，不再 60s 超时；看门狗 `probeRoute=/config, probeStatus=200`。
3. 老源→豆儿源、豆儿源→老源双向换源：无 `listening` 事件也成功，日志 `probeSourceReady=true` + generation 递增，站点当场切换。
4. 12s 探针边界：故意下发慢源，确认 12s 内未命中则失败且**不删源**。
5. 失败回滚 + Safe Mode：制造 reload 失败与回滚失败，确认 `state=safe_mode`、19788 `/config` 空站点、`/health` 200、主 `index.js` 与源列表未变、UI 提示诚实。
6. `/config` 路由与 tag：确认两种源响应头 `X-CatFlix-Instance-Tag` 与 Swift 期望一致；验证旧进程占端口时不被误判（BUG-1 修复后重点）。
7. 覆盖安装：保留订阅脚本/源列表，`engineState=.failed` 且进程存活时提交新源，确认只走热重载、不交叉覆盖。
8. 状态机：预热/搜索补偿在 `.failed` 后能恢复 ready 并拉到站点（BUG-2 修复后重点）；反复失败后确认无自动删源。
9. 删源护栏：仅「清除订阅 → 确定清除」删源，取消/失败分支源列表完好。

> 说明：「真机编译运行需 CI + 覆盖安装验证」本身**不作为 Bug**；本报告列出的 Bug 均为静态证据可判定的源码问题。

---

# 第 2 轮回归验证（最终）

> QA：严过关（Yan） · 2026-12-01。静态复核，未编译、未跑单测。依据工程师修复后的落盘文件。

## 7. 第 1 轮 4 个 Bug 复核

| Bug | 结果 | 证据 |
|---|---|---|
| BUG-1 tag fail-open 不对称 | ✅ 已修复 | `SourceProbe.swift:32` 仅 `expectedTag.isEmpty` 放行，`:35` 严格相等；`NodeRunner.swift:659-660` 同样仅期望空放行；与 `engine-boot.js:987` `!expectedTag \|\| sample.tag === expectedTag` 对称。`SourceSwapTests.swift:119-130` 断言同步更新。`waitReady` `/health` 分支 `actualTag.isEmpty→true`（`:490-493`）为内置源兼容设计，按要求不判 Bug |
| BUG-2 reload 取消自身 startTask | ✅ 已修复 | `NodeRunner.swift:264-273`：reload ok 后同步 `instanceTag`、`.engineReady` watchdog 打点、`diag`，随后 `return true`；不再走必失败的 waitReady+generation guard。reload（`:702-713`）仍完成 `_state=.ready`、`startTask=nil`、`startGeneration+1`；提前返回后无 await/取消检查，收尾无遗漏 |
| BUG-3 waitReady 无 deadline | ✅ 已修复 | `NodeRunner.swift:474` `deadline = Date().addingTimeInterval(60)`，`:476-481` 每轮（取消检查后）判定，保留 120 次轮询双保险 |
| BUG-4 失败路径超时 | ✅ 已修复 | `engine-boot.js:723` 初始探针 10000（原 12000）、`:727` 回滚 1000（原 2000）、`:728` 重试 1（原 2，共 2 次）；`SourceProbe.swift:18` `timeoutMs=10_000`、`:16` `intervalMs=200`，与 JS 10000/200 一致 |

## 8. 防回归复核

- **判据一致性**：JS/Swift 均为 200 + tag 严格匹配（仅期望 tag 空时 fail-open）+ 合法 JSON；间隔 200ms 一致。✅
- **performStart 新竞态**：reload 已同步状态并作废 startTask，提前 return 未跳过任何必要打点；`.ready` 由 reload 写入，`ensureStarted` 返回 true 后 `fetchAllSites()` 走 waitReady，不会交叉 reload。✅
- **失败预算**：典型 10s + 2s + 2×(1s+2s) + 0.5s ≈ 18.5s < Swift 20s（`NodeRunner.swift:678`）。注意 `startSafeServer()` 内还有一次 `closeSourceServers()`；若每轮 close 都吃满 2s，理论约 20.5s，但此前 `sourceServers.clear()` 已执行、通常瞬时返回。**非阻断观察项**，真机重点看 safe_mode 响应能否在 20s 内回到 Swift。
- **全量红线**：`grep -rnE '\} label \{' --include=*.swift .` 零命中；`commitScript()` 仍仅 `SubscriptionManager.swift:530/563` 两处；失败分支仅 `discardStagedScript()`+`markLoadFailed()`，无删源；`replaceAllSources([])` 仍唯一在 `:645` 二次确认路径；`node --check` 通过；`index.js` git diff 干净、md5 `d8e69da8c37a29afe50fdc8de9dbf268`。✅
- **符号存在性**：`Net.probeSession`（`Net.swift:41`）、`WatchdogSnapshot.markProbe`（`:106`）、`mark(.engineReady, operation:)`（`NodeRunner.swift:271/301`，签名 `WatchdogSnapshot.swift:86`）、`SourceProbe.path/evaluate/isValidJSON` 均存在。✅
- **非阻断备注**：`NodeRunner.swift:636` 注释仍写「响应 tag 为空时只判 ok」、`engine-boot.js:720` 注释仍写「总超时 12s」，与代码不符，仅注释过期，不影响运行。

## 9. 最终判定

**无阻断 Bug；最终智能路由：NoOne。可进入 CI 打包（`.github/workflows/build-ipa.yml`）；真机编译、TrollStore 覆盖安装与下列场景仍需人工验收，不作为源码 Bug。**

真机必测（精简）：① 老源/豆儿源首次冷启动均 ≤12s 靠 `/config`+tag 就绪；② 双向换源无 listening 事件仍成功、generation 递增、站点当场切换；③ 12s 探针超时 + 回滚 SafeMode，主脚本/源列表不变、提示诚实；④ `/config` 路由与 tag 注入、旧进程占端口不误判；⑤ 覆盖安装保留订阅脚本/源列表；⑥ `.failed` 但心跳存活时只走热重载、不交叉覆盖；⑦ 「清除订阅」二次确认是唯一删源入口。
