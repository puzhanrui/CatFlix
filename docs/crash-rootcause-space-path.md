# 崩溃根因诊断：NODE_OPTIONS 空格路径截断（v13 真机日志实证）

## 结论（确定性崩溃，非概率性 Jetsam）

点播放闪退 / 启动数秒闪退的**真正根因**是 `NODE_OPTIONS=--require=<含空格路径>` 被 Node 按空格分词截断，导致 preload 阶段找不到模块、抛出未捕获异常，nodejs-mobile 内嵌 Node 直接终止进程。此前所有"Jetsam 内存猜测"均不成立。

## 真机日志铁证（用户提供，2026-11-29）

### 1. Node 输出尾部（决定性）
```
Warning: disabling flag --expose_wasm due to conflicting flags
node:internal/modules/cjs/loader:1143
  throw err;
  ^

Error: Cannot find module '/var/mobile/Containers/Data/Application/5B3CBDE0-.../Library/Application'
Require stack:
- internal/preload
    at Module._resolveFilename (node:internal/modules/cjs/loader:1140:15)
    ...
  code: 'MODULE_NOT_FOUND',
  requireStack: [ 'internal/preload' ]
}
Node.js v18.20.4
```

关键：模块路径被截断为 `.../Library/Application`。完整路径应为
`.../Library/Application Support/nodejs/engine-boot.js`——**"Application Support" 中间有空格**。

### 2. Swift 引擎日志（因果链）
每次循环都是：
```
[08:39:24] 开始空闲预热
[08:39:24] ensureStarted 开始（state=starting）
[08:39:24] deployRuntime 完成
[08:39:24] ✅ framework 加载成功，找到 node_start
[08:39:24] NODE_OPTIONS=--require=/var/.../Library/Application Support/nodejs/engine-boot.js
[08:39:24] 即将调用 node_start，argv[1]=...
```
**没有** `node_start 返回 X` 这一行 → node_start 内部直接终止进程，从未返回。

### 3. 运行日志（循环证据）
```
08:39:19 App 进入首页
08:39:24 预热→node_start   → 崩溃
08:39:28 App 进入首页        ← 重启
08:39:33 预热→node_start   → 崩溃
08:39:35 App 进入首页        ← 重启
08:39:40 预热→node_start   → 崩溃
08:39:41 App 进入首页        ← 重启
```
每 5 秒空闲预热触发一次崩溃，完全吻合 `schedulePrewarm()` 的 5 秒延迟。

## 机制分析

1. `nodeHome` = `~/Library/Application Support/nodejs`（`applicationSupportDirectory`，路径含空格）。
2. `bootPath` = `~/Library/Application Support/nodejs/engine-boot.js`（含空格）。
3. `setenv("NODE_OPTIONS", "--require=" + bootPath, 1)`：
   ```
   NODE_OPTIONS=--require=/var/.../Library/Application Support/nodejs/engine-boot.js
   ```
4. Node 解析 `NODE_OPTIONS` 时**按空格分词**：
   - token1 = `--require=/var/.../Library/Application`
   - token2 = `Support/nodejs/engine-boot.js`（无效/被忽略）
5. Node 尝试 preload `/var/.../Library/Application` → `MODULE_NOT_FOUND` → `internal/preload` 抛出未捕获异常。
6. **致命点**：engine-boot.js 本身加载失败，它内部的 `uncaughtException` handler 根本来不及安装 → 异常无人接管 → nodejs-mobile 嵌入式 Node 终止整个进程 → App 闪退。
7. 注意 `argv[1]`（index.js 路径虽也含空格）**不受影响**，因为它是独立的 argv 元素、不经过字符串分词——这解释了为何 index.js 能部署、framework 能加载，唯独 preload 失败。

## 修复方案（工程师执行）

**主修**：把 `--require` 从 `NODE_OPTIONS` 环境变量移到 `node_start` 的 **argv 数组**中：
- Node CLI 标准支持 `node --require=<path> script.js`；argv 是预先切好的 C 字符串数组，元素内空格不会被再次分词，彻底规避问题。
- 具体：`args = [strdup("node"), strdup("--require="+bootPath), strdup(entryPath), nil]`（仅当 boot 存在时插入 `--require`）。
- 同时 `unsetenv("NODE_OPTIONS")` 清除任何残留，双保险。

**收益（一石二鸟）**：boot 成功加载后，其 `uncaughtException`/`unhandledRejection` handler 与网络对象序列化守卫、输出限流全部生效，Node 内部异常不再轻易终止进程，稳定性大幅提升——可能连带解决此前未解释的内部崩溃。

## 铁律
- 不改 Bundle ID / 显示名 / 版本 / header 透传 / 主题 / 导航 / Node 加载机制（dlopen/dlsym）。
- iOS 15 API + Swift 5.9；本地无 Mac，编译期自检务必严格（strdup/free 配套、Optional、类型闭合）。
