# QA 测试报告 — CatFlix 崩溃日志 / 订阅 / 深色 / 导航（本轮大改）

| 项目 | 内容 |
| --- | --- |
| 文档类型 | QA 严格验证（编译期逐文件审查 + 逻辑审查 + 配置核验） |
| 测试人 | 严过关（Yan，QA 工程师） |
| 被测改动 | 17 文件（8 新增 + 9 修改）：日志系统 6 + 订阅 2 新增；CatFlixApp/NodeRunner/NodeCatClient/DetailView/TmdbDetailView/PlayerPresenter/SecureHLSLoader/SettingsView/Theme/ContentView 修改 |
| 参考文档 | `docs/arch-design-logs-subscription-ui.md`、`docs/prd-increment-logs-subscription-ui.md` |
| 测试环境 | Linux 沙箱（**无 Swift/XcodeGen/真机**，纯静态审查；本地无 Mac 已是前两轮构建失败主因） |
| 测试轮次 | 第 1 轮 |
| **路由判定** | **ROUTE: Engineer**（2 个需处理项：1 个编译高风险待真机确认 + 1 个逻辑 Bug） |

> **给主理人的一句话**：历史 4 类编译坑（Character/String、String?→String、Codable、init self 顺序）本轮**逐文件排查未发现复现**；但发现 **1 个编译高风险点（`os_proc_available_memory` 符号可见性，中风险需 CI 确认）** 与 **1 个确定逻辑 Bug（崩溃报告不清除 → 每次启动都弹异常退出提示）**。建议一并处理后再构建。

---

## 1. 编译期正确性审查（最高优先级，逐文件逐项）

### 1.1 历史 4 类编译坑 — 逐项排查结论

| 历史坑 | 排查范围 | 结论 |
| --- | --- | --- |
| **Character vs String 混用** | 全部 17 文件 `firstIndex(of:)`/`lastIndex(of:)`/`range(of:)`/`contains` | ✅ 未发现传 Character 的地方。新增代码无 `String.firstIndex(Character)` 用法；`hasPrefix("...")`/`contains("...")` 均传 String 字面量 |
| **String? → String 强塞** | `flex()` 返回值、log 参数、AlertMessage.text 等 | ✅ `NodeCatClient.flex` 返回 `String?` 均经 `if let`/`?? ""` 解包；`CrashReporter.signalName` 返回非可选 `StaticString`；所有 `AppLogger.log(message: String)` 传的是字面量或 `String` |
| **Codable 合成 / CodingKeys 不一致** | `LogEntry`、`WatchdogState`、`SubscriptionState`（+ 3 个 enum） | ✅ 三者均**无自定义 CodingKeys**，纯属性合成 Codable，case 与存储属性一一对应；`LogEntry` 有自定义 init 但**所有 let 属性均在该 init 中赋值**（id/timestamp/level/screen/operation/message），不影响合成；`WatchdogState`/`SubscriptionState` 全 `var` 带默认值，合成安全。`LogLevel`/`AppPhase`/`VerifyStatus`/`SourceMode` 均为 `String, Codable`，rawValue 合法 |
| **init 中 self 未初始化完就调实例方法** | 4 个单例 init | ✅ `AppLogger.init`/`WatchdogSnapshot.init`/`SubscriptionManager.init` 均只用 `NSSearchPathForDirectoriesInDomains`/`UserDefaults` 等静态/全局调用；`LogExporter.init()` 空。`static let encoder/decoder` 为静态延迟属性，不在 init 调实例方法 |

### 1.2 新增类型引用闭合性

| 类型 | 定义 | 引用点 | 结论 |
| --- | --- | --- | --- |
| `AppPhase` | WatchdogSnapshot.swift:5 | NodeRunner(6)/DetailView(3)/CatFlixApp(3)/NodeCatClient(3)/PlayerPresenter(1) | ✅ 全 12 case 均存在 |
| `LogLevel` | AppLogger.swift:5 | 全工程 `.info/.warn/.error/.debug` | ✅ |
| `WatchdogState` | WatchdogSnapshot.swift:21 | snapshot() 内部 | ✅ |
| `LifecycleState` | WatchdogSnapshot.swift:29 | CatFlixApp `.active/.cleanExit` | ✅ |
| `SubscriptionState` | SubscriptionManager.swift:19 | SubscriptionView/manager | ✅ |
| `SourceMode` | SubscriptionManager.swift:14 | manager/currentSourceMode/View | ✅ |
| `CrashReport` | CrashReporter.swift:6 | LogExporter.lastReport() | ✅ |
| `PlayResult` | NodeCatClient.swift:5 | DetailView:326/ApiService:97 | ✅ headers 为 `[String:String]`，两处调用类型一致 |
| `Palette`/`LightPalette`/`DarkPalette` | Theme.swift:8-42 | `AppTheme.palette()` 私有 | ✅ 见 1.3 |
| `NodeRunnerState` | NodeRunner.swift:22 | ensureStarted/restart/prewarm | ✅ |
| `VerifyStatus`/`SubscriptionDescriptor`/`SubscriptionError` | SubscriptionManager.swift | refresh/refreshScript/View | ✅ |

### 1.3 Theme.swift 动态配色（重点复核"existential 三元"修复）

```swift
private protocol Palette { var ink: UIColor { get } ... }   // ✅ private protocol
private static func palette(_ trait: UITraitCollection) -> Palette {  // ✅ 返回 existential
    if trait.userInterfaceStyle == .dark { return DarkPalette() }     // ✅ if/else 非三元
    return LightPalette()
}
private static func dynamic(_ pick: @escaping (Palette) -> UIColor) -> Color {
    Color(uiColor: UIColor { trait in pick(palette(trait)) })          // ✅ UIColor provider 闭包
}
static var ink: Color { dynamic { $0.ink } }                          // ✅ 闭包参数类型由签名推断
```

- **existential 三元问题**：工程师已把原来的三元改为 `if/else` 返回 `Palette` existential，规避了"不同类型三元表达式"编译错误 → ✅ 修复到位。
- **protocol existential 作返回类型**：Swift 5.9 默认允许（非 `any` 语法仅警告，非错误；`SWIFT_VERSION: 5.9`）→ ✅。
- **UIColor trait provider**：`UIColor { trait in ... }` 是 iOS 13+ API，`$0.userInterfaceStyle` 合法 → ✅。
- **`Color(uiColor:)`**：iOS 15 API → ✅。
- **`UIColor(hex:)` convenience init**：`self.init(red:...)` 在所有分支后调用 → ✅。
- **覆盖性**：`AppTheme.ink/secondary/accent/cardFill/chipFill/stroke/pageBackground/placeholder/pink/orange/blue/green` 均为动态色；`SoftCard`/`PosterCard` 描边已由硬编码 `Color.white.opacity(0.55)` 改为 `AppTheme.stroke` → ✅ 视图层无遗漏浅色硬编码。

### 1.4 CrashReporter.swift C 互操作签名（逐项核对）

| 用法 | 代码 | Swift 签名核对 | 结论 |
| --- | --- | --- | --- |
| `StaticString.withUTF8Buffer` | `aText(_ s: StaticString)` → `s.withUTF8Buffer { ... }` | StaticString 有 `withUTF8Buffer(_:)`，闭包给 `UnsafeBufferPointer<UInt8>` | ✅ |
| `signalName` 返回 StaticString 传 aText | `aText(signalName(sig))` | 返回 `StaticString` 字面量，参数类型匹配 | ✅ |
| `@convention(c)` 闭包 | `cfxSignalHandler: @convention(c) (Int32)->Void` | 只调全局函数、无捕获 | ✅ |
| `signal(_:_:)` | `signal(sig, cfxSignalHandler)` | Darwin `signal(_:Int32,_:@convention(c)(Int32)->Void)`，返回旧 handler 用 `_ =` 忽略 | ✅ |
| `backtrace(_:_:)` | `backtrace(fb, Int32(kFrameCount))`，fb 为 `UnsafeMutablePointer<UnsafeMutableRawPointer?>?` | Darwin 签名匹配，`if let fb` 解包 | ✅ |
| `UnsafeMutablePointer.allocate/initialize` | `allocate(capacity:)`+`initialize(repeating:0,count:)` | 合法，CChar/UInt8 重复值 | ✅ |
| `NSSetUncaughtExceptionHandler` | 闭包 `{ exception in ... }` | 参数 `NSException`，`.reason`/`.callStackSymbols` 合法 | ✅ |
| `time(nil)` → `UInt64(time(nil))` | `aDec(UInt64(time(nil)))` | `time(nil)->time_t`(Int64 on 64-bit)，`UInt64(...)` 显式构造 | ✅ |
| `UInt64(bitPattern: Int64(...))` | sig/excType/code | 合法 bitPattern 构造 | ✅ |
| `open(path, flags, mode_t(0o644))` | `open($0, O_WRONLY|O_CREAT|O_APPEND, mode_t(0o644))` | Darwin `open(_:UnsafePointer<CChar>,_ :Int32,_ :mode_t)->Int32` | ✅ |
| `rename(_:_:)` 经 withCString | `tmp.path.withCString{src in url.path.withCString{dst in _=rename(src,dst)}}` | 嵌套 withCString 合法 | ✅ |

### 1.5 CatFlixApp.swift（@main App 入口）

- `init()` 中调 `CrashReporter.install()`（静态方法）+ `WatchdogSnapshot.shared.mark(.launch,...)`：SwiftUI App 的 `init` 中调用静态方法/单例合法（不涉及存储属性 self 初始化顺序，因为 `App` 结构体的 `@StateObject` 有默认值）→ ✅
- `.onChange(of: scenePhase) { phase in ... }` **单参闭包**：iOS 15 写法正确（iOS 17 才双参）→ ✅
- `.sheet(isPresented:)`、`.alert(_:isPresented:actions:message:)` 修饰符链：iOS 15 API → ✅
- `@StateObject private var x = X.shared`（sourceManager/library）：SwiftUI App 中合法，工程师保留 → ✅
- `checkAbnormalExit`/`schedulePrewarm` 私有实例方法在 `.onAppear` 中调用 → ✅

### 1.6 方法签名改动后所有调用点同步（grep 全工程确认）

| 方法 | 定义签名 | 调用点 | 结论 |
| --- | --- | --- | --- |
| `AppLogger.shared.log` | `log(_ level,_ message,screen:operation:)` 全默认 | 20 处，全部 `log(.level, "msg", screen:operation:)` | ✅ 逐行核对多行调用参数标签正确 |
| `WatchdogSnapshot.mark` | `mark(_ phase,operation:engineState:)` 全默认 | 18 处 | ✅ |
| `CrashReporter.*` | install/setLastOperation/hasPendingReport/lastReport/clearReport | install(1)/setLastOperation(1)/hasPendingReport(1)/lastReport(1) | ✅ 签名匹配 |
| `NodeRunner.ensureStarted` | `async->Bool` | NodeCatClient:46,144、restart:187、prewarm:207 | ✅ |
| `NodeRunner.prewarmIfIdle` | `async->Void` | CatFlixApp:85 | ✅ |
| `NodeRunner.restart` | `async->Bool` | 定义外无调用（预留） | ✅ 不阻断 |
| `deployRuntime` | 改为无参 `()->Bool`，内部读 UserDefaults | NodeRunner:147（唯一调用） | ✅ 已同步 |
| `replaceSource` | `replaceSource(_ data:)` throws + `replaceSource(with:)` 兼容 | SubscriptionManager:218 用 `replaceSource(data)` | ✅ 两重载均在 |
| `PlayBridgeService.bridge` | 未改本轮 | TmdbDetailView:337 | ✅ |
| `PlayerPresenter.present` | `present(url:title:headers:onProgress:onClose:)` | DetailView:358（带 headers）、PlayerHub×2/Library×1（headers:[:]） | ✅ 未回归 |

### 1.7 iOS 15 API 越界排查

全工程 grep `NavigationStack`/`ContentUnavailableView`/`presentationDetents`/`.task {}`/双参 onChange/`Date.now`/`scrollContentBackground`：
- ✅ 未发现越界。
- `.textSelection(.enabled)`（LogCenterView:32、SubscriptionView:152）为 **iOS 15.0+** API → ✅ 合规（任务书已提示）。
- `.foregroundStyle(.white.opacity(0.92))`（ContentView:60）为 iOS 15 API → ✅。
- `NavigationView`/`Form`/`ToolbarItem` 均 iOS 15 → ✅。

### 1.8 ⚠️ 编译高风险项（需 CI 真机确认，非确定错误）

**HR-1：`os_proc_available_memory()` 符号可见性（NodeRunner.swift:197）**

```swift
#if canImport(os)
import os
#endif
...
#if canImport(os)
let available = os_proc_available_memory()   // ← 高风险
```

- **返回类型**：C 签名 `size_t os_proc_available_memory()`，Swift 将 `size_t` 导入为 `Int`（Apple 官方 StdlibRationales），故 `available`(Int) 与 `threshold = 120*1024*1024`(Int) 比较 `available >= threshold` **类型正确，无 UInt/Int 错误**，`available / (1024*1024)` 亦合法。此项**排除**。
- **符号可见性风险**：有权威案例（StackOverflow 67406682）指出 `import os` 单独**可能**报 `Cannot find 'os_proc_available_memory' in scope`，需桥接头 `#include <os/proc.h>` 或 `import os.proc`；但也有真实 iOS 项目（huggingface deep-charger）用 `import os` 直接调用成功（较新 SDK）。**结论**：取决于 Xcode SDK 版本，属中风险。本工程无桥接头、`import os` 单一导入。
- **建议（消除不确定性）**：改为显式导入 `import os.proc`（若 SDK 支持），或退回 `TaskInfo` 方式（更复杂），或最直接——用编译器可用的 `ProcessInfo` + 移除内存守卫改保守策略。**鉴于前两轮已因编译错误失败 2 次，建议工程师优先消除此不确定性**（例如用 `#if canImport(os) import os` 已不足，补桥接头或改写法）。

> 说明：因 Linux 无 Xcode/Swift，此项**无法本地证伪**；按"宁可多报不可漏报"原则列出，供 CI 构建前决策。

---

## 2. 逻辑正确性审查

| 模块 | 检查项 | 结论 |
| --- | --- | --- |
| **崩溃捕获链路** | `CrashReporter.install()` 在 `CatFlixApp.init()` 最早调用 | ✅ 早于任何 Node/大量分配 |
| | `AppLogger.log` 转发 `CrashReporter.setLastOperation` + `WatchdogSnapshot.recordOperation` | ✅ AppLogger.swift:112-113 |
| | 信号/Mach 回调 async-safe | ⚠️ 主体合规（只 `write()`+静态缓冲+`backtrace` 原始地址）；但 NSException 回调用了 `(exception.reason ?? "").withCString`（Foundation 字符串，非信号上下文，可接受），信号回调 `writeSignalCrash` 未调用 Foundation → ✅ 基本合规 |
| | 三路去重（crashHandled） | ✅ 信号/NSException/Mach 均检查 `crashHandled==0` |
| | **崩溃报告清除** | ❌ **BUG-1**：`clearReport()` 定义但**全工程无调用点**，`hasPendingReport()` 因文件存在恒为 true → 每次启动都弹"异常退出"提示。见 §4 |
| **NodeRunner 状态机** | single-flight 无竞态 | ✅ 锁内切 state + 存 startTask，并发 await 同一 task.value；`startTask` 在 ready/failed 时清空 |
| | performStart checkpoint 打点 | ✅ deploy/dlopen/nodeStart/healthWait/ready 全 mark |
| | 失败复位 | ✅ `fail()` 与 performStart 失败分支均置 `.failed` + 清 startTask |
| | `prewarmIfIdle` 内存守卫 + 不在 launch 期 | ✅ App 延迟 5s 调用；`state==.idle` 且内存阈值判断（受 HR-1 影响） |
| | `deployRuntime` 尊重 sourceMode | ✅ `subscriptionValid` 时跳过 bundle 覆盖，内置源保留 |
| | `restart` | ✅ 非 ready 时复位 idle 再 ensureStarted |
| **订阅机制** | 三格式分类 | ✅ `.md5`/`.js`/JSON 分类正确，`.md5` 用 `dropLast(4)` 推导 jsURL |
| | MD5 比对（Insecure.MD5） | ✅ `Insecure.MD5.hash(data:)` + hex 比对忽略大小写 |
| | `replaceSource` 与 deployRuntime 协作 | ✅ 订阅部署写 modeKey=subscription；deployRuntime 读取跳过覆盖 |
| | 失败兜底 | ✅ catch 写 status=failed + 中文错误，不动 Node 源 |
| | 状态持久化 | ✅ UserDefaults 存 state + mode 独立键 |
| **深色/导航** | 动态色覆盖 | ✅ 见 1.3 |
| | 5 tab 等宽不换行、搜索对称 | ✅ `.frame(maxWidth:.infinity)`+`lineLimit(1)`+`minimumScaleFactor`+左占位对称 |
| **主路径未回归** | header 透传 | ✅ PlayResult.headers→episode.headers→PlayerPresenter(headers:)→SecureHLSLoader/AVURLAsset；`DetailView:306` 用 `episode.headers` 兜底修复了上轮 BUG-1 |
| | 首页零 Node | ✅ 本轮未改 HomeView；预热改在 5s 后 idle 期，非 launch |
| | 内置源兜底 | ✅ restoreBuiltinSource + restoreBuiltin |
| | project.yml link:false | ✅ 未改 |

---

## 3. 配置核验

| 项 | 结果 |
| --- | --- |
| `PRODUCT_BUNDLE_IDENTIFIER` | ✅ `com.catflix.catflix`（未变） |
| `PRODUCT_NAME` | ✅ `CatFlix`（未变，scheme/产物名稳定） |
| `CFBundleDisplayName` | ✅ `CatFlix`（本轮正确） |
| 版本 2.0 / 20 | ✅ 未变 |
| `UIFileSharingEnabled` | ✅ `true`（日志可从文件 App 取） |
| `sources: path CatFlix` | ✅ 递归包含 `Logging/`、`Subscription/` 全部新增 `.swift`，无需手动列 |
| resources 三文件 | ✅ index.js/engine-boot.js/sites.json 未破坏 |

---

## 4. 源码 Bug

### BUG-1：崩溃报告永不清除 → 每次启动都弹"异常退出"提示（P2，逻辑）

- **文件/行号**：`CrashReporter.swift:293-296`（`clearReport` 定义）、`CrashReporter.swift:258-260`（`hasPendingReport`）、`CatFlixApp.swift:71-78`（`checkAbnormalExit`）
- **问题**：`clearReport()` 删除崩溃文件并复位 `crashHandled`，但**全工程无任何调用点**（grep 确认仅定义处）。一旦发生过一次崩溃，`catflix-crash.txt` 永久存在，`hasPendingReport()` 恒返回 true，导致**每一次**冷启动都执行 `checkAbnormalExit()` 弹出"上次异常退出"提示。
  - 更严重：`setLifecycle(.cleanExit)` 只在 scenePhase 进 background 时写，正常杀进程（用户上滑关闭）通常也走 background，但崩溃报告文件本身不会因 cleanExit 被清除 → 提示逻辑与生命周期标记脱节。
  - 违背 PRD L05 验收："正常退出不弹"。
- **影响**：非阻断编译，属体验/正确性瑕疵；用户已折腾 12 版，反复弹错误提示会加剧负面体验。
- **建议修法**：在 `CatFlixApp.checkAbnormalExit()` 判定并**展示提示后**调用 `CrashReporter.clearReport()`（把"已读"语义落地）；或在 `hasPendingReport()` 读取后由调用方清除。注意清除时机应在用户看到提示之后（可放 `showAbnormalAlert=true` 前），避免丢失尚未展示的现场。

---

## 5. 遗留风险

| # | 风险 | 等级 | 说明 |
| --- | --- | --- | --- |
| R-1 | `os_proc_available_memory` 符号可见性 | **编译中风险** | HR-1，需 CI 构建确认；建议工程师主动消除不确定性 |
| R-2 | 真机编译未实测 | 高 | Linux 无 Xcode；前两轮已失败 2 次，务必 CI 先编译 |
| R-3 | 崩溃捕获真机有效性未验证 | 中 | NSException/信号/Mach 回调逻辑合规但需真机触发验证；Jetsam（SIGKILL）原理上不可捕获，靠看门狗快照兜底 |
| R-4 | 深色模式全屏回归未做 | 中 | 静态色已改动态，但需真机 6 类屏幕（首页/详情/设置/日历/搜索/播放器）逐屏确认无浅粉底灰字 |
| R-5 | Mach 异常仅落盘未转发 | 低 | 架构 Q4 已接受（iOS 上 Mach 多转 SIGSEGV/SIGBUS 由信号路覆盖） |
| R-6 | `restart()` 无调用点 | 低 | 预留接口，不阻断 |

---

## 6. 路由判定

```
ROUTE: Engineer
```

**依据**：
1. **HR-1（编译高风险）**：`NodeRunner.swift:197` `os_proc_available_memory()` 符号可见性依赖 SDK，鉴于前两轮构建失败教训，建议工程师改用更稳妥写法或补桥接头，把不确定性清零。
2. **BUG-1（确定逻辑 Bug）**：`CrashReporter.clearReport()` 无调用点，崩溃报告不清除 → 每次启动误弹异常退出提示，违背 PRD L05。

**积极结论**：历史 4 类编译坑本轮逐文件排查**未发现复现**；新增类型引用闭合、签名调用点全同步、Codable 全一致、Theme existential 三元已正确修复、C 互操作签名合规、配置与资源未破坏、header 透传主路径与首页零 Node 未回归。**若无 HR-1/BUG-1，本版编译通过信心较高。** 建议工程师处理完这两项后进入 CI 构建（第 2 轮回归）。
