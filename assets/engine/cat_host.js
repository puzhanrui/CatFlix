// 猫源（CatVod nodejs 源）的宿主：跑在用户自己安装的 Node.js 里，由 NodeRuntime.kt 启动。
// 参数：控制端口、口令、临时目录。每个源在自己的 Worker 里运行（它们都往 globalThis 上挂东西，放一起会打架），
// 源自己起一个 HTTP 服务，这里只负责启动它并把端口告诉应用。
const http = require('http');
const { Worker } = require('worker_threads');

const [controlPort, token, tmpDir, watch] = process.argv.slice(2);
if (tmpDir) process.env.TMPDIR = tmpDir;
// 电脑版（子进程）：应用退出后标准输入断开，跟着退出；手机上不传这个参数
if (watch === 'stdin') process.stdin.on('end', () => process.exit(0)).on('error', () => process.exit(0)).resume();
process.on('uncaughtException', (e) => console.error('host uncaught', e && e.stack || e));
process.on('unhandledRejection', (e) => console.error('host rejection', e && e.stack || e));

const workerCode = `
const { parentPort, workerData } = require('worker_threads');
const http = require('http');
const path = require('path');
const fs = require('fs');
fs.mkdirSync(process.env.NODE_PATH, { recursive: true });
// 源用这两个全局函数向宿主要 HTTP 服务、问应用的消息端口（没有，返回 0）
globalThis.catServerFactory = (handle) => {
  const server = http.createServer((req, res) => handle(req, res));
  server.on('listening', () => parentPort.postMessage({ port: server.address().port }));
  return server;
};
globalThis.catDartServerPort = () => 0;
// R117：出站请求诊断 + Telegram 域 UA 补齐。TG搜 引擎 200 返回空，
// 需区分源没发请求/被 t.me 拦/响应形态。只记 host、路径类别、
// 方法、状态、字节数、UA/cookie 有无，不记完整带参 URL/cookie/关键词。
const __cfBrowserUA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 15_3_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.4 Mobile/15E148 Safari/604.1';
function __cfPathCat(u) {
  try {
    const seg = new URL(u).pathname.split('/').filter(Boolean);
    if (!seg.length) return 'root';
    const first = seg[0].replace(/[^A-Za-z0-9_-]/g, '').slice(0, 24);
    return first || 'other';
  } catch (_) { return 'unparsed'; }
}
function __cfIsTelegram(host) {
  return host === 't.me' || host === 'telegram.me' || host.endsWith('.telegram.org') || host === 'telegram.org';
}
function __cfRecord(rec) {
  try { parentPort.postMessage({ outbound: rec }); } catch (_) {}
}
(function __cfInstrument() {
  const https = require('https');
  for (const mod of [http, https]) {
    const origRequest = mod.request;
    mod.request = function (...args) {
      const started = Date.now();
      let urlStr = '', method = 'GET', headers = {};
      try {
        const a0 = args[0], a1 = args[1];
        const opts = (a0 && typeof a0 === 'object' && !(a0 instanceof URL)) ? a0
          : (a1 && typeof a1 === 'object' && typeof a1 !== 'function') ? a1 : {};
        if (typeof a0 === 'string' || a0 instanceof URL) urlStr = String(a0);
        else if (opts.href) urlStr = String(opts.href);
        else urlStr = (opts.protocol || (mod === https ? 'https:' : 'http:')) + '//' +
          (opts.hostname || opts.host || '') + (opts.path || '/');
        method = String(opts.method || 'GET').toUpperCase();
        headers = opts.headers || {};
        const host = new URL(urlStr).hostname;
        const hasUA = Object.keys(headers).some((k) => k.toLowerCase() === 'user-agent');
        if (!hasUA && __cfIsTelegram(host)) {
          if (opts.headers) opts.headers['User-Agent'] = __cfBrowserUA;
          else opts.headers = { 'User-Agent': __cfBrowserUA };
          if (typeof a0 === 'string' || a0 instanceof URL) {
            if (typeof a1 === 'function') args.splice(1, 0, opts);
            else if (!a1) args.push(opts);
          }
        }
      } catch (_) {}
      const req = origRequest.apply(this, args);
      try {
        const host = (() => { try { return new URL(urlStr).hostname; } catch (_) { return 'unparsed'; } })();
        if (host !== '127.0.0.1' && host !== 'localhost') {
          const hasUA = Object.keys(headers).some((k) => k.toLowerCase() === 'user-agent');
          const hasCookie = Object.keys(headers).some((k) => k.toLowerCase() === 'cookie');
          req.on('response', (res) => {
            const len = Number(res.headers['content-length'] || -1);
            __cfRecord({ ts: started, host, pathCat: __cfPathCat(urlStr), method,
              status: res.statusCode || 0, bytes: Number.isFinite(len) ? len : -1,
              hasUA, hasCookie, uaAdded: !hasUA && __cfIsTelegram(host),
              ms: Date.now() - started, via: 'http' });
          });
          req.on('error', (e) => {
            __cfRecord({ ts: started, host, pathCat: __cfPathCat(urlStr), method,
              status: 0, bytes: -1, hasUA, hasCookie,
              uaAdded: !hasUA && __cfIsTelegram(host),
              ms: Date.now() - started, via: 'http',
              err: String((e && e.code) || 'error').slice(0, 32) });
          });
        }
      } catch (_) {}
      return req;
    };
    mod.get = function (...args) {
      const req = mod.request.apply(this, args);
      req.end();
      return req;
    };
  }
  if (typeof globalThis.fetch === 'function') {
    const origFetch = globalThis.fetch;
    globalThis.fetch = async function (input, init) {
      const started = Date.now();
      let urlStr = '', method = 'GET', hasUA = false, hasCookie = false, uaAdded = false;
      try {
        urlStr = typeof input === 'string' ? input : String((input && input.url) || input);
        method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        const hdrs = new Headers((init && init.headers) || (input && input.headers) || {});
        hasUA = hdrs.has('user-agent');
        hasCookie = hdrs.has('cookie');
        const host = new URL(urlStr).hostname;
        if (!hasUA && __cfIsTelegram(host)) {
          hdrs.set('user-agent', __cfBrowserUA);
          uaAdded = true;
          init = Object.assign({}, init, { headers: hdrs });
          if (typeof input !== 'string' && input && input.url) {
            input = new Request(input, init);
            init = undefined;
          }
        }
      } catch (_) {}
      const host = (() => { try { return new URL(urlStr).hostname; } catch (_) { return 'unparsed'; } })();
      try {
        const res = await origFetch.call(this, input, init);
        if (host !== '127.0.0.1' && host !== 'localhost') {
          let bytes = Number(res.headers.get('content-length') || -1);
          if (!Number.isFinite(bytes) || bytes < 0) {
            try { bytes = (await res.clone().arrayBuffer()).byteLength; } catch (_) { bytes = -1; }
          }
          __cfRecord({ ts: started, host, pathCat: __cfPathCat(urlStr), method,
            status: res.status, bytes, hasUA, hasCookie, uaAdded,
            ms: Date.now() - started, via: 'fetch' });
        }
        return res;
      } catch (e) {
        if (host !== '127.0.0.1' && host !== 'localhost') {
          __cfRecord({ ts: started, host, pathCat: __cfPathCat(urlStr), method,
            status: 0, bytes: -1, hasUA, hasCookie, uaAdded,
            ms: Date.now() - started, via: 'fetch',
            err: String((e && e.cause && e.cause.code) || (e && e.code) || 'error').slice(0, 32) });
        }
        throw e;
      }
    };
  }
})();

try {
  const configFile = path.join(workerData.dir, 'index.config.js');
  const loaded = fs.existsSync(configFile) ? require(configFile) : {};
  const source = require(path.join(workerData.dir, 'index.js'));
  if (typeof source.start !== 'function') throw new Error('index.js 没有导出 start()，不是猫源');
  Promise.resolve(source.start(loaded.default || loaded)).catch((e) =>
    parentPort.postMessage({ error: String((e && e.message) || e) }));
} catch (e) {
  parentPort.postMessage({ error: String((e && e.message) || e) });
}
`;

const sources = new Map();

// R34 修复：探测某个本地端口的 /config 是否返回合法站点清单（video.sites 非空）。
// 聚合源（如带 token 鉴权的猫爪系）会监听两个端口：管理口 /config 返回 401，
// 业务口 /config 返回 {video:{sites:[...]}}。旧版 load() 取 worker 第一个上报的
// 端口，若管理口先 listen 就会把管理口当业务口回传给 App，验活连到它拿到 401 而回滚。
function probeSites(port, timeoutMs) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (ok) => {
      if (!done) {
        done = true;
        resolve(ok);
      }
    };
    let req;
    try {
      req = http.get(
        { host: '127.0.0.1', port: port, path: '/config', timeout: timeoutMs },
        (res) => {
          if (res.statusCode !== 200) {
            res.resume();
            finish(false);
            return;
          }
          let body = '';
          res.setEncoding('utf8');
          res.on('data', (c) => {
            body += c;
            if (body.length > 4 * 1024 * 1024) {
              req.destroy();
              finish(false);
            }
          });
          res.on('end', () => {
            try {
              const j = JSON.parse(body);
              finish(
                !!(j && j.video && Array.isArray(j.video.sites) && j.video.sites.length > 0)
              );
            } catch (_) {
              finish(false);
            }
          });
        }
      );
    } catch (_) {
      finish(false);
      return;
    }
    req.on('error', () => finish(false));
    req.on('timeout', () => {
      req.destroy();
      finish(false);
    });
  });
}

// 多端口收集窗口（收齐同批上报的端口）与单端口探测超时。
// R38 O3：收集窗口 1000 → 300ms，每次 /load 省约 0.7s。窗口按新端口
// 续期（见下 setTimeout），300ms 只约束「相邻两次上报的间隔」；
// 多端口源第二口上报晚于 300ms 时会漏采、回退首口，Dart 验活再按
// 原逻辑失败回滚——需真机拿真实多端口源验证一次，见 R38 说明。
const PORT_COLLECT_WINDOW_MS = 300;
const PORT_PROBE_TIMEOUT_MS = 2000;

function load(id, dir) {
  const running = sources.get(id);
  if (running) return running.ready;
  const worker = new Worker(workerCode, {
    eval: true,
    workerData: { dir },
    // 源把数据库、配置写在 NODE_PATH 下：每个源一个目录
    env: Object.assign({}, process.env, { NODE_PATH: dir + '/data' }),
  });
  const ready = new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('源启动超时')), 60000);
    const ports = [];
    let collectTimer = null;
    let settled = false;
    const settle = async () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      const uniq = [];
      for (const p of ports) if (!uniq.includes(p)) uniq.push(p);
      // 单端口源：与旧版完全一致，直接回传第一个端口（最快路径）。
      if (uniq.length <= 1) return resolve(uniq[0] || 0);
      // 多端口源：逐个探测 /config，挑出返回合法 sites 的业务口。
      for (const p of uniq) {
        if (await probeSites(p, PORT_PROBE_TIMEOUT_MS)) return resolve(p);
      }
      // 全部探测失败：回退首个端口（Dart 侧验活按原逻辑失败并回滚，不比现状差）。
      console.error('[cat_host] multi-port probe: no port returned valid sites, ports=' + uniq.join(','));
      resolve(uniq[0]);
    };
    worker.on('message', (m) => {
      if (!m || (!m.port && !m.error)) return;
      if (m.error) {
        clearTimeout(timer);
        if (collectTimer) clearTimeout(collectTimer);
        if (!settled) {
          settled = true;
          reject(new Error(m.error));
        }
        return;
      }
      if (settled || ports.includes(m.port)) return;
      ports.push(m.port);
      // 每收到新端口就续一个收集窗口，给同一批端口上报留出时间。
      if (collectTimer) clearTimeout(collectTimer);
      collectTimer = setTimeout(settle, PORT_COLLECT_WINDOW_MS);
    });
    worker.once('error', (e) => {
      clearTimeout(timer);
      reject(e);
    });
    worker.once('exit', (code) => {
      clearTimeout(timer);
      if (sources.get(id) && sources.get(id).worker === worker) sources.delete(id);
      reject(new Error('源已退出（' + code + '）'));
    });
  });
  ready.catch(() => {
    if (sources.get(id) && sources.get(id).worker === worker) sources.delete(id);
    worker.terminate();
  });
  const entry = { worker, ready, outbound: [] };
  worker.on('message', (m) => {
    if (m && m.outbound) {
      entry.outbound.push(m.outbound);
      if (entry.outbound.length > 100) entry.outbound.splice(0, entry.outbound.length - 100);
    }
  });
  sources.set(id, entry);
  return ready;
}

// R76：宿主保活。NodeMobile 引擎一旦退出，同进程重启不受
// 官方支持（Dart 侧自愈只能尽力），故宿主绝不能因事件循环
// 空转退出：常驻一个 ref'd 定时器兜底。控制口 listen 出错/
// 被关闭时自动重监听——旧版无 error 处理，listen 失败被
// uncaughtException 吞掉后进程活着但控制口永久消失，App 侧
// 每次 /load 都连接被拒且无从恢复（真机 16:30 三连失败形态）。
setInterval(() => {}, 2147483647);

const controlServer = http.createServer((req, res) => {
  const send = (code, body) => {
    res.writeHead(code, { 'content-type': 'application/json' });
    res.end(JSON.stringify(body));
  };
  if (req.headers['x-token'] !== token) return send(403, { error: 'forbidden' });
  if (req.url === '/ping') return send(200, { ok: true, node: process.version });
  let text = '';
  req.setEncoding('utf8');
  req.on('data', (chunk) => {
    text += chunk;
  });
  req.on('end', async () => {
    try {
      const body = text ? JSON.parse(text) : {};
      if (req.url === '/load') return send(200, { port: await load(String(body.id), String(body.dir)) });
      if (req.url === '/outbound') {
        const entry = sources.get(String(body.id));
        const since = Number(body.since || 0);
        const list = entry ? entry.outbound.filter((r) => r.ts >= since) : [];
        return send(200, { ok: true, outbound: list.slice(-30) });
      }
      if (req.url === '/unload') {
        const running = sources.get(String(body.id));
        sources.delete(String(body.id));
        if (running) await running.worker.terminate();
        return send(200, { ok: true });
      }
      send(404, { error: 'not found' });
    } catch (e) {
      send(500, { error: String((e && e.message) || e) });
    }
  });
});

let controlListening = false;
let controlRelistenTimer = null;
function listenControl() {
  if (controlListening) return;
  try {
    controlServer.listen(Number(controlPort), '127.0.0.1');
  } catch (e) {
    console.error('[cat_host] control listen throw', e && e.stack || e);
    scheduleControlRelisten();
  }
}
function scheduleControlRelisten() {
  if (controlRelistenTimer) return;
  controlRelistenTimer = setTimeout(() => {
    controlRelistenTimer = null;
    listenControl();
  }, 1000);
}
controlServer.on('listening', () => {
  controlListening = true;
  console.log('cat host ready on ' + controlPort);
});
controlServer.on('error', (e) => {
  controlListening = false;
  console.error('[cat_host] control server error, relisten in 1s', e && e.stack || e);
  scheduleControlRelisten();
});
controlServer.on('close', () => {
  controlListening = false;
  console.error('[cat_host] control server closed, relisten in 1s');
  scheduleControlRelisten();
});
listenControl();
