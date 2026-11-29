# QA 回归报告 — NODE_OPTIONS 空格路径崩溃修复（argv --require 注入）

| 项目 | 内容 |
| --- | --- |
| 文档类型 | QA 回归验证（C 指针 argv 构造严格编译期审查 + 逻辑审查 + 配置核验） |
| 测试人 | 严过关（Yan，QA 工程师） |
| 被测改动 | **仅 1 文件**：`CatFlix/NodeRunner.swift`（+21 / -6） |
| 根因 | `NODE_OPTIONS=--require=<含空格路径>` 被 Node 按空格分词截断 → `MODULE_NOT_FOUND` → engine-boot.js 保护 handler 来不及安装 → nodejs-mobile 终止进程（v13 真机铁证，见 `docs/crash-rootcause-space-path.md`） |
| 测试环境 | Linux 沙箱（**无 Swift/XcodeGen/真机**，纯静态审查；本地无 Mac 是前几轮构建失败主因） |
| 测试轮次 | 第 1 轮 |
| **路由判定** | **ROUTE: NoOne**（本轮修复通过；编译期未发现错误） |

> **给主理人的一句话**：本轮修复精准命中真机铁证根因——把 `--require` 从会被按空格分词的 `NODE_OPTIONS` 移到 argv 独立元素。逐行审查 argv 构造的类型链、内存配套、argc 计算**全部正确，未发现编译错误**；且顺带把上一轮 HR-1（`os_proc_available_memory`）彻底移除。**编译一次过信心高。** 真机能否播放仍需 CI 编译 + 用户实测确认。

---

## 1. 编译期正确性审查（最高优先级，逐项）

### 1.1 argv 构造类型链（核心，逐行核对 262–280 行）

| # | 检查项 | 代码 | Swift 类型核对 | 结论 |
| --- | --- | --- | --- | --- |
| 1 | `bootPath` 作用域 | `let bootPath = ...`（244 行）引用于 263–264 行 | 定义与引用同处 `Thread { [weak self] in ... }` 闭包体（209–283 行），`bootPath` 为 `String`，作用域完全覆盖 | ✅ 同一作用域、可见 |
| 2 | `strdup` 返回 / `argBoot` 三元 | `var argBoot: UnsafeMutablePointer<CChar>? = cond ? strdup("--require=\(bootPath)") : nil` | Darwin `strdup(_:) -> UnsafeMutablePointer<CChar>!`（IUO）；显式标注 `UnsafeMutablePointer<CChar>?` 提供上下文类型，IUO 结果与 `nil` 统一为该 Optional | ✅ 类型匹配 |
| 3 | `strdup` 参数 String→C 字符串 | `strdup("node")` / `strdup("--require=\(bootPath)")` / `strdup(self.entryPath)` | String 插值表达式隐式转 `UnsafePointer<CChar>!`；strdup 内部已 malloc 拷贝，临时 buffer 生命周期足够。同文件既有 `setenv("HOME", self.nodeHome, 1)`（235 行，传 String 变量）已编译通过，佐证该转换在本 toolchain 有效 | ✅ |
| 4 | `args` 数组元素 | `[arg0]` / `append(b)` / `append(arg1)` / `append(nil)`，声明为 `[UnsafeMutablePointer<CChar>?]` | `arg0`/`arg1` 为 IUO → 作 Optional 元素；`if let b` 解包后为非 Optional 指针 → 隐式提升为 Optional；`nil` 为合法 Optional 元素。5 处元素类型一致 | ✅ |
| 5 | `withUnsafeMutableBufferPointer` 与函数签名 | `nodeStart(Int32(buf.count - 1), buf.baseAddress)` | `buf` 为 `UnsafeMutableBufferPointer<UnsafeMutablePointer<CChar>?>` → `buf.baseAddress` 为 `UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?`，与 `NodeStartFunc` 第二参数（第 8 行定义）**逐字一致**；`Int32(Int)` 显式构造 | ✅ 完全匹配 |
| 6 | `free` 配套 | `free(arg0); if let b = argBoot { free(b) }; free(arg1)` | 3 块 `strdup` 内存各释放一次；`args` 数组仅持别名指针、未二次 free → 无 double-free、无泄漏；nil 终止元素无需 free；释放在 node_start 返回后，生命周期覆盖调用全程 | ✅ |
| 7 | argc 与 argv 顺序 | boot 存在：`[node, --require=…, entry, nil]` → count=4、argc=3；boot 缺失：`[node, entry, nil]` → count=3、argc=2 | argv[0]=程序名、argv[1]=`--require`、argv[2]=脚本、末尾 NULL；与标准 `node --require=X main.js` 及主理人对照实验一致；`buf.count-1` 正确排除 NULL 终止项 | ✅ |
| 8 | 诊断日志构造 | `for item in args { if let item = item { argvDesc += String(cString: item) } }` | `String(cString:)` 接受 `UnsafePointer<CChar>`，`if let` 跳过 nil；无非可选解包、无越界 | ✅ |

### 1.2 历史 4 类编译坑 + API 边界

| 项 | 结论 |
| --- | --- |
| Character vs String 混用 | ✅ 本轮无 `firstIndex(of:)`/`contains` 等调用，不涉及 |
| String? → String 强塞 | ✅ `if let b = argBoot`、`if let item` 均规范解包，无强塞 |
| Codable / CodingKeys / init self 顺序 | ✅ 本轮改动不触及任何 Codable 类型或 init，无复现 |
| iOS16+ API 越界 | ✅ 无 `NavigationStack`/`ContentUnavailableView`/双参 onChange 等；`unsetenv`/`strdup`/`free`/`String(cString:)`/`setenv` 均 iOS15 可用、Darwin 导入 |
| **上一轮 HR-1 闭环** | ✅ grep 确认 `os_proc_available_memory` 与 `import os` **仅存于第 189 行注释文字**，无任何实际代码引用——上一轮"编译中风险"已消除 |

> 说明：Linux 无 Xcode/Swift，以上为严格静态类型推导；argv 构造属标准 Swift/C 互操作写法，类型链闭合，未发现可导致构建失败的隐患。

---

## 2. 逻辑正确性审查

| 检查项 | 结论 |
| --- | --- |
| `unsetenv("NODE_OPTIONS")` 清残留 | ✅ 环境变量为进程级，App 冷启本为空；`unsetenv` 作为双保险正确，且无条件执行（即使 boot 缺失也清），无副作用 |
| `--require` 作 argv 元素的 CLI 识别 | ✅ 标准 Node CLI 支持 `node --require=<path> script.js`；nodejs-mobile `node_start` 走同一套 `node::Start` 解析（原 `[node, entry, nil]` argv 能启动猫源即为佐证）；argv 元素内空格不会被二次分词，正中根因 |
| engine-boot.js 存在性判断自洽 | ✅ unsetenv 段（246 行）与 argv 构造段（263 行）用**同一个 `bootPath`**，逻辑一致；246 段的 `fileExists` 仅控制 diag 文案、不影响行为；boot 缺失时 argv 退回 `[node, entry, nil]`（argc=2），正确降级、不会因找不到 boot 而崩溃 |
| 部署路径匹配 | ✅ `deployRuntime()`（352–363 行）把 engine-boot.js 拷到 `nodeHome/engine-boot.js`，与 `bootPath`（244 行）拼接结果一致，`fileExists` 判定可靠 |
| 保留项未回归 | ✅ PORT/HOST/HOME/NODE_PATH/NODE_ENV/NODE_NO_WARNINGS（233–238）、freopen/setvbuf（255–259）、chdir（251）、dlopen/dlsym/unsafeBitCast（217–230）、状态机 single-flight（112–175）、deployRuntime（311–383）、订阅 replaceSource/restore（388–407）、prewarmIfIdle（190–197）全部未动 |
| 跨文件未动 | ✅ header 透传、主题、导航、Bundle ID/版本/显示名本轮均未触及 |

---

## 3. 配置核验

| 项 | 结果 |
| --- | --- |
| `git diff --name-only` | ✅ **仅 `CatFlix/NodeRunner.swift`**；`docs/crash-rootcause-space-path.md` 为 untracked 诊断文档，不在 `sources: path CatFlix` 内，**不参与编译** |
| `project.yml` | ✅ `sources: path: CatFlix`（自动含全部 swift）；resources 三文件（index.js / engine-boot.js / sites.json）保留；`PRODUCT_BUNDLE_IDENTIFIER: com.catflix.catflix`、`PRODUCT_NAME: CatFlix` 未变 |
| `Info.plist` | ✅ CFBundleDisplayName / CFBundleShortVersionString / CFBundleVersion / UIFileSharingEnabled 五项键存在且未改（2.0 / 20 / CatFlix / true） |
| engine-boot.js 资源 | ✅ 位于 `CatFlix/nodejs-project/engine-boot.js`，可被 `bundled()` 找到并部署（363 行 diag 佐证） |

---

## 4. 遗留风险

| # | 风险 | 等级 | 说明 |
| --- | --- | --- | --- |
| R-1 | 真机编译未实测 | 高 | Linux 无 Xcode；但本轮改动编译期逐项核对闭合、信心高，务必 CI 先编译 |
| R-2 | 真机 `node_start` 对 `--require` argv 的解析 | 低–中 | 理论上与标准 `node::Start` 一致且主理人对照实验已证明；建议真机启动后查 `node-stdout.log` 是否出现 `node_start 返回 X` 与 boot handler 生效日志，确认 preload 成功 |
| R-3 | 上一轮 BUG-1（`clearReport()` 无调用点） | 中 | 属上一轮报告项，**本轮单文件改动未处理**；会导致偶发"每次启动误弹异常退出提示"。请主理人确认是否已在别处修复或另行安排，避免遗漏（详见 `docs/qa-report-logs-subscription-ui.md`） |
| R-4 | 播放/深色全屏真机回归未做 | 中 | 需 IPA 交付后用户实测 |

---

## 5. 路由判定

```
ROUTE: NoOne
```

**依据**：本轮空格路径崩溃修复（`NODE_OPTIONS` → argv `--require`）编译期类型链完全闭合、`strdup/free` 配套正确、argc/argv 顺序正确、逻辑自洽、保留项与跨文件零回归；并顺带消除上一轮 HR-1。**就本轮修复而言无源码 Bug，可进入 CI 构建（第 2 轮真机回归）。** R-3（上轮 BUG-1）为既有遗留、非本轮引入，已在遗留风险中明确提示，请主理人单独跟进。
