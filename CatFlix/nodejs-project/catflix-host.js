/*
 * catflix-host.js — CatFlix v63 常驻宿主入口（node_start 的 argv[1]）
 *
 * v63 修复：切源 startup/stop timed out → 旧 Worker terminate 不等待 exit，fastify.close()
 * 又被源后台长连接拖住，导致 19788 释放滞后，新源 listen 撞端口后反复换端口而永不 ready。
 * 本文件新增「端口释放门闩」（waitForBusinessPortFree）：停旧源后、起新源前均以真实
 * bind 探测确认 19788 空闲，首发与回滚两条路径共同经过，杜绝端口撞车。
 *
 * 主线程在这里只做三件事：
 *   1) 持有 SourceWorkerHost（真正的猫源只在 Worker 里加载，切源 = terminate 旧 Worker +
 *      新起一个 Worker，天然无模块级单例残留，从根上修复「切源后菜单还是旧源」）；
 *   2) 注册 19789 控制端点（ping / reload / events），把 Native 的 reload 载荷转成
 *      sourceHost 的 run/stop/probe/reset 命令；
 *   3) 失败兜底：新源起不来 → 用旧脚本「新起一个 Worker」回滚；连续失败 → Safe Mode
 *      （19788 仅提供空 /config，磁盘主脚本与站点清单都不动）。
 *
 * 强约束：
 *   - 本文件绝不 require / compile 猫源脚本，源码内不出现任何写死的源路径；
 *     所有脚本路径来自 Native 的 reload 载荷。
 *   - 必须是主线程：Worker 里加载本文件属于配置错误，立即抛错。
 *   - 不改 md5 源下载的 index.js 一个字节：per-run 包视图里用只读副本 + stub config。
 */
'use strict';

const { isMainThread } = require('worker_threads');
if (!isMainThread) {
  throw new Error('catflix-host.js must run on the main thread, not inside a source worker');
}

const http = require('http');
const net = require('net');
const path = require('path');
const fs = require('fs');
const { SourceWorkerHost } = require('./source-worker-host');
const { validateRunIdentity } = require('./source-runtime-protocol');

const CONTROL_PORT = 19789;
const BUSINESS_PORT = 19788;
const STARTUP_TIMEOUT_MS = 30_000;
// v63：终止后端口释放的等待预算。nodejs-mobile 的 worker.terminate() 可能延迟触发 exit，
// 旧 Worker 的 fastify.close() 还会被 QuarkPlay 等长连接拖住；必须确认 19788 真正空闲再
// 起新 Worker，否则新源 listen(19788) 撞 EADDRINUSE → 反复换端口 → 30s startup 超时 → SafeMode。
const PORT_RELEASE_TIMEOUT_MS = 8_000;
const PORT_POLL_INTERVAL_MS = 150;
const EVENT_QUEUE_MAX = 200;
const SAFE_MODE_CONFIG_BODY = JSON.stringify({ video: { sites: [] } });

let controlState = 'ready';           // ready / reloading / rolled_back / safe_mode
let generation = 0;                   // 本进程已成功启动的 run 代数（响应 X-CatFlix-Reload-Generation）
let activeRunID = '';                 // 当前业务 runID（响应 X-CatFlix-Run-Id）
let consecutiveFailures = 0;
let safeServer = null;
const eventQueue = [];
const runWaiters = new Map();          // runID -> { resolve, reject, timer }
let commandQueue = Promise.resolve();  // 串行化 run/stop/reset，避免并发启停竞态

function hostLog(message) {
  try { console.error(`[catflix-host] ${message}`); } catch (e) {}
}

function pushEvent(event) {
  try {
    eventQueue.push({ ...event, at: Date.now() });
    if (eventQueue.length > EVENT_QUEUE_MAX) {
      eventQueue.splice(0, eventQueue.length - EVENT_QUEUE_MAX);
    }
  } catch (e) {}
}

/// SourceWorkerHost 的事件回调：既入队供 /events 取证，也唤醒 run 等待者。
const sourceHost = new SourceWorkerHost({
  onEvent: event => {
    pushEvent(event);
    const waiter = runWaiters.get(event.runID);
    if (!waiter) return;
    if (event.type === 'sourceReady') {
      clearTimeout(waiter.timer);
      runWaiters.delete(event.runID);
      waiter.resolve({ ok: true, port: event.port, event });
    } else if (event.type === 'sourceFailed' || event.type === 'sourceRuntimeFailed') {
      clearTimeout(waiter.timer);
      runWaiters.delete(event.runID);
      waiter.resolve({
        ok: false,
        // R166：500 字符只剩报错首行、看不出编译路线，放大到 2000 带堆栈。
        error: (event.error || 'source failed').toString().slice(0, 2000),
        event,
      });
    } else if (event.type === 'sourceStopComplete' && waiter.stopping) {
      clearTimeout(waiter.timer);
      runWaiters.delete(event.runID);
      waiter.resolve({ ok: true, stopped: true, event });
    }
  },
  onHostError: error => hostLog('SourceWorkerHost error: ' + (error && (error.stack || error.message) || error)),
});

/**
 * 为一次 run 准备「不可变事务包视图」。
 * MiraPlay runtime 的 loadSource 从 <sourcePath>/index.js 与 <sourcePath>/index.config.js
 * 读取并编译，但把虚拟 __filename 指向 <sourceCompatibilityPath>，从而保留旧源的
 * __dirname / require('./index.config.js') / fs 相对路径语义。
 * CatFlix 的源是单个 6.6MB 脚本：这里为每个 runID 生成一个只读副本目录，
 * 内容逐字节复制（不改 md5 源一个字节），并补一个空 config stub。
 */
function preparePackageView(command) {
  const runDir = path.join(command.sourceHome, '.source-runs', command.runID);
  fs.mkdirSync(runDir, { recursive: true });
  const target = path.join(runDir, 'index.js');
  if (!fs.existsSync(target)) {
    fs.copyFileSync(command.sourcePath, target);
    fs.chmodSync(target, 0o444);
  }
  const configTarget = path.join(runDir, 'index.config.js');
  if (!fs.existsSync(configTarget)) {
    fs.writeFileSync(configTarget, 'module.exports = {};\n', { mode: 0o444 });
  }
  return {
    sourcePath: runDir,
    sourceCompatibilityPath: command.sourceCompatibilityPath,
  };
}

/// 构造 SourceWorkerHost.start 所需命令；路径全部来自载荷，不写死。
function buildCommand(data, overrides) {
  const sourceHome = data.sourceHome;
  const sourceCompatibilityPath = data.sourceCompatibilityPath || sourceHome;
  const base = {
    sourceID: data.sourceID,
    runID: data.runID,
    generation: data.generation,
    sourcePath: data.scriptPath,
    sourceHome,
    sourceCompatibilityPath,
    nativeServerPort: data.nativeServerPort || BUSINESS_PORT,
    workerEntryPath: path.join(__dirname, 'source-worker-runtime.js'),
    moduleSearchPaths: [sourceHome],
  };
  return Object.assign(base, overrides || {});
}

/// 等待某个 runID 的 sourceReady / sourceFailed / stopComplete，带超时。
function waitForRun(runID, stopOnly, timeoutMs) {
  return new Promise(resolve => {
    const timer = setTimeout(() => {
      if (runWaiters.delete(runID)) {
        resolve({ ok: false, error: 'source startup/stop timed out', timeout: true });
      }
    }, timeoutMs);
    runWaiters.set(runID, { resolve, timer, stopping: Boolean(stopOnly) });
  });
}

/// 计算严格单调递增的 generation：同时参考 Swift 传值、本进程已用值和
/// RunIdentityState 内部已见过的最大值，杜绝回滚/重放导致的 "stale start command"。
function nextGeneration(requested) {
  const requestedGen = Number.isSafeInteger(requested) && requested > 0 ? requested : 0;
  const internalLatest = Number.isSafeInteger(sourceHost.identity.latestGeneration)
    ? sourceHost.identity.latestGeneration : 0;
  const gen = Math.max(requestedGen, internalLatest + 1, generation + 1);
  return gen;
}

/// 真正启动一个 Worker 并等它就绪。成功返回 {ok:true, port}，失败返回 {ok:false,error}。
/// v63：起 Worker 前先确认业务端口空闲——这是「terminate 不等待 exit」缺陷的最后一道门闩，
/// 首发与回滚两条路径都经过这里，避免新源 listen 撞旧源的残留端口。
async function startAndWait(command) {
  const port = command.nativeServerPort || BUSINESS_PORT;
  const released = await waitForBusinessPortFree(port, PORT_RELEASE_TIMEOUT_MS);
  if (!released) {
    return { ok: false, error: 'business port ' + port + ' still in use before start' };
  }
  const view = preparePackageView(command);
  const finalCommand = Object.assign({}, command, view);
  const waited = waitForRun(command.runID, false, STARTUP_TIMEOUT_MS);
  let started;
  try {
    started = sourceHost.start(finalCommand);
  } catch (e) {
    const w = runWaiters.get(command.runID);
    if (w) { clearTimeout(w.timer); runWaiters.delete(command.runID); }
    return { ok: false, error: (e && e.message || String(e)).toString().slice(0, 500) };
  }
  void started;
  return waited;
}

/// v63：探测业务端口是否空闲。用一次真实 bind 判定，而不是假设 terminate 后端口立即可用。
/// 返回 true=空闲；false=仍被占用（超时）。
function isBusinessPortFree(port) {
  return new Promise(resolve => {
    const probe = net.createServer();
    probe.unref();
    probe.once('error', () => { try { probe.close(); } catch (e) {} resolve(false); });
    try {
      probe.listen(port, '127.0.0.1', () => {
        probe.close(() => resolve(true));
      });
    } catch (e) {
      resolve(false);
    }
  });
}

/// v63：等待业务端口释放到可绑定状态。nodejs-mobile 上 terminate/exit 与 fastify.close
/// 存在延迟；切源必须等 19788 真正空出来，否则新 Worker 的源脚本 listen 撞端口并换端口，
/// 导致 sourceReady 永远不来（表现为 source startup/stop timed out → SafeMode）。
async function waitForBusinessPortFree(port, timeoutMs) {
  const deadline = Date.now() + Math.max(1, timeoutMs);
  for (;;) {
    if (await isBusinessPortFree(port)) return true;
    if (Date.now() >= deadline) return false;
    await new Promise(resolve => setTimeout(resolve, PORT_POLL_INTERVAL_MS));
  }
}

/// 停掉当前活动 Worker（幂等：没有活动实例直接返回 ok）。
/// v63：stop 完成事件之后，追加「端口释放门闩」，确保返回时 19788 已空闲。
async function stopActiveIfAny() {
  const active = sourceHost.active;
  if (!active) {
    // 无活动 Worker 也可能残留占用（如上一轮换端口后的孤儿）：仍等端口空闲。
    const released = await waitForBusinessPortFree(BUSINESS_PORT, PORT_RELEASE_TIMEOUT_MS);
    return { ok: released, stopped: false, portReleased: released };
  }
  const id = {
    sourceID: active.sourceID,
    runID: active.runID,
    generation: active.generation,
  };
  const waited = waitForRun(active.runID, true, 5000);
  try {
    await sourceHost.stop(id);
  } catch (e) {
    const w = runWaiters.get(active.runID);
    if (w) { clearTimeout(w.timer); runWaiters.delete(active.runID); }
    return { ok: false, error: (e && e.message || String(e)).toString().slice(0, 500) };
  }
  const stopResult = await waited;
  // 即便 stopComplete 已到，也必须以端口可绑定为准（terminate/exit 可能尚未完成）。
  const released = await waitForBusinessPortFree(BUSINESS_PORT, PORT_RELEASE_TIMEOUT_MS);
  if (!released) {
    hostLog('警告：停止旧源后 19788 在 ' + PORT_RELEASE_TIMEOUT_MS + 'ms 内仍被占用');
  }
  return {
    ok: Boolean(stopResult && stopResult.ok) && released,
    stopped: true,
    portReleased: released,
    error: released ? (stopResult && stopResult.error) : 'business port 19788 not released after stop',
  };
}

/// Safe Mode：主线程起一个最小 server 占 19788，只提供空 /config + /health。
async function startSafeServer(sourceHome) {
  try { await stopActiveIfAny(); } catch (e) {}
  if (safeServer && safeServer.listening) return true;
  const server = http.createServer((req, res) => {
    let pathname = '';
    try { pathname = new URL(req.url, 'http://127.0.0.1').pathname; }
    catch (e) { pathname = String(req.url || '').split('?')[0]; }
    try { res.setHeader('Content-Type', 'application/json; charset=utf-8'); } catch (e) {}
    try { res.setHeader('X-CatFlix-Instance-Tag', process.env.CATFLIX_INSTANCE_TAG || ''); } catch (e) {}
    if ((pathname === '/config' || pathname === '/health') && req.method === 'GET') {
      res.writeHead(200);
      res.end(pathname === '/config' ? SAFE_MODE_CONFIG_BODY : JSON.stringify({ ok: true }));
      return;
    }
    res.writeHead(404);
    res.end(JSON.stringify({ ok: false, error: 'not found' }));
  });
  return new Promise(resolve => {
    let done = false;
    const finish = ok => { if (!done) { done = true; resolve(ok); } };
    server.once('error', () => finish(false));
    try { server.listen(BUSINESS_PORT, '127.0.0.1', () => finish(true)); }
    catch (e) { finish(false); }
  }).then(ok => {
    if (ok) {
      safeServer = server;
      controlState = 'safe_mode';
      hostLog('Safe Mode 已监听 19788（空 /config）');
    }
    return ok;
  });
}

async function closeSafeServerIfAny() {
  if (!safeServer) return;
  const s = safeServer;
  safeServer = null;
  try { await new Promise(resolve => { s.close(() => resolve()); setTimeout(resolve, 500); }); }
  catch (e) {}
}

/**
 * run：串行停旧 → 起新 Worker → 等就绪；失败则用旧脚本新起一个 Worker 回滚。
 * 返回 { ok, generation, tag, state, port, error }。
 */
async function runSource(data) {
  await closeSafeServerIfAny();
  if (sourceHost.active) {
    const stopped = await stopActiveIfAny();
    if (!stopped.ok) {
      hostLog('停旧源失败，仍继续尝试起新源: ' + (stopped.error || ''));
    }
  }

  const finalGeneration = nextGeneration(data.generation);
  const tag = data.runID || '';
  const command = buildCommand(data, { generation: finalGeneration });

  const result = await startAndWait(command);
  if (result.ok) {
    generation = finalGeneration;
    activeRunID = tag;
    consecutiveFailures = 0;
    controlState = 'ready';
    return { ok: true, generation, tag, state: 'ready', port: result.port };
  }

  // 新源失败：用旧脚本（fallbackScriptPath）「新起一个 Worker」回滚。
  hostLog('新源启动失败，尝试用旧脚本新起 Worker 回滚: ' + (result.error || ''));
  const fallback = data.fallbackScriptPath;
  if (!fallback) {
    consecutiveFailures += 1;
    if (consecutiveFailures >= 2) await startSafeServer(data.sourceHome);
    return {
      ok: false, generation, tag,
      state: controlState === 'safe_mode' ? 'safe_mode' : 'rolled_back',
      error: result.error || 'new source failed',
    };
  }
  const rollbackData = Object.assign({}, data, {
    scriptPath: fallback,
    runID: data.runID + '_rb',
    sourceID: data.sourceID,
    generation: finalGeneration + 1,
  });
  const rollback = await startAndWait(buildCommand(rollbackData));
  if (rollback.ok) {
    generation = finalGeneration + 1;
    activeRunID = rollbackData.runID;
    consecutiveFailures = 0;
    controlState = 'rolled_back';
    return {
      ok: false, generation, tag, state: 'rolled_back',
      error: result.error || 'new source failed; rolled back',
    };
  }
  // 回滚也失败 → Safe Mode（19788 空 /config），清单不变。
  consecutiveFailures += 1;
  await startSafeServer(data.sourceHome);
  return {
    ok: false, generation, tag,
    state: controlState === 'safe_mode' ? 'safe_mode' : 'rolled_back',
    error: result.error || 'new source failed and rollback failed',
  };
}

function handleReload(data) {
  const action = data && data.action ? String(data.action) : 'run';
  if (action === 'run') {
    try { validateRunIdentity(data); }
    catch (e) {
      return Promise.resolve({
        ok: false, generation, tag: '', state: controlState,
        error: 'invalid run identity: ' + (e && e.message || e),
      });
    }
    controlState = 'reloading';
    const p = commandQueue.then(() => runSource(data)).catch(e => {
      controlState = 'ready';
      return {
        ok: false, generation, tag: data.runID || '', state: controlState,
        error: (e && e.message || String(e)).toString().slice(0, 500),
      };
    });
    commandQueue = p.catch(() => {});
    return p;
  }
  if (action === 'stop') {
    const p = commandQueue.then(() => stopActiveIfAny()).then(r => ({
      ok: r.ok, generation, tag: activeRunID, state: 'ready',
      error: r.error || (r.ok ? undefined : 'stop failed'),
    }));
    commandQueue = p.catch(() => {});
    return p;
  }
  if (action === 'probe') {
    if (!sourceHost.active) {
      return Promise.resolve({ ok: false, generation, tag: activeRunID, state: controlState, error: 'no active source' });
    }
    const id = {
      sourceID: sourceHost.active.sourceID,
      runID: sourceHost.active.runID,
      generation: sourceHost.active.generation,
      requestId: data.requestId || ('probe-' + Date.now()),
    };
    return sourceHost.probe(id).then(
      () => ({ ok: true, generation, tag: activeRunID, state: controlState }),
      e => ({ ok: false, generation, tag: activeRunID, state: controlState,
              error: (e && e.message || String(e)).toString().slice(0, 500) })
    );
  }
  if (action === 'reset') {
    const p = commandQueue
      .then(() => stopActiveIfAny())
      .then(() => ({ ok: true, generation, tag: activeRunID, state: 'ready' }));
    commandQueue = p.catch(() => {});
    return p;
  }
  // ping / 未知动作：仅回心跳。
  return Promise.resolve({ ok: true, generation, tag: activeRunID, state: controlState });
}

function sendJSON(res, status, payload) {
  try {
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    res.setHeader('X-CatFlix-Reload-Generation', String(generation));
    if (activeRunID) res.setHeader('X-CatFlix-Run-Id', activeRunID);
    res.writeHead(status);
    res.end(JSON.stringify(payload));
  } catch (e) {
    try { res.end(); } catch (e2) {}
  }
}

function handleRequest(req, res) {
  let pathname = '';
  try { pathname = new URL(req.url, 'http://127.0.0.1').pathname; }
  catch (e) { pathname = String(req.url || '').split('?')[0]; }

  if (pathname === '/__catflix_ping' && req.method === 'GET') {
    sendJSON(res, 200, { ok: true, generation, tag: activeRunID, state: controlState });
    return;
  }
  if (pathname === '/__catflix_events' && req.method === 'GET') {
    sendJSON(res, 200, { ok: true, events: eventQueue.slice() });
    return;
  }
  if (pathname === '/__catflix_reload' && req.method === 'POST') {
    let raw = '';
    req.on('data', chunk => { if (raw.length < 1024 * 1024) raw += chunk.toString(); });
    req.on('error', () => { try { res.end(); } catch (e) {} });
    req.on('end', () => {
      let data = {};
      try { data = JSON.parse(raw || '{}'); } catch (e) {}
      // 载荷校验：run 必须带 sourceID/runID/generation/scriptPath。
      if (data.action !== 'stop' && data.action !== 'probe' && data.action !== 'reset' && data.action !== 'ping') {
        const missing = ['sourceID', 'runID', 'generation', 'scriptPath']
          .filter(k => data[k] === undefined || data[k] === null || data[k] === '');
        if (missing.length) {
          sendJSON(res, 400, { ok: false, generation, tag: '', state: controlState,
                               error: 'missing payload fields: ' + missing.join(',') });
          return;
        }
      }
      Promise.resolve(handleReload(data)).then(result => {
        sendJSON(res, result.ok ? 200 : 500, result);
      }).catch(e => {
        sendJSON(res, 500, { ok: false, generation, tag: '', state: controlState,
                             error: (e && e.message || String(e)).toString().slice(0, 500) });
      });
    });
    return;
  }
  sendJSON(res, 404, { ok: false, error: 'not found' });
}

function installControlServer() {
  const configured = Number(process.env.CATFLIX_CONTROL_PORT || CONTROL_PORT);
  const port = (Number.isFinite(configured) && configured > 0) ? configured : CONTROL_PORT;
  const server = http.createServer(handleRequest);
  server.on('clientError', (err, socket) => {
    try { socket.end('HTTP/1.1 400 Bad Request\r\n\r\n'); } catch (e) {}
  });
  server.on('error', e => hostLog('控制端点绑定失败: ' + (e && e.message || e)));
  server.listen(port, '127.0.0.1', () => hostLog('控制端点已监听 127.0.0.1:' + port));
  return server;
}

const controlServer = installControlServer();

/// 冷启动：主线程不再加载源，宿主按 Swift 注入的初始脚本提示自主拉起第一个 Worker。
/// 只有 CATFLIX_INITIAL_SCRIPT 存在时才自启；换源完全由 /__catflix_reload 驱动。
function autoStartInitialSource() {
  const scriptPath = process.env.CATFLIX_INITIAL_SCRIPT || '';
  if (!scriptPath) return;
  const sourceHome = process.env.HOME || path.dirname(scriptPath);
  const sourceCompatibilityPath = path.dirname(scriptPath);
  const bootRunID = 'boot-' + Date.now().toString(36);
  hostLog('冷启动自启源 Worker: ' + scriptPath + ' runID=' + bootRunID);
  const data = {
    action: 'run',
    sourceID: 'catflix-boot',
    runID: bootRunID,
    generation: 1,
    scriptPath,
    fallbackScriptPath: undefined,
    sourceHome,
    sourceCompatibilityPath,
    nativeServerPort: Number(process.env.PORT || process.env.DEV_HTTP_PORT || BUSINESS_PORT),
  };
  commandQueue = commandQueue.then(() => runSource(data)).then(result => {
    hostLog('冷启动源 Worker 结果: ok=' + result.ok + ' state=' + result.state
      + ' generation=' + result.generation);
  }).catch(e => hostLog('冷启动源 Worker 异常: ' + (e && e.message || e)));
}

setTimeout(autoStartInitialSource, 0);

process.on('uncaughtException', err => {
  hostLog('uncaughtException: ' + (err && (err.stack || String(err))));
});
process.on('unhandledRejection', err => {
  hostLog('unhandledRejection: ' + (err && (err.stack || String(err))));
});

// 暴露给 engine-boot / 诊断用的最小桥；不导出任何源路径。
module.exports = {
  sourceHost,
  getGeneration: () => generation,
  getActiveRunID: () => activeRunID,
  getControlState: () => controlState,
  controlServer,
};
