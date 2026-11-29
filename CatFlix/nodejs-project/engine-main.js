/*
 * engine-main.js — CatFlix 的 Node 引擎宿主（移植自 MiraPlay 的 SourceWorkerHost）
 *
 * 架构与 MiraPlay 完全一致：
 *
 *   Swift ──HTTP──> 猫源 Fastify 服务（127.0.0.1:PORT）
 *                        ▲
 *                        │ 由 source-worker-runtime 注入 catServerFactory 创建
 *                   Worker 线程（source-worker-runtime.js）
 *                        ▲ MessagePort 控制通道
 *                  本文件（宿主，跑在主线程）
 *
 * 好处：
 *   1) 猫源任何 JS 崩溃只让 Worker 退出，主线程与 App 都活着；
 *   2) 与 MiraPlay 共用同一套 runtime / 守护模块，源行为完全一致
 *      （catServerFactory、catDartServerPort、只读源文件保护、子 Worker 继承）；
 *   3) Worker 起不来时自动降级为主线程直接跑源，保证"至少能用"。
 *
 * 与 MiraPlay 的差异：MiraPlay 的原生桥是编译进二进制的 myaddon，这里改成本地
 * HTTP /msg 服务，行为等价（源的 messageToDart 调用能拿到 200 与 JSON）。
 */
'use strict';

const { Worker } = require('worker_threads');
const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = Number(process.env.PORT) || 19788;
const sourceDir = path.join(__dirname, 'pkg');
const compatDir = path.join(__dirname, 'home');
const runtimePath = path.join(__dirname, 'source-worker-runtime.js');
const diagPath = process.env.CATFLIX_DIAG || path.join(__dirname, 'engine-diag.log');

const STABLE_MS = 20000;
const MAX_BACKOFF_MS = 30000;
const START_TIMEOUT_MS = 25000;

let generation = 0;
let worker = null;
let controlPort = null;
let nativePort = 0;
let nativeServer = null;
let startedAt = 0;
let earlyFailures = 0;
let stopped = false;
let fellBackToMain = false;
let ready = false;

function log(msg) {
  const line = '[' + new Date().toISOString() + '] ' + msg;
  try { fs.appendFileSync(diagPath, line + '\n'); } catch (e) {}
  try { console.log('[engine] ' + msg); } catch (e) {}
}

// ── 本地 /msg 服务：等价于 MiraPlay 的原生桥 ────────────────────────────────
function startNativeServer() {
  try {
    nativeServer = http.createServer((req, res) => {
      if (req.method !== 'POST') { res.writeHead(404); res.end(''); return; }
      let body = '';
      req.on('data', (c) => { if (body.length < 65536) body += c; });
      req.on('end', () => {
        let action = '';
        try { action = JSON.parse(body || '{}').action || ''; } catch (e) {}
        if (action) log('源 → 原生消息: ' + action);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        // queryProfile 返回云档案；没有云端时返回空对象即"本地档案"
        res.end('{}');
      });
    });
    nativeServer.on('error', (e) => log('原生消息服务异常: ' + (e && e.message)));
    nativeServer.listen(0, '127.0.0.1', () => {
      const addr = nativeServer.address();
      nativePort = addr && typeof addr === 'object' ? addr.port : 0;
      log('原生消息服务已监听 127.0.0.1:' + nativePort);
    });
  } catch (e) {
    log('原生消息服务启动失败（不影响源）: ' + (e && e.message));
    nativePort = PORT;
  }
}

// ── 主线程降级：直接把源 require 进来并 start() ─────────────────────────────
function fallbackToMainThread(reason) {
  if (fellBackToMain || stopped) return;
  fellBackToMain = true;
  log('降级为主线程运行源，原因: ' + reason);
  try {
    const entry = path.join(sourceDir, 'index.js');
    const mod = require(entry);
    if (mod && typeof mod.start === 'function') {
      const ret = mod.start();
      if (ret && typeof ret.then === 'function') {
        ret.catch((e) => log('主线程源 start 失败: ' + (e && (e.stack || e.message) || e)));
      }
      log('主线程源 start() 已调用');
    } else {
      log('❌ 源没有导出 start()，无法启动');
    }
  } catch (e) {
    log('❌ 主线程加载源失败: ' + (e && (e.stack || e.message) || e));
  }
}

function scheduleRestart(reason) {
  if (stopped) return;
  const lived = startedAt ? Date.now() - startedAt : 0;
  if (lived >= STABLE_MS) earlyFailures = 0; else earlyFailures += 1;
  const delay = Math.min(1000 * Math.pow(2, Math.max(0, earlyFailures - 1)), MAX_BACKOFF_MS);
  log('将在 ' + delay + 'ms 后重启 Worker（' + reason + '，连续早崩=' + earlyFailures + '）');
  setTimeout(spawnWorker, delay);
}

function spawnWorker() {
  if (stopped) return;
  generation += 1;
  const identity = { sourceID: 'catflix', runID: 'run-' + generation, generation: generation };
  let w;
  try {
    w = new Worker(runtimePath, {
      workerData: identity,
      env: Object.assign({}, process.env, { NODE_PATH: compatDir }),
    });
  } catch (e) {
    log('❌ 创建 Worker 失败: ' + (e && (e.stack || e.message) || e));
    fallbackToMainThread('Worker 无法创建');
    return;
  }
  worker = w;
  startedAt = Date.now();
  ready = false;
  log('Worker 已启动（第 ' + generation + ' 代）');

  const timer = setTimeout(() => {
    if (ready) return;
    log('Worker 启动超时，切换主线程');
    try { w.terminate(); } catch (e) {}
    fallbackToMainThread('Worker 启动超时');
  }, START_TIMEOUT_MS);

  w.on('message', (msg) => {
    if (!msg || typeof msg !== 'object') return;
    if (msg.type === 'sourceRuntimeControlChannel' && msg.port) {
      controlPort = msg.port;
      controlPort.on('message', onControlMessage);
      controlPort.start();
      controlPort.postMessage({
        type: 'initialize',
        sourcePath: sourceDir,
        sourceCompatibilityPath: compatDir,
        nativeServerPort: nativePort || PORT,
        moduleSearchPaths: [sourceDir, __dirname],
      });
      log('已下发 initialize');
    }
  });

  w.on('error', (e) => {
    log('Worker 崩溃（已隔离，主线程存活）: ' + (e && (e.stack || e.message) || e));
  });

  w.on('exit', (code) => {
    clearTimeout(timer);
    log('Worker 退出 code=' + code + '，存活 ' + (Date.now() - startedAt) + 'ms');
    controlPort = null;
    if (stopped) return;
    if (!ready && earlyFailures >= 2) {
      fallbackToMainThread('Worker 连续启动失败');
    } else {
      scheduleRestart('Worker 退出');
    }
  });
}

function onControlMessage(msg) {
  if (!msg || typeof msg !== 'object') return;
  switch (msg.type) {
    case 'sourceLoading':
      log('源开始加载…');
      break;
    case 'sourceServerListening':
      log('源 HTTP 服务已监听端口 ' + msg.port);
      break;
    case 'sourceReady':
      ready = true;
      log('✅ 源就绪，端口 ' + msg.port + '（Swift 轮询 /health 即可）');
      break;
    case 'sourceFailed':
    case 'sourceRuntimeFailed':
      log('❌ 源失败 [' + (msg.phase || '') + ']: ' + (msg.error || ''));
      if (msg.phase === 'load') fallbackToMainThread('源加载失败');
      break;
    case 'sourceStopComplete':
      log('源已停止');
      break;
    case 'sourceExited':
      log('源退出 code=' + msg.exitCode);
      break;
    case 'sourceStopFailed':
      log('源停止失败: ' + (msg.error || ''));
      break;
    default:
      break;
  }
}

process.on('uncaughtException', (e) => {
  log('主线程 uncaughtException（已捕获，App 不崩）: ' + (e && (e.stack || e.message) || e));
});
process.on('unhandledRejection', (e) => {
  log('主线程 unhandledRejection（已捕获）: ' + (e && (e.stack || e.message) || e));
});

function shutdown() {
  stopped = true;
  try { controlPort && controlPort.postMessage({ type: 'stop' }); } catch (e) {}
  setTimeout(() => { try { worker && worker.terminate(); } catch (e) {} }, 300);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

try {
  fs.mkdirSync(sourceDir, { recursive: true });
  fs.mkdirSync(compatDir, { recursive: true });
} catch (e) {}

startNativeServer();
spawnWorker();
setInterval(function () {}, 1 << 30); // 保持主线程事件循环
