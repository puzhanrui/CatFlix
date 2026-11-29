# QA 审查报告 — v15（桥接并发 / 日志复制崩溃 / 清空功能）

| 项目 | 内容 |
| --- | --- |
| 文档类型 | QA 严格审查（**首次并发代码编译期拦截** + 逻辑审查 + 主路径回归） |
| 测试人 | 严过关（Yan，QA 工程师） |
| 被测改动 | 5 文件：`PlayBridgeService.swift`、`LogExporter.swift`、`LogCenterView.swift`、`WatchdogSnapshot.swift`、`NodeCatClient.swift`（+140 / -29），另 `docs/bridge-and-log-fix.md`（untracked，不参与编译） |
| 测试环境 | Linux 沙箱（**无 Swift/XcodeGen/真机**，纯静态审查） |
| 测试轮次 | 第 1 轮 |
| **路由判定** | **ROUTE: Engineer**（1 个 P2 逻辑瑕疵需修；**编译期无阻断问题，可先发 CI 构建**） |

> **给主理人的一句话**：首次引入的 `withTaskGroup` 部分**逐行核对无编译错误**——`@unchecked Sendable` 满足泛型硬约束、闭包类型闭合、`stride`/标签 break/`ArraySlice` 用法合法；唯一保守提示是 `MaoSource` 非 Sendable 捕获在严格并发下会告警（本项目 Swift 5.9 minimal 模式不阻断）。逻辑上 3 项修复均到位，但发现 **1 个 P2 瑕疵：清空后 `buildText()` 仍含看门狗段，日志中心不显示"暂无日志"空态**。编译一次过信心高，建议先构建、瑕疵随后修。

---

## 1. 编译期正确性审查（最高优先级，逐项）

### 1.1 withTaskGroup 专项（本轮最大风险点）

| # | 检查项 | 代码 | Swift 5.9 核对 | 结论 |
| --- | --- | --- | --- | --- |
| 1 | `withTaskGroup` 签名 | `await withTaskGroup(of: SearchOutcome.self) { group in ... }` | 闭包 `(inout TaskGroup<SearchOutcome>) async -> [SearchOutcome]`，`group` 为 `inout` 参数可调用 `addTask`/`next()`；写法标准 | ✅ |
| 2 | 泛型硬约束 `ChildTaskResult: Sendable` | `private struct SearchOutcome: @unchecked Sendable` | `withTaskGroup(of:)` 要求 `ChildTaskResult: Sendable`（**硬约束**）。`SearchOutcome` 显式声明 `@unchecked Sendable`，**满足约束、不报错**。字段 `String`/`MaoSource`/`[VideoItem]` 虽非全 Sendable，但 `@unchecked` 明确告诉编译器跳过检查，合法 | ✅ 满足 |
| 3 | `group.addTask` 闭包类型 | 闭包内 `try? await ApiService.search(source: keyword:)`，返回 `SearchOutcome` | `ApiService.search(source: MaoSource, keyword: String, page: Int=1) async throws -> [VideoItem]`（ApiService.swift:57），调用参数标签/类型全匹配；`try? await` + `?? []` 得到 `[VideoItem]`；返回 `SearchOutcome(title:source:items:)` 成员逐一对应 | ✅ |
| 4 | `group.next()` 收集 | `while let outcome = await group.next() { collected.append(outcome) }` | `next()` → `SearchOutcome?`，`while let` 解包合法；body 返回 `[SearchOutcome]` 与 `let outcomes` 类型一致 | ✅ |
| 5 | **闭包捕获 Sendable（保守提示）** | `group.addTask` 闭包捕获 `source: MaoSource`、`title: String` | `addTask` 闭包为 `@Sendable`；`title:String` 是 Sendable；`source:MaoSource`（struct+Codable+Hashable，**未显式 Sendable**）捕获在严格并发下会产生告警。**但本项目 `SWIFT_VERSION: 5.9`，未设 `SWIFT_STRICT_CONCURRENCY=complete`、未开 warnings-as-errors → minimal 模式下仅 warning，不导致构建失败**。若 CI 额外加 `-strict-concurrency=complete -warnings-as-errors` 则会报错 | ⚠️ 低风险（不阻断，建议清零） |
| 6 | 带标签循环 + break | `searchLoop: for batchStart in stride(...) { ... break searchLoop }` | 标签置于外层 `for`，`break searchLoop` 位于内层 `for outcome`/`for item` 内，带标签 break 可跳出任意外层标注循环，**语法合法**；完全命中后跳出所有批次，逻辑正确 | ✅ |
| 7 | `ArraySlice` 遍历与元组 append | `let targets = pool.prefix(maxSources)`；`pairs.append((title, source))` | `prefix` → `ArraySlice<MaoSource>`，`for source in targets` 合法；`pairs` 类型 `[(title:String, source:MaoSource)]`，无标签元组 `(title, source)` 在赋值上下文转换为带标签元组，**合法** | ✅ |
| 8 | 下标范围 | `let batch = Array(pairs[batchStart..<end])`，`end = min(batchStart+concurrencyLimit, pairs.count)` | `stride(from:0, to:pairs.count, by:6)` 保证 `batchStart < pairs.count`，`end <= pairs.count`，范围合法；`Array(<ArraySlice>)` 包装正确 | ✅ |
| 9 | 常量定义 | `concurrencyLimit = 6`、`maxSources = 12` | 均定义于 24–26 行，值正确 | ✅ |
| 10 | 前序白名单 bug 修复 | `normalizedNodeKey` 剥离 `node_` 前缀，比较侧同源归一化 | **顺带修复了上一轮 TMDB 版的白名单前缀失配 bug**（`preferredNodeKeys.contains` 恒 false）；`contains(where:)` 两端均归一化 ✅ | ✅ 积极发现 |

> **withTaskGroup 结论**：写法符合 Swift 5.5+/iOS 15 并发 API，类型链闭合。**确定性编译错误 = 0**。仅 #5 为保守提示（严格并发模式的告警风险），当前工程配置下不阻断。

### 1.2 LogExporter.swift

| # | 检查项 | 结论 |
| --- | --- | --- |
| 1 | `capped` 限长：`text.prefix(22_000)`/`text.suffix(6_000)` 返回 `Substring`，`String(...)` 包装 | ✅ 正确；按 `Character` 截取避免中文 UTF-8 截断 |
| 2 | `30_000`/`22_000`/`6_000` 数字字面量下划线分隔 | ✅ Swift 合法 |
| 3 | `copyToPasteboard() -> Bool`：局部 `let setBlock = { ... succeeded = ... }` 捕获并修改外部 `var succeeded` | ✅ Swift 允许局部闭包捕获并修改外部 var（by reference）；`sync(execute:)` 同步执行，传非逃逸闭包合法 |
| 4 | `DispatchQueue.main.sync` 死锁守卫 | ✅ `if Thread.isMainThread { setBlock() } else { DispatchQueue.main.sync(...) }` —— 主线程直接执行、后台线程才 sync，**无主线程 sync 自死锁** |
| 5 | `board.string = nil`、`board.string == text` | ✅ `UIPasteboard.string` 为 `String?`，赋 nil 合法；`String? == String` 由 Optional 提升重载支持 |
| 6 | `clearAll()` 调用 `AppLogger.shared.clear()` / `NodeRunner.shared.clearDiagnosticLog()` / `CrashReporter.clearReport()` / `WatchdogSnapshot.shared.reset()` | ✅ 逐一 grep 确认存在：`AppLogger.clear()`（136 行，无参）、`NodeRunner.clearDiagnosticLog()`（92 行）、`CrashReporter.clearReport()`（293 行，static 无参）、`WatchdogSnapshot.reset()`（99 行）——签名全匹配 |

### 1.3 LogCenterView.swift

| # | 检查项 | 结论 |
| --- | --- | --- |
| 1 | `copyToPasteboard()` 返回值改动后调用点 | ✅ grep 全工程唯一调用点 `LogCenterView.swift:50` `if LogExporter.shared.copyToPasteboard() { ... }`，返回值被正确消费；方法带 `@discardableResult`，不产生未使用告警 |
| 2 | 新增 trash 按钮 + 确认 alert | ✅ `@State private var confirmClear = false`；trash 按钮 `Button { confirmClear = true }`；`.alert("清空所有日志？", isPresented: $confirmClear) { ... } message: { ... }` |
| 3 | `.alert` 签名与工程一致性 | ✅ 用 iOS 15 `.alert(_:isPresented:actions:message:)`，与 `SettingsView:181`、的 `.alert("上次异常退出", isPresented:)`（CatFlixApp:54）同款；`Button("取消", role: .cancel)`/`Button("清空", role: .destructive)` 的 `ButtonRole` 为 iOS 15 API |
| 4 | toolbar `ToolbarItem` 内 HStack 三按钮 | ✅ 合法 SwiftUI，无冲突 |
| 5 | iOS16+ API 越界 | ✅ 无 `NavigationStack`/`ContentUnavailableView`/`presentationDetents`/双参 onChange；`.textSelection(.enabled)`、`.foregroundColor` 均 iOS 15 |

### 1.4 WatchdogSnapshot.swift

- `reset()`（99–105 行）：`state = WatchdogState()`（存在）、`FileManager.removeItem(at: stateURL)`（存在）、`Self.atomicWrite(Data(LifecycleState.cleanExit.rawValue.utf8), to: lifecycleURL)` —— `LifecycleState.cleanExit`（第 31 行 case 存在）、`atomicWrite(_:to:)`（115 行）均存在，签名匹配 ✅
- `queue.sync` 内修改 `self.state` 合法（值类型属性）✅

### 1.5 通用检查

| 项 | 结论 |
| --- | --- |
| Optional 解包 | ✅ `try?`、`if let`、`?? []`、`board.string == text` 均规范，无 `String? → String` 强塞 |
| Character/String 混用（历史坑） | ✅ `range(of: separator)` 传 String（第 169 行，注释明确规避 `firstIndex(of: Character)`）；`components(separatedBy: CharacterSet)`、`trimmingCharacters(in:)` 参数正确；无混用 |
| 方法签名改动调用点同步 | ✅ `copyToPasteboard`（1 处）、`clear()`/`reset()`/`clearReport()`（均单调用点）全同步 |
| Codable / init self 顺序 | ✅ 本轮未改动任何 Codable 存储结构或 init，`WatchdogState` 合成 Codable 未受影响 |

---

## 2. 逻辑正确性审查

| 模块 | 检查项 | 结论 |
| --- | --- | --- |
| **桥接** | 可信源优先排序 | ✅ `tier()`：白名单 node=0 / 其他 node=1 / 非 node=2，排序升序；`normalizedNodeKey` 两端归一化，白名单命中可靠 |
| | 完全命中跳出全部批次 | ✅ `base >= 92 → break searchLoop` 跳出最外层批次循环 |
| | 一般命中取最高分 | ✅ `best` 在主任务串行更新，`total > current.score` 时替换，逻辑有效 |
| | 超时 8s | ✅ `NodeCatClient.swift:163` `req.timeoutInterval = 40 → 8`，改动正确；8s × 分批并发 ≪ 原 40s × 32 次串行 |
| | 并发批次取消其余任务 | ⚠️ 方案文档提"首个命中 cancelAll"，实现用 `group.next()` 收齐整批后打分、未调 `group.cancelAll()`；因批内并发、总耗时≈最慢任务（≤8s），**不影响正确性，仅效率次优**，可接受 |
| **复制** | 崩溃堆栈是否保留 | ✅ 崩溃段置顶，头 22_000 字符足以覆盖崩溃报告 + 看门狗快照，限长不丢关键信息 |
| | 失败降级写文件 | ✅ `writeShareFile()` 写 Documents，`UIFileSharingEnabled=true`，用户可从「文件」App 取 |
| | 主线程 + 先清旧值 | ✅ 双保险到位，针对 UIPasteboard 超长覆盖崩溃对症 |
| **清空** | 清所有日志源 | ✅ 运行日志/引擎诊断/崩溃报告/看门狗四处全覆盖（`clearAll`） |
| | 清空后空态 | ❌ **BUG-1（P2）**：`buildText()` 无条件拼看门狗段（LogExporter.swift:30–38），`reset()` 后该段仍为默认非空 → 清空后 `text = buildText()` 非空，日志中心**不显示"暂无日志"空态**。详见第 4 节 |
| | reset 写 cleanExit 防误弹 | ✅ `reset()` 写 `LifecycleState.cleanExit`，避免下次启动误判异常退出（与上轮 BUG-1 部分相关，见遗留风险 R-3） |

---

## 3. 主路径未回归

`git diff --name-only` 确认本轮**仅 5 个文件**变更（LogCenterView / LogExporter / WatchdogSnapshot / NodeCatClient / PlayBridgeService），+ `docs/bridge-and-log-fix.md` 为 untracked 不参与编译。

| 项 | 结果 |
| --- | --- |
| v14 argv `--require` 修复（NodeRunner.swift） | ✅ 未触碰 |
| header 透传（PlayResult→episode.headers→PlayerPresenter→SecureHLSLoader） | ✅ 未触碰 |
| 订阅机制 / Theme 深色 / 导航 | ✅ 未触碰 |
| Bundle ID / 版本 / 显示名（project.yml、Info.plist） | ✅ 未触碰 |
| project.yml `sources: path CatFlix`、resources 三文件 | ✅ 未触碰 |

---

## 4. 源码 Bug

### BUG-1：清空日志后日志中心不显示空态（P2，逻辑/体验）

- **文件/行号**：`LogExporter.swift:30–38`（`buildText` 无条件 append 看门狗段）、`LogExporter.swift:124–129`（`clearAll`）、`LogCenterView.swift:19–20`（空态判断）、`LogCenterView.swift:85`（清空后 `text = buildText()`）
- **问题**：`clearAll()` 正确清空了四类日志源，`WatchdogSnapshot.reset()` 把内存 state 复位为 `WatchdogState()` 默认值。但 `buildText()` 第 30–38 行**无条件**拼接看门狗快照段（"====== 最后现场快照 ======\n阶段：launch\n..."），且 `NodeRunner.diagnosticLog()` 即使删了诊断文件仍拼 "=== 引擎状态 ===" 段。因此清空后 `text = buildText()` **仍为非空字符串**，日志中心第 19 行空态条件（`text.isEmpty || text == "（暂无运行日志）"`）不成立 → 用户点"清空"后仍看到看门狗/引擎状态文本，而非诊断文档 §四要求的"刷新为空态"。
- **影响**：非阻断编译、不影响播放/闪退主路径；属体验瑕疵——用户会觉得"没清干净"。
- **建议修法**（择一）：
  1. 最小改动：`LogCenterView.swift:85` 清空后直接 `text = ""`（立即进入空态），下次 `.onAppear` 再由 `buildText()` 重建看门狗现场；
  2. 或 `buildText()` 空态感知：`reset()` 后设标志，`buildText()` 在看门狗为默认态且无崩溃/运行日志时返回 ""；
  3. 或产品确认：若"保留当前现场快照"是可接受行为，则修改需求描述，不做代码改动。
- **取舍建议**：因涉及"构建一次通过"最高优先级，**此项可不阻断本轮构建**，工程师在下一轮或同批小改中处理即可。

---

## 5. 遗留风险

| # | 风险 | 等级 | 说明 |
| --- | --- | --- | --- |
| R-1 | `MaoSource`/`VideoItem` 非 Sendable 捕获 | 低 | §1.1 #5，当前 Swift 5.9 minimal 模式仅告警；若 CI 加 strict-concurrency + warnings-as-errors 会报错。建议给两 struct 加 `: Sendable`（纯值类型，零成本）彻底清零 |
| R-2 | 真机编译未实测 | 高 | Linux 无 Xcode；本轮编译期逐项闭合、信心高，但 `withTaskGroup` 首次引入，务必 CI 先编译 |
| R-3 | 上轮 BUG-1（`clearReport` 启动后不清除） | 中 | 本轮 `clearAll()` 已在用户主动清空时调用 `clearReport()`，但**"崩溃提示展示后自动清除"仍未实现**，`CatFlixApp.checkAbnormalExit()` 提示后若无 clearReport，仍可能每次启动误弹。属上一轮遗留，请主理人确认是否另行处理 |
| R-4 | 桥接命中/播放真机回归未做 | 中 | 并发搜索与 8s 超时需真机确认命中率与转圈时长；建议真机查运行日志中"桥接命中"耗时 |
| R-5 | 8s 超时可能漏慢源 | 低 | 比 40s 大幅改善；可信源已排前，慢源漏掉可接受 |

---

## 6. 路由判定

```
ROUTE: Engineer
```

**依据**：BUG-1（清空后不显示空态，P2 逻辑瑕疵）需工程师确认/修复。

**但明确建议**：本轮**编译期无确定性错误**，`withTaskGroup` 类型链闭合、`@unchecked Sendable` 满足硬约束，`copyToPasteboard`/`clearAll`/alert/`reset` 全部签名匹配、调用点同步，**历史 4 类编译坑无复现、无 iOS16+ API**。为保"一次过 + 不耽误构建"，**可先将本版发 CI 构建（第 2 轮真机回归），BUG-1 与 R-1（可选）随后并行处理**。积极结论：桥接并发改造、白名单前缀 bug 修复、复制崩溃对症处理、超时优化均到位，主路径零回归。
