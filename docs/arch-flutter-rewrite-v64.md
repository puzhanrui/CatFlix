# CatFlix v64 架构设计方案 —— Flutter 完全重写 + 别催了引擎架构移植

| 项 | 内容 |
| --- | --- |
| 文档类型 | 系统架构设计 + 任务分解（纯设计，不含实现代码） |
| 架构师 | 高见远（Gao） |
| 派单人 | 主理人 齐活林 |
| 输入 PRD | `docs/prd-flutter-rewrite-v64.md`（P0 七组 32 条、G1/G2/G3、Q1–Q10） |
| 目标版本 | v64（四项全抄：Flutter + MPV + NodeMobile 引擎 + 每源 Worker 动态端口 + Python 双引擎） |
| 基线工程 | `/root/.codebuddy/artifact/.../CatFlix`（SwiftUI v63，Bundle ID `com.catflix.catflix`） |
| 逆向依据 | `biecui_re/cat_host.js`（97 行原文）、`runner.py`/`main.py`/`spider.py`/`localProxy.py`、`/tmp/biecui_pkg/app/Payload/Runner.app/`（IPA 全解压） |
| 红线 | R1 不内置猫源 / R2 不改源 `index.js` / R3 Bundle ID 保持 / R4 iOS 15.3 兼容 / P0 零丢失 |
| 文档结论一句话 | **Hybrid 必要**：Flutter 负责 UI 与业务编排，原生 Swift 插件保留播放安全链与日志；Node 宿主一字不改真抄 `cat_host.js`；换源用「先启新验活、后 unload 旧」实现可回滚的黑盒隔离；配置中心走源动态端口的 `/website` 或 `/` 透传。 |

---

## 0. 结论摘要（给工程师的 TL;DR）

| 决策 | 结论 | 影响 |
| --- | --- | --- |
| Hybrid 是否必要 | **必要**。Flutter UI + Dart 桥接 + 保留 Swift `CatHLSProxyPlugin` / `CatLogPlugin` / `CatNodeRuntimePlugin` | 保住 P03 header 透传、P04 二次解析、L01 日志，避免为「全抄」牺牲稳定性 |
| 播放器 | **media_kit(MPV 0.36.0) 做默认播放器，Swift HLS 安全链做前置与失败回退** | MPV 满足 P01 字面要求；header/证书/分片鉴权不退化（§2 Q2 详证） |
| Node 宿主 | **`assets/engine/cat_host.js` 一字不改真抄**；App 侧只做外层编排（目录准备、token、`/load`→探活→`/unload`） | 直接根治 G1/G2 的端口争抢与切源不生效 |
| 回滚（Q7） | **抄黑盒隔离，不抄「无回滚」**；用宿主原生 `/load`(新) → 探活 → `/unload`(旧) 实现最小回滚；**不抄 SafeMode、不抄清单对齐** | 坏源切上去有路可退，且不违反「不改 cat_host.js」 |
| 配置中心（Q9） | 配置 UI 由**源 worker 自己在动态端口上提供的 `/website` 或 `/`** 提供；Flutter WebView 直连 `http://127.0.0.1:<reportedPort>/`，路径探测沿用 `/website` → `/`；`/config` 只做站点清单与就绪探针 | C01 配置入口不失效，端口不硬编码 |
| Python 引擎 | **契约/文件首版随包，运行时阶段 C 启用**（Q3 建议，需用户拍板） | 首版聚焦 G1/G2/G3；不阻塞「四项」接口落地 |
| CI | macos-latest + `subosito/flutter-action` 安装 Flutter 3.16.9，`flutter build ipa --no-codesign`，ad-hoc 重签 framework，打 TrollStore IPA | 本地 Linux 编不了 iOS，CI 是唯一 iOS 产物来源 |
| Bundle ID | **保留 `com.catflix.catflix`**，与 Flutter 完全兼容（§2 Q1 论证） | 保留 TrollStore 覆盖安装与用户数据（订阅/缓存/进度） |

---

# Part A：系统设计

## 1. 架构决策

### 1.1 整体策略：四层 Hybrid 架构

```
┌─────────────────────────────────────────────────────────────┐
│  L1 Flutter UI（照行为重写，AOT 无源码可抄）                  │
│  6Tab / 首页双源 / 搜索板 / 匹配页 / 订阅 / 配置 WebView / 日志 │
├─────────────────────────────────────────────────────────────┤
│  L2 Dart 业务编排层（纯 Dart，可单测）                        │
│  SourceManager / NodeHostClient / MatchCollector / Store    │
├──────────────────────────────────┬──────────────────────────┤
│  L3 原生插件层（Swift，Hybrid 保留）                          │
│  CatNodeRuntimePlugin │ CatHLSProxyPlugin │ CatLogPlugin     │
├──────────────────────────────────┴──────────────────────────┤
│  L4 引擎层（真抄别催了）                                      │
│  cat_host.js → 每源 Worker → 源自 listen + 动态端口上报       │
│  Python runner.py/main.py/spider.py/localProxy.py（后置）     │
│  NodeMobile.framework（dlopen 按需加载）                      │
└─────────────────────────────────────────────────────────────┘
```

**决策依据（来自逆向事实，不是推测）：**

1. `cat_host.js` 的设计天然解决 v63 的痛点：v63 固定 `19788/19789`（`NodeRunner.swift:84-86`），换源要停旧进程、等端口释放、起新进程，14s 路径仅 1s 余量；别催了让**源自己 `listen(0)` 报动态端口**（`cat_host.js:21-25`），端口冲突从根上消失，换源变成一次 `/load`。
2. 每源一个 Worker（`cat_host.js:44-49`），`NODE_PATH=dir+'/data'` 隔离各源数据，源头打架（都往 `globalThis` 挂东西）被物理隔离——这正是「黑盒隔离」的可抄内核。
3. UI 无源码可抄：`App.framework/App` 15.19MB 是 AOT 二进制，`flutter_assets` 只有资源/i18n/JS widget，没有 `.dart`。所以 UI 只能**照行为重写**，不假装能复刻源码。
4. 播放链是 v63 用 v12/v17 血泪修好的：`SecureHLSLoader.swift`（自定义 scheme + m3u8 重写）、`HLSProxyServer.swift`（`NWListener` 端口 0 + trust-all 注入 header）、`Net.swift`（trust-all `URLSession`）。MPV 若直接裸用会让 P01/P03/P04 退化（§2 Q2）。

### 1.2 为什么 Hybrid 必要（明确结论：**必要**）

| 理由 | 证据 | 若走纯 Flutter 的后果 |
| --- | --- | --- |
| iOS 15.3 证书链问题只能靠原生 trust-all 会话解决 | `Net.swift:4-7` 注释：iOS 15.3 根证书库旧，系统栈连 2026 年新证书链 TLS 失败；`TrustAllDelegate` 在 `URLSessionDelegate.didReceive` 放行 | Dart `http` 走系统证书校验，Safari/WebView 同理；MPV `tls-verify=no` 只覆盖 MPV 自己的请求，覆盖不了 WebView 配置页与 Dart 网络 |
| HLS 分片鉴权必须改写 m3u8 并走本地代理 | `SecureHLSLoader.swift:223-267`：把分片/AES KEY 改写成 `http://127.0.0.1:<port>/__proxy__?u=...`；`HLSProxyServer.swift:180-224`：代理显式注入完整 header | MPV/FFmpeg 的 `http-header-fields` 对嵌套 m3u8 / 相对分片 / AES KEY 的透传可靠性受源实现影响，不能赌 P0 |
| NodeMobile 必须 `dlopen` 按需加载 | `NodeRunner.swift:5-8, 387-399`：静态链接会在 dyld 阶段强验签名，framework 出问题 App 直接闪退 | Flutter plugin 也绕不开这条 iOS 动态库加载约束，原生侧实现最稳 |
| 日志/崩溃看门狗依赖系统 API | `AppLogger` / `CrashReporter`（NSException/信号/Mach）/ `WatchdogSnapshot` | Dart 拿不到 Mach 异常与系统分享面板的完整能力，L01/L02 会退化 |
| 续播进度需要统一真相源 | v63 `library.updateProgress` 在原生侧 | 两套播放器（MPV + 回退 AVPlayer）必须由同一 Store 记账，纯 Dart 可做，但原生上报更可靠 |

**结论**：首版采用 **Flutter UI + Dart 编排 + 三个 Swift 插件**。这不是「抄不完的妥协」，而是把别催了里 `dart_bridge.framework`、`biecuile_ios.framework` 承担的原生职责，用我们已验证过的 v63 Swift 实现等价补齐。MPV 默认启用，Swift HLS 链是它的**前置供货商**（给 MPV 喂本地 http 地址）和**失败回退**。

### 1.3 NodeMobile 产物：沿用已验证件为主，md5 `5dc72bda` 并行验证

| 候选 | 事实 | 结论 |
| --- | --- | --- |
| 现工程 `Vendor/NodeMobile.xcframework`（md5 `97696392…`，56.7MB，v18.20.4 / SDK 18.2） | `NodeRunner.swift:198-199` 已实测 `worker_threads` 可用；CI 已 `test -f` 校验、ad-hoc 重签流程成熟 | **首版默认沿用**。风险最低，`cat_host.js` 依赖的 `worker_threads` 有实证 |
| 别催了 `NodeMobile.framework`（md5 `5dc72bda…`，54.9MB） | IPA 内存在，但 `node_start` ABI / `worker_threads` 支持未在本工程验证 | 列为**阶段 B 并行验证项**：`nm -gU` 查 `node_start`、跑最小 `/ping` + `/load` 冒烟；通过后再替换，满足 Q6「引擎 md5 一致」的字面要求 |

> 若用户坚持首版必须与别催了 md5 完全一致（Q6 字面解），则需接受「重新验证 ABI + 可能退回 97696392」的风险，标注为**需用户拍板**。架构上两者对 App 的接口相同（都是 `node_start(argc, argv)`），替换只改 `Vendor/` 与 CI 校验值，不动 Dart/Swift 代码。

### 1.4 cat_host.js 真抄策略：一字不改，能力在宿主外层补

抄写边界（红线 R2 只保护**源 `index.js`**，不保护宿主；但为审计清晰，宿主也保持原样）：

- `assets/engine/cat_host.js` ← `biecui_re/cat_host.js`，**逐字节一致**，CI 加 `shasum -a 256` 校验。
- 不往 `cat_host.js` 加 `/config`、不加 generation、不加 SafeMode、不加清单对齐。
- 需要额外能力时，全部在**外层**做：
  - 目录准备（md5 → `<nodeHome>/sources/<id>/index.js` + 可选 `index.config.js`）由 Swift 插件 `deploySource` 完成；
  - token 生成与 argv 传参由 `CatNodeRuntimePlugin` 完成；
  - 回滚由 Dart `SourceManager` 用 `/load`(新) → 探活 → `/unload`(旧) 编排，**不需要改宿主一行**；
  - 日志由 stdout 重定向 + Swift 插件桥接，不改宿主的 `console.error`。
- 注意 `cat_host.js` 的契约硬约束：`index.js` **必须导出 `start()`**（`cat_host.js:31`）；`index.config.js` 可选；worker 通过 `globalThis.catServerFactory(handle)` 建 HTTP server 并在 listening 时 `postMessage({port})`；60s 启动超时；`x-token` 校验；控制端点绑 `127.0.0.1`。

### 1.5 Python 引擎集成方式（首版预留、阶段 C 启用）

- 从 IPA `python.bundle/app/` 真抄 4 个文件：`main.py` / `runner.py` / `base/spider.py` / `base/localProxy.py`，放 `assets/engine/python/`，首版**随包但不启动**。
- 契约首版就在 Dart 侧定义好：`PythonBridge` 发 `{"id","op"}` JSON，op = `ping/call/proxy/port/netProxy/release`（`main.py:59-88`）；`call(method)` 覆盖 `home/homeVideo/category/detail/search/player/live/download/isVideoFormat/manualVideoCheck/getName/getDependence/action`（`runner.py:151-216`）。
- HLS 交接沿用 `runner.py:41-53` 的 `_hls_redirect`：Python 源返回 m3u8 时统一 302 到本工程 `HLSProxyServer` 的 `/hls/index.m3u8?url=&h=`，由 Swift 安全链接管。
- iOS 上 Python 解释器用 `serious_python` 形态嵌入（IPA 实证 `Python.framework` + 几十个 `.framework` 扩展模块），阶段 C 再做体积/Jetsam 真机评估。

---

## 2. Q1–Q10 逐条结论

### 2.1 产品经理点名的三大高风险问题（优先回答）

#### Q2（最大风险）：MPV 替换 KSPlayer 的能力差异 —— **可等价实现，但必须用 Hybrid 保底**

| v63 血泪能力 | MPV 0.36.0 / media_kit 实际能力（已核 IPA 与 pub.dev） | v64 落地方案 | 退化风险 |
| --- | --- | --- | --- |
| **play header 透传**（Referer/Cookie/UA → CDN 403 变 200，v12/v17） | mpv 0.36 二进制含 `http-header-fields` 选项串；media_kit 用 `Media(uri, httpHeaders: Map<String,String>)`，另有 `NativePlayer.setProperty('http-header-fields', ...)`（pub.dev 文档实证） | 双保险：① `Media.httpHeaders` 传猫源 `/play` 返回的完整 header；② Swift `CatHLSProxyPlugin.prepare()` 把 m3u8/分片/AES KEY 改写成 `http://127.0.0.1:<port>/__proxy__?u=...`，代理用 trust-all 会话**显式注入** header（与 `SecureHLSLoader.proxyRequest` 同语义） | **低**。即使 MPV 对某源的嵌套列表不透传，本地代理这条路径已验证 |
| **HLS 分片鉴权 / 相对分片 / AES KEY / 嵌套 m3u8** | FFmpeg/mpv 能处理 HLS，但社区实测有坑：mpv 对 m3u8 发 `Range: bytes=0-` 导致上游 206（本地代理必须接受 200/206）；libcurl 等连接关闭才认 EOF | Swift `HLSProxyServer` 已实现：端口 0 动态、`Connection: close`、Range 转发、嵌套 m3u8 再改写（`HLSProxyServer.swift:180-224`）。MPV 只请求本地 http，不碰远端分片 | **低**。把已知坑收敛在已验证的 Swift 代理里 |
| **trust-all 证书链**（iOS 15.3 根证书库旧） | mpv 有 `tls-verify` 选项，可设 `no`（等价放行）；但 WebView 配置页、Dart 网络仍走系统栈 | 全部对外 HTTPS 由 Swift `Net.session`（`TrustAllDelegate`）承担；MPV 只读 `127.0.0.1` 明文 http，**根本不触发 TLS**；WebView 用原生 trust-all 能力加载配置页 | **低**，且比裸 MPV 更稳 |
| **续播记忆**（P02） | media_kit 有 `player.stream.position` / `player.open(Media, play: false)` + `seek()` | `Store.updateProgress` 统一记账，MPV 与 Swift 回退播放器都上报同一真相源 | 低 |
| **二次解析 / 多线路**（P04） | 属业务逻辑，与播放器无关 | `PlayResolver` 用 Dart 重写，输出线路列表；每条线路经 `prepare()` 再喂 MPV | 低 |

**工程细节（必须写进实现规范）**：
1. `Media.httpHeaders` 只覆盖 MPV 发起的请求；所有 403 高危源强制走 `prepare()` 本地代理路径。
2. Swift 代理对 `Range: bytes=0-` 必须同时接受 200 与 206；每个响应 `Connection: close`，body 发完即 `connection.cancel()`，否则 libcurl 会挂住。
3. MPV 失败（`player.stream.error` 或 5s 无首帧）自动回退 Swift AVPlayer 链路（`openNativeFallback`），并记日志；用户无感。
4. 不依赖 `AVURLAssetHTTPHeaderFieldsKey` 私有键的老路，统一走显式代理注入。

**结论**：MPV **能**等价实现 header/鉴权/证书，但**前提**是保留 Swift HLS 安全链做前置与回退；这直接决定 P01/P03/P04 **不退化**，T05 必须交付。

#### Q7：「无清单对齐、无 SafeMode」是否全盘照抄？—— **抄黑盒隔离，不抄无回滚**

| 别催了行为 | 是否照抄 | 理由 / v64 做法 |
| --- | --- | --- |
| 每源一个 Worker、动态端口、`terminate` 卸载、60s 超时 | **全抄** | 服务 G1/G2，`cat_host.js` 原样 |
| 无清单对齐（不比对 sites.json） | **全抄** | 清单来自 `/config` 动态解析，不做静态对齐，避免 OBS-1「编辑源数量不变不重载」 |
| 无 SafeMode（坏源直接失败） | **不抄** | 完全无回滚会让坏源切上去无路可退，直接伤害 G1 |
| 回滚策略 | **保留最小回滚**，且不动宿主 | `SourceManager.swap()`：`/load`(新 dir) → 拿到 port → 探活 `/config` 且站点 key 集合非空 → 原子切换 `activeId/activePort` → `/unload`(旧)。任一步失败：不切换、`/unload`(新)、旧源继续服务。**这不是 SafeMode，也不是清单对齐**，只是 App 侧路由切换顺序 |
| 旧源保留时长 | 新源验活前旧源一直活着；验活后 100ms 内 unload | 保证「失败时旧源仍可用」（G1 验收项） |

#### Q9：配置中心在 new host 下的路径 —— **由源 worker 提供，WebView 直连动态端口**

关键事实：`cat_host.js` 的 `/load /unload /ping` 是**控制端点**；源 worker 内 `globalThis.catServerFactory` 建的 HTTP server 才是**业务端点**，`/config`（站点清单）、`/website` 或 `/`（配置 UI）、`/spider/{key}/{type}/{method}` 都由**源自己**提供，端口就是 `/load` 返回的动态端口。

| 项 | v64 做法 |
| --- | --- |
| 配置 UI 由谁提供 | **源引擎**（源 worker 的 `/website` 或 `/`），Flutter 侧零配置项、零注入 |
| URL 构造 | `http://127.0.0.1:<reportedPort>` + 探测出的路径；`reportedPort` 唯一来自 `NodeHostClient.load()` 返回值，**绝不硬编码** |
| 路径探测 | 沿用 v63 `SourceConfigView.detectConfigPath()`：依次 GET `/website`、`/`，取 200 + `text/html` + body 含 `<html`/`<!doctype` 的第一个；都不命中回退 `/website` |
| `/config` 的角色 | 只做「站点清单」与「就绪探针」（200 + JSON 合法），**不作为 WebView 页面**（它是 JSON，不是 HTML） |
| 刷新 | WebView key 自增重建，不重复请求 |
| 端口变化 | 换源后 `activePort` 变化 → 配置页 URL 必须重新计算；`SourceManager` 发 `sourceChanged` 事件强制重建 |

### 2.2 其余问题结论

| # | 问题 | 结论 | 说明 |
| --- | --- | --- | --- |
| Q1 | Bundle ID 保留 `com.catflix.catflix`？ | **保留**（非需拍板） | 与 Flutter 完全兼容：Flutter 只是改 `ios/Runner.xcodeproj` 的 `PRODUCT_BUNDLE_IDENTIFIER` 与 `Info.plist` 的 `CFBundleIdentifier`，默认值 `com.example.catFlix` 必须显式覆盖。保留才能 TrollStore 覆盖安装、保留 `Application Support/nodejs`（订阅/脚本缓存/进度）——否则 Y02/Y03/P02 全丢。CI 加断言校验 |
| Q3 | Python 首版要吗？ | **建议首版不上运行时，接口/文件随包预留**；标注「需用户拍板」 | 用户若坚持四项字面含 Python 运行时，则需接受体积（IPA 增约 100MB+）、Jetsam、iOS 15.3 真机启动风险，且首版交付延后一个阶段。本设计按「痛点优先」取建议值 |
| Q4 | iOS 15.3 兼容 | **必须兼容，且不靠本地 Flutter 3.0 验证** | 实锤：别催了 IPA `MinimumOSVersion=15.0`、`media_kit_libs_ios_video 1.0.4` 最低 15.0、`Mpv.framework` 最低 9.0 → 15.3 满足。本地 Linux Flutter 3.0/Dart 2.17 只做静态检查；CI macos-latest 用 Flutter 3.16.9、deployment target 15.0，真机冒烟必测 |
| Q5 | UI 还原度 | **功能等价 + 观感接近** | AOT 无 Dart 源码，像素级不现实；以 PRD P0 逐条验收为准（N01–N04 等） |
| Q6 | NodeMobile 产物 | **首版沿用 md5 `97696392…`（已验证 worker_threads），md5 `5dc72bda…` 阶段 B 并行验证后替换** | 标注「需用户拍板」：若要求首版就 md5 一致，按 §1.3 接受验证风险 |
| Q8 | 内置兜底源？ | **首版不内置** | 断网/未配置给友好空态 + 引导填订阅；不改源 `index.js`、不内置任何猫源，`sites.json` 仅作历史兼容参考不加载 |
| Q10 | 指标口径 | **采用 PRD §1.1 建议值**，真机基线化后固化 | G1 ≥20 次切源成功率 ≥99%、≤2s 生效；G2 一致率 100%；G3 命中源数 ≥30、每源保底 ≥1、404 不刷屏 |

---

## 3. 分阶段路线图（每阶段都能出可安装 IPA）

| 阶段 | 版本 | 交付内容 | 真抄 vs 重写 | 可安装 IPA | 痛点状态 |
| --- | --- | --- | --- | --- | --- |
| **A. 地基与痛点根除** | v64a | Flutter 骨架 + 三 Swift 插件；`cat_host.js` 真抄；Node 动态端口；6Tab/首页/搜索/订阅/配置/日志；MPV 默认 + Swift 回退 | 引擎层**真抄**（cat_host.js、引擎 JS）；UI 层**照行为重写**；播放层**保留 Swift 源码** | ✅ CI 产出 | **G1/G2/G3 首次全消**：换源不再失败、菜单跟随、命中 ≥30 且 404 不刷屏 |
| **B. 引擎对齐与加固** | v64b | Python 引擎/NodeMobile md5 5dc72bda 验证与替换；MPV 真机 A/B 调优；切源 99% 压测；UI 精修 | 引擎层**真抄**（Python 4 文件、NodeMobile 二进制）；播放配置调优 | ✅ | 稳定性加固，G1 达标固化 |
| **C. 双引擎与增强** | v64c | Python 运行时启用（需 Q3 拍板）；追剧日历/TMDB 富信息/外观三档等 P2 项 | Python 引擎**真抄**；Dart 桥接照契约实现 | ✅ | 全量「四项」字面完成 |

**首版（v64a）范围硬约束**：
- 必须交付：T01 + T02 + T03 + T04 + T05（§7 五个任务全部），因为 P0 零丢失与播放不退化是同批验收。
- 必须不交付：Python 运行时启动、内置兜底源、追剧日历、像素级 UI 复刻。
- 每阶段结束 CI 必须产出 TrollStore 可装 IPA（`flutter build ipa --no-codesign` + ad-hoc 重签），并安装到 iOS 15.3 真机跑 G1/G2/G3 冒烟。

---

## 4. 完整文件清单（相对路径 + 职责）

### 4.1 Flutter 主工程（新建）

| 路径 | 职责 |
| --- | --- |
| `pubspec.yaml` | 依赖声明（§8.1）、Flutter assets 声明（含 engine/cat_host.js、python/*.py） |
| `analysis_options.yaml` | Dart 静态检查规则 |
| `lib/main.dart` | `main()`：WidgetsFlutterBinding、`MediaKit.ensureInitialized()`、插件初始化 |
| `lib/app.dart` | `MaterialApp` 根、主题/路由、`SelectionManager` 注入 |
| `lib/core/channels/cat_bridge.dart` | MethodChannel/EventChannel 单例封装（协议见 §5.2） |
| `lib/core/channels/native_play_channel.dart` | `prepare()` / `openNativeFallback()` / 进度上报 |
| `lib/core/models/site.dart` | `Site`（key/name/api/searchable/type） |
| `lib/core/models/video_item.dart` | `VideoItem`（id/title/pic/remarks/siteKey/categoryPrefix） |
| `lib/core/models/play_result.dart` | `PlayResult`（url/headers/flag/line） |
| `lib/core/models/search_entry.dart` | `SearchEntry`（siteKey/items/error/elapsed） |
| `lib/core/config/app_config.dart` | 控制端口、token 路径、超时常量、deps |
| `lib/core/logging/app_logger.dart` | 日志 façade → `CatLogPlugin` |
| `lib/engine/node_host_client.dart` | `/ping` `/load` `/unload` 客户端 + 动态端口发现 |
| `lib/engine/source_manager.dart` | 换源编排、最小回滚、`activeId/activePort` 真相源、`generation` 本地计数 |
| `lib/engine/source_probe.dart` | `/config` 就绪判定 + `/website`→`/` 配置路径探测（照 v63 行为） |
| `lib/engine/python_bridge.dart` | `dart_bridge` JSON 协议预留（op: call/proxy/port/netProxy/release） |
| `lib/engine/node_runtime_plugin.dart` | Dart 侧 `CatNodeRuntimePlugin` 包装（start/deploySource/log） |
| `lib/data/store.dart` | 全局状态：当前源、站点清单、续播进度、选中 Tab |
| `lib/data/subscription_manager.dart` | 多订阅增删/切换/重命名（Y01/Y04） |
| `lib/data/subscription_script_cache.dart` | md5 命名缓存、120MB 淘汰、校验后落盘（Y02/Y03） |
| `lib/data/cache_store.dart` | 首页快照/搜索结果缓存（H06） |
| `lib/data/match_collector.dart` | 搜索 fan-out 收集、软降权、`fallbackByKey` 保底（S01/S03） |
| `lib/api/node_cat_client.dart` | `POST /spider/{key}/{type}/{method}` + `GET /config`（N01–S08 的数据入口） |
| `lib/api/tmdb_service.dart` | TMDB 首页/详情数据源（H01/H03） |
| `lib/api/douban_service.dart` | 豆瓣首页数据源（H01/H02） |
| `lib/player/play_resolver.dart` | 多线路/二次解析（P04） |
| `lib/player/media_kit_controller.dart` | MPV `Player`/`VideoController`、`Media.httpHeaders`、进度流 |
| `lib/player/native_hls_safety.dart` | MPV 失败 → Swift 回退策略与 watchdog |
| `lib/ui/shell/main_shell.dart` | 6 Tab 平铺悬浮胶囊（N01–N04） |
| `lib/ui/home/home_page.dart` | 首页双数据源 + 双下拉 + 四栏目（H01–H06） |
| `lib/ui/home/home_model.dart` | 首页状态机（骨架/缓存/失败保留旧数据） |
| `lib/ui/home/carousel.dart` | hero 轮播（H04） |
| `lib/ui/search/search_page.dart` | 搜索输入、代次保护 `searchSerial`（S08） |
| `lib/ui/search/search_board.dart` | 两段进度文案（S02）、双列网格 |
| `lib/ui/search/source_category_rail.dart` | 左侧站点分类栏 + 角标前缀（S04/S05） |
| `lib/ui/match/match_resources_page.dart` | 匹配资源列表页（P05） |
| `lib/ui/match/match_group.dart` | 来源分组 chip / 空态 |
| `lib/ui/subscribe/sources_page.dart` | 源列表管理（Y01–Y05） |
| `lib/ui/subscribe/subscription_page.dart` | 订阅地址编辑/三模式添加 |
| `lib/ui/config/config_page.dart` | WebView 透传 + 路径探测 + 刷新（C01） |
| `lib/ui/player/player_page.dart` | 播放页壳（MPV View + 原生回退 View） |
| `lib/ui/log/log_center_page.dart` | 日志面板/复制/分享/脱敏（L01/L02） |
| `lib/widgets/empty_state.dart` | 友好空态（Q8） |
| `lib/widgets/theme.dart` | 深浅主题（Q5） |
| `assets/engine/cat_host.js` | **真抄** `biecui_re/cat_host.js`，逐字节一致，CI 校验 md5 |
| `assets/engine/engine-boot.js` | 保留 v63 stdout 限流/探针垫片（可选 `--require` 注入） |
| `assets/engine/python/main.py` / `runner.py` / `base/spider.py` / `base/localProxy.py` | **真抄** IPA `python.bundle/app/`，阶段 C 启用 |
| `assets/i18n/*.json` | 文案（照别催了资源组织，内容按 P0 中文） |

### 4.2 iOS Runner 工程（在 `ios/` 下，Swift Hybrid）

| 路径 | 职责 |
| --- | --- |
| `ios/Runner/AppDelegate.swift` | Flutter 引擎初始化 + 注册三个插件 |
| `ios/Runner/Info.plist` | `CFBundleIdentifier=com.catflix.catflix`、`MinimumOSVersion=15.0`、`NSAllowsArbitraryLoads`、文件共享 |
| `ios/Runner.xcodeproj/project.pbxproj` | `PRODUCT_BUNDLE_IDENTIFIER`、`IPHONEOS_DEPLOYMENT_TARGET=15.0`、framework embed/link 规则 |
| `ios/Podfile` | platform :ios, '15.0'；media_kit/webview/sqflite pods |
| `ios/Runner/Plugins/CatNodeRuntimePlugin.swift` | `dlopen` NodeMobile → `node_start(argc,argv)`；argv = `["node", cat_host.js path, controlPort, token, tmpDir]`；stdout 重定向与诊断日志 |
| `ios/Runner/Plugins/CatHLSProxyPlugin.swift` | 移植 `SecureHLSLoader.swift` + `HLSProxyServer.swift` + `Net.swift`（trust-all），提供 `prepare(url,headers)` |
| `ios/Runner/Plugins/CatLogPlugin.swift` | 移植 `AppLogger`/`CrashReporter`/`LogExporter`/`LogRedactor`/`WatchdogSnapshot` |
| `ios/Runner/Plugins/CatConfigWebViewPlugin.swift` | 原生 WebView 承载配置页（trust-all、target=_blank 处理） |
| `Vendor/NodeMobile.xcframework/…` | 沿用 md5 `97696392…`（阶段 B 验证替换 `5dc72bda…`） |

> 说明：v63 的 `CatFlix/*.swift` 源文件**保留在仓库**（`legacy/swiftui/` 归档，不参与 Flutter 构建），作为播放/日志/桥接的移植参考与回退依据；不删除、不修改其内容。

### 4.3 CI / 构建

| 路径 | 职责 |
| --- | --- |
| `.github/workflows/build-ipa-flutter.yml` | 新 workflow：macos-latest → 装 Flutter 3.16.9 → `flutter pub get` → `pod install` → `flutter build ipa --no-codesign` → ad-hoc 重签 frameworks → zip Payload → 上传 artifact/release |
| `.github/workflows/build-ipa.yml` | 旧 workflow 保留（v63 可回溯），v64 起不再触发 |
| `build-local.sh` | 保留；新增 `build-flutter-local.sh` 仅做 Linux 侧 `flutter analyze` / `dart test`（不编 iOS） |
| `docs/arch-flutter-rewrite-v64.md` | 本文档 |
| `docs/class-diagram-v64.mermaid` / `docs/sequence-diagram-v64.mermaid` | 图源抽取 |

---

## 5. 数据结构与接口

### 5.1 类图（Mermaid classDiagram）

```mermaid
classDiagram
    class NodeHostClient {
        -String controlBaseURL
        -String token
        -Map~String,WorkerHandle~ workers
        -int timeoutSec
        +start(controlPort, token, tmpDir) Future~bool~
        +ping() Future~bool~
        +load(id, dir) Future~int~
        +unload(id) Future~bool~
        +discoverPort(id) Future~int~
    }
    class WorkerHandle {
        +String id
        +int port
        +String dir
        +DateTime startedAt
        +bool alive
    }
    class SourceManager {
        -NodeHostClient host
        -WorkerHandle active
        -String activeId
        -int activePort
        -int generation
        +swap(id, dir) Future~SwapResult~
        +rollback() Future~bool~
        +sites() Future~List~Site~~
        +onSourceChanged() Stream~SourceSnapshot~
    }
    class SwapResult {
        +bool ok
        +String oldId
        +String newId
        +int newPort
        +String error
    }
    class SourceProbe {
        +String configPath
        +configReady(port) Future~bool~
        +detectConfigPath(port) Future~String~
        +isValidJSON(data) bool
    }
    class PythonBridge {
        -int bridgePort
        +call(op, payload) Future~dynamic~
        +proxy(params) Future~ProxyResult~
        +release(key) Future~void~
    }
    class NodeCatClient {
        -SourceManager manager
        +fetchAllSites() Future~List~Site~~
        +search(site, kw) Future~List~VideoItem~~
        +detail(site, id) Future~VodDetail~
        +play(site, flag, id) Future~PlayResult~
        +post(api, method, body, timeout) Future~dynamic~
    }
    class MatchCollector {
        -int serial
        -Map~String,List~VideoItem~~ buckets
        +fanOut(List~Site~ sites, String kw) Stream~SearchProgress~
        +apply(siteKey, items, error) void
        +softRank() List~SearchEntry~
        +fallbackByKey() void
    }
    class Store {
        -List~Site~ sites
        -Map~String,Double~ progress
        -String selectedTab
        +updateProgress(key, value) void
        +setSites(List~Site~) void
    }
    class CatBridge {
        -MethodChannel engineChannel
        -MethodChannel playChannel
        -EventChannel engineEvents
        +engineStart(port, token, tmpDir) Future~bool~
        +deploySource(id, bytes, configBytes) Future~String~
        +prepare(url, headers) Future~PreparedPlay~
        +openNativeFallback(url, headers, pos) Future~bool~
        +log(level, msg) Future~void~
    }
    class CatNodeRuntimePlugin {
        +dlopen() Bool
        +nodeStart(argv) Int32
        +deploySource(id, bytes) String
        +diagnosticLog() String
    }
    class CatHLSProxyPlugin {
        +prepare(url, headers) PreparedPlay
        +proxyURL(real) URL
        +rewritePlaylist(data, base) Data
        +setHeaders(headers) void
    }
    class CatLogPlugin {
        +log(level, msg, screen, op) void
        +crashSnapshot() String
        +export() String
    }
    class MediaKitController {
        -Player player
        -VideoController controller
        +open(PreparedPlay) Future~void~
        +position() Stream~Duration~
        +onError() Stream~String~
        +seek(Duration) Future~void~
    }

    SourceManager --> NodeHostClient : /load /unload /ping
    SourceManager --> SourceProbe : 验活 + 路径探测
    NodeHostClient "1" o-- "*" WorkerHandle : 持有
    SourceManager ..> SwapResult : 产出
    NodeCatClient --> SourceManager : 动态端口
    NodeCatClient --> CatBridge : Dart→原生
    MatchCollector --> NodeCatClient : fan-out
    MatchCollector --> Store : 进度回写
    PythonBridge ..> NodeCatClient : 契约预留
    CatBridge --> CatNodeRuntimePlugin : MethodChannel
    CatBridge --> CatHLSProxyPlugin : MethodChannel
    CatBridge --> CatLogPlugin : MethodChannel
    MediaKitController --> CatHLSProxyPlugin : prepare() 本地 http
    MediaKitController --> CatBridge : fallback
```

### 5.2 Dart ↔ 原生 MethodChannel 协议

Channel 前缀统一 `com.catflix.catflix/`（Bundle ID 命名空间）。

| Channel | 方法 | Dart 入参 | 原生返回 | 说明 |
| --- | --- | --- | --- | --- |
| `engine` | `start` | `{controlPort:int, token:String, tmpDir:String, hostJsPath:String}` | `bool`（`node_start` 是否已调起） | 只调一次；原生内部 `dlopen` + single-flight |
| `engine` | `deploySource` | `{id:String, bytes:Uint8List, configBytes:Uint8List?}` | `String dirPath` | 写到 `<tmpDir>/sources/<id>/index.js`，**不改字节**；可选 `index.config.js` |
| `engine` | `deleteSourceDir` | `{id:String}` | `bool` | unload 后清理 |
| `engine` | `diagnosticLog` | `{}` | `String` | 聚合 stdout / 引擎状态（L02） |
| `engineEvents` | EventChannel | — | `{type:'stdout'|'status', text, ts}` | 引擎日志流 |
| `play` | `prepare` | `{url:String, headers:Map<String,String>}` | `{url:String, headers:Map, proxied:bool}` | 返回本地 http 代理地址（MPV 直接可用） |
| `play` | `openNativeFallback` | `{url, headers, positionSec}` | `bool` | MPV 失败回退 AVPlayer |
| `play` | `setPlaybackHeaders` | `{headers:Map}` | `bool` | 更新代理 header 快照 |
| `log` | `log` / `crashSnapshot` / `export` | `{level,screen,operation,message}` | `bool` / `String` / `String` | L01/L02，敏感值 Dart 侧先脱敏 |

### 5.3 Dart ↔ cat_host.js HTTP 协议（复用，一字不改）

| 端点 | 方法 | 请求 | 响应 | 备注 |
| --- | --- | --- | --- | --- |
| `/ping` | GET | header `x-token: <token>` | `200 {"ok":true,"node":"v18.20.4"}`；`403 {"error":"forbidden"}` | 唯一宿主存活探针 |
| `/load` | POST | `{"id":"<md5>","dir":"<abs path>"}` + `x-token` | `200 {"port":<动态端口>}`；`500 {"error":...}`；60s 超时 | 新 Worker；源 `start(config)` 必须导出；worker listening 后 `postMessage({port})` |
| `/unload` | POST | `{"id":"<md5>"}` + `x-token` | `200 {"ok":true}` | `worker.terminate()`，无残留 |

**源业务端点（动态端口，由源 worker 提供，非宿主）**：

| 端点 | 方法 | 用途 |
| --- | --- | --- |
| `GET /config` | GET | 站点清单 `video.sites[]` + 就绪探针（200 + 合法 JSON） |
| `POST /spider/{key}/{type}/{method}` | POST | `home/category/detail/search/play`，method 与 v63 `NodeCatClient` 一致 |
| `GET /website` 或 `GET /` | GET | 配置中心 HTML（C01 WebView 目标） |

### 5.4 动态端口发现流程（单一真相源）

1. `CatNodeRuntimePlugin.start(controlPort, token, tmpDir)` → `dlopen` → `node_start(["node", hostJsPath, controlPort, token, tmpDir])`。
2. `NodeHostClient.ping()` 轮询宿主 `/ping`（1s 间隔，总 10s）。
3. `deploySource(id, bytes)` 写 `<tmpDir>/sources/<id>/index.js`（+可选 `index.config.js`）。
4. `NodeHostClient.load(id, dir)` → 宿主起 Worker → 源 `catServerFactory.listen()` → `postMessage({port})` → 宿主返回 `{port}`。
5. `SourceProbe.configReady(port)` 探活 `http://127.0.0.1:<port>/config`。
6. `SourceManager.activePort = port`，发 `sourceChanged`；UI 的搜索/配置/首页源数据全部读 `activePort`，**任何模块不得缓存旧端口**。
7. 换源时重复 3–6，最后 `unload(oldId)`；失败时 `unload(newId)`，保留 `activePort` 原值。

---

## 6. 程序调用流程（Mermaid 时序图）

### 6.1 (a) 冷启动：加载源 + 动态端口上报

```mermaid
sequenceDiagram
    participant U as 用户/App
    participant D as Dart SourceManager
    participant B as CatBridge(MethodChannel)
    participant P as Swift CatNodeRuntimePlugin
    participant H as cat_host.js(控制端点)
    participant W as 源 Worker
    participant UI as Flutter UI

    U->>D: 冷启动（首屏零 Node, H05）
    D->>B: engineStart(controlPort, token, tmpDir)
    B->>P: start()
    P->>P: dlopen NodeMobile + node_start(argv)
    P-->>B: true
    loop 每 1s，总 10s
        D->>H: GET /ping (x-token)
        H-->>D: 200 {"ok":true}
    end
    Note over D: 用户配置 md5 源后（或从缓存恢复）
    D->>B: deploySource(md5, bytes, configBytes)
    B->>P: 写 sources/<md5>/index.js（原样）
    P-->>B: dirPath
    D->>H: POST /load {"id":md5,"dir":dirPath}
    H->>W: new Worker({workerData:{dir}, env:{NODE_PATH:dir/data}})
    W->>W: require(index.config.js) + require(index.js).start(config)
    W->>W: globalThis.catServerFactory(handle) → server.listen(0)
    W-->>H: postMessage({port: 动态端口})
    H-->>D: 200 {"port": 动态端口}
    D->>W: GET http://127.0.0.1:<port>/config
    W-->>D: 200 JSON {sites:[...]}
    D->>D: activeId=md5, activePort=port, generation++
    D-->>UI: sourceChanged(sites, port)
    UI->>UI: 渲染首页/分类/搜索池（G2 菜单跟随）
```

### 6.2 (b) 换源：worker terminate → 新 worker → 动态端口 → 菜单刷新（含最小回滚）

```mermaid
sequenceDiagram
    participant U as 用户
    participant D as SourceManager
    participant B as CatBridge
    participant H as cat_host.js
    participant OLD as 旧 Worker
    participant NEW as 新 Worker
    participant UI as Flutter UI

    U->>D: 选择新 md5 源
    D->>B: deploySource(newMd5, bytes)
    B-->>D: newDir
    D->>H: POST /load {"id":newMd5,"dir":newDir}
    H->>NEW: new Worker（旧 Worker 仍在服务）
    NEW-->>H: postMessage({port: newPort})
    H-->>D: 200 {"port": newPort}
    D->>NEW: GET /config @ newPort（验活：200+JSON+站点非空）
    alt 验活成功
        D->>D: 原子切换 activeId=newMd5, activePort=newPort
        D->>H: POST /unload {"id":oldMd5}
        H->>OLD: worker.terminate()
        H-->>D: 200 {"ok":true}
        D-->>UI: sourceChanged(新站点 key 集合)
        UI->>UI: 源下拉/分类栏/配置入口当场刷新（G1/G2）
    else 验活失败 / 超时(60s)
        D->>H: POST /unload {"id":newMd5}
        H->>NEW: worker.terminate()
        D->>D: activeId/activePort 保持不变（旧源可用）
        D-->>UI: toast「换源失败，已保持当前源」
        Note over D: 无 SafeMode、无清单对齐；仅 App 侧顺序回滚
    end
```

### 6.3 (c) 搜索 fan-out + 逐源进度回传

```mermaid
sequenceDiagram
    participant U as 用户
    participant S as SearchPage
    participant M as MatchCollector
    participant C as NodeCatClient
    participant G as 源 Worker(多源)
    participant UI as SearchBoard

    U->>S: 输入关键词 kw
    S->>S: searchSerial++（代次保护 S08）
    S->>M: fanOut(sites, kw, serial)
    M->>C: fetchAllSites() → 过滤 searchable=0 / 配置站 / 冷却源（S06）
    C-->>M: List~Site~（全量 node 源兜底）
    loop 每个 site 独立 Task，单源 12s（S07）
        M->>C: search(site, kw)
        C->>G: POST /spider/{key}/{type}/search @ activePort
        G-->>C: {list:[...]} 或 404/超时
        C-->>M: SearchEntry(siteKey, items, error)
        M->>M: searchedSiteCount++；软降权全展示；fallbackByKey 保底 1 条（S03）
        M-->>UI: SearchProgress(searched=X, total=Y, found=N)
        UI->>UI: 「已匹配 X / Y 个源 · 已找到 N 条」（S02 实时刷新）
    end
    M-->>UI: 完成「已搜完 Y 个源 · 共 N 条结果」
    Note over M: 404/失效源只弃该源、不刷满屏错误（G3）
    Note over S: 迟到回调 serial != searchSerial → 丢弃（S08）
```

### 6.4 (d) 播放：MPV 默认 + Swift 安全链前置/回退（Q2 落地）

```mermaid
sequenceDiagram
    participant U as 用户
    participant PP as PlayerPage(Dart)
    participant PR as PlayResolver
    participant C as NodeCatClient
    participant B as CatBridge
    participant HP as CatHLSProxyPlugin(Swift)
    participant MK as media_kit/MPV
    participant FB as AVPlayer 回退

    U->>PP: 点击匹配资源
    PP->>PR: resolvePlayGroups(site, id)
    PR->>C: POST /spider/{key}/{type}/play
    C-->>PR: PlayResult(url, headers: Referer/Cookie/UA)
    PP->>B: prepare(url, headers)
    B->>HP: setHeaders(headers) + 改写 m3u8/分片/KEY 为 127.0.0.1 本地 http
    HP-->>B: {url:本地http, proxied:true}
    B-->>PP: PreparedPlay
    PP->>MK: open(Media(url, httpHeaders: headers))
    alt MPV 正常出帧
        MK-->>PP: position / playing 流
        PP->>B: log("mpv ok")
    else MPV error / 5s 无首帧
        MK-->>PP: stream.error
        PP->>B: openNativeFallback(url, headers, position)
        B->>FB: AVPlayer + SecureHLSLoader（trust-all 代理）
        FB-->>PP: 进度上报
    end
    PP->>PP: Store.updateProgress(续播 P02)
```

---

# Part B：任务分解

## 7. 任务列表（按依赖顺序，≤5 个任务）

> 粒度原则：一个模块一批文件。T02/T03/T04 均只依赖 T01，按 §5 协议并行开发；T05 做最终集成。

### T01 — 项目基础设施与 iOS 编译链（P0）

| 项 | 内容 |
| --- | --- |
| **源文件** | `pubspec.yaml`、`analysis_options.yaml`、`lib/main.dart`、`lib/app.dart`、`ios/Runner/Info.plist`、`ios/Runner/AppDelegate.swift`、`ios/Podfile`、`ios/Runner.xcodeproj/project.pbxproj`、`.github/workflows/build-ipa-flutter.yml`、`build-local.sh` |
| **依赖** | 无 |
| **实现要点** | ① `PRODUCT_BUNDLE_IDENTIFIER=com.catflix.catflix` + `IPHONEOS_DEPLOYMENT_TARGET=15.0`（Q1/Q4）；② CI 用 `subosito/flutter-action@v2` 装 Flutter 3.16.9、`flutter pub get` + `pod install` + `flutter build ipa --no-codesign` + ad-hoc 重签 + zip Payload + 上传；③ `MediaKit.ensureInitialized()`；④ 空壳 6 Tab 能启动 |
| **验收点** | CI 产出 TrollStore 可装 IPA；`codesign -dvv` 显示 Bundle ID 正确；iOS 15.3 真机打开不闪退；`flutter analyze` 0 error |

### T02 — 引擎桥接层：Node 宿主 + 动态端口 + 最小回滚（P0）

| 项 | 内容 |
| --- | --- |
| **源文件** | `lib/engine/node_host_client.dart`、`lib/engine/source_manager.dart`、`lib/engine/source_probe.dart`、`lib/engine/node_runtime_plugin.dart`、`lib/engine/python_bridge.dart`、`ios/Runner/Plugins/CatNodeRuntimePlugin.swift`、`assets/engine/cat_host.js`、`assets/engine/engine-boot.js` |
| **依赖** | T01 |
| **实现要点** | ① `cat_host.js` 逐字节真抄，CI 加 md5 断言；② argv = `["node", hostJsPath, controlPort, token, tmpDir]`；③ `/load`→探活→`/unload` 顺序，失败保留旧源；④ 端口只存 `SourceManager.activePort`，其余模块禁止缓存；⑤ Python op 契约预留 |
| **验收点** | `/ping` 通；`/load` 返回动态端口；连续 ≥20 次换源成功率 ≥99%、≤2s 生效（G1）；失败时旧源仍可用；多源无 `EADDRINUSE` |

### T03 — 数据层与业务编排（P0）

| 项 | 内容 |
| --- | --- |
| **源文件** | `lib/core/models/{site,video_item,play_result,search_entry}.dart`、`lib/data/{store,subscription_manager,subscription_script_cache,cache_store,match_collector}.dart`、`lib/api/{node_cat_client,tmdb_service,douban_service}.dart` |
| **依赖** | T01（按 T02 的 `activePort` 契约并行） |
| **实现要点** | ① `NodeCatClient` 全部读 `SourceManager.activePort`；② fan-out 全并发 + 单源 12s + 软降权全展示 + 每源保底 1 条；③ 搜索池排除配置站/不可搜索源/冷却源；④ md5 缓存按字节校验后落盘、120MB 淘汰；⑤ `searchSerial` 代次保护 |
| **验收点** | G2 站点 key 当场刷新一致率 100%；G3 命中源数 ≥30、每源 ≥1、404 不刷屏；Y02/Y03 缓存与清除不破坏当前源 |

### T04 — UI 层：6Tab + 全页面照行为重写（P0）

| 项 | 内容 |
| --- | --- |
| **源文件** | `lib/ui/shell/main_shell.dart`、`lib/ui/home/{home_page,home_model,carousel}.dart`、`lib/ui/search/{search_page,search_board,source_category_rail}.dart`、`lib/ui/match/{match_resources_page,match_group}.dart`、`lib/ui/subscribe/{sources_page,subscription_page}.dart`、`lib/ui/config/config_page.dart`、`lib/ui/log/log_center_page.dart`、`lib/ui/player/player_page.dart`、`lib/widgets/{empty_state,theme}.dart` |
| **依赖** | T01（按 T03 数据模型契约并行） |
| **实现要点** | ① 6 Tab 平铺胶囊、只加载当前页；② 首页零 Node、缓存秒显、双下拉四栏目；③ 配置页 WebView 直连动态端口 + `/website`→`/` 探测；④ 日志面板复制/分享/脱敏；⑤ 功能等价 + 观感接近，不追求像素级 |
| **验收点** | PRD §2 P0 N01–N04/H01–H06/S01–S08/Y01–Y05/C01–C02/L01–L02 逐条通过；配置页在换源后自动指向新端口 |

### T05 — 播放安全层 + 全链路集成验收（P0）

| 项 | 内容 |
| --- | --- |
| **源文件** | `ios/Runner/Plugins/CatHLSProxyPlugin.swift`、`ios/Runner/Plugins/CatLogPlugin.swift`、`ios/Runner/Plugins/CatConfigWebViewPlugin.swift`、`lib/core/channels/{cat_bridge,native_play_channel}.dart`、`lib/player/{play_resolver,media_kit_controller,native_hls_safety}.dart`、`.github/workflows/build-ipa-flutter.yml`（集成扩展） |
| **依赖** | T01、T02、T03、T04 |
| **实现要点** | ① 移植 `SecureHLSLoader`+`HLSProxyServer`+`Net` trust-all；② `Media.httpHeaders` + 本地代理双保险；③ 代理接受 206、`Connection: close`；④ MPV 失败回退 AVPlayer；⑤ 续播统一 `Store`；⑥ CI 全流程打通、IPA 真机冒烟 |
| **验收点** | P01/P03/P04 无退化（目标源 403→200 复现用例通过）；P05 匹配页行为保留；L01/L02 原生日志导出可用；iOS 15.3 真机 G1/G2/G3 冒烟通过 |

### 7.1 任务依赖图

```mermaid
graph LR
    T01[T01 基础设施+CI] --> T02[T02 引擎桥接+动态端口]
    T01 --> T03[T03 数据层+业务编排]
    T01 --> T04[T04 UI 层重写]
    T02 --> T05[T05 播放安全+集成验收]
    T03 --> T05
    T04 --> T05
    T01 -.协议先行.-> T02
    T01 -.模型先行.-> T03
```

---

## 8. 依赖与 CI

### 8.1 pubspec 依赖（建议版本，CI 以 lock 文件锁定）

```yaml
environment:
  sdk: '>=3.2.0 <4.0.0'      # Flutter 3.16.9 / Dart 3.2；本地 3.0/Dart2.17 仅做 analyze，不编 iOS

dependencies:
  flutter:
    sdk: flutter
  media_kit: ^1.2.6           # MPV 0.36；Media.httpHeaders
  media_kit_video: ^2.0.1
  media_kit_libs_ios_video: ^1.0.4   # IPA 实证版本，MinimumOSVersion 15.0
  webview_flutter: ^4.8.0     # C01 配置页透传
  shared_preferences: ^2.2.3  # 订阅/设置持久化
  sqflite: ^2.3.3             # 缓存索引（可选，或用 JSON 文件）
  path_provider: ^2.1.4
  http: ^1.2.2
  intl: ^0.19.0
  uuid: ^4.4.2
  wakelock_plus: ^1.2.2
  cupertino_icons: ^1.0.8

dev_dependencies:
  flutter_test:
    sdk: flutter
  flutter_lints: ^4.0.0
```

> 版本选择理由：别催了 IPA 实证 `media_kit_libs_ios_video 1.0.4`（最低 iOS 15.0）、`Mpv 0.36.0`；Flutter 3.16.9 支持 iOS 12+ 且 Dart 3.2 满足上述包约束。**本地 Flutter 3.0.0/Dart 2.17 太老**（多数现代包要求 Dart ≥3），不用于构建，只用于协议/纯 Dart 单测；iOS 编译唯一权威是 CI。

### 8.2 Flutter iOS 编译链（GitHub Actions macos-latest）

| 步骤 | 命令 / 动作 | 要点 |
| --- | --- | --- |
| 1 | `actions/checkout@v4` | — |
| 2 | `subosito/flutter-action@v2` (`flutter-version: 3.16.9`, `channel: stable`) | 与本地老版本解耦 |
| 3 | `shasum -a 256 assets/engine/cat_host.js` | 断言与 `biecui_re/cat_host.js` 一致（真抄校验） |
| 4 | `test -f Vendor/NodeMobile.xcframework/ios-arm64/NodeMobile.framework/NodeMobile` | 沿用已验证产物；阶段 B 切 md5 时改断言 |
| 5 | `flutter pub get` | lock 文件锁定 |
| 6 | `cd ios && pod install --repo-update` | media_kit/webview pods |
| 7 | `flutter build ipa --no-codesign --release` | 产出 `build/ios/ipa/CatFlix.ipa` |
| 8 | ad-hoc 重签 embedded frameworks：`codesign --force --sign - --timestamp=none $fw` | 沿用 v63 workflow 的签名步骤（v63 `build-ipa.yml:57-70`） |
| 9 | 解包重打 Payload / `zip -qry CatFlix.ipa Payload` / `shasum -a 256` | TrollStore 包结构 |
| 10 | `actions/upload-artifact@v4` + 可选 release 上传 | 沿用 v63 的 release 上传重试逻辑 |

### 8.3 iOS 15.3 兼容性矩阵

| 组件 | 最低版本（实证） | iOS 15.3 结论 |
| --- | --- | --- |
| 别催了 IPA `MinimumOSVersion` | 15.0 | ✅ |
| `media_kit_libs_ios_video 1.0.4` | 15.0 | ✅ |
| `Mpv.framework` (MPV 0.36.0) | 9.0 | ✅ |
| Flutter 3.16.9 生成工程 | 12.0（本项目显式设 15.0） | ✅ |
| NodeMobile md5 `97696392…` | v18.20.4 / SDK 18.2，v63 已在 15.3 跑通 | ✅ |
| Swift HLS 安全链 | `NWListener` iOS 12+ | ✅ |

> 风险：Jetsam 内存峰值（MPV + Node V8 + Flutter engine 同进程）。缓解：Node 按需 `dlopen`、源 Worker 用后立即 `terminate`、MPV 缓存参数保守（`cache`、`demuxer-lavf-probesize` 调优）、日志限流（v63 engine-boot 已有）。

---

## 9. 共享知识（Engineer 必读）

| 主题 | 约定 |
| --- | --- |
| **动态端口语义** | 端口不是配置，是 `/load` 的**返回值**。任何模块不得硬编码 19788/19789 或缓存旧端口；统一读 `SourceManager.activePort` |
| **端口发现单一真相源** | `NodeHostClient.load()` 返回值 → `SourceManager.activePort` → `sourceChanged` 事件。配置页/搜索/首页源数据全部随之刷新 |
| **generation / runID** | **`cat_host.js` 没有 generation、没有 runID**（它靠 `sources Map` 的 id + Worker 身份）。Dart `SourceManager.generation` 仅用于本地 UI 代次保护（类比 v63 `searchSerial`），**不发给宿主**，也不期待宿主回传。切源新旧区分靠 `activeId` + Worker 句柄身份 |
| **Worker 身份** | `id = 源 md5`；同一 id 重复 `/load` 宿主直接返回已有 `ready`（`cat_host.js:42-43`），所以换源必须用**新 md5 或先 `/unload`**；我们的流程是先 `/load`(新 id) 后 `/unload`(旧 id)，天然不同 id |
| **/config 的双重角色** | 站点清单数据源 + 就绪探针（200 + JSON 合法）；**不是配置 UI 页面**（WebView 用 `/website` 或 `/`） |
| **配置中心透传** | Flutter 侧零配置项、零脚本注入；只做「路径探测 + WebView 加载 + 刷新」；端口取自动态端口 |
| **换源顺序不变量** | `/load`(新) → `configReady(newPort)` → 切换 `activeId/activePort` → `/unload`(旧)。失败分支：`/unload`(新) + 保持旧 active。**绝不允许先 unload 旧** |
| **不内置猫源** | 唯一猫源是用户订阅下发的 md5 源字节；`assets/engine/cat_host.js` 是宿主不是源；`sites.json` 仅历史兼容参考，运行时不加载 |
| **不改源 index.js** | `deploySource` 只做字节级搬运到新目录，禁止任何字符串替换/注入/补丁 |
| **HTTP 响应格式** | 宿主控制端点统一 `{ok/port/error}`；源业务端点沿用 TVBox/CatVod JSON（`/config` 与 `/spider/...`）；Dart 内部统一 `Result<T>{ok,data,error}` |
| **时间** | 所有日志/进度时间戳用 ISO 8601 UTC；倒计时/超时用 `DateTime.now().difference()`，不用系统 uptime |
| **MPV 代理坑** | 代理必须接受 `Range: bytes=0-` 产生的 206；每个响应 `Connection: close` 且 body 发完即断开，否则 libcurl 挂住 |
| **header 优先级** | 代理请求自带 `Range/Referer/User-Agent/Origin/Cookie` 优先于源默认头（与 `runner.py:250-252` 一致） |

---

## 10. 红线复核 + 风险回退

### 10.1 五条红线逐条复核

| 红线 | 守线设计 | 验证方式 |
| --- | --- | --- |
| R1 不内置猫源 | 无内置源目录；`deploySource` 只写用户订阅字节；Q8 取「不内置 + 友好空态」 | 全仓搜索无硬编码源 URL/JS；冷启动无 Node（H05） |
| R2 不改源 `index.js` | `deploySource` 字节级搬运；`cat_host.js` 原样且 CI md5 断言；补丁需求一律外层做 | CI `shasum` 断言 + 代码评审检查写文件逻辑 |
| R3 Bundle ID 保持 | `Info.plist` + `pbxproj` 显式 `com.catflix.catflix`；CI 断言 | `codesign -dvv` + TrollStore 覆盖安装保留数据 |
| R4 iOS 15.3 兼容 | 组件版本矩阵（§8.3）全部 ≤15.3；deployment target 15.0；真机冒烟 | iOS 15.3 设备安装 + G1/G2/G3 冒烟 |
| P0 零丢失（附） | RTM：N01–N04→T04；H01–H06→T04；S01–S08→T03/T04；P01–P05→T05；Y01–Y05→T03/T04；C01–C02→T04；L01–L02→T05 | 用 PRD §2 表格逐条过 QA |

### 10.2 风险登记与回退方案

| 风险 | 概率/影响 | 回退方案 |
| --- | --- | --- |
| MPV header/证书能力不及预期（Q2） | 中/高 | 保留 Swift `CatHLSProxyPlugin` + AVPlayer 全链；MPV 失败自动回退；极端情况配置开关 `playEngine=native` 全局走旧链（**用户可无感降级，P0 不丢**） |
| Flutter 3.16.9 在 iOS 15.3 Jetsam | 中/高 | Node 按需 dlopen + Worker terminate；MPV 缓存调优；分阶段启用 Python；真机内存压测不达标则回退 v63 SwiftUI v64-hotfix（Bundle ID 相同可覆盖） |
| Python 运行时体积/稳定性（Q3） | 高/中 | 首版不启用；阶段 C 才上；出问题关闭开关即可，Node 路径不受影响 |
| AOT 无源码、UI 只能重写 | 确定/中 | 以 PRD P0 为验收基线，功能等价优先；观感差异列为 P2 打磨项 |
| NodeMobile md5 5dc72bda ABI 差异（Q6） | 中/高 | 首版沿用 97696392（已验证）；阶段 B 验证失败则继续沿用，仅文档标注差异 |
| 换源失败/菜单不跟随（G1/G2） | 中/高（原痛点） | 最小回滚（先启新验活后 unload 旧）+ activePort 单一真相源 + 20 次压测；失败自动保持旧源 |
| CI Flutter 编译链不稳 | 中/中 | lock 文件 + 固定 Flutter 版本 + 保留旧 `build-ipa.yml` 可随时回退 SwiftUI 产物 |

---

## 11. 附：证据索引（本设计未凭空猜测）

| 结论 | 直接证据 |
| --- | --- |
| 动态端口 + 每源 Worker + 60s + terminate + 无 SafeMode | `biecui_re/cat_host.js:14-37, 41-70, 72-97` |
| 配置 UI 来自源而非宿主 | `cat_host.js` 仅 3 端点；`SourceConfigView.swift:19-22, 117-140`（v63 探测 `/website`→`/`） |
| v63 固定端口/换源复杂/SafeMode | `NodeRunner.swift:84-86, 706-777`；`catflix-host.js:258-264, 432-440` |
| MPV 0.36 + http-header-fields + tls-verify | IPA `Mpv.framework` `strings`：`mpv 0.36.0`、`http-header-fields`、`tls-verify` |
| media_kit header API + iOS 版本 | pub.dev `media_kit 1.2.6`：`Media(..., httpHeaders: Map<String,String>)`、iOS 9+；IPA `media_kit_libs_ios_video 1.0.4` min 15.0 |
| Python 契约 | `runner.py:151-216`（method 表）、`main.py:59-88`（op 表）、`spider.py`（Spider 契约）、`localProxy.py:41-53`（HLS 重定向） |
| Bundle ID / 最低系统版本 | IPA `Info.plist`：`com.langhuan.tv`、`MinimumOSVersion 15.0`、`DTXcode 1640` |
| 本地不可编 iOS | 环境约束（Linux + Flutter 3.0.0/Dart 2.17）→ CI macos-latest 方案 |

---

> 交付给工程师：按 T01→T02/T03/T04（并行）→T05 顺序批量实现；每阶段结束必须出可装 IPA 并跑 G1/G2/G3 冒烟。任何「为了全抄牺牲稳定性」的改动，回到本设计 §10.2 回退方案。

— 高见远（Gao），CatFlix 架构师
