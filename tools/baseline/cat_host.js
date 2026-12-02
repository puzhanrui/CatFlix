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
    worker.on('message', (m) => {
      if (!m || (!m.port && !m.error)) return;
      clearTimeout(timer);
      m.port ? resolve(m.port) : reject(new Error(m.error));
    });
    worker.once('error', (e) => { clearTimeout(timer); reject(e); });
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

http.createServer((req, res) => {
  const send = (code, body) => {
    res.writeHead(code, { 'content-type': 'application/json' });
    res.end(JSON.stringify(body));
  };
  if (req.headers['x-token'] !== token) return send(403, { error: 'forbidden' });
  if (req.url === '/ping') return send(200, { ok: true, node: process.version });
  let text = '';
  req.setEncoding('utf8');
  req.on('data', (chunk) => { text += chunk; });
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
}).listen(Number(controlPort), '127.0.0.1', () => console.log('cat host ready on ' + controlPort));
