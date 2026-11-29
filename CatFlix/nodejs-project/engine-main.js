/*
 * engine-main.js — CatFlix Node 引擎入口（移植自 MiraPlay / iOS Node 最佳实践）。
 *
 * 两个关键设计：
 * 1) worker 隔离：猫源 index.js 跑在 worker 线程，而非主线程。猫源是 6.6MB
 *    Fastify 服务，内部未捕获异常多；放 worker 后崩溃只让 worker 退出，主线程
 *    继续存活，Swift 侧最多看到接口失败（提示"源不可用"），绝不闪退。
 * 2) 指数退避重启：iOS 一个进程里 Node 只能启动一次，也不允许重启进程。
 *    因此崩溃恢复只能在进程内做——终止 worker 再起新的（新 V8 isolate、
 *    新模块缓存，端口不变）。连续早崩按 1s→2s→4s… 最长 30s 退避，稳定运行
 *    一段时间后重置退避计数。这与 MiraPlay 的 SourceWorkerHost 思路一致。
 */
'use strict';

const { Worker } = require('worker_threads');
const path = require('path');
const fs = require('fs');

const entry = path.join(__dirname, 'index.js');
const diagPath = process.env.CATFLIX_DIAG || path.join(__dirname, 'engine-diag.log');

const STABLE_MS = 20000;      // worker 存活超过此值视作"稳定"，重置退避
const MAX_BACKOFF_MS = 30000; // 最大退避 30s

let worker = null;
let consecutiveEarly = 0;
let startedAt = 0;
let stopped = false;

function diag(msg) {
  try {
    fs.appendFileSync(diagPath, '[' + new Date().toISOString() + '] ' + msg + '\n');
  } catch (e) {}
}

function backoffMs(n) {
  const ms = Math.min(1000 * Math.pow(2, Math.max(0, n - 1)), MAX_BACKOFF_MS);
  return ms;
}

function spawnWorker() {
  if (stopped) return;
  const bootPath = path.join(__dirname, 'engine-boot.js');
  const fsx = fs.existsSync(bootPath);

  function makeWorker(withGuard) {
    const opts = {
      argv: [process.argv[0], entry],
      env: process.env,
      resourceLimits: { maxOldGenerationSizeMb: 512 },
    };
    // 关键：--require 只在主进程启动时执行一次，不会自动作用于 worker。
    // 必须通过 execArgv 显式把保护脚本注入 worker，猫源才会受双层保护。
    if (withGuard && fsx) opts.execArgv = ['--require=' + bootPath];
    return new Worker(entry, opts);
  }

  try {
    worker = makeWorker(true);
  } catch (e) {
    // 某些 nodejs-mobile 构建可能不接受 execArgv 的 --require；降级为不带保护
    // 启动，至少让猫源能跑（主线程仍受 NODE_OPTIONS 保护），不要因此起不来。
    diag('带保护启动 worker 失败，降级重试: ' + (e && (e.message || e)));
    try {
      worker = makeWorker(false);
    } catch (e2) {
      diag('降级启动 worker 仍失败: ' + (e2 && (e2.message || e2)));
      scheduleRestart();
      return;
    }
  }
  startedAt = Date.now();
  diag('worker 已启动（连续早崩计数=' + consecutiveEarly + '），entry=' + entry);

  worker.on('error', (e) => {
    diag('worker 崩溃(已隔离，主线程存活): ' + (e && (e.stack || e.message) || e));
  });
  worker.on('exit', (code) => {
    const lived = Date.now() - startedAt;
    diag('worker 退出 code=' + code + '，存活 ' + lived + 'ms');
    if (lived >= STABLE_MS) {
      consecutiveEarly = 0; // 稳定运行过，重置退避
    } else {
      consecutiveEarly += 1;
    }
    scheduleRestart();
  });
  worker.on('message', (m) => {
    diag('worker message: ' + (typeof m === 'string' ? m : JSON.stringify(m)));
  });
}

function scheduleRestart() {
  if (stopped) return;
  const delay = backoffMs(consecutiveEarly);
  diag('将在 ' + delay + 'ms 后重启 worker（指数退避，连续早崩=' + consecutiveEarly + '）');
  setTimeout(spawnWorker, delay);
}

process.on('uncaughtException', (e) => {
  diag('主线程 uncaughtException(已捕获): ' + (e && (e.stack || e.message) || e));
});
process.on('unhandledRejection', (e) => {
  diag('主线程 unhandledRejection(已捕获): ' + (e && (e.stack || e.message) || e));
});
process.on('SIGTERM', () => { stopped = true; try { worker && worker.terminate(); } catch (e) {} });
process.on('SIGINT', () => { stopped = true; try { worker && worker.terminate(); } catch (e) {} });

spawnWorker();
setInterval(() => {}, 1 << 30); // 主线程保持事件循环
