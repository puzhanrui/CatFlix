# v14 真机日志诊断：桥接转圈 + 日志复制崩溃 + 缺清空

## 一、v14 成果确认（已解决）
日志 `08:49:18 已清除 NODE_OPTIONS，engine-boot 改由 argv --require 注入` → `08:49:20 ✅ Node 引擎就绪`，
`state=ready`，闪退循环消失。**空格路径崩溃已根治。**

## 二、新问题 1：点播放后一直转圈"正在匹配播放源…"（P0）

### 证据（运行日志时间线）
```
08:51:12 点播放（桥接）：斗破苍穹
08:50:27 guazi/3/search 500 (RSA_PKCS1_PADDING, CVE-2023-46809)
08:50:49 guazi 500 同上
08:51:26 qwmkv/3/search 403 Forbidden
08:52:07 请求超时（40s）
08:52:08 yiyingshi/3/search 500 CERT_HAS_EXPIRED
08:52:09 桥接命中：共和|动漫 / 斗破苍穹   ← 57 秒后才命中
```
用户截图停在"正在匹配播放源…"，命中后进入猫源详情页又卡在加载线路。

### 根因（PlayBridgeService.swift + NodeCatClient.swift）
1. **致命逻辑缺陷**：`bridge()` 命中判定 `if total >= 110 { break searchLoop }`。
   但最高分 = matchScore 100 + preferred 10 + nodeBonus 3 = 113；
   普通命中（非白名单源如"共和"）= 100 + 0 + 3 = **103 < 110 → 不 break**，
   命中后仍继续串行遍历剩余所有 (标题 × 源) 组合，每个失效源卡 40 秒。
2. **串行遍历**：`for title in candidates { for source in pool.prefix(8) { await search } }`，
   最多 4×8=32 次串行请求。
3. **超时过长**：`NodeCatClient.post` 的 `req.timeoutInterval = 40`。
4. **排序错误**：`pool.sort` 把非 node 源排前面（第 47-51 行），
   而实测能出 m3u8 的恰是 node 白名单源（appv7zhuijudaren/libvio/wogg），被排到最后。
5. 猫源共 92 个可搜索站点，大量站点失效（500/403/证书过期/超时）。

### 修复方案
1. 命中即停：完全匹配（matchScore≥100，即标题相等/去噪相等）直接 `break searchLoop`；
   保留"取最高分"逻辑但不再因阈值卡住。改为：一旦 `base >= 92` 且来自可信源，立即返回。
2. 超时 40s → 8s（NodeCatClient.post）。
3. 串行 → 并发：用 `withTaskGroup` 并发搜索一批源（并发上限 6），首个完全命中即取消其余。
4. 排序：可信 node 白名单源（appv7zhuijudaren/libvio/wogg）排最前，其次其他 node 源，最后非 node 源。
5. maxSources 从 8 提到能覆盖白名单 + 若干候选（如 12）。
6. 桥接命中后，猫源 DetailView 的 `resolvePlayGroups` 也受益于超时从 40→8。

## 三、新问题 2：日志不能复制（复制时崩溃，P0）

### 证据
Node 输出尾部堆栈含 `Pasteboard` / `UIKitCore` / `Foundation` 多层调用 +
`error in connection_block_invoke_2: Connection interrupted` —— 典型 UIPasteboard 服务崩溃/超时。
根因：`LogExporter.buildText()` 聚合了完整引擎诊断日志（累积几十条 node_start + 崩溃堆栈 + 全部运行日志），
文本体量过大，`UIPasteboard.general.string = 超长文本` 触发系统剪贴板服务异常。

### 修复
1. `buildText()` 加长度上限（如 30000 字符），超出保留头尾 + 中间省略提示，
   杜绝超长文本进剪贴板。
2. `copyToPasteboard()` 加 try/catch（Objective-C 异常捕获）+ 主线程保证；
   失败降级为写入分享文件并提示用户用系统分享导出。
3. 引擎诊断日志本身也限长（NodeRunner.diagnosticLog 的 node-stdout.log 只取尾部 4000 已有，
   但 Swift 引擎日志 diag 累积无上限——AppLogger 滚动文件已有上限，diag 文件需确认上限或纳入）。

## 四、新问题 3：日志没有清空功能（P1）
在 LogCenterView 工具栏增加"清空"按钮（垃圾桶图标）：
- 调用新的 `LogExporter.clearAll()`：清空 AppLogger 日志文件、NodeRunner.clearDiagnosticLog()、
  CrashReporter.clearReport()、Watchdog 复位；清空后刷新 text 为空态。
- 加二次确认 alert，防误清。

## 五、铁律
- 不改 Bundle ID / 显示名 / 版本 / Node 加载机制 / 崩溃捕获 / 订阅 / 主题 / 导航。
- v14 的 argv --require 修复必须保持不动。
- iOS 15 API + Swift 5.9；withTaskGroup 是 Swift 5.5+ 可用，iOS 15 支持。
- 本地无 Mac，编译期自检严格。
