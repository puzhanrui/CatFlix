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
  sources.set(id, { worker, ready });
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
