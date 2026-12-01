# QA 验证报告：换源失效（md5 源切换）+ 配置站点不显示 两 Bug 修复

> 验证人：严过关（Yan）· QA 工程师 · 版本 v1.0
> 环境：Linux 沙箱，**无 Xcode / Swift 工具链 / NodeMobile.framework 运行环境**。
> 方法：静态审查 + 逻辑走查 + 可真实执行的静态脚本检查（`node --check`、require.cache 行为探针）。
> **声明：未编译、未跑真机、未跑单测；不声称任何运行时结论。**

---

## 一、核验结果表

| # | 核验项 | 结果 | 证据 |
|---|---|---|---|
| R1① | `grep -rn "重启后生效\|需重启" --include=*.swift` = 0 | ✅ 通过 | 0 命中；宽泛"重启"仅命中注释 / 日志文案 / 崩溃说明，无换源提示 |
| R1② | `grep -rnE '\} label \{'` = 0 | ✅ 通过 | 0 命中 |
| R1③ | fetchAllSites 接入所有 replaceAllSources 调用点 | ✅ 通过 | 业务调用点 4 处：`SubscriptionManager.swift:527/584/680` 均为 `nodeSources(from: fetchAllSites)`；`:362` 为 JSON 订阅（保持）；`:622` 为清空。`fetchSites()` 仅剩 `DoubanHomeViewModel.swift:162`（搜索链路，正确） |
| R1④ | HomeView.swift 未改动 | ✅ 通过 | `git status` 无 HomeView；`sourceRow` `:124` 仍 `name.contains("配置")` → `commit(.sourceConfig)` |
| R2a | `node --check engine-boot.js` | ✅ 通过 | exit 0 |
| R2b | installHotReload 在 installHostBridge 之后安装 | ✅ 通过 | `engine-boot.js:1069` installHostBridge → `:1073` installHotReload |
| R2c | preservedCacheKeys 快照含 engine-boot 自身 | ✅ 通过 | `:723` 顶层快照（在实际 require http/net 之后）；Node 探针实测 `SELF_IN_CACHE=true` |
| R2d | closeSourceServers 用 socket.destroy，不用 closeAllConnections | ✅ 通过 | `:845-873` destroy + 2s 强推，全文件无 closeAllConnections |
| R2e | 控制端口 server 用引用排除不被关闭 | ✅ 通过 | `:1025` wrapServerListen → `:1028` 先赋值 controlServer → `:1036` 再 listen；`:822 if (this !== controlServer)` |
| R2f | 失败回滚 bootstrap(index.js) | ✅ 通过 | `:968 fallback=HOME/pkg/index.js`（HOME=nodeHome，与 entryPath 一致），`:969 bootstrapScript(fallback)` |
| R2g | __CATFLIX_STARTED__ 置 false 复用 hostBridge 门控 | ✅ 通过 | `:898 globalThis.__CATFLIX_STARTED__=false`；hostBridge `:534` 门控解冻 |
| R3 | Swift API 存在性 & 签名 | ✅ 通过 | 见下表，全部匹配 |
| R5 | iOS 15.3 兼容 | ✅ 通过 | 无 `@unknown`；`HomeMode: String` 满足 @AppStorage；onChange 旧签名；无 iOS16+ API；测试文件未挂 target |

### R3 Swift API 符号核对

| 符号 | 位置 | 签名匹配 |
|---|---|---|
| `NodeRunner.stageScript` | NodeRunner.swift:638 | `(_ data: Data) throws` ✅ |
| `NodeRunner.commitScript` | :651 | `() throws` ✅ |
| `NodeRunner.discardStagedScript` | :666 | `()` ✅ |
| `NodeRunner.stagedScriptPath` | :648 | `() -> String` ✅ |
| `NodeRunner.reload` | :589 | `(scriptPath:String, generation:UInt64) async -> ReloadResult` ✅ |
| `NodeRunner.controlBaseURL` | :104 | `String`（19789）✅ |
| `NodeRunner.reloadGeneration` | :107 | `UInt64` ✅ |
| `ReloadResult` | :28 | Decodable，CodingKeys instanceTag="tag" ✅ |
| `NodeCatClient.fetchAllSites` | NodeCatClient.swift:77 | `async throws -> [Site]` ✅ |
| `NodeCatClient.decodeSites` | :87 | `static(_ data:, filterSearchable:) throws -> [Site]` ✅ |
| `MaoSource.isConfigSite` | Models.swift:25 | `Bool`，含 nodeSite?.key=="baseset" 兼容 node_ 前缀 ✅ |
| `SourceManager.replaceAllSources` | SourceManager.swift:59 | `(_ newSources:[MaoSource])`，`:68 firstActivatableKey` 跳过配置站点 ✅ |
| `SourceManager.setActive` | :102 | `(_ key:String)` ✅ |
| `Net.session` | Net.swift | `static let session: URLSession` ✅ |

**不匹配项：0。**

---

## 二、逻辑走查（重点）

### 1. 热重载能否真生效 / listenWaiter 时序 — ✅ 设计严密
- `bootstrapScript` 先 `createListenWaiter(5s)`（:899）再 `Module._load`（:903），**waiter 先于脚本执行建立，无漏建竞态**。
- `wrapServerListen` 包裹 `net.Server.prototype.listen`，在 `:824` 仅当端口==sourcePort 时挂 `once('listening', resolveListenWaiter)`；'listening' 在真实 bind 后触发，resolve 唯一且 `settled` 幂等（:776-783）。关闭旧 server → 清 cache → 重跑脚本 → 新 listen 的链条完整。
- **ok:true ⟺ 新 server 已 listen**：reload 成功必须等 `bootstrapScript` 的 listen promise resolve；"引擎报成功却仍跑旧脚本"在此设计下**不可达**。
- 超时匹配：引擎侧最坏 2s(close)+5s(listen)=7s；回滚再 2+5=7s，合计 14s < Swift 15s（见观察项 O2）。

### 2. node_start 单次守卫 — ✅ 两条路径正确
- 冷启动 `nodeLaunchGuard=false`→置 true→走 dlopen+node_start；再入 `alreadyLaunched=true`→跳过二次 node_start，改 `reload(entryPath)`（:245-256）。控制端点常驻使 node_start 永不返回，守卫避免双 V8，正确。
- `resetForSourceSwap()` 仅 idle/failed 冷换源调用，ready 分支不调用（:298-309）。

### 3. 失败回滚一致性 — ✅ 一致，无分裂
- reload 失败 → Swift `discardStagedScript`（删 staging，不 commit，:448）+ 引擎 `bootstrap(index.js)` 恢复旧源（:967-969）→ **两侧同为旧源**。
- "引擎旧源 + Swift commit 新脚本"的分裂路径不存在：commit 只在 `result.ok==true` 后发生（:521/467/504）。
- `/config` 拉取失败但 reload 成功 → commit 新脚本（新源确已生效），提示诚实（:467-479）；符合架构 §1.2.4。

### 4. 未生效判定 — ✅ 条件合理，非阻塞（针对任务点名项分析）
- 条件：`!oldKeys空 && oldKeys==newKeys && !previousMD5空 && actual==previousMD5`（:483-486）。
- **误判（两个不同源恰好 key 相同）**：若 MD5 不同则 `actual==previousMD5` 不成立 → 不回滚，正确放行合法换源。仅当脚本字节完全相同（MD5 相同）才判未生效，此时回滚无害（内容一致）。
- **漏判（reload 谎称成功）**：见 §1，ok:true 必然意味着新 server listen，新脚本已生效；若新旧站点 key 相同属合法"同站点源"，commit 正确。不构成"谎称成功"。
- 首次换源 previousMD5="" → `!previousMD5空` 为 false，不会误伤首次部署。

### 5. 配置站点 — ✅ 链路通、激活跳过、搜索隔离
- 进 sources：`fetchAllSites` 不过滤 searchable（NodeCatClient:82），配置站点进 `sources`；HomeView `sourceMenu` ForEach 全量（:103）→ `sourceRow` 命中"配置" → `.sourceConfig` WebView，链路通。
- 激活跳过：`replaceAllSources` 与两处 `setActive` 均走 `firstActivatableKey` 跳过 isConfigSite，baseset 排首风险已规避。
- 搜索池：`PlayBridgeService:68 searchable==1 && !isConfigSite`；`MatchCollector:321` 同条件；`DoubanSiteResolver:19-20` 保持 `searchable!=0 && !name.contains("配置")`。三链路均排除配置站点。

### 6. 并发 / 覆盖安装 — ✅
- Swift `reloadGate/enterReload` 单飞（:175-191）；引擎 `reloadInProgress` 409（:948）；双层串行门。
- staging 残留：冷启动 `deployRuntime:568` 清理，无害。
- 覆盖安装：subscriptionValid 保留 index.js（NodeRunner:533），engine-boot 每次覆盖部署（:550-559），冷启动加载主脚本，行为与热重载一致。

### 7. 观察项（非 Bug，不阻塞交付，真机关注）
- **O1**：`HomeView.sourceRow` 用 `name.contains("配置")`，与 `isConfigSite` 的 `key=="baseset"` 不完全等价；若配置站点名不含"配置"则首页会误激活。设计约束配置站名固定"配置|中心"，现实不触发。
- **O2**：回滚最坏路径 14s vs Swift 15s 仅 1s 余量，iOS 磁盘 I/O 偏慢时 Swift 可能退化为 timeout 错误（结果一致，仅诊断文案降级）。
- **O3**：`SourcesView.swift:272` 手动加源 `setActive(sources.first)` 未跳过 isConfigSite；该路径来源为用户 JSON 而非 /config，风险低。
- **O4**：`nodeLaunchGuard` 在 dlopen 前置 true；framework 缺失时引擎无法自恢复（既有边界，架构接受）。

---

## 三、Bug 列表

**阻塞性源码 Bug：0。** 两个目标 Bug 的修复在静态层面完整、自洽，未发现会导致真机翻车的确定性缺陷。

观察项 O1–O4 均为低风险边界，不构成路由 Engineer 的依据。

---

## 四、智能路由判定

**Routing Decision: NoOne**

- 红线 4 项、JS 引擎 7 项、Swift API 全量、iOS15.3 兼容：**全部通过**。
- 逻辑走查六条主链路（热重载时序 / 单次守卫 / 失败回滚 / 未生效判定 / 配置站点 / 并发覆盖安装）均自洽。
- 无需路由 Engineer（无确定性源码 Bug）；无需路由 QA（检查脚本本身无问题，`node --check`/探针均真实执行且通过）。
- **"真机编译运行需 CI + 覆盖安装验证"不作为 Bug**：沙箱无 NodeMobile.framework，热重载无法真机验证，属环境限制，已转为下方待办清单。

---

## 五、真机验证待办清单（必须项）

> 沙箱无法执行，需在 iOS 15.3 / TrollStore 真机 + CI 覆盖安装完成。

1. **老源形态（自启动 Fastify）**：填 md5 地址提交 → 不杀进程 / 不重启 App，站点 key 集合当场变新源；左上角出现「配置|中心」，点击打开配置 WebView 可填 cookie。
2. **豆儿源形态（exports.start）**：同流程验证 hostBridge 注入 + `start()` 经 `__CATFLIX_STARTED__` 解冻后正常 listen(19788)。
3. **reload 前后站点变化**：确认 `/config` 前后 key 集合不同；搜索 / 豆瓣 / 播放不把配置站点当视频源。
4. **失败回滚**：断网 / 坏脚本 / 模拟 5s timeout → 引擎回滚 index.js 旧源、Swift 丢 staging，提示"新源加载失败，已保持当前源不变"，无任何"重启"字样。
5. **未生效判定**：重复提交同一脚本（MD5 相同 + key 相同）→ 提示"该源未能热切换"且旧源可用。
6. **并发**：reload 期间连点提交 → 409 / reloadBusy，不双 V8、不 EADDRINUSE。
7. **覆盖安装**：覆盖后数据保留，冷启动加载最后成功提交的 index.js，配置入口仍在；staging 残留不生效。
8. **iOS 15.3 / OOM**：无 `EADDRINUSE`、无 Jetsam；控制端口 19789 占用时降级路径可观测。
9. **编译**：CI 用 `build-local.sh` / GitHub Actions 真机签名归档，确认 SwiftUI label 冒号、@AppStorage 枚举、无 iOS16+ API 编译通过。
