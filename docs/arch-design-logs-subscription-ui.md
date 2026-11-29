# CatFlix 增量架构设计：崩溃日志 / 完整订阅地址 / 深色模式 / 导航对称

| 项目 | 内容 |
| --- | --- |
| 文档类型 | 系统架构设计 + 任务分解（增量，聚焦本轮 4 诉求） |
| 架构师 | 高见远（Gao） |
| 上游输入 | `docs/prd-increment-logs-subscription-ui.md`、`docs/play-rootcause-diagnosis.md`、`docs/qa-report-play-fix.md` + 全量源码 |
| 目标平台 | iOS 15.3+ / TrollStore / SwiftUI + XcodeGen + 内嵌 NodeMobile.framework（Node 18.20.4，6.6MB 猫源） |
| 交付边界 | P0：日志能力 + 播放闪退防护｜P1：订阅地址 / 深色 / 导航｜真机验证由用户完成 |
| 硬约束 | 只用系统框架（无 SPM 三方库）；仅 iOS 15 API；不破坏"首页零 Node"与现有 header 透传主路径 |

---

## 0. 执行摘要（先读结论）

| 问题 | 结论 |
| --- | --- |
| **播放闪退是不是 Jetsam？** | **高度可能是，且被一个确定性并发缺陷放大**。`NodeRunner.ensureStarted()` 在 `started=true` 之前释放了锁，并发调用可同时 `dlopen` + `node_start` + `freopen` + `chdir`，产生双份 V8 实例与端口争抢；主触发时机是"点播放 → bridge → 详情 onAppear → detail 调用 → Node 冷启动"，用户感知为"点播放闪退"。 |
| **本版能否根治？** | **不能 100% 根治 Jetsam（SIGKILL 无信号可被捕获），但能把发生概率大幅降低并做到"闪退必留现场"**。根治需改变引擎架构（独立进程/替换 6.6MB Fastify 源），超出本轮范围。本版交付"概率降低组合拳 + 全链路日志兜底"。 |
| **靠什么让用户拿到有效日志？** | 三层：① `AppLogger` 全链路打点（含屏幕/操作上下文）；② `WatchdogSnapshot` 在引擎启动每一阶段原子落盘"最后操作"；③ `CrashReporter` 捕获 NSException/信号/Mach（对 Jetsam 无效，但覆盖其余崩溃）。日志中心一键复制 + 系统分享导出。 |
| **需要主理人拍板** | 见 §10：预热时机与阈值、`--max-old-space-size` 取值、换源需重启 App 的 UX、"根治"降级为"概率降低 + 日志保证"的口径。 |

---

## 1. 实现方案（Implementation Approach）

### 1.1 核心技术难点

| 难点 | 说明 | 应对 |
| --- | --- | --- |
| D1 Jetsam 不可捕获 | 系统杀进程发 SIGKILL，NSException/信号/Mach 均无回调 | 看门狗"最后操作快照"原子落盘 + 启动期异常退出检测 |
| D2 崩溃回调 async-signal-safe | 回调中不得分配内存 / 调 ObjC / 用 Foundation | 预打开文件 fd + `write()` + 预分配静态缓冲 + 仅存地址与模块偏移 |
| D3 Node 冷启动在关键路径 | 6.6MB JS 解析 + Fastify 启动，iOS 15.3 内存峰值高 | 单飞（single-flight）+ 空闲预热（带内存水位守卫）+ 分阶段 checkpoint |
| D4 全局副作用不可回滚 | `freopen`/`chdir`/`setenv` 均改进程全局状态 | 收敛到唯一启动 Task 内、只执行一次、加状态机 |
| D5 换源与已启动引擎 | 替换 `pkg/index.js` 不影响已加载进内存的 Node | `sourceMode` 持久化 + `deployRuntime` 尊重订阅源 + 提示重启生效 |
| D6 深色改造面广 | 视图众多，硬编码浅色点多 | 只在 `AppTheme` 层改动态色（`UIColor` provider），视图基本零改 + 少量描边微调 |

### 1.2 框架/库选型（全部系统能力，不引入三方）

| 能力 | 选型 | 理由 |
| --- | --- | --- |
| 崩溃捕获 | Foundation `NSSetUncaughtExceptionHandler` + Darwin `sigaction`（SIGABRT/SEGV/BUS/FPE/ILL/PIPE）+ Mach `task_set_exception_ports` | 系统原生；无 SPM 依赖，规避 TrollStore 签名复杂度 |
| 异步安全写盘 | `open`/`write`/`close`（POSIX）+ `backtrace()` 原始地址 | 唯一在信号上下文可用的可靠写路径 |
| 运行日志 | 自建 `AppLogger` 单例 + 串行 `DispatchQueue` | 可控轮转/脱敏/上下文，避免 `os_log` 无法导出 |
| MD5 校验 | `CryptoKit.Insecure.MD5`（iOS 13+） | 系统框架，无三方依赖 |
| 日志导出 | `UIActivityViewController`（UIKit 桥接）+ `Documents` 目录文件 | 已开 `UIFileSharingEnabled`，双通道（复制 + 系统分享） |
| 动态配色 | `UIColor { trait in ... }` provider（iOS 13+） | 随 `preferredColorScheme` 自动深浅，视图零改 |
| 构建 | 现有 XcodeGen（`project.yml`）；源码路径 `CatFlix` 递归包含新文件 | 新增 `.swift` 自动纳入，**无需改 project.yml sources** |

### 1.3 架构分层

```
┌───────────────────────────────────────────────────────────┐
│ UI 层    ContentView / DetailView / TmdbDetailView /        │
│          SettingsView / LogCenterView / SubscriptionView    │
├───────────────────────────────────────────────────────────┤
│ 横切层   AppLogger · WatchdogSnapshot · LogRedactor ·       │
│          CrashReporter · LogExporter · AppTheme(动态色)     │
├───────────────────────────────────────────────────────────┤
│ 业务层   NodeRunner(状态机) · NodeCatClient · PlayerPresenter│
│          SecureHLSLoader · SubscriptionManager              │
├───────────────────────────────────────────────────────────┤
│ 基础层   Net(trust-all) · NodeMobile.framework(dlopen) ·    │
│          Documents 沙盒日志/源文件系统                       │
└───────────────────────────────────────────────────────────┘
```

---

## 2. P01 播放闪退根因深度分析（最高优先级）

### 2.1 崩溃触发链还原（关键洞察：冷启动在"进详情"而非"playURL"）

```
TMDB 详情点「播放」→ PlayBridgeService.bridge → dismiss → 0.45s 后 selectedItem
→ ContentView present DetailView → onAppear → load()
→ ApiService.resolvePlayGroups → NodeCatClient.detail → call() → ensureStarted()
→ 【Node 冷启动：V8 解析 6.6MB + Fastify listen】→ Jetsam
```
用户感知为"点播放闪退"，**实际崩溃点在详情页加载触发的 Node 冷启动**。这解释了为何 v12 修好 header 透传后仍闪退——header 链路与崩溃无关。

### 2.2 可疑崩溃点逐项判定

| # | 可疑点 | 判定 | 依据 / 后果 |
| --- | --- | --- | --- |
| S1 | **Node 冷启动内存峰值（Fastify + 6.6MB JS）** | **主因（高置信）** | 与 v11"启动闪退"同根因；无崩溃信号、无日志符合 Jetsam 特征；iOS 15.3 老设备内存水位低 |
| S2 | **`ensureStarted()` 并发重复启动** | **确定性缺陷，放大器（高）** | `lock` 在部署/启动前即释放（NodeRunner.swift:111-113），并发调用可双份 `dlopen`+`node_start`+`freopen`+`chdir`，双 V8 + 端口 19788 争抢 → 内存翻倍 → 触发 Jetsam |
| S3 | **`freopen` 重定向 stdout/stderr** | 中（全局副作用，非直接崩溃） | 进程级不可逆；重复调用会二次重定向；pino 直写 fd 1，与 engine-boot.js 的 `process.stdout.write` 包装双层叠加；应收敛为"仅一次" |
| S4 | **`chdir(nodeHome)` / `setenv(HOME/NODE_PATH)`** | 中低（全局副作用） | 改进程 cwd/HOME，影响相对路径解析与 `NSHomeDirectory()` 语义；日志系统路径必须改用 `NSSearchPathForDirectoriesInDomains` |
| S5 | **`started=true` 提前置位** | 中（状态不一致） | 线程 start 后立即置 true，若 `node_start` 失败/OOM，`started` 永久为真，后续只空转 `waitReady()` 30s → 卡死假象 |
| S6 | **`AVURLAssetHTTPHeaderFieldsKey` 私有 key** | 低 | 传 header 字典可用，但非公开 API；对异常 header 值敏感；建议加类型/键名白名单过滤 |
| S7 | **`SecureHLSLoader` 单例并发可变状态** | 低（QA R-3） | `extraHeaders/referer/ua` 可被新播放 `setHeaders` 与并发 delegate 回调竞态；单会话下影响小 |
| S8 | **UIKit present 时机** | 低（已加固） | `PlayerPresenter` 已有 busy 检测 + 10 次重试，`DetailView` 有 0.45s 延迟；残留 `playerQueue` 为死代码，需清理 |

### 2.3 根因结论

- **主因**：Jetsam（S1），属 SIGKILL，**崩溃捕获器在原理上无法拦截**——这是"拿不到日志"的根本原因。
- **可被修复的确定性放大器**：S2 并发重复启动、S3/S4 全局副作用重复执行、S5 状态机缺陷。这些**很可能在"点播放 → 详情加载 + 用户抢点"的竞态窗口内发生**，是把"启动闪退"推迟为"播放闪退"的具体机制。
- **判定**：本版**无法 100% 根治** Jetsam，但**可以消除 S2/S3/S4/S5 这些真实缺陷 + 降低 S1 峰值 + 把冷启动移出点击关键路径**，从而把闪退概率显著降低，并用看门狗保证"任何剩余崩溃都留下可定位现场"。

### 2.4 本版可落地的防护组合（根治尝试 + 兜底）

| 层 | 措施 | 目标 | 风险/权衡 |
| --- | --- | --- | --- |
| A 消除竞态 | `NodeRunner` 改为状态机 `idle/starting/ready/failed` + 存储 `startTask`，所有调用方 await 同一 Task（single-flight） | 杜绝双份 V8 / 重复 freopen / 端口争抢 | 低；纯内部重构 |
| B 全局副作用收敛 | `dlopen`/`setenv`/`chdir`/`freopen`/`setvbuf` 只在唯一启动路径执行一次；失败时 `started` 复位 | 消除不可逆副作用叠加与卡死 | 低 |
| C 冷启动移出点击路径 | 首页渲染稳定后**延迟空闲预热**（默认 5s，`os_proc_available_memory()` 高于阈值才执行），带完整 checkpoint；点击时若已 ready 则零冷启动 | 把 Jetsam 窗口从"点播放"移到"空闲时刻"，即便被杀也只是回到首页重载 | **与 v11 教训的权衡**：不在 launch 期预热，而在首屏稳定后；阈值需真机调 |
| D 降低峰值 | 保留 engine-boot.js 双层保护；`--max-old-space-size` 取值改为可配置实验项（默认不设，真机 A/B 后决定） | 压低 V8 峰值 | 128MB 曾致 OOM，勿盲目启用 |
| E present 加固 | 清理死代码 `playerQueue`；header 注入加白名单过滤；保留 busy 检测与 0.45s 延迟 | 规避 S6/S8 | 低 |
| F 崩溃必留现场 | `WatchdogSnapshot` 在 deploy/dlopen/node_start/health/play返回/present 各阶段原子写 `phase`；`AppLogger` 全链路打点；`CrashReporter` 兜底其余崩溃 | 满足"闪退→有效日志"闭环 | 低 |
| G 启动异常提示 | 启动读生命周期标记：上次 `active` 且无 `cleanExit` → 弹"上次异常退出，是否导出日志？" | 用户无需知道去哪找日志 | 误报可接受（仅提示） |

**明确口径**：A–E 属"根治尝试"（概率降低），F–G 属"必留日志兜底"。二者组合 = 本版 P01 的完整交付。

---

## 3. 文件列表（相对 `CatFlix/` 仓库根）

| 文件 | 状态 | 归属任务 |
| --- | --- | --- |
| `CatFlix/Logging/AppLogger.swift` | 新增 | T01 |
| `CatFlix/Logging/CrashReporter.swift` | 新增 | T01 |
| `CatFlix/Logging/WatchdogSnapshot.swift` | 新增 | T01 |
| `CatFlix/Logging/LogRedactor.swift` | 新增 | T01 |
| `CatFlix/Logging/LogCenterView.swift` | 新增 | T03 |
| `CatFlix/Logging/LogExporter.swift` | 新增 | T03 |
| `CatFlix/Subscription/SubscriptionManager.swift` | 新增 | T04 |
| `CatFlix/Subscription/SubscriptionView.swift` | 新增 | T04 |
| `CatFlix/CatFlixApp.swift` | 修改 | T01 / T05 |
| `CatFlix/NodeRunner.swift` | 修改 | T02 / T04 |
| `CatFlix/NodeCatClient.swift` | 修改 | T02 |
| `CatFlix/DetailView.swift` | 修改 | T02 |
| `CatFlix/TmdbDetailView.swift` | 修改 | T02 |
| `CatFlix/PlayerPresenter.swift` | 修改 | T02 |
| `CatFlix/SecureHLSLoader.swift` | 修改 | T02 |
| `CatFlix/SettingsView.swift` | 修改 | T03 / T04 / T05 |
| `CatFlix/Theme.swift` | 修改 | T05 |
| `CatFlix/ContentView.swift` | 修改 | T05 |
| `CatFlix/Models.swift` | 修改（可选） | T04 |
| `project.yml` | 核验（无需改） | T01 |
| `CatFlix/Info.plist` | 核验（无需改） | T01 |

---

## 4. 数据结构与接口（Class Diagram）

```mermaid
classDiagram
    class LogLevel {
        <<enumeration>>
        debug
        info
        warn
        error
        fatal
    }
    class LogEntry {
        +Date timestamp
        +LogLevel level
        +String screen
        +String operation
        +String message
        +String rendered() String
    }
    class AppLogger {
        +AppLogger shared
        -DispatchQueue queue
        -URL logURL
        -Int64 maxBytes
        +log(level, message, screen, operation)
        +setScreen(name)
        +setOperation(name)
        +entries() LogEntry[]
        +exportRedacted() String
        -rotateIfNeeded()
    }
    class LogRedactor {
        +redact(text) String
        +maskKeyValue(line) String
    }
    class CrashReport {
        +Date timestamp
        +String kind
        +String reason
        +String backtrace
        +String lastScreen
        +String lastOperation
    }
    class CrashReporter {
        +install()
        +lastReport() CrashReport
        +hasPendingReport() Bool
        +clearReport()
        -signalHandler(code, info, ctx)
        -machHandler(excType, code)
        -writeAsyncSafe(buf, len)
    }
    class WatchdogSnapshot {
        +AppPhase phase
        +String lastOperation
        +String engineState
        +Date updatedAt
        +mark(phase, operation, engineState)
        +snapshot() WatchdogSnapshot
        +setLifecycle(state)
        +wasAbnormalExit() Bool
    }
    class AppPhase {
        <<enumeration>>
        launch
        homeReady
        detailLoad
        engineDeploy
        engineDlopen
        engineNodeStart
        engineHealthWait
        engineReady
        playTapped
        playParsed
        playerPresent
        idle
    }
    class LogExporter {
        +buildText() String
        +writeShareFile() URL
        +presentShare(from)
        +copyToPasteboard()
    }
    class LogCenterView {
        +body
        -entries
        -filterType
        -showShare
    }
    class SubscriptionState {
        +String address
        +Date lastUpdate
        +VerifyStatus status
        +String expectedMD5
        +String actualMD5
        +SourceMode mode
        +String errorMessage
    }
    class VerifyStatus {
        <<enumeration>>
        none
        verifying
        success
        failed
    }
    class SourceMode {
        <<enumeration>>
        builtin
        subscription
    }
    class SubscriptionDescriptor {
        +URL md5URL
        +URL jsURL
        +Kind kind
    }
    class SubscriptionManager {
        +SubscriptionManager shared
        +SubscriptionState state
        +classify(address) SubscriptionDescriptor
        +refresh(address) async
        +verifyAndDeploy(md5, js) async Bool
        +restoreBuiltin()
        +isBuiltin() Bool
        -persist()
    }
    class SubscriptionView {
        +body
        -addressInput
    }
    class NodeRunnerState {
        <<enumeration>>
        idle
        starting
        ready
        failed
    }
    class NodeRunner {
        +NodeRunner shared
        +NodeRunnerState state
        -Task startTask
        +ensureStarted() async Bool
        +prewarmIfIdle() async
        +restart() async Bool
        +replaceSource(data)
        +deployRuntime(sourceMode) Bool
        +diagnosticLog() String
        -waitReady() async Bool
    }
    class NodeCatClient {
        +playURL(site, flag, id) async PlayResult
        +detail(site, id) async
        -call(endpoint, body) async
    }
    class PlayResult {
        +String url
        +String headers
    }
    class PlayerPresenter {
        +present(url, title, headers, onProgress, onClose)
        -presentWhenReady(attempt)
    }
    class SecureHLSLoader {
        +setHeaders(headers, fallbackReferer)
        +rewriteForPlayer(url) URL
    }
    class AppTheme {
        +Color ink
        +Color secondary
        +Color accent
        +LinearGradient pageBackground
        +Color cardFill
    }
    class Palette {
        <<interface>>
        +Color ink
        +Color secondary
        +Color pageBgTop
        +Color accent
    }
    class LightPalette
    class DarkPalette
    class CatFlixApp {
        +body
    }
    class SettingsView {
        +body
    }
    class ContentView {
        +topCapsule
    }

    AppLogger "1" *-- "many" LogEntry
    AppLogger ..> LogRedactor : uses
    CrashReporter --> CrashReport : produces
    CrashReporter ..> WatchdogSnapshot : reads last op
    CrashReporter ..> AppLogger : logs
    WatchdogSnapshot --> AppPhase
    LogExporter --> AppLogger : reads
    LogExporter --> CrashReporter : reads
    LogExporter --> WatchdogSnapshot : reads
    LogExporter ..> LogRedactor : uses
    LogCenterView --> LogExporter
    LogCenterView --> AppLogger
    SubscriptionManager --> SubscriptionState
    SubscriptionManager ..> SubscriptionDescriptor : classifies
    SubscriptionManager ..> NodeRunner : replaceSource / deployRuntime
    SubscriptionView --> SubscriptionManager
    NodeRunner --> NodeRunnerState
    NodeRunner ..> WatchdogSnapshot : mark phase
    NodeRunner ..> AppLogger : log
    NodeCatClient --> PlayResult
    NodeCatClient ..> NodeRunner : ensureStarted
    DetailView ..> NodeCatClient
    DetailView ..> PlayerPresenter
    PlayerPresenter ..> SecureHLSLoader
    Palette <|.. LightPalette
    Palette <|.. DarkPalette
    AppTheme --> Palette : dynamic pick
    CatFlixApp ..> CrashReporter : install
    CatFlixApp ..> WatchdogSnapshot : setLifecycle
    CatFlixApp ..> NodeRunner : prewarmIfIdle
    SettingsView --> LogCenterView
    SettingsView --> SubscriptionView
    ContentView --> AppTheme
```

---

## 5. 调用流程（Sequence Diagrams）

### 5.1 点播放链路：打点 + 单飞 + 冷启动 checkpoint

```mermaid
sequenceDiagram
    participant U as 用户
    participant TD as TmdbDetailView
    participant PB as PlayBridgeService
    participant DV as DetailView
    participant API as ApiService
    participant NC as NodeCatClient
    participant NR as NodeRunner
    participant WD as WatchdogSnapshot
    participant LG as AppLogger
    participant PP as PlayerPresenter
    U->>TD: 点「播放」
    TD->>LG: log(点播放, screen=TMDB详情, 标题)
    TD->>PB: bridge(media)
    PB-->>TD: item + source
    TD->>DV: dismiss + 0.45s 后 present
    DV->>LG: setScreen(猫源详情)
    DV->>API: resolvePlayGroups
    API->>NC: detail(site,id)
    NC->>NR: ensureStarted()
    NR->>NR: 若 starting → await 同一 startTask(单飞)
    NR->>WD: mark(engineDeploy)
    NR->>NR: deployRuntime / dlopen / setenv / chdir / freopen(仅一次)
    NR->>WD: mark(engineNodeStart)
    NR->>NR: node_start(V8 解析 6.6MB + Fastify)
    alt Jetsam（无信号）
        Note over NR,WD: 进程被杀；快照保留最后 phase=engineNodeStart
    else 启动成功
        NR->>WD: mark(engineHealthWait → engineReady)
        NR-->>NC: /health 200
        NC-->>DV: groups
        U->>DV: 点选集
        DV->>NC: playURL
        NC-->>DV: PlayResult(url, headers)
        DV->>LG: log(play 返回, 成功/失败)
        DV->>PP: present(0.45s 后, headers)
        PP->>WD: mark(playerPresent)
        PP-->>U: 出画面
    end
```

### 5.2 崩溃 / 异常退出 → 下次启动提示 → 导出

```mermaid
sequenceDiagram
    participant U as 用户
    participant App as CatFlixApp
    participant WD as WatchdogSnapshot
    participant CR as CrashReporter
    participant LG as AppLogger
    participant LE as LogExporter
    participant LCV as LogCenterView
    Note over App,WD: 上次前台运行未写 cleanExit / 或崩溃回调已落盘
    U->>App: 冷启动
    App->>WD: wasAbnormalExit()
    App->>CR: hasPendingReport()
    WD-->>App: true
    App->>U: 弹窗「上次异常退出，是否导出日志？」
    U->>App: 是 → 打开日志中心
    App->>LCV: present
    LCV->>LE: buildText()
    LE->>LG: entries()
    LE->>CR: lastReport()
    LE->>WD: snapshot()
    LE->>LE: LogRedactor.redact + 时间戳排序
    LE-->>LCV: 脱敏全文（崩溃堆栈高亮）
    U->>LCV: 一键复制 / 系统分享
    LCV->>U: 剪贴板 / UIActivityViewController
    Note over U: 发给主理人；或「文件」App 直接取 Documents 下日志
```

### 5.3 完整订阅地址刷新

```mermaid
sequenceDiagram
    participant U as 用户
    participant SV as SubscriptionView
    participant SM as SubscriptionManager
    participant NET as Net.session
    participant NR as NodeRunner
    participant LG as AppLogger
    U->>SV: 填地址 / 点刷新
    SV->>SM: refresh(address)
    SM->>SM: classify：.md5 / .js / JSON 订阅
    alt .md5 直链
        SM->>NET: GET *.md5 → 32hex expected
        SM->>SM: 推导同目录 index.js URL
        SM->>NET: GET index.js (6.6MB)
        SM->>SM: Insecure.MD5(data) 比对
    else index.js 直链
        SM->>NET: GET index.js
        SM->>SM: 尝试同路径 *.md5；无则标记未校验
    else JSON 订阅
        SM->>NET: GET 订阅内容
        SM->>SM: SourceManager.parseSources → 加入源列表
    end
    alt 校验通过
        SM->>NR: replaceSource(data) + sourceMode=subscription
        SM->>SM: persist(status=success, 时间, MD5)
        SM->>U: 「已更新，重启 App 后生效」
        SM->>LG: log(订阅成功)
    else 校验失败/网络失败
        SM->>SM: persist(status=failed, 中文错误)
        SM->>U: 中文提示；保留内置源兜底
        SM->>LG: log(订阅失败)
    end
```

---

## 6. 关键机制设计

### 6.1 崩溃日志系统

| 组件 | 关键设计 |
| --- | --- |
| `AppLogger` | 单例 + 串行队列；每条 `LogEntry` 含 `timestamp(ISO8601 毫秒)/level/screen/operation/message`；滚动写 `Documents/catflix-runlog.txt`，上限 512KB，超出保留尾部并轮转 `.1`；`exportRedacted()` 输出全文 |
| `CrashReporter` | `install()` 在 `didFinishLaunching` 最早期调用；NSException + 6 类信号 + Mach 异常三路；**信号/Mach 回调只做**：预开 fd → `write()` 固定缓冲（kind/reason/时间戳/lastOperation/backtrace 地址+模块偏移）→ `_exit` 前置标记；堆栈符号化延后（存地址+偏移，开发者用 dSYM 还原） |
| 三路去重 | Mach 异常优先（先落盘并写 pending 标记），信号回调检测 pending 则跳过；NSException 走符号化 `callStackSymbols` 全量写 |
| `WatchdogSnapshot` | 原子写（写临时文件 + `rename`）`Documents/catflix-watchdog.txt`，内容 `{phase, lastOperation, engineState, updatedAt}`；关键节点调用 `mark()`；生命周期 `setLifecycle(active/cleanExit)`；`wasAbnormalExit()` = 上次 active 且无 cleanExit |
| `LogRedactor` | 正则掩码：`apikey`/`token`/`cookie`/`Authorization` 的**值** → `****`（保留键名）；**订阅地址完整保留**（换源排障必需） |
| `LogExporter` | 聚合运行日志 + 崩溃报告 + 看门狗快照 + `NodeRunner.diagnosticLog()`（引擎细节）；按时间排序、脱敏；生成 `Documents/catflix-export-<ts>.txt`；`UIActivityViewController` 分享 + 剪贴板复制双通道 |
| `LogCenterView` | 倒序全文、崩溃段红色高亮、类型标签（崩溃/操作/引擎）、顶部复制/分享、空态"暂无日志"；筛选与搜索为 P2 |
| 与诊断日志关系 | **整合不并存**：`diagnosticLog()` 保留为引擎细节数据源，由日志中心统一聚合展示；设置页「引擎诊断日志」入口保留但改为跳转日志中心并定位引擎段，避免两处查找 |

### 6.2 订阅地址机制

| 环节 | 设计 |
| --- | --- |
| 格式兼容 | ① `.md5` 直链：下载取 32hex 作 expected，推导同目录 `index.js`；② `index.js` 直链：直接下载，尝试同路径 `.md5`，无则标"未校验"；③ JSON 订阅：复用 `SourceManager.parseSources` 加入源列表（与"引擎替换"分属两种语义） |
| 校验 | `Insecure.MD5.hash(data:)` 得本地 hex，与 expected 忽略大小写比对 |
| 部署 | `NodeRunner.replaceSource(data)` 原子写 `pkg/index.js`；`SubscriptionState.mode=subscription` 持久化 |
| **与 deployRuntime 协作（关键）** | 现 `deployRuntime()` 仅按 size 判断覆盖（NodeRunner.swift:254-260），会把订阅源覆盖回内置。改为 `deployRuntime(sourceMode)`：`subscription` 且本地文件存在且有效 → **跳过** bundle 覆盖；`builtin` → 确保 bundle 版本。内置兜底永不删除 |
| 引擎已启动时换源 | 替换文件不影响已加载的 V8；`refresh` 成功后提示"重启 App 生效"；提供 `restoreBuiltin()` 删除订阅标记与文件 → 下次启动回内置 |
| 状态持久化 | `UserDefaults` 存 `SubscriptionState`（地址/更新时间/校验状态/MD5/mode/错误），设置页展示三项状态 |
| 失败兜底 | 任何失败保留内置源，`status=failed` + 中文错误，不破坏现有播放 |

### 6.3 深色自适应（最小侵入）

- 只在 `AppTheme` 层把 `static` 常量/计算属性改为**动态色**：`Color(uiColor: UIColor { trait in trait.userInterfaceStyle == .dark ? dark : light })`；`pageBackground` 用动态色拼渐变。`CatFlixApp.preferredColorScheme` 已由 `appearanceMode` 驱动，动态色自动跟随三档。
- 配色（沿用品牌紫、提亮）：

| 元素 | 浅色 | 深色 |
| --- | --- | --- |
| 页背景 | `#F8F6FC→#FDEDF4→#F5F8FF` | `#0E0E12→#17151B→#1A1820` |
| 卡片 | `secondarySystemBackground 0.82` | `#1F1D24` 不透明 |
| 主文字 ink | `#17151B` | `#F5F3F7` |
| 次文字 secondary | `#77717F` | `#A9A3B2` |
| accent | `#6C5CE7` | `#8B7CF6`（提亮） |

- 少量描边微调：`SoftCard` 的 `Color.white.opacity(0.55)` 与 `PosterCard` 描边改动态（深色降到 0.12）；`topCapsule` 选中态 `Color(uiColor: .systemBackground)` 改 `AppTheme.cardFill`。视图主体零改。

### 6.4 导航对称（保留 5 tab，仅修对称/不换行）

- `ContentView.topCapsule`：内层 5 个 tab 由"等宽 HStack"改为每个按钮 `.frame(maxWidth: .infinity)` + `Text.lineLimit(1).minimumScaleFactor(0.8)` + 缩小 padding（`horizontal: 8`）/字号（`.footnote`）；胶囊本身 `.fixedSize(horizontal: false, vertical: true)` 防竖排。
- 搜索按钮对称：胶囊占中段弹性宽，搜索按钮固定 42×42；左侧加等宽占位（`Color.clear.frame(width:42)`）或品牌小图标，使胶囊视觉居中、搜索左右对称。
- **不改交互**：`tab` 绑定、`selection.showSearch` 触发逻辑保持不变。

### 6.5 稳定性设计原则

1. **信号上下文零分配**：崩溃回调禁用 Foundation/ObjC/malloc/锁，仅 `write()` 到预开 fd。
2. **全局副作用只做一次**：Node 启动相关 `setenv/chdir/freopen` 收敛进唯一 Task，重复调用 await 同一结果。
3. **状态机而非布尔**：`NodeRunner` 用 `idle/starting/ready/failed`，失败可复位，避免 `started` 假真。
4. **原子落盘**：看门狗快照与源替换均"写临时 + rename"，杜绝半写文件。
5. **兜底不破坏主路径**：所有新增打点/防护不得改变 header 透传、播放重试、内置源兜底行为。
6. **iOS 15 兼容**：禁用 `NavigationStack`/`ContentUnavailableView`/`presentationDetents` 等 16+ API。
7. **可观测优先于完美修复**：宁可多打点、多 checkpoint，也不在关键路径引入未经真机验证的激进优化。

---

## 7. 依赖包（Required Packages）

**无新增第三方依赖**（保持 TrollStore 无 SPM、无签名复杂度）。

| 依赖 | 类型 | 用途 |
| --- | --- | --- |
| Foundation / UIKit / SwiftUI | 系统 | 基础、分享面板、UI |
| AVFoundation / AVKit | 系统 | 播放器（沿用，不改） |
| Darwin (`sigaction`, `open/write`, `backtrace`) | 系统 | 信号捕获与 async-safe 写盘 |
| Mach (`task_set_exception_ports`) | 系统 | EXC_BAD_ACCESS 捕获 |
| CryptoKit (`Insecure.MD5`) | 系统 | 订阅源 MD5 校验（iOS 13+） |
| NodeMobile.xcframework | 已内嵌 | Node 引擎（沿用，`link:false` + dlopen） |
| XcodeGen | 构建工具 | `project.yml` 递归包含新 `.swift`，无需改配置 |

---

## 8. 有序任务列表（Task List，按依赖排序）

> 硬约束：≤5 任务；每任务 ≥3 文件；T01 为基础设施（配置 + 入口 + 核心能力地基）。

| 任务 | 名称 | 涉及文件（新增/修改） | 要点 | 依赖 | 优先级 |
| --- | --- | --- | --- | --- | --- |
| **T01** | 日志基础设施 + App 入口接入 | `Logging/AppLogger.swift`(新)、`Logging/CrashReporter.swift`(新)、`Logging/WatchdogSnapshot.swift`(新)、`Logging/LogRedactor.swift`(新)、`CatFlixApp.swift`(改)、`project.yml`(核验)、`Info.plist`(核验) | 单例日志/轮转/脱敏；三路崩溃捕获 async-safe；看门狗快照 + 生命周期标记；`didFinishLaunching` 最早 install；核验递归包含与 UIFileSharing | — | P0 |
| **T02** | 播放防护与全链路打点 | `NodeRunner.swift`(改)、`NodeCatClient.swift`(改)、`DetailView.swift`(改)、`TmdbDetailView.swift`(改)、`PlayerPresenter.swift`(改)、`SecureHLSLoader.swift`(改) | 状态机 + single-flight；全局副作用收敛 + 失败复位；空闲预热 + checkpoint 打点；清理 `playerQueue`、header 白名单；play/解析/present 打点 | T01 | P0 |
| **T03** | 日志中心 UI + 导出链路 | `Logging/LogCenterView.swift`(新)、`Logging/LogExporter.swift`(新)、`SettingsView.swift`(改，加日志中心入口) | 全文/高亮/类型标签；聚合诊断日志；复制 + 系统分享双通道；脱敏；异常退出提示落位 | T01 | P0 |
| **T04** | 完整订阅地址机制 | `Subscription/SubscriptionManager.swift`(新)、`Subscription/SubscriptionView.swift`(新)、`NodeRunner.swift`(改：`deployRuntime(sourceMode)`)、`SettingsView.swift`(改，加订阅入口)、`Models.swift`(改，可选) | 三格式兼容；MD5 校验；`sourceMode` 持久化；`deployRuntime` 尊重订阅源；换源重启提示；内置兜底 | T02, T03 | P1 |
| **T05** | 深色主题 + 导航对称 + 集成联调 | `Theme.swift`(改)、`ContentView.swift`(改)、`SettingsView.swift`(改，外观区微调)、`CatFlixApp.swift`(改，核验动态色) | `AppTheme` 动态色深浅两套；描边/选中态微调；5 tab 等宽不换行 + 搜索对称；分屏回归、编译联调 | T01 | P1 |

### 8.1 任务依赖图

```mermaid
graph TD
    T01[T01 日志基础设施 + 入口] --> T02[T02 播放防护 + 打点]
    T01 --> T03[T03 日志中心 UI + 导出]
    T02 --> T04[T04 订阅地址机制]
    T03 --> T04
    T01 --> T05[T05 深色 + 导航 + 联调]
    T03 -.SettingsView 分区协调.-> T05
```

> 冲突规避：`SettingsView.swift` 被 T03/T04/T05 修改，分别只动"日志入口区 / 订阅入口区 / 外观区"，按 T03→T04→T05 顺序合并；`NodeRunner.swift` 被 T02/T04 修改，T04 基于 T02 的状态机增加 `sourceMode` 参数。

---

## 9. 共享知识（跨文件约定）

- **日志唯一入口**：所有运行日志必须走 `AppLogger.shared.log(...)`，禁止散落 `print`/`NSLog`（NodeRunner 现有 `diag` 保留但内部转发到 AppLogger）。
- **时间戳**：统一 ISO8601 + 毫秒，UTC 存储、本地展示；崩溃/快照/日志三者时间可对齐。
- **路径**：一律用 `NSSearchPathForDirectoriesInDomains(.documentDirectory/.applicationSupportDirectory, ...)`；**禁止用 `NSHomeDirectory()`**（被 `setenv(HOME)` 污染）。
- **日志文件**：`Documents/catflix-runlog.txt`（512KB 轮转）、`catflix-watchdog.txt`、`catflix-crash.txt`、`catflix-export-<ts>.txt`；均受 UIFileSharing 可见。
- **崩溃回调**：只写预开 fd，禁用任何 ObjC/Foundation/分配/锁；存"地址 + 模块名 + 偏移"，符号化在开发者侧用 dSYM 完成。
- **引擎状态**：`NodeRunner.state` 是唯一真相；任何调用方不得直接 `dlopen`/`freopen`/`chdir`；`ensureStarted` 并发必须单飞。
- **换源语义**：替换 `pkg/index.js` 不影响已运行 Node；`sourceMode=subscription` 时 `deployRuntime` 不得用 bundle 覆盖；内置源为不可删除兜底。
- **脱敏规则**：`apikey`/`token`/`cookie`/`Authorization` 值掩码；**订阅地址保留**；导出前统一经 `LogRedactor`。
- **配色约定**：视图只引用 `AppTheme.*`，不新增硬编码浅色；深色描边统一在主题层处理。
- **iOS 15 API**：禁用 16+ API；保持 header 透传、播放重试、内置兜底行为不变。
- **错误文案**：全部中文，面向"折腾 12 版、情绪不佳"的用户，提示要给出下一步动作。

---

## 10. 待明确事项（需主理人拍板）

| # | 事项 | 架构建议 | 影响 |
| --- | --- | --- | --- |
| Q1 | P01 口径：接受"概率降低 + 必留日志"，而非 100% 根治 | 接受；Jetsam 不可捕获是平台限制，彻底根治需独立进程/换源架构（后续版本） | 决定验收措辞 |
| Q2 | 空闲预热开关与阈值 | 首屏稳定后延迟 5s、`os_proc_available_memory()` 高于阈值才预热；默认可关，真机调 | 与 v11 教训权衡的关键 |
| Q3 | `--max-old-space-size` 取值 | 默认不设；真机 A/B 后再试 256MB（128MB 曾致 OOM，勿盲用） | 影响峰值内存 |
| Q4 | Mach 与信号双抓的实现深度 | 第一版 Mach 只落盘 + 去重，不做完整异常端口转发；够用且低风险 | 实现复杂度 |
| Q5 | 换源后"重启 App 生效" UX | 接受提示式重启（进程内无法安全重启 V8）；`restoreBuiltin` 下次启动生效 | 用户体验 |
| Q6 | 异常退出提示误报 | 接受（仅弹窗提示，用户可忽略）；正常退出写 `cleanExit` | 误报容忍度 |
| Q7 | 符号化方案 | 端上存地址+偏移，开发者用 dSYM 还原；日志中心不做端上符号化 | 排障流程 |
| Q8 | QA 真机型号 / iOS 15.3 版本 / 连续播放次数 | 按 PRD §6.6 默认 ≥10 次；至少覆盖 1 台小屏机验证导航 | 验收条件 |
| Q9 | P2 需求（日志筛选/搜索 S 多源/播放器选集） | 本轮不实现，接口预留（LogCenterView.filterType、SubscriptionState.mode 扩展） | 范围控制 |

---

> 附：`docs/sequence-diagram.mermaid`、`docs/class-diagram.mermaid` 为上一增量（TMDB）产物，本轮 Mermaid 图内嵌于本文档，未覆盖旧文件。
