# QA 审查报告 — v17 BugFix 回归验证（独立审查）

| 项目 | 内容 |
| --- | --- |
| 文档类型 | QA 独立回归审查（10 文件逐行 + 静态编译风险专项 + 逻辑正确性 + 零回归） |
| 测试人 | 严过关（Yan，QA 工程师） |
| 被测改动 | 10 文件，+183 / -30，已落盘未 commit（`git diff` 全量核对） |
| 覆盖故障 | A. CoreMediaErrorDomain -12881；B. 片名串台；C. header=0；D. 反复预热 |
| 测试环境 | Linux 沙箱（无 Swift / XcodeGen / 真机），纯静态审查 + Apple 官方文档核对 |
| 测试轮次 | 第 1 轮 |
| **路由判定** | **ROUTE: Engineer**（2 项 P1 源码逻辑缺陷 + 2 项 P2；编译期无阻断错误） |
| **commit 建议** | 可先推 CI 编译（无编译级阻断），**但暂不建议交付发版**；P1 修复或真机验证通过后再发 |

> **一句话结论**：编译期逐项闭合、无确定性 Swift 错误，可安全过编译关卡；但 A 的 302 修复会绕开项目自建的 trust-all 链路，使 https 分片重新走系统旧证书栈；B 的令牌未覆盖「同一详情页连续点播放」，串台仍可复现。两处均属源码问题，需回工程师。

---

## 1. 逐文件审查结论

### 1.1 SecureHLSLoader.swift（A 核心，最严格审查）

| # | 检查点 | 代码位置 | 结论 |
| --- | --- | --- | --- |
| 1 | 302 重定向 API 可用性 | `:127-136` `loadingRequest.redirect = URLRequest(...)` + `HTTPURLResponse(statusCode:302)` + `finishLoading()` | ✅ **API 正确且 iOS 15 可用**。经 Apple 官方文档核对：`AVAssetResourceLoadingRequest.redirect` 为 iOS 7.0+（`{ get set }`，`URLRequest?`），`HTTPURLResponse(url:statusCode:httpVersion:headerFields:)` 与 `finishLoading()` 均 iOS 15 内可用。所谓 `AVAssetResourceLoadingRedirectRequest` / `request.redirect(to:)` **并非 AVFoundation 的公开 API**，工程师未使用它们，改用 `loadingRequest.redirect` 是正确选择 |
| 2 | 重定向触发语义 | `:128-135` | ✅ 「302 response + redirect + finishLoading」是社区验证过的可用组合；仅设 `redirect` 不设 302 response 会超时，本实现已覆盖该坑。⚠️ 302 response 的 `url:` 用了**目标** `real` 而非原始 `loadingRequest.request.url`，社区可用范例多用原请求 URL；AVFoundation 若校验 response/request URL 一致性可能忽略 302 → 超时。列 P2-3 |
| 3 | 主列表仍走字节回填 | `:149-208`；仅 `:144-147` 命中媒体扩展名才重定向 | ✅ `#EXTM3U` / `mpegurl` 分支保持原 `rewritePlaylist` + `respond(with:)` + `finishLoading()` 字节回填，**未被误改成重定向**。`contentType` 固定 `application/vnd.apple.mpegurl` 对纯列表分支正确 |
| 4 | 分片 / KEY 判断误伤面 | `:113-120` 扩展名集合；`:170-176` 无扩展名非列表兜底 | ✅ 扩展名集合覆盖 ts/m4s/mp4/m4v/mov/aac/mp3/webvtt/vtt/key/pkey；无扩展名资源先探测再重定向，逻辑闭环。⚠️ `#EXT-X-MAP` 的 BYTERANGE 子段若 URI 无扩展名，`rewriteURIAttribute` 会编码为 custom scheme，随后走「先下载再重定向」的双请求路径——功能正确但浪费一次全量下载（非阻断） |
| 5 | HTTP 状态码 | `:158-164` | ✅ `(200..<300).contains` 边界正确；非 2xx 用 `URLError(.badServerResponse)` 结束，无空 data 泄漏 |
| 6 | range 溢出保护 | `:191-207` | ✅ `start = max(0, min(offset, count))`；`requested < Int.max - start` 防加法溢出；`start < end` 才 `subdata(in:)`，无越界崩溃。`Int(dataRequest.requestedOffset)` 在 64 位 iOS 无截断风险。空响应 `Data()` 属 EOF 可接受 |
| 7 | **trust-all 链路断裂** | `:143-147` + `:171-175` | ❌ **P1-1**：所有 https 分片 / KEY 被 302 回原生地址后，由系统 HLS 栈发起请求，**绕过 `Net.session`（TrustAllDelegate）**。这与本文件头部 `:8-11` 及 `Net.swift:1-9` 自述的根因（iOS 15.3 根证书库不信任新签证书链 → TLS 失败）直接冲突，可能以「403/SSL 失败黑屏」替代原 -12881 |
| 8 | 线程与生命周期 | `:174` 在 URLSession 回调内调用 `redirect` | ⚠️ 非阻断：回调在后台队列调用 `finishLoading()`，AVAssetResourceLoadingRequest 支持该用法；`didCancel` 为空实现，取消后仍可能完成请求，但没有野指针（对象由闭包强持有） |

### 1.2 PlayerPresenter.swift

| # | 检查点 | 代码位置 | 结论 |
| --- | --- | --- | --- |
| 1 | KVO / 通知重绑 | `:212-228` | ✅ `invalidate()` + `removeObserver(token)` + 置 nil + `observeError()` 重新绑定，无重复注册、无野指针；`usedProxy` 在入口即置 false，杜绝二次回退递归；重绑在新 `replaceCurrentItem` 之后，`object:` 指向新 item，正确 |
| 2 | `AVURLAssetHTTPHeaderFieldsKey` 与自定义 scheme 冲突 | `:232-246` | ✅ 编译期无冲突（字符串字面量 key，`[String: Any]` 上下文推断正确）。v12 直连分支行为保持不变；代理分支新增该 option 属预期。⚠️ 见 P2-1：该 key 对 HLS 子请求（302 后分片/KEY）的透传无官方保证 |
| 3 | header 过滤零回归 | `:249-261` vs 原内联实现 | ✅ 过滤条件、`isValidHeaderKey`、`blockedHeaderKeys`、UA/Referer 兜底顺序与 v12 **逐字等价**；`Self.headerValue(result...)` 判空后用原始 `headers` 生成 Referer，与旧版一致。Referer/Cookie/UA 透传未被破坏 |
| 4 | 回退后二次失败 | `:212-214` | ⚠️ 非阻断：回退后 `usedProxy == false`，`retryFallback()` 立即 return，只能记录日志、无后续兜底；注释所称「再次失败时无人感知」实际只到日志层 |

### 1.3 NodeCatClient.swift（C 核心）

| # | 检查点 | 代码位置 | 结论 |
| --- | --- | --- | --- |
| 1 | 多字段名 | `:112-115` | ✅ `header/headers/playHeaders` + 嵌套 `data.header/headers`，仅在为空时回退嵌套，不会误覆盖顶层值 |
| 2 | 多形态解析 | `:131-178` | ✅ 字典（含 `{key:{value:...}}` 嵌套）、`[{key,value}]` 数组、`&` 查询串三种形态均覆盖；`maxSplits:1` 保证 Cookie/签名值中的 `=` 不被切断；JSON 字符串二次递归有终止性（每层剥离引号），无死循环 |
| 3 | 解包崩溃风险 | `:135-177` | ✅ 全部经 `flex` + `guard`，`put` 对 key/value 均防空；`String(parts[0])` 为合法 `Substring → String`；`trimmingCharacters(in: .whitespaces)` 的 `CharacterSet` 推断正确；`as? [String: Any]` / `[[String: Any]]` 安全桥接。无 `!` 强解包 |
| 4 | 日志新增键名输出 | `:117-119` | ✅ `keys.sorted().joined(separator: ",")` 在 `[String: String]` 上合法；便于真机确认 header=0 是否修复 |

### 1.4 Store.swift + 5 个 View（B 核心）

| # | 检查点 | 结论 |
| --- | --- | --- |
| 1 | 令牌实现 | `Store.swift:174-192`：`@Published private(set) var navigationSerial: UInt64`，类内 `+= 1` 合法；外部读取 getter 合法；`commit(_:for:)` 过期丢弃 + 日志 ✅ |
| 2 | 5 处延迟提交改造 | `CatalogView:208-215`、`SearchView:214-233`、`MatchResourcesView:307-329`、`TmdbDetailView:312-320` 均先 `nextNavigationSerial()` 再 `commit(for:)`；`MatchResourcesView` 连 `sm.setActive` 也纳入 guard ✅；全仓 grep 确认 0.45s 闭包内已无直接 `selectedItem/route/matchMedia` 写入 ✅ |
| 3 | DetailView 播放 guard | `DetailView:294, 354-361`：guard 存在且闭包捕获的是 `let` 快照，顺序正确。❌ 但 `navigationSerial` **只读未增**，见 P1-2 |
| 4 | 未纳入令牌的写入口 | `HomeView:243`、`LibraryView:139` 同步写 route；`CalendarView:294` 在 `await MainActor.run` 中写 `selectedItem`，均未 bump serial，见 P2-2 |

### 1.5 CatFlixApp.swift（D 核心）

| # | 检查点 | 结论 |
| --- | --- | --- |
| 1 | 定时器只排一次 | `:12` 新增 `@State didSchedulePrewarm`；`:98-108` `guard !didSchedulePrewarm else { return }` + 立即置 true。SwiftUI `App` 的 `@State` 非 mutating setter 合法；防重入判断正确，模态关闭/场景恢复导致的重复 `onAppear` 不会再排定时器 ✅ |
| 2 | 按需启动未受影响 | `ensureStarted()` 链路未改，预热失效不影响首次播放 ✅ |

---

## 2. 静态编译风险专项检查

| 风险类型 | 核对结果 |
| --- | --- |
| `Self.` 作用域 | ✅ `SecureHLSLoader` 中 `Self.mediaPathExtensions` / `Self.isMediaResource` 为实例方法内静态成员引用；`PlayerPresenter.PlayerSession` 内 `Self.headerValue/filteredHeaders/makeAsset/referer` 均为该嵌套类的静态成员；跨类型访问的 `PlayerPresenter.isValidHeaderKey/blockedHeaderKeys` 为 `fileprivate`，同文件可见（历史 v13 坑未复现） |
| `Character` / `String` | ✅ `split(separator: "&")` / `split(separator: "=")` 传字符字面量推断 `Character`；`String(parts[0])` 完成 `Substring → String`；无 `firstIndex(of:)` 传 String 的混用 |
| 可选解包 | ✅ 新代码无 `!`；`try?`、`as?`、`guard let`、`??` 链类型一致；`commit(.detail(item), for:)` 的 `AppRoute → AppRoute?` 隐式注入合法 |
| `Codable` / `Encodable` | ✅ 本轮未触碰任何 Codable 类型或 CodingKeys；`PlayResult` 非 Codable，无一致性风险 |
| API iOS 15 可用性 | ✅ `redirect` iOS 7+（Apple 文档核对）、`HTTPURLResponse(url:statusCode:httpVersion:headerFields:)` iOS 7+、`finishLoading()` iOS 6+、`.onChange(of:)` 单参 iOS 15、`NSKeyValueObservation` iOS 11+；无 iOS 16+ API |
| `private(set)` 读取 | ✅ `navigationSerial` 外部只读（`DetailView:294`）；写入仅在 `SelectionManager` 类内 |
| escaping 闭包捕获 | ✅ `put` 为非 escaping 局部函数捕获 `self`/`result`，合法；`asyncAfter` 闭包捕获 `let serial`/`let navSerial` 值快照，避免捕获可变状态；`PlayerSession` 的 KVO/通知均 `[weak self]` |
| `AppLogger` 签名 | ✅ `.debug` 存在于 `LogLevel`（AppLogger.swift:6）；`log(_:message:screen:operation:)` 与全部新增调用逐标签吻合 |
| 方法签名 / 调用点同步 | ✅ `makeAsset` 参数未变；`commit(for:)` 全部 5 处调用点参数标签一致 |

**结论：未发现确定性编译错误，编译关卡通过（ROUTE 非因编译而退回）。**

---

## 3. 发现的源码缺陷（按严重度）

### P1-1 — 302 重定向绕开 trust-all，https 分片可能重新 TLS 失败
- **位置**：`CatFlix/SecureHLSLoader.swift:143-147`、`:171-175`；关联 `CatFlix/Net.swift:1-9`、`SecureHLSLoader.swift:8-11`
- **现象**：m3u8 主列表仍由 `Net.session`（`TrustAllDelegate` 放行 serverTrust）抓取，但分片/AES KEY 一旦 302 到原生 `https://`，即由 AVFoundation 系统网络栈请求，系统默认信任评估恢复生效。项目自身文档明确记载 iOS 15.3 不信任 2026 新证书链会导致黑屏。修复 A 后可能从 `-12881` 变成 `NSURLErrorSecureConnectionFailed` / 403。
- **建议**：对 `real.scheme == "http"` 的分片保留 302；对 `https` 分片改走本地 loopback HTTP 代理（由 `Net.session` 转发并注入 header），或至少在真机上用目标源验证证书链后再定稿。若主理人确认现网分片域名证书可被 iOS 15.3 信任，可将此项降级为「真机必验项」而非阻断。

### P1-2 — 同一详情页连续点播放，令牌不递增，串台仍可复现
- **位置**：`CatFlix/DetailView.swift:294`（`let navSerial = selection.navigationSerial`）、`:354-361`（guard）
- **现象**：`play(_:)` 每次调用都只读同一个 serial；同一详情页点 A 集、马上点 B 集，两次 `Task` 捕获相同 `navSerial`，0.45s 后两个闭包均通过 guard 并调用 `PlayerPresenter.present`。后到的慢解析闭包可让播放器显示/播放 A（用户选的是 B）。`episodeSection` 的 Button（`:239`）无 disabled 保护，可快速连点。B 的修复对「跨页串台」有效，对「同页连点串台」无效。
- **建议**：把 `:294` 改为 `let navSerial = selection.nextNavigationSerial()`，让每次播放请求都成为最新会话；过期请求连 `library.record(session:)` 也应跳过（目前 record 在 guard 之前，`:347`，会留下错误历史记录，需一并移入 guard 或延后）。

### P2-1 — `AVURLAssetHTTPHeaderFieldsKey` 对 302 后子请求的透传无保证
- **位置**：`PlayerPresenter.swift:239-240`、注释 `:231`
- **现象**：该 key 为非公开私有键，社区普遍反馈只对首个 playlist 请求生效，分片/KEY 请求可能不带 Referer/Cookie；若 CDN 校验防盗链，分片 403。工程师注释中的因果断言缺少依据。
- **建议**：真机抓包确认 `.ts` / `.key` 请求实际携带的 header；若不携带，需在 302 目标 URL 上附加鉴权参数，或恢复本地代理注入。

### P2-2 — 令牌机制未覆盖所有 route 写入口
- **位置**：`HomeView.swift:243`、`LibraryView.swift:139`、`CalendarView.swift:294`（异步）
- **现象**：这些入口直接写 `selection.route/selectedItem`，不 `nextNavigationSerial()`，因此不会作废其他页面挂起的 0.45s 闭包；旧闭包仍可能覆盖新选择。B 的覆盖面不完整。
- **建议**：将所有 route 写入收敛到 `SelectionManager` 的统一入口，内部自动 bump serial；或至少在这三处补 `nextNavigationSerial()`。

### P2-3 — 302 response 的 URL 使用了重定向目标
- **位置**：`SecureHLSLoader.swift:129-133`
- **现象**：`HTTPURLResponse(url: url, ...)` 中的 `url` 是目标地址，而 `loadingRequest.request.url` 是 custom-scheme 原地址。社区可用范例通常以原请求 URL 构造 302 响应、由 `Location` 指向目标；若 AVFoundation 校验两者一致性，可能忽略 302 而超时。
- **建议**：改为 `HTTPURLResponse(url: loadingRequest.request.url, ...)`，保留 `Location` 为目标，零成本降低风险。

---

## 4. 零回归核验

| 文件 / 链路 | 结果 |
| --- | --- |
| `project.yml` / `Info.plist` / CI 配置 | ✅ 未改，Bundle ID / 版本 / sources 稳定 |
| `NodeRunner.swift` / `engine-boot.js` | ✅ 未改 |
| `ApiService.swift` / `Models.swift` / `PlayResolver.swift` / `PlayBridgeService.swift` | ✅ 未改 |
| `Logging/` 全部文件 | ✅ 未改（仅新增调用，签名已核对） |
| v12 header 过滤语义 | ✅ 等价重构，Referer/Cookie/UA 透传保持原样 |
| 改动范围 | ✅ 恰为 10 文件 +183/-30，无越界修改 |

---

## 5. 遗留风险

| # | 风险 | 等级 | 说明 |
| --- | --- | --- | --- |
| R-1 | 真机编译与 -12881 实际消除未验证 | 高 | Linux 无 Xcode，静态审查只能保证编译期闭合；A 的运行时行为必须 CI + 真机确认 |
| R-2 | 证书链 / header 透传组合风险 | 高 | 见 P1-1 / P2-1，二者叠加可能导致「能解析但播不出」 |
| R-3 | 无扩展名分片双请求 | 低 | 先下载再 302，浪费带宽，可能影响首帧时间 |
| R-4 | `@Published navigationSerial` 触发额外视图刷新 | 低 | 每次跳转多一次 objectWillChange，iOS 15 上开销可忽略 |

---

## 6. 路由判定

```
ROUTE: Engineer
```

**依据**：编译期无阻断错误，但 P1-1（trust-all 链路断裂）与 P1-2（同页连点令牌不递增）为源码逻辑缺陷，QA 无权自行修改源码，须回工程师修复；P2-1/P2-2/P2-3 建议一并处理或列为真机必验项。

**commit / 推送编译建议**：可以把当前改动 commit 并推 CI 编译（编译关卡已过，不必等待），但**暂缓发版**；待 P1 修复或真机验证 A 的 302 链路在目标源上确实能播且带对 header 后再对外交付。

---
---

# 第二轮复核（工程师返工后）— 独立复核结论

| 项目 | 内容 |
| --- | --- |
| 轮次 | 第 2 轮（硬上限，本轮后不再进入第 3 轮） |
| 测试人 | 严过关（Yan，QA 工程师） |
| 被测改动 | 13 文件修改 + 1 新文件 `CatFlix/HLSProxyServer.swift`（283 行全文逐行审查） |
| 审查方式 | `git diff` 全量 + 新文件全文 + Apple 官方文档/社区行为核对；Linux 沙箱无 Swift/Xcode（已确认 `swift not found`），无法实编译/真机 |
| **路由判定** | **ROUTE: NoOne** |
| **commit 建议** | **可 commit 推 CI 编译**（无编译级阻断、无确定性播放挂起）；**发版前必须真机验证** P2-1（代理绑定/启动）与 P2-5（降级频率） |

> **一句话结论**：上轮 2 个 P1 与 4 个 P2 在源码层已闭环；本地代理方案的安全链路设计正确，`u=` 参数编码经核对无误（不会截断带 `?`/`&` 的分片 URL），令牌覆盖 9/9 完整。未发现编译级错误或必然挂起/崩溃。遗留 4 项 P2/P3 均为「低概率/需真机确证」风险，其中 P2-1（NWListener 组合未定义行为）是唯一需在真机日志确认的关键项。

---

## 1. HLSProxyServer.swift 逐行审查（最高风险文件）

| # | 检查点 | 行号 | 结论 |
| --- | --- | --- | --- |
| 1 | 监听地址只绑 loopback | `:64` `requiredLocalEndpoint = hostPort(.ipv4(.loopback), port: 0)` | ⚠️ **P2-1**：意图正确，但同时 `:68` 又用 `NWListener(using:on: port)`。`on:` 为便利构造器，Apple 文档未明示是否保留 `parameters.requiredLocalEndpoint` 的 host。若被覆盖为 `.any`，端口对局域网暴露；若参数冲突进入 `.failed`，则 `boundPort` 恒 0 → 全量降级直连 → **P1-1 修复失效**。需真机看日志 `HLS 本地代理就绪：127.0.0.1:<port>` 确认 |
| 2 | 端口选取 / 重启冲突 | `:61` `Port(rawValue: 0)`、`:86` 读 `listener.port?.rawValue` | ✅ 用 0 让系统分配随机端口，App 重启重新分配，**无固定端口冲突风险**。`listener.port` 为 `Port?`（Apple 文档：ready 后可用），在 `.ready` 分支读取，时序正确 |
| 3 | `UInt16(listener.port?.rawValue ?? 0)` | `:86` | ✅ `Port` 符合 `RawRepresentable`（`RawValue = UInt16`），`rawValue` 非可选，`?? 0` 后为 `UInt16`，`UInt16(UInt16)` 恒等构造**编译 OK**（冗余但无害） |
| 4 | 生命周期 / 重复启动 | `:28` `startAttempted`、`:52-59` 双重检查、`:106` start | ✅ 并发调用只启动一次；失败时 `:71`/`:96` 重置标志可重试。无重复 start |
| 5 | 启动等待与死锁 | `:78` semaphore、`:106-107` start+wait(1s) | ✅ stateUpdateHandler 在私有 `queue` 上 signal，调用方在 URLSession 回调线程 wait，**不同队列不死锁**；最长阻塞 1s 属短暂等待非挂起 |
| 6 | `deinit` 泄漏 | 全文件 | ✅ 单例 `shared` 常驻、listener 不 cancel 属设计取舍（全局代理），无野指针；`:108-110` 旧 listener 未显式 cancel 为 P2-4（低） |
| 7 | URL 解码正确性 | `:163-168` `URLComponents(string: target).queryItems` | ✅ **重点核对无误**：`URLQueryItem` 生成 URL 时把 `&`→`%26`、`=`→`%3D`、空格→`%20`（samwize/Apple 文档双向确认），`:46` 写入的 `real.absoluteString` 因此完整 round-trip。分片 URL 自带 `?token=1&sig=2` 时**不会截断**。`+` 保持字面量且 `queryItems` 不做 form 解码，`base64 签名` 安全。中文路径走 UTF-8 百分号编码，正确 |
| 8 | 畸形请求边界 | `:156-162`、`:251-262` | ✅ method/path/query/scheme 均 guard；`headerValue` 用 `maxSplits:1` 不切断签名值中的 `=`。⚠️ `:129-148` 递归 append 无总上限为 P2-2（低） |
| 9 | 响应构造合法性 | `:226-237` | ✅ 状态行 / `Content-Length` / `Content-Type` / `Connection: close` 齐备且合法；`reasonPhrase(206)="Partial Content"` 正确；`Content-Range`/`Accept-Ranges` 转发正确；`:234-236` `.contentProcessed` 后 cancel，**AVPlayer 不会悬挂等待** |
| 10 | 并发安全 | `:25` stateLock、`:265-282` FetchBox | ✅ `boundPort/startAttempted/listener` 受锁；每连接独立 FetchBox 且自身加锁；`dataTask` 回调线程调 `connection.send` 线程安全；无数据竞争 |
| 11 | 降级不悬挂 | `:38-48` 返回 nil、`:178-195` 502、`:117-124` cancel | ✅ 代理不可用返回 nil→直连；上游失败/非 2xx 均 respond 502；连接取消时 FetchBox.cancel 终止 task。**无「既不 respond 也不 finish」的悬挂路径** |
| 12 | Range 处理 | `:175-177`、`:210-212` | ✅ 客户端 Range 透传，206 与 Content-Range 正确回填，兼容 AVPlayer 分片请求 |

## 2. SecureHLSLoader.swift 复核

| # | 检查点 | 行号 | 结论 |
| --- | --- | --- | --- |
| 1 | 嵌套 m3u8 递归 | `:118-122`、`:200-203`、`:223-241` | ✅ base 用 `http?.url ?? real`（上游真实 URL），相对分片路径解析正确；嵌套列表在代理取流时按需逐层改写，**非无限递归**（每层由 AVPlayer 新请求驱动） |
| 2 | 主列表 vs 分片双通道 | `:126-190` 主列表字节回填；`:88-97` 分片走代理 | ✅ 主列表仍自定义 scheme + `respond(with:)` + `finishLoading()`；分片/KEY 走 `http://127.0.0.1`。两者 header 均经 `request(for:)`（`:197-219`）注入，Referer/Cookie/UA 完整 |
| 3 | 代理方法可见性 | `proxyRequest:` `:113`、`rewrittenPlaylist:base:` `:118` 均 `internal` | ✅ 与 HLSProxyServer 跨文件调用匹配，**编译通过** |
| 4 | `String(data: data.prefix(512), ...)` | `:151`、HLSProxy `:199` | ✅ `Data.SubSequence == Data`，`String(data:encoding:)` 参数类型匹配，**编译 OK** |
| 5 | 降级可达性 | `:91-97`、`:224-228` | ✅ `proxyURL` 返回 nil→`absolute`（直连）且记录日志；`startIfNeeded` 在改写前调用，逻辑可达 |

## 3. Store + 9 处令牌写入点复核

| 入口 | bump | 闭包校验 | 结论 |
| --- | --- | --- | --- |
| `DetailView.play` `:295` | ✅ `nextNavigationSerial()` | ✅ `:357` guard + `library.record` 移入 guard 后（`:361`） | **P1-2 已闭环**；同页连点 A/B 旧闭包被作废且不留错误历史 |
| `CatalogView.openDetail` `:211` | ✅ | ✅ `commit(.detail)` | ✅ |
| `SearchView.openTmdbDetail` `:217` / `openMaoDetail` `:225` | ✅✅ | ✅ `commit` ×2 | ✅ |
| `MatchResourcesView.play` `:314` | ✅ | ✅ `:324` guard + `commit`（`setActive` 也纳入 guard） | ✅ |
| `TmdbDetailView` `:315` | ✅ | ✅ `commit(.matchResources)` | ✅ |
| `HomeView.openDetail` `:244` / `LibraryView` `:139` / `CalendarView` `:295` | ✅✅✅ | 同步写，无需校验 | ✅ 原 P2-2 三遗漏已补齐 |
| `ContentView` `:44` binding set | ❌ 未 bump | — | ⚠️ P3-6：仅用于系统关闭模态置 nil，不产生新播放会话；考虑到关闭时 route=nil 与挂起闭包可能竞态，风险低，列观察项 |

**副作用核查**：全仓 grep 9/9 写入口已 bump，6/6 延迟闭包已校验；每次操作均 bump 使最新令牌总通过，**未发现合法连续跳转被误判过期**。

## 4. 编译风险专项（第二轮）

| 风险 | 结论 |
| --- | --- |
| `NWListener`/`NWConnection`/`NWParameters` iOS 15 可用性 | ✅ 均 iOS 12+；`requiredLocalEndpoint`、`hostPort`、`in_addr.loopback` 为 Network.framework 公开 API |
| 闭包签名 / escaping / weak self | ✅ stateUpdateHandler/newConnectionHandler/dataTask 回调均 `[weak self]` + `guard let self`；DispatchSemaphore/NSLock 使用正确 |
| `Substring→String` / `String.Index` 边界 | ✅ `String(parts[0])`、`data.subdata(in: start..<end.lowerBound)`、`line[start..<end.lowerBound]` 索引同源，无越界 |
| `UInt16` 转换 / 可选解包 | ✅ 见 1.3；新代码无 `!` 强解包 |
| `Self.` 作用域 / 方法签名同步 | ✅ `Self.proxyPath/urlParameter/reasonPhrase/headerValue` 均为本类静态成员；跨文件调用签名一致 |
| `AppLogger` 签名 | ✅ `.info/.warn` 存在（`AppLogger.swift:7-8`），`log(_:message:screen:operation:)`（`:99`）匹配全部新增调用 |
| **结论** | **无确定性 Swift 编译错误，编译关卡通过** |

## 5. 本轮遗留问题（按严重度）

- **P2-1｜NWListener 组合为未定义行为**：`HLSProxyServer.swift:64,68`。同时设 `requiredLocalEndpoint(loopback)` 与 `on:`；若 host 被覆盖→局域网暴露，若参数冲突→启动失败→全量降级直连→P1-1 回归。**缓解**：真机确认日志出现 `HLS 本地代理就绪：127.0.0.1:<port>`，且同网段无法访问该端口；建议改为仅 `NWListener(using: parameters)` 并让 `requiredLocalEndpoint` 携带 `port: .any`。
- **P2-2｜header 缓冲无上限**：`HLSProxyServer.swift:129-148` 递归 append 无总量限制。实际 AVPlayer 请求头 <16KB，仅异常/恶意本地请求可触发，风险低。建议加 64KB 上限。
- **P2-3｜超时后不重试**：`HLSProxyServer.swift:107`。`wait` 超时但 listener 停在 `.waiting` 时 `startAttempted` 不重置，后续不再尝试。若永不 ready 则永久降级。建议超时分支重置标志。
- **P2-4｜旧 listener 未 cancel**：`HLSProxyServer.swift:108-110`。失败态 listener 仍赋值，下次启动覆盖且未显式 cancel。低。
- **P3-5｜降级即回到原风险**：降级直连路径正确可用，但意味着 iOS 15.3 证书链问题回归。属可用性优先的既定取舍，需真机统计降级频率。
- **P3-6｜ContentView binding 未 bump**：`ContentView.swift:44`，见第 3 节，观察项。

## 6. 上轮问题闭环确认

| 上轮编号 | 状态 |
| --- | --- |
| P1-1 302 绕开 trust-all | ✅ 已改为本地代理 + `Net.session` 显式注入，设计闭环；残留 P2-1 启动风险 |
| P1-2 令牌只读不增 | ✅ `nextNavigationSerial()` + record 后移，闭环 |
| P2-1 header 透传无保证 | ✅ 代理 `request(for:)` 显式注入，闭环 |
| P2-2 令牌未覆盖三入口 | ✅ Home/Library/Calendar 均补 bump，闭环 |
| P2-3 302 response URL | ✅ 302 方案已弃用，问题消失 |

## 7. 路由判定

```
ROUTE: NoOne
```

**依据**：无编译级错误、无确定性播放挂起/崩溃；上轮 2×P1 + 4×P2 源码层已闭环；遗留 4×P2/P3 均为低概率或需真机确证风险，QA 无权也不宜在无确定性证据时退回源码。

**commit / 推送编译建议**：**可以 commit 并推 CI 编译**（编译关卡已过）。**发版前必须真机验证**：①代理就绪日志含 `127.0.0.1:<port>` 且分片确经代理、未全量降级；②带 `?`/`&` 签名的分片可正常播放（验证 `u=` 编码）；③同页连点 A/B 不串台。若 ①失败（启动冲突/端口对外可达）则按 P2-1 回工程师。
