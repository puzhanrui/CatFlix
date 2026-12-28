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
// R168：cat-compat 绝对路径，供子 Worker/子进程 --require 注入。
globalThis.__cfCompatPath = workerData.compatPath || '';
// 源用这两个全局函数向宿主要 HTTP 服务、问应用的消息端口（没有，返回 0）
globalThis.catServerFactory = (handle) => {
  const server = http.createServer((req, res) => handle(req, res));
  server.on('listening', () => parentPort.postMessage({ port: server.address().port }));
  return server;
};
globalThis.catDartServerPort = () => 0;
// R156：不是所有源都用 catServerFactory 建服务。自己
// http.createServer().listen() 的源，宿主此前永远等不到
// 端口上报，界面一直停在「启动」直到 60s 超时（路也形态）。
// 包装 createServer：任何 HTTP 服务一监听就把端口报给宿主，
// 宿主按 /config 探测挑业务口（多端口逻辑不变，重复上报
// 同一端口宿主会去重）。
(function __cfReportServerPorts() {
  const report = (server) => {
    try {
      // 同一 server 只挂一次监听上报，关掉重 listen 仍会
      // 再次触发 listening 上报新端口。
      if (server.__cfPortReport) return server;
      server.__cfPortReport = true;
      server.on('listening', () => {
        try {
          const addr = server.address();
          if (addr && addr.port) parentPort.postMessage({ port: addr.port });
        } catch (_) {}
      });
    } catch (_) {}
    return server;
  };
  const origHttpCreate = http.createServer;
  http.createServer = function () {
    return report(origHttpCreate.apply(this, arguments));
  };
  try {
    const https = require('https');
    const origHttpsCreate = https.createServer;
    https.createServer = function () {
      return report(origHttpsCreate.apply(this, arguments));
    };
  } catch (_) {}
  // R164：路也 R163 真机仍超时未上报端口。源不一定走
  // createServer：new http.Server()、express/fastify 内部
  // 建的 server、https.Server 都绕过上面的包装。改在
  // net.Server.prototype.listen 这一层兜底：任何 server
  // 一 listen 就上报端口，宿主按 /config 探测挑业务口
  // （原始 TCP 口探测不过会继续等后续端口，见宿主 settle
  // 的 6s 窗口）。createServer 包装保留，重复上报宿主去重。
  try {
    const net = require('net');
    const origListen = net.Server.prototype.listen;
    net.Server.prototype.listen = function () {
      report(this);
      return origListen.apply(this, arguments);
    };
  } catch (_) {}
})();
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
  return host === 't.me' || host === 'telegram.me' || host === 'telegram.dog' || host.endsWith('.telegram.org') || host === 'telegram.org';
}
function __cfRecord(rec) {
  try { parentPort.postMessage({ outbound: rec }); } catch (_) {}
}
function __cfIsRedirect(status) {
  return status === 301 || status === 302 || status === 303 ||
    status === 307 || status === 308;
}
function __cfNextMethod(status, method) {
  if (status === 303 && method !== 'HEAD') return 'GET';
  if ((status === 301 || status === 302) && method === 'POST') return 'GET';
  return method;
}
// R119/R121: t.me/s 307 的 Location 可能是 tg://resolve?domain=频道
// 或 turrit://resolve?domain=频道(R120 真机日志 loc=turrit:stop-non-http,
// turrit 是第三方 Telegram 客户端 scheme),直接跟随报 ERR_INVALID_PROTOCOL。
// 转回 t.me/s 会再次 307 到 app scheme 形成循环,故改走备用域名
// telegram.me/s/频道,再被跳 app scheme 时走 telegram.dog/s/频道,
// 两次转换后停止防循环。保留 q 等查询参数,Location 没带 q 时
// 从原请求 URL 补。其他非 http scheme 定性后诚实停止该跳。
// 只记 scheme/host/路径类别。
// 注意:本段在 workerCode 模板字符串内,禁止写反斜杠转义(会被模板吞掉,
// R119 正则因此变成非法正则、所有源 /load 失败);需要时用 split 等无转义写法。
function __cfRedirectTarget(location, base, convertedCount) {
  let u;
  try { u = new URL(location, base); } catch (_) { return { stop: 'unparsed' }; }
  const scheme = u.protocol.replace(/:$/, '').toLowerCase();
  if (scheme === 'http' || scheme === 'https') return { url: u, scheme };
  const isResolve = (scheme === 'tg' || scheme === 'turrit') &&
    (u.hostname === 'resolve' || u.pathname.split('/').filter(Boolean)[0] === 'resolve');
  if (isResolve) {
    const count = Number(convertedCount) || 0;
    if (count >= 2) return { stop: 'tg-loop', scheme };
    const domain = u.searchParams.get('domain') || '';
    if (!/^[A-Za-z0-9_]{1,64}$/.test(domain)) {
      return { stop: 'tg-no-domain', scheme };
    }
    let baseUrl = null;
    try { baseUrl = new URL(base); } catch (_) {}
    const baseHost = baseUrl ? baseUrl.hostname : '';
    if (baseHost === 'telegram.dog') return { stop: 'tg-loop', scheme };
    const nextHost = baseHost === 'telegram.me' ? 'telegram.dog' : 'telegram.me';
    const next = new URL('https://' + nextHost + '/s/' + domain);
    u.searchParams.forEach((v, k) => {
      if (k !== 'domain') next.searchParams.set(k, v);
    });
    if (!next.searchParams.has('q') && baseUrl &&
        baseUrl.searchParams.get('q')) {
      next.searchParams.set('q', baseUrl.searchParams.get('q'));
    }
    return { url: next, scheme, converted: true };
  }
  return { stop: 'non-http', scheme };
}
function __cfMergeCookie(existing, setCookie) {
  const jar = new Map();
  const put = (pair) => {
    const i = pair.indexOf('=');
    if (i <= 0) return;
    jar.set(pair.slice(0, i).trim(), pair.slice(i + 1).trim());
  };
  if (existing) String(existing).split(';').forEach((p) => put(p.trim()));
  const list = Array.isArray(setCookie) ? setCookie
    : (setCookie ? [setCookie] : []);
  for (const sc of list) put(String(sc).split(';')[0].trim());
  return Array.from(jar.entries()).map((e) => e[0] + '=' + e[1]).join('; ');
}
(function __cfInstrument() {
  const https = require('https');
  for (const mod of [http, https]) {
    const origRequest = mod.request;
    mod.request = function (...args) {
      const started = Date.now();
      let urlStr = '', method = 'GET', headers = {}, reqOpts = {};
      let userCallback = null;
      try {
        const a0 = args[0], a1 = args[1], a2 = args[2];
        const opts = (a0 && typeof a0 === 'object' && !(a0 instanceof URL)) ? a0
          : (a1 && typeof a1 === 'object' && typeof a1 !== 'function') ? a1 : {};
        reqOpts = opts;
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
          headers = opts.headers;
          if (typeof a0 === 'string' || a0 instanceof URL) {
            if (typeof a1 === 'function') args.splice(1, 0, opts);
            else if (!a1) args.push(opts);
          }
        }
        // R118: Telegram 域跳转跟随需要截获 response,回调形式先摘下
        // 当作 response 监听统一处理;非 Telegram 域完全走原路径,
        // 靠 302 Location 取直链的源不受影响。
        if (__cfIsTelegram(host)) {
          for (let i = args.length - 1; i >= 0; i--) {
            if (typeof args[i] === 'function') {
              userCallback = args[i];
              args.splice(i, 1);
              break;
            }
          }
        }
      } catch (_) {}
      const req = origRequest.apply(this, args);
      try {
        const host = (() => { try { return new URL(urlStr).hostname; } catch (_) { return 'unparsed'; } })();
        if (host !== '127.0.0.1' && host !== 'localhost') {
          const hasUA = Object.keys(headers).some((k) => k.toLowerCase() === 'user-agent');
          const hasCookie = Object.keys(headers).some((k) => k.toLowerCase() === 'cookie');
          const record = (h, p, m, status, bytes, hop, err) => {
            __cfRecord({ ts: started, host: h, pathCat: __cfPathCat(p), method: m,
              status, bytes, hasUA, hasCookie,
              uaAdded: !hasUA && __cfIsTelegram(host),
              ms: Date.now() - started, via: 'http', hop,
              ...(err ? { err } : {}) });
          };
          if (!__cfIsTelegram(host)) {
            req.on('response', (res) => {
              const len = Number(res.headers['content-length'] || -1);
              record(host, urlStr, method, res.statusCode || 0,
                Number.isFinite(len) ? len : -1, 0);
            });
            req.on('error', (e) => {
              record(host, urlStr, method, 0, -1, 0,
                String((e && e.code) || 'error').slice(0, 32));
            });
          } else {
            // R118: t.me/s 回 307 空体,源的 http 库不跟随就拿到空列表。
            // 宿主层跟随最多 5 跳:合并 Set-Cookie、保留 UA 等请求头、
            // 303(及 301/302 的 POST)转 GET、相对 Location 补全;
            // 每跳记状态/字节。请求体缓冲上限 5MB 供 307/308 重放。
            const state = {
              url: urlStr, method, hop: 0, done: false, tgConverted: 0,
              headers: Object.assign({}, headers),
              chunks: [], bodyBytes: 0, bodyOverflow: false,
              listeners: [], current: req,
            };
            if (userCallback) state.listeners.push(userCallback);
            const origOn = req.on.bind(req);
            const origOnce = req.once.bind(req);
            const origWrite = req.write.bind(req);
            const origEnd = req.end.bind(req);
            const origSetHeader = req.setHeader ? req.setHeader.bind(req) : null;
            const deliver = (res) => {
              if (state.done) return;
              state.done = true;
              const ls = state.listeners.slice();
              state.listeners = [];
              if (!ls.length) { try { res.resume(); } catch (_) {} return; }
              for (const fn of ls) { try { fn(res); } catch (_) {} }
            };
            const fail = (e) => {
              if (state.done) return;
              state.done = true;
              try { req.emit('error', e); } catch (_) {}
            };
            const attach = (hopReq) => {
              state.current = hopReq;
              hopReq.on('response', (res) => {
                const status = res.statusCode || 0;
                const len = Number(res.headers['content-length'] || -1);
                let hopHost = host;
                try { hopHost = new URL(state.url).hostname; } catch (_) {}
                record(hopHost, state.url, state.method, status,
                  Number.isFinite(len) ? len : -1, state.hop);
                const location = res.headers.location;
                if (!__cfIsRedirect(status) || !location || state.hop >= 5) {
                  deliver(res);
                  return;
                }
                const target = __cfRedirectTarget(
                  location, state.url, state.tgConverted);
                if (target.stop || target.converted) {
                  __cfRecord({ ts: started, host: hopHost,
                    pathCat: __cfPathCat(state.url), method: state.method,
                    status, bytes: -1, hasUA, hasCookie,
                    uaAdded: !hasUA && __cfIsTelegram(host),
                    ms: Date.now() - started, via: 'http', hop: state.hop,
                    locScheme: target.scheme || 'unparsed',
                    locAction: target.converted ? 'tg-to-https'
                      : 'stop-' + target.stop,
                    ...(target.converted ? {
                      locHost: target.url.hostname,
                      locPathCat: __cfPathCat(target.url.toString()),
                    } : {}) });
                }
                if (target.stop) { deliver(res); return; }
                if (target.converted) state.tgConverted += 1;
                const nextUrl = target.url;
                const nextMethod = __cfNextMethod(status, state.method);
                const nextHeaders = Object.assign({}, state.headers);
                const cookieKey = Object.keys(nextHeaders)
                  .find((k) => k.toLowerCase() === 'cookie');
                const merged = __cfMergeCookie(
                  cookieKey ? nextHeaders[cookieKey] : '',
                  res.headers['set-cookie']);
                if (merged) nextHeaders[cookieKey || 'Cookie'] = merged;
                if (nextMethod === 'GET' && state.method !== 'GET') {
                  for (const k of Object.keys(nextHeaders)) {
                    const lk = k.toLowerCase();
                    if (lk === 'content-length' || lk === 'content-type' ||
                        lk === 'transfer-encoding') delete nextHeaders[k];
                  }
                }
                if (nextUrl.hostname !== hopHost) {
                  for (const k of Object.keys(nextHeaders)) {
                    if (k.toLowerCase() === 'authorization') delete nextHeaders[k];
                  }
                }
                res.resume();
                res.on('end', () => {
                  if (state.done) return;
                  state.hop += 1;
                  state.url = nextUrl.toString();
                  state.method = nextMethod;
                  state.headers = nextHeaders;
                  const nextMod = nextUrl.protocol === 'https:' ? https : http;
                  const nextOpts = {
                    protocol: nextUrl.protocol,
                    hostname: nextUrl.hostname,
                    port: nextUrl.port || undefined,
                    path: nextUrl.pathname + nextUrl.search,
                    method: nextMethod,
                    headers: nextHeaders,
                  };
                  if (reqOpts.rejectUnauthorized !== undefined) {
                    nextOpts.rejectUnauthorized = reqOpts.rejectUnauthorized;
                  }
                  if (nextUrl.username) {
                    nextOpts.auth = decodeURIComponent(nextUrl.username) + ':' +
                      decodeURIComponent(nextUrl.password || '');
                  }
                  let nextReq;
                  try { nextReq = nextMod.request(nextOpts); }
                  catch (e) { fail(e); return; }
                  attach(nextReq);
                  if (nextMethod !== 'GET' && nextMethod !== 'HEAD' &&
                      !state.bodyOverflow) {
                    for (const c of state.chunks) {
                      try { nextReq.write(c); } catch (_) {}
                    }
                  }
                  nextReq.end();
                });
              });
              hopReq.on('error', (e) => {
                let hopHost = host;
                try { hopHost = new URL(state.url).hostname; } catch (_) {}
                record(hopHost, state.url, state.method, 0, -1, state.hop,
                  String((e && e.code) || 'error').slice(0, 32));
                if (hopReq === req) {
                  // 首跳错误走 req 自身的 error 事件,监听者已挂在 req 上
                  if (!state.done) state.done = true;
                  return;
                }
                fail(e);
              });
            };
            attach(req);
            const capture = (chunk, encoding) => {
              if (chunk === undefined || chunk === null) return;
              try {
                const buf = Buffer.isBuffer(chunk) ? chunk
                  : Buffer.from(String(chunk),
                      typeof encoding === 'string' ? encoding : 'utf8');
                state.bodyBytes += buf.length;
                if (state.bodyBytes > 5 * 1024 * 1024) {
                  state.bodyOverflow = true;
                  state.chunks = [];
                } else if (!state.bodyOverflow) state.chunks.push(buf);
              } catch (_) { state.bodyOverflow = true; }
            };
            req.write = function (chunk, encoding, cb) {
              capture(chunk, encoding);
              return origWrite(chunk, encoding, cb);
            };
            req.end = function (chunk, encoding, cb) {
              if (chunk !== undefined && typeof chunk !== 'function') {
                capture(chunk, encoding);
              }
              return origEnd(chunk, encoding, cb);
            };
            if (origSetHeader) {
              req.setHeader = function (name, value) {
                try { state.headers[name] = value; } catch (_) {}
                return origSetHeader(name, value);
              };
            }
            const origAbort = req.abort ? req.abort.bind(req) : null;
            const origDestroy = req.destroy ? req.destroy.bind(req) : null;
            if (origAbort) req.abort = function () {
              try {
                if (state.current && state.current !== req) state.current.abort();
              } catch (_) {}
              return origAbort();
            };
            if (origDestroy) req.destroy = function (e) {
              try {
                if (state.current && state.current !== req) state.current.destroy(e);
              } catch (_) {}
              return origDestroy(e);
            };
            const intercept = (origFn) => function (event, fn) {
              if (event === 'response' && typeof fn === 'function' && !state.done) {
                state.listeners.push(fn);
                return req;
              }
              return origFn(event, fn);
            };
            req.on = intercept(origOn);
            req.addListener = req.on;
            req.once = intercept(origOnce);
            if (req.prependListener) {
              const origPrepend = req.prependListener.bind(req);
              req.prependListener = intercept(origPrepend);
            }
          }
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
      let hdrs = new Headers();
      let body = init && init.body !== undefined ? init.body : undefined;
      const redirectMode = (init && init.redirect) ||
        (input && input.redirect) || 'follow';
      try {
        urlStr = typeof input === 'string' ? input : String((input && input.url) || input);
        method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        hdrs = new Headers((init && init.headers) || (input && input.headers) || {});
        hasUA = hdrs.has('user-agent');
        hasCookie = hdrs.has('cookie');
        const host0 = new URL(urlStr).hostname;
        if (!hasUA && __cfIsTelegram(host0)) {
          hdrs.set('user-agent', __cfBrowserUA);
          uaAdded = true;
        }
        if (body === undefined && input && typeof input === 'object' &&
            input.method && String(input.method).toUpperCase() !== 'GET' &&
            String(input.method).toUpperCase() !== 'HEAD' &&
            typeof input.clone === 'function') {
          try { body = await input.clone().arrayBuffer(); } catch (_) {}
        }
      } catch (_) {}
      const host = (() => { try { return new URL(urlStr).hostname; } catch (_) { return 'unparsed'; } })();
      const external = host !== '127.0.0.1' && host !== 'localhost';
      const record = (u, m, status, bytes, hop, err) => {
        if (!external) return;
        let h = host;
        try { h = new URL(u).hostname; } catch (_) {}
        __cfRecord({ ts: started, host: h, pathCat: __cfPathCat(u), method: m,
          status, bytes, hasUA, hasCookie, uaAdded,
          ms: Date.now() - started, via: 'fetch', hop,
          ...(err ? { err } : {}) });
      };
      // R118: 手动跟随跳转(最多 5 跳)以便合并 Set-Cookie 并逐跳记录;
      // 源显式 redirect:'manual' 时 Telegram 域仍跟随(t.me/s 307 空体
      // 正是 TG搜 空列表根源),非 Telegram 域尊重源的 manual 意图
      // (靠 Location 取直链的源)。redirect:'error' 原样透传。
      const follow = redirectMode !== 'error' &&
        (redirectMode !== 'manual' || __cfIsTelegram(host));
      let curUrl = urlStr, curMethod = method, curBody = body;
      let tgConverted = 0;
      const replayable = curBody === undefined || curBody === null ||
        typeof curBody === 'string' || Buffer.isBuffer(curBody) ||
        curBody instanceof ArrayBuffer || ArrayBuffer.isView(curBody) ||
        (typeof URLSearchParams !== 'undefined' && curBody instanceof URLSearchParams);
      try {
        for (let hop = 0; ; hop++) {
          const hopInit = Object.assign({}, init, {
            signal: (init && init.signal) || (input && input.signal) || undefined,
            method: curMethod, headers: hdrs,
            redirect: follow ? 'manual' : redirectMode,
          });
          if (curMethod === 'GET' || curMethod === 'HEAD') delete hopInit.body;
          else if (curBody !== undefined) hopInit.body = curBody;
          const res = await origFetch.call(this, curUrl, hopInit);
          const location = res.headers.get('location');
          const isRedirect = __cfIsRedirect(res.status) && !!location;
          if (!follow || !isRedirect || hop >= 5) {
            if (external) {
              let bytes = Number(res.headers.get('content-length') || -1);
              if (!Number.isFinite(bytes) || bytes < 0) {
                // R118: 无 content-length 时只量前 3MB 就停,大流/视频不被诊断拖住;
                // 量满上限记 bytes=3145728 表示至少这么大。
                try {
                  const reader = res.clone().body.getReader();
                  let total = 0;
                  for (;;) {
                    const part = await reader.read();
                    if (part.done) break;
                    total += part.value.byteLength;
                    if (total >= 3145728) { try { reader.cancel().catch(() => {}); } catch (_) {} break; }
                  }
                  bytes = total;
                } catch (_) { bytes = -1; }
              }
              record(curUrl, curMethod, res.status, bytes, hop);
            }
            return res;
          }
          const len = Number(res.headers.get('content-length') || -1);
          record(curUrl, curMethod, res.status,
            Number.isFinite(len) ? len : -1, hop);
          const target = __cfRedirectTarget(location, curUrl, tgConverted);
          if (target.stop || target.converted) {
            __cfRecord({ ts: started, host, pathCat: __cfPathCat(curUrl),
              method: curMethod, status: res.status, bytes: -1,
              hasUA, hasCookie, uaAdded,
              ms: Date.now() - started, via: 'fetch', hop,
              locScheme: target.scheme || 'unparsed',
              locAction: target.converted ? 'tg-to-https'
                : 'stop-' + target.stop,
              ...(target.converted ? {
                locHost: target.url.hostname,
                locPathCat: __cfPathCat(target.url.toString()),
              } : {}) });
          }
          if (target.stop) return res;
          if (target.converted) tgConverted += 1;
          const nextUrl = target.url;
          const nextMethod = __cfNextMethod(res.status, curMethod);
          if (nextMethod !== 'GET' && nextMethod !== 'HEAD' && !replayable) {
            return res;
          }
          const setCookie = typeof res.headers.getSetCookie === 'function'
            ? res.headers.getSetCookie() : res.headers.get('set-cookie');
          const merged = __cfMergeCookie(hdrs.get('cookie') || '', setCookie);
          if (merged) hdrs.set('cookie', merged);
          if (nextMethod === 'GET' && curMethod !== 'GET') {
            hdrs.delete('content-length');
            hdrs.delete('content-type');
            curBody = undefined;
          }
          if (nextUrl.hostname !== new URL(curUrl).hostname) {
            hdrs.delete('authorization');
          }
          try { if (res.body) await res.body.cancel(); } catch (_) {}
          curUrl = nextUrl.toString();
          curMethod = nextMethod;
        }
      } catch (e) {
        record(curUrl, curMethod, 0, -1, 0,
          String((e && e.cause && e.cause.code) || (e && e.code) || 'error').slice(0, 32));
        throw e;
      }
    };
    // R142：猫源惯例全局 origFetch（彩豆 5 个站点直接
    // 调用，宿主未暴露报 origFetch is not a function）。
    // 指向现有 fetch 封装：参数/返回值一致，跳转跟随、
    // Cookie 合并与诊断记录照常，不改源文件。
    globalThis.origFetch = globalThis.fetch;
  }
})();

// R140/R141：源脚本正则兼容。唐三源 bundle 里有 Unicode
// 属性转义正则但没带 u 标志，嵌入式 Node 旧 V8 直接解析
// 报错 Invalid property name in character class，整个源
// /load 失败。R140 只变换顶层 index.js 且用一条正则去
// 匹配字面量，压缩包单行时匹配错位、子模块 require 与
// 字符串构造 RegExp 都漏掉，真机仍同错（2026-12-25
// 19:39-19:40 三次）。R141 整类处理，宿主内存兼容、
// 不改源文件：
// 1) 分词扫描每个被编译的 JS 文件（Module._compile 钩
//    子，含子模块），跳过字符串/注释/模板，区分除法与
//    正则字面量，给缺 u 的属性类字面量补 u；
// 2) 编译仍报同错时按报错原文定位字面量补 u 再编译
//    （R156，旧激进兜底会误改字符串里的同形文本）；
// 3) 全局 RegExp 构造器：字符串形式含属性类且缺 u 时
//    主动补 u（作者意图就是 Unicode 属性类）；
// 4) R156：vm / Function 动态编译同样走 1)+2)，扫描器
//    正确处理模板字符串插值里的正则。
// 注意本段在模板字符串内，禁止写反斜杠转义与模板插值
// 写法，反斜杠/引号用 charCode 拼。
function __cfPatchUnicodeRegex(code) {
  const BS = String.fromCharCode(92);
  const BT = String.fromCharCode(96);
  const SQ = String.fromCharCode(39);
  const DQ = String.fromCharCode(34);
  const NL = String.fromCharCode(10);
  // R164：含 eval 的代码也要扫（远程 bundle 经 eval 执行，
  // 属性类正则只出现在 eval 的字符串里、文件本身没有）。
  if (code.indexOf(BS + 'p{') < 0 && code.indexOf('eval') < 0) {
    return { code: code, patched: 0 };
  }
  const kw = { 'return': 1, 'typeof': 1, 'case': 1, 'delete': 1,
    'void': 1, 'in': 1, 'instanceof': 1, 'new': 1, 'do': 1,
    'else': 1, 'yield': 1, 'await': 1, 'throw': 1 };
  let out = '';
  let i = 0;
  let patched = 0;
  let prev = 'op';
  const n = code.length;
  const isId = (c) => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
    (c >= '0' && c <= '9') || c === '_' || c === '$';
  // R156：模板字符串不能整段跳过——插值表达式里可以有正则
  // 字面量（旧版整段跳过会漏补 u），嵌套模板还会让扫描错位
  // 跳过后面一大段。改状态机：模板文本原样抄，遇插值开头进
  // 代码模式并记花括号深度，配平的右花括号回模板模式。
  let inTpl = false;
  const tplDepth = [];
  // R164：eval 改写需要在参数右括号前补一个右括号，
  // 记下待插入位置，扫描到该位置时先输出。
  const pendingClose = {};
  while (i < n) {
    if (pendingClose[i]) {
      for (let t = 0; t < pendingClose[i]; t++) out += ')';
      delete pendingClose[i];
    }
    const c = code[i];
    const c2 = i + 1 < n ? code[i + 1] : '';
    if (inTpl) {
      if (c === BS) { out += code.slice(i, i + 2); i += 2; continue; }
      if (c === BT) {
        out += c; i++; inTpl = false; prev = 'value'; continue;
      }
      if (c === '$' && c2 === '{') {
        out += '$' + '{'; i += 2;
        tplDepth.push(0); inTpl = false; prev = 'op'; continue;
      }
      out += c; i++; continue;
    }
    if (c === BT) { out += c; i++; inTpl = true; continue; }
    if (c === '{') {
      if (tplDepth.length) tplDepth[tplDepth.length - 1]++;
      out += c; i++; prev = 'op'; continue;
    }
    if (c === '}') {
      if (tplDepth.length && tplDepth[tplDepth.length - 1] === 0) {
        tplDepth.pop(); out += c; i++; inTpl = true; continue;
      }
      if (tplDepth.length) tplDepth[tplDepth.length - 1]--;
      out += c; i++; prev = 'value'; continue;
    }
    if (c === '/' && c2 === '/') {
      let j = i;
      while (j < n && code[j] !== NL) j++;
      out += code.slice(i, j);
      i = j;
      continue;
    }
    if (c === '/' && c2 === '*') {
      let j = code.indexOf('*/', i + 2);
      j = j < 0 ? n : j + 2;
      out += code.slice(i, j);
      i = j;
      continue;
    }
    if (c === SQ || c === DQ || c === BT) {
      let j = i + 1;
      while (j < n) {
        if (code[j] === BS) { j += 2; continue; }
        if (code[j] === c) { j++; break; }
        if (c !== BT && code[j] === NL) break;
        j++;
      }
      out += code.slice(i, j);
      i = j;
      prev = 'value';
      continue;
    }
    if (c === '/' && prev !== 'value') {
      let j = i + 1;
      let inClass = false;
      let closed = false;
      while (j < n) {
        const ch = code[j];
        if (ch === BS) { j += 2; continue; }
        if (ch === NL) break;
        if (ch === '[') inClass = true;
        else if (ch === ']') inClass = false;
        else if (ch === '/' && !inClass) { closed = true; break; }
        j++;
      }
      if (closed) {
        let k = j + 1;
        while (k < n && code[k] >= 'a' && code[k] <= 'z') k++;
        const body = code.slice(i + 1, j);
        const flags = code.slice(j + 1, k);
        if (body.indexOf(BS + 'p{') >= 0 && flags.indexOf('u') < 0) {
          out += '/' + body + '/' + flags + 'u';
          patched++;
        } else {
          out += code.slice(i, k);
        }
        i = k;
        prev = 'value';
        continue;
      }
    }
    if (isId(c)) {
      let j = i;
      while (j < n && isId(code[j])) j++;
      const word = code.slice(i, j);
      // R164：唐三 R163 真机仍同错，说明属性类正则不在
      // require/vm/Function 编译的代码里，而是远程 bundle
      // 经 eval 执行（或 ESM import，见加载钩子）。把裸
      // eval(x) 改写成 eval(__cfPatchCode(x))：callee 仍是
      // eval 本人，直接 eval 作用域完全保留，只在执行前
      // 把代码字符串里的属性类正则补 u；不含属性类的
      // 代码 __cfPatchCode 原样返回，豆儿/彩豆不受影响。
      // globalThis.eval(x) 改写到 __cfEval（间接执行+补 u）；
      // 其他成员调用 obj.eval() 不改；对象/类方法定义
      // eval() {} 不改（右括号后紧跟左花括号判定）。
      if (word === 'eval') {
        let p = out.length - 1;
        while (p >= 0 && (out[p] === ' ' || out[p] === NL ||
            out[p] === String.fromCharCode(9))) p--;
        let q = j;
        while (q < n && (code[q] === ' ' || code[q] === NL ||
            code[q] === String.fromCharCode(9))) q++;
        const isMember = p >= 0 && out[p] === '.';
        let memberGlobal = false;
        if (isMember) {
          let e = p - 1;
          while (e >= 0 && (out[e] === ' ' || out[e] === NL)) e--;
          let b = e;
          while (b >= 0 && isId(out[b])) b--;
          const owner = out.slice(b + 1, e + 1);
          memberGlobal = owner === 'globalThis' || owner === 'window' ||
            owner === 'global' || owner === 'self';
        }
        // R168：间接 eval 引用（const e = eval; (0, eval)(x);
        // return eval）拿到裸 eval，内层代码不补 u。换成
        // __cfEval（间接执行+补 u+报错定位重试）；对象键不碰。
        if (!isMember && code[q] !== '(' && code[q] !== '.' &&
            code[q] !== ':') {
          const tail = out.slice(Math.max(0, out.length - 12))
            .replace(/\\s+$/, '');
          const tailNs = tail.replace(/\\s+/g, '');
          const assignRef = tail.endsWith('=') &&
            !tail.endsWith('==') && !tail.endsWith('!=') &&
            !tail.endsWith('<=') && !tail.endsWith('>=') &&
            !tail.endsWith('=>') && !tail.endsWith('+=') &&
            !tail.endsWith('-=') && !tail.endsWith('*=') &&
            !tail.endsWith('/=');
          const commaRef = tailNs.endsWith('(0,');
          const returnRef = tail.endsWith('return') &&
            (tail.length === 6 ||
             !isId(tail[tail.length - 7]));
          if (assignRef || commaRef || returnRef) {
            out += '__cfEval';
            patched++;
            i = j;
            prev = 'value';
            continue;
          }
        }
        if ((!isMember || memberGlobal) && code[q] === '(') {
          let depth = 0;
          let r = q;
          let closeAt = -1;
          while (r < n) {
            const ch = code[r];
            const ch2 = r + 1 < n ? code[r + 1] : '';
            if (ch === '/' && ch2 === '/') {
              while (r < n && code[r] !== NL) r++;
              continue;
            }
            if (ch === '/' && ch2 === '*') {
              const e2 = code.indexOf('*/', r + 2);
              r = e2 < 0 ? n : e2 + 2;
              continue;
            }
            if (ch === SQ || ch === DQ || ch === BT) {
              let s2 = r + 1;
              while (s2 < n) {
                if (code[s2] === BS) { s2 += 2; continue; }
                if (code[s2] === ch) { s2++; break; }
                if (ch !== BT && code[s2] === NL) break;
                s2++;
              }
              r = s2;
              continue;
            }
            if (ch === '(') depth++;
            else if (ch === ')') {
              depth--;
              if (depth === 0) { closeAt = r; break; }
            }
            r++;
          }
          let after = closeAt + 1;
          while (after < n && (code[after] === ' ' ||
              code[after] === NL ||
              code[after] === String.fromCharCode(9))) after++;
          if (closeAt >= 0 && code[after] !== '{') {
            if (memberGlobal) {
              // 去掉已输出的 owner. 部分，换成 __cfEval
              let e = p - 1;
              while (e >= 0 && (out[e] === ' ' || out[e] === NL)) e--;
              let b = e;
              while (b >= 0 && isId(out[b])) b--;
              out = out.slice(0, b + 1) + '__cfEval';
            } else {
              out += 'eval(__cfPatchCode(';
              pendingClose[closeAt] = (pendingClose[closeAt] || 0) + 1;
              // 参数的左括号由扫描继续原样输出，这里跳过它
              // 后面的内容照常扫；把 i 定位到左括号之后，
              // 并补上左括号本身已被 __cfPatchCode( 包含，
              // 故直接从 q+1 继续，中间空白丢弃无妨。
              patched++;
              i = q + 1;
              prev = 'op';
              continue;
            }
            patched++;
            i = j;
            prev = 'value';
            continue;
          }
        }
      }
      out += word;
      i = j;
      prev = kw[word] ? 'op' : 'value';
      continue;
    }
    out += c;
    i++;
    if (c === ')' || c === ']' || c === '}') prev = 'value';
    else if (c === ' ' || c === NL || c === String.fromCharCode(9) ||
        c === String.fromCharCode(13)) { /* 空白不改 prev */ }
    else prev = 'op';
  }
  return { code: out, patched: patched };
}

// R156：编译仍报属性类正则缺 u 时，按报错原文定位。旧激进
// 兜底给每个属性类出现位置就近补 u，字符串/注释里的同形
// 文本也会被改、真正的字面量反而可能没补上，唐三真机
// R141-R155 一直同错。报错信息里带完整字面量原文，在代码
// 里找到它、确认后面不是已有标志字母，再补 u；一处一处补、
// 编译重试，扫描器漏掉哪种写法都能收敛。
function __cfPatchByError(code, msg) {
  const BS = String.fromCharCode(92);
  const NL = String.fromCharCode(10);
  const prefix = 'Invalid regular expression: ';
  const at = msg.indexOf(prefix);
  if (at < 0) return { code: code, patched: 0 };
  const rest = msg.slice(at + prefix.length);
  if (rest[0] !== '/') return { code: code, patched: 0 };
  let j = 1;
  let inClass = false;
  let closed = false;
  while (j < rest.length) {
    const ch = rest[j];
    if (ch === BS) { j += 2; continue; }
    if (ch === NL) break;
    if (ch === '[') inClass = true;
    else if (ch === ']') inClass = false;
    else if (ch === '/' && !inClass) { closed = true; break; }
    j++;
  }
  if (!closed) return { code: code, patched: 0 };
  let k = j + 1;
  while (k < rest.length && rest[k] >= 'a' && rest[k] <= 'z') k++;
  const literal = rest.slice(0, k);
  const flags = rest.slice(j + 1, k);
  if (flags.indexOf('u') >= 0) return { code: code, patched: 0 };
  // R170：一次补全部同形出现。旧版一处一补，压缩 bundle
  // 里字符串/注释同形文本排在真字面量前面时会耗尽重试
  // 上限（唐三 R169 真机仍同错）。后面紧跟字母的已有
  // 更多标志（含已补 u）跳过。
  let out = '';
  let from = 0;
  let patched = 0;
  for (;;) {
    const pos = code.indexOf(literal, from);
    if (pos < 0) break;
    const after = code[pos + literal.length] || '';
    if (after >= 'a' && after <= 'z') {
      out += code.slice(from, pos + literal.length);
      from = pos + literal.length;
      continue;
    }
    out += code.slice(from, pos + literal.length) + 'u';
    from = pos + literal.length;
    patched++;
  }
  if (!patched) return { code: code, patched: 0 };
  return { code: out + code.slice(from), patched: patched };
}


// R170：真机 V8 无完整 ICU，源里本来就带 gu 的
// 属性类正则也报 Invalid property name，补 u 永远
// 没用（多版没修好的真因）。把已知属性类展开成等价
// 字符范围再编译，近似覆盖标题归一化用途。
function __cfExpandUnicodeProps(code) {
  const BS = String.fromCharCode(92);
  if (code.indexOf(BS + 'p{') < 0) return code;
  const P = BS+'u0021-'+BS+'u002F'+BS+'u003A-'+BS+'u0040'+
    BS+'u005B-'+BS+'u0060'+BS+'u007B-'+BS+'u007E'+
    BS+'u00A1'+BS+'u00AB'+BS+'u00B7'+BS+'u00BB'+BS+'u00BF'+
    BS+'u2010-'+BS+'u2027'+BS+'u2030-'+BS+'u205E'+
    BS+'u3001-'+BS+'u303F'+BS+'uFF01-'+BS+'uFF0F'+
    BS+'uFF1A-'+BS+'uFF20'+BS+'uFF3B-'+BS+'uFF40'+
    BS+'uFF5B-'+BS+'uFF65';
  const S = BS+'u0024'+BS+'u002B'+BS+'u003C-'+BS+'u003E'+
    BS+'u005E'+BS+'u0060'+BS+'u007C'+BS+'u007E'+
    BS+'u00A2-'+BS+'u00A9'+BS+'u00AC'+BS+'u00AE'+
    BS+'u00B0-'+BS+'u00B1'+BS+'u00D7'+BS+'u00F7'+
    BS+'u2190-'+BS+'u2BFF'+BS+'uFF04'+BS+'uFFE0-'+BS+'uFFEF';
  const L = 'A-Za-z'+BS+'u00C0-'+BS+'u024F'+BS+'u4E00-'+BS+'u9FFF'+
    BS+'u3040-'+BS+'u30FF'+BS+'uAC00-'+BS+'uD7AF';
  const N = '0-9'+BS+'u00B2'+BS+'u00B3'+BS+'u00BC-'+BS+'u00BE'+
    BS+'uFF10-'+BS+'uFF19';
  return code
    .split(BS+'p{P}').join(P)
    .split(BS+'p{S}').join(S)
    .split(BS+'p{L}').join(L)
    .split(BS+'p{N}').join(N)
    .split(BS+'p{Extended_Pictographic}').join(BS+'u2600-'+BS+'u27BF')
    .split(BS+'p{Emoji_Component}').join(BS+'u200D'+BS+'uFE0F');
}

// R170：统一编译入口，原文优先。先原样编译，报属性类
// 正则缺 u 就按报错定位一次补全部同形出现重试；扫描改写
// 只作最后兜底（它会弄坏压缩 bundle，R168/R169 唐三
// 真机证据）。cat-compat 与 cat_host 两份必须一致：子
// Worker 经 --require cat-compat 编译源，R169 只改了
// cat_host 兜底、cat-compat 没同步，所以仍同错。
function __cfCompileWithPatch(code, compile) {
  const BS = String.fromCharCode(92);
  if (typeof code !== 'string' ||
      (code.indexOf(BS + 'p{') < 0 && code.indexOf('eval') < 0)) {
    return compile(code);
  }
  let cur = __cfExpandUnicodeProps(code);
  for (let attempt = 0; attempt < 30; attempt++) {
    try {
      return compile(cur);
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (msg.indexOf('Invalid regular expression') >= 0 &&
          msg.indexOf(BS + 'p{') >= 0) {
        const r2 = __cfPatchByError(cur, msg);
        if (r2.patched) { cur = r2.code; continue; }
      }
      // 原文路线走不通才扫描改写一次再试。
      if (cur === code) {
        try {
          const r = __cfPatchUnicodeRegex(__cfExpandUnicodeProps(code));
          if (r.patched && r.code !== code) { cur = r.code; continue; }
        } catch (_) {}
      }
      throw e;
    }
  }
  return compile(cur);
}

function __cfInstallRegexCompat() {
  if (globalThis.__cfRegexCompat) return;
  globalThis.__cfRegexCompat = true;
  const BS = String.fromCharCode(92);
  const Module = require('module');
  const origCompile = Module.prototype._compile;
  Module.prototype._compile = function (content, filename) {
    const self = this;
    return __cfCompileWithPatch(content, (code) =>
      origCompile.call(self, code, filename));
  };
  // R164：eval 改写的运行时助手。__cfPatchCode 只变换代码
  // 字符串（补 u + 嵌套 eval 改写），不含属性类/eval 时
  // 原样返回；__cfEval 供 globalThis.eval 改写使用，间接
  // 执行并按报错定位重试。两者挂全局，ESM 模块与 vm
  // 沙箱（注入）都能拿到。
  globalThis.__cfPatchCode = function (code) {
    if (typeof code !== 'string') return code;
    if (code.indexOf(BS + 'p{') < 0 && code.indexOf('eval') < 0) {
      return code;
    }
    try {
      const r = __cfPatchUnicodeRegex(code);
      return r.patched ? r.code : code;
    } catch (_) {
      return code;
    }
  };
  globalThis.__cfEval = function (code) {
    if (typeof code !== 'string') return code;
    let cur = globalThis.__cfPatchCode(code);
    for (let attempt = 0; attempt < 30; attempt++) {
      try {
        return (0, eval)(cur);
      } catch (e) {
        const msg = String((e && e.message) || e);
        if (msg.indexOf('Invalid regular expression') < 0 ||
            msg.indexOf(BS + 'p{') < 0) throw e;
        const r2 = __cfPatchByError(cur, msg);
        if (!r2.patched) throw e;
        cur = r2.code;
      }
    }
    return (0, eval)(cur);
  };
  // R164：ESM import 绕过 Module._compile（远程 bundle 存
  // 成 .mjs 或 type:module 后 import，R156 全漏）。Node
  // 18.19+ 的 module.register 注册加载钩子，在加载线程里
  // 对 module 格式源码做同一套扫描变换；注册失败（旧
  // Node）静默跳过，其余路径不受影响。钩子代码由扫描器
  // 函数原文拼成，避免两份实现漂移。
  try {
    if (typeof Module.register === 'function') {
      const loaderCode =
        'const __cfPatchUnicodeRegex = ' +
        __cfPatchUnicodeRegex.toString() + ';' +
        'export async function load(url, context, nextLoad) {' +
        ' const result = await nextLoad(url, context);' +
        ' try {' +
        '  if (result && result.source && result.format === "module") {' +
        '   const text = typeof result.source === "string"' +
        '     ? result.source' +
        '     : Buffer.from(result.source).toString("utf8");' +
        '   const BS = String.fromCharCode(92);' +
        '   if (text.indexOf(BS + "p{") >= 0 ||' +
        '       text.indexOf("eval") >= 0) {' +
        '     const r = __cfPatchUnicodeRegex(text);' +
        '     if (r.patched) result.source = r.code;' +
        '   }' +
        '  }' +
        ' } catch (_) {}' +
        ' return result;' +
        '}';
      Module.register(
        'data:text/javascript,' + encodeURIComponent(loaderCode));
      globalThis.__cfRegexDiag = 'loader-registered';
    }
  } catch (e) {
    globalThis.__cfRegexDiag = 'loader-failed:' +
      String((e && e.message) || e).slice(0, 120);
  }
  // R164：源自己开子 Worker 以 eval 方式跑代码字符串时，
  // 新线程没有本垫片。包装 Worker 构造器，eval 代码先
  // 过扫描变换；文件形式的子 Worker 仍覆盖不到，靠错误
  // 堆栈诊断定位。
  try {
    const wt = require('worker_threads');
    const OrigWorker = wt.Worker;
    function CfWorker(filename, options) {
      let code = filename;
      let opts = options;
      try {
        if (options && options.eval && typeof filename === 'string' &&
            (filename.indexOf(BS + 'p{') >= 0 ||
             filename.indexOf('eval') >= 0)) {
          const r = __cfPatchUnicodeRegex(filename);
          if (r.patched) code = r.code;
        }
        // R168：文件形式子 Worker 此前完全没垫片（R164 只处理
        // eval 字符串）。给它注入 --require cat-compat，子线程
        // 入口即装同一套补 u；eval 形式同样注入 execArgv。
        const compatPath = globalThis.__cfCompatPath || '';
        if (compatPath) {
          opts = Object.assign({}, options || {});
          const ea = Array.isArray(opts.execArgv)
            ? opts.execArgv.slice() : [];
          if (ea.indexOf(compatPath) < 0) {
            opts.execArgv = ['--require', compatPath].concat(ea);
          }
        }
      } catch (_) {}
      return new OrigWorker(code, opts);
    }
    CfWorker.prototype = OrigWorker.prototype;
    wt.Worker = CfWorker;
  } catch (_) {}
  // R156：源不只走 require 编译。蜘蛛代码常以字符串形式经
  // vm / Function 构造器动态编译，这两条路旧版完全没覆盖，
  // 属性类正则缺 u 照样整源挂。逐个包装，入参不是字符串或
  // 既无属性类也无 eval 时原样直通。eval 本人不包装（换
  // 掉全局 eval 会改作用域），改在扫描器里改写调用点为
  // eval(__cfPatchCode(x))，作用域保留（R164）。
  try {
    const vm = require('vm');
    const OrigScript = vm.Script;
    function CfScript(code, options) {
      return __cfCompileWithPatch(code, (c) => new OrigScript(c, options));
    }
    CfScript.prototype = OrigScript.prototype;
    vm.Script = CfScript;
    if (typeof vm.compileFunction === 'function') {
      const origCompileFunction = vm.compileFunction;
      vm.compileFunction = function (code, params, options) {
        return __cfCompileWithPatch(code, (c) =>
          origCompileFunction(c, params, options));
      };
    }
    const origRunThis = vm.runInThisContext;
    vm.runInThisContext = function (code, options) {
      return __cfCompileWithPatch(code, (c) => origRunThis(c, options));
    };
    // R164：沙箱里没有全局助手，改写后的 eval 调用会报
    // __cfPatchCode 未定义，注入前先补上（源自己定义了
    // 同名全局则不覆盖）。
    const injectHelpers = (sandbox) => {
      try {
        if (sandbox && typeof sandbox === 'object') {
          if (!sandbox.__cfPatchCode) {
            sandbox.__cfPatchCode = globalThis.__cfPatchCode;
          }
          if (!sandbox.__cfEval) sandbox.__cfEval = globalThis.__cfEval;
          // R168：沙箱自带 eval/Function/RegExp 是新 realm 的
          // 原生实现，源从沙箱里取出来编译蜘蛛代码会绕过全部
          // 垫片。用宿主已补 u 的版本影子覆盖（源自己定义了
          // 同名属性则不覆盖）。
          if (!Object.prototype.hasOwnProperty.call(sandbox, 'eval')) {
            sandbox.eval = globalThis.__cfEval;
          }
          if (!Object.prototype.hasOwnProperty.call(sandbox, 'Function')) {
            sandbox.Function = globalThis.Function;
          }
          if (!Object.prototype.hasOwnProperty.call(sandbox, 'RegExp')) {
            sandbox.RegExp = globalThis.RegExp;
          }
        }
      } catch (_) {}
    };
    const origRunContext = vm.runInContext;
    vm.runInContext = function (code, context, options) {
      injectHelpers(context);
      return __cfCompileWithPatch(code, (c) =>
        origRunContext(c, context, options));
    };
    const origRunNew = vm.runInNewContext;
    vm.runInNewContext = function (code, sandbox, options) {
      injectHelpers(sandbox);
      return __cfCompileWithPatch(code, (c) =>
        origRunNew(c, sandbox, options));
    };
    if (typeof vm.createContext === 'function') {
      const origCreateContext = vm.createContext;
      vm.createContext = function (sandbox, options) {
        injectHelpers(sandbox);
        return origCreateContext(sandbox, options);
      };
    }
  } catch (_) {}
  try {
    const wrapFunctionCtor = (Orig) => {
      function CfFunctionCtor() {
        const args = Array.prototype.slice.call(arguments);
        if (!args.length || typeof args[args.length - 1] !== 'string') {
          return Orig.apply(null, args);
        }
        const head = args.slice(0, args.length - 1);
        return __cfCompileWithPatch(args[args.length - 1], (body) =>
          Orig.apply(null, head.concat([body])));
      }
      CfFunctionCtor.prototype = Orig.prototype;
      try {
        Object.defineProperty(Orig.prototype, 'constructor', {
          value: CfFunctionCtor, writable: true, configurable: true,
        });
      } catch (_) {}
      return CfFunctionCtor;
    };
    globalThis.Function = wrapFunctionCtor(Function);
    // async / generator 函数的构造器同理（经原型 constructor
    // 拿到），源用它们拼代码时一并覆盖。
    try {
      wrapFunctionCtor(Object.getPrototypeOf(async function () {}).constructor);
    } catch (_) {}
    try {
      wrapFunctionCtor(Object.getPrototypeOf(function* () {}).constructor);
    } catch (_) {}
  } catch (_) {}
  // R168：子进程/cluster 路线。R167 把这套写进了旧 Swift 工程
  // 的 nodejs-project（不进 Flutter 包），真机等于没改。这次写
  // 进实际运行的 cat_host workerCode + cat-compat：源 fork/
  // spawn/exec 新 Node 进程或 cluster.fork 时注入 --require
  // cat-compat，新进程入口即装补 u。
  try {
    const compatPath = globalThis.__cfCompatPath ||
      (typeof __filename === 'string' &&
       __filename.endsWith('cat-compat.js') ? __filename : '');
    if (compatPath) {
      const cp = require('child_process');
      const isNodeCmd = (cmd) => {
        if (typeof cmd !== 'string') return false;
        const base = cmd.split('/').pop().split(BS).pop()
          .toLowerCase();
        return cmd === process.execPath || base === 'node' ||
          base === 'nodejs' || base === 'node.exe';
      };
      const origFork = cp.fork;
      cp.fork = function (modulePath, args, options) {
        let a = args;
        let o = options;
        if (a && !Array.isArray(a)) { o = a; a = []; }
        o = Object.assign({}, o || {});
        const ea = Array.isArray(o.execArgv) ? o.execArgv.slice() : [];
        if (ea.indexOf(compatPath) < 0) {
          o.execArgv = ['--require', compatPath].concat(ea);
        }
        return origFork.call(this, modulePath, a || [], o);
      };
      for (const name of ['spawn', 'execFile', 'spawnSync',
          'execFileSync']) {
        const orig = cp[name];
        if (typeof orig !== 'function') continue;
        cp[name] = function (command, args, options) {
          let a = args;
          let o = options;
          if (a && !Array.isArray(a)) { o = a; a = []; }
          if (isNodeCmd(command) && !(o && o.shell)) {
            a = ['--require', compatPath].concat(a || []);
          }
          return orig.call(this, command, a || [], o);
        };
      }
      for (const name of ['exec', 'execSync']) {
        const orig = cp[name];
        if (typeof orig !== 'function') continue;
        cp[name] = function (command, options, callback) {
          let cmd = command;
          try {
            if (typeof cmd === 'string') {
              const m = cmd.match(
                /^\\s*(node|nodejs)(\\s|$)/);
              if (m && cmd.indexOf(compatPath) < 0) {
                cmd = cmd.replace(m[0], m[0] +
                  '--require ' + JSON.stringify(compatPath) + ' ');
              }
            }
          } catch (_) {}
          return orig.call(this, cmd, options, callback);
        };
      }
      try {
        const cluster = require('cluster');
        const ensureCluster = () => {
          try {
            const s = cluster.settings || {};
            const ea = Array.isArray(s.execArgv)
              ? s.execArgv.slice() : [];
            if (ea.indexOf(compatPath) < 0) {
              cluster.setupPrimary({
                execArgv: ['--require', compatPath].concat(ea),
              });
            }
          } catch (_) {}
        };
        const origClusterFork = cluster.fork;
        cluster.fork = function (env) {
          ensureCluster();
          return origClusterFork.call(this, env);
        };
      } catch (_) {}
      try {
        require('module').syncBuiltinESMExports();
      } catch (_) {}
    }
  } catch (_) {}
  // R168：vm.SourceTextModule 动态编译 ESM 不走 _compile 也不走
  // 加载钩子，单独包装构造器补 u。
  try {
    const vm2 = require('vm');
    if (typeof vm2.SourceTextModule === 'function') {
      const OrigSTM = vm2.SourceTextModule;
      vm2.SourceTextModule = class extends OrigSTM {
        constructor(code, options) {
          let patchedCode = code;
          try {
            if (typeof code === 'string') {
              const r = __cfPatchUnicodeRegex(code);
              if (r.patched) patchedCode = r.code;
            }
          } catch (_) {}
          super(patchedCode, options);
        }
      };
    }
  } catch (_) {}
  const OrigRegExp = RegExp;
  function CfRegExp(pattern, flags) {
    let f = flags;
    try {
      const src = typeof pattern === 'string' ? pattern
        : (pattern && pattern.source);
      const fl = typeof flags === 'string' ? flags
        : (pattern && pattern.flags);
      if (src && src.indexOf(BS + 'p{') >= 0 &&
          (!fl || fl.indexOf('u') < 0)) {
        f = (fl || '') + 'u';
      }
    } catch (_) {}
    return new OrigRegExp(pattern, f);
  }
  CfRegExp.prototype = OrigRegExp.prototype;
  const statics = ['input', 'lastMatch', 'lastParen', 'leftContext',
    'rightContext', '$1', '$2', '$3', '$4', '$5', '$6', '$7', '$8', '$9'];
  for (const name of statics) {
    try {
      Object.defineProperty(CfRegExp, name, {
        get: () => OrigRegExp[name],
        configurable: true,
      });
    } catch (_) {}
  }
  globalThis.RegExp = CfRegExp;
}
__cfInstallRegexCompat();

function __cfRequireCompat(file) {
  return require(file);
}

try {
  const configFile = path.join(workerData.dir, 'index.config.js');
  const loaded = fs.existsSync(configFile) ? __cfRequireCompat(configFile) : {};
  const source = __cfRequireCompat(path.join(workerData.dir, 'index.js'));
  if (typeof source.start !== 'function') throw new Error('index.js 没有导出 start()，不是猫源');
  Promise.resolve(source.start(loaded.default || loaded)).catch((e) =>
    parentPort.postMessage({ error: __cfErrorText(e) }));
} catch (e) {
  parentPort.postMessage({ error: __cfErrorText(e) });
}
function __cfErrorText(e) {
  // R168：此前只回 message 无堆栈，几轮都看不出编译路线。
  // 带堆栈前段 + 垫片诊断（loader 注册成败），日志可定位。
  // R169：SyntaxError 堆栈第二行是整行压缩源码，截前段
  // 只剩源码片段、真因和帧全被挤掉。只回 diag+错误名+
  // message+帧行。
  const stack = String((e && e.stack) || '');
  const frames = stack.split(String.fromCharCode(10))
    .filter((l) => l.trim().indexOf('at ') === 0)
    .slice(0, 6).join(' | ');
  const loc = stack.split(String.fromCharCode(10))[0] || '';
  return '[regexDiag=' + (globalThis.__cfRegexDiag || 'unknown') +
    '] ' + loc.slice(-160) + ' ' +
    String((e && e.name) || 'Error') + ': ' +
    String((e && e.message) || e).slice(0, 400) +
    (frames ? ' frames: ' + frames.slice(0, 600) : '');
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
    workerData: { dir, compatPath: require('path').join(tmpDir || '', 'cat-compat.js') },
    // 源把数据库、配置写在 NODE_PATH 下：每个源一个目录
    env: Object.assign({}, process.env, { NODE_PATH: dir + '/data' }),
  });
  let entryRef = null;
  const ready = new Promise((resolve, reject) => {
    const ports = [];
    let collectTimer = null;
    let settled = false;
    let probing = false;
    let settling = false;
    let firstPortAt = 0;
    // R156：超时报错带诊断——有没有上报端口、启动期间发过
    // 哪些出站请求（只记 host），下次卡「启动」能直接定性是
    // 没建服务、等网络还是 /config 没就绪，不用再猜。
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      const out = (entryRef && entryRef.outbound) || [];
      const hosts = [];
      for (const r of out) {
        if (r && r.host && !hosts.includes(r.host)) hosts.push(r.host);
      }
      const detail = ports.length
        ? '已上报端口 ' + ports.join(',') + ' 但 /config 未就绪'
        : '未上报业务端口';
      reject(new Error('源启动超时（60s，' + detail + '，出站 ' +
        out.length + ' 次' +
        (hosts.length ? '：' + hosts.slice(0, 5).join(',') : '') + '）'));
    }, 60000);
    // R123 换源提速：端口一上报就立即探测 /config，合法业务口
    // 直接 settle，不再干等 300ms 收集窗口（旧版每次 /load
    // 固定多等窗口）。探测不合法（管理口先到）则落回收集
    // 窗口+逐口探测的原逻辑，多端口源正确性不变；/config
    // 探测结果源内有缓存，Dart 验活再拉不重复付首拉成本。
    const trySettleFast = async (port) => {
      if (settled || probing) return;
      probing = true;
      let ok = false;
      try { ok = await probeSites(port, 800); } catch (_) { ok = false; }
      probing = false;
      if (settled || !ok) return;
      settled = true;
      clearTimeout(timer);
      if (collectTimer) clearTimeout(collectTimer);
      resolve(port);
    };
    const settle = async () => {
      if (settled || settling) return;
      settling = true;
      try {
        // R156：逐个探测已上报端口挑业务口；一个都不合法时
        // 不立刻回退首口——自建服务的源可能先报管理/代理口、
        // 业务口晚几秒才监听（或 /config 首调慢），给首口后
        // 6s 窗口继续收端口重试，窗口过后才回退首口（Dart
        // 验活按原逻辑失败回滚，不比现状差）。
        for (;;) {
          if (settled) return;
          const uniq = [];
          for (const p of ports) if (!uniq.includes(p)) uniq.push(p);
          if (!uniq.length) return;
          for (const p of uniq) {
            if (await probeSites(p, PORT_PROBE_TIMEOUT_MS)) {
              if (settled) return;
              settled = true;
              clearTimeout(timer);
              return resolve(p);
            }
            if (settled) return;
          }
          if (Date.now() - firstPortAt >= 6000) {
            settled = true;
            clearTimeout(timer);
            console.error('[cat_host] port probe: no port returned valid sites, ports=' + uniq.join(','));
            return resolve(uniq[0]);
          }
          await new Promise((r) => setTimeout(r, 700));
        }
      } finally {
        settling = false;
      }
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
      if (!ports.length) firstPortAt = Date.now();
      ports.push(m.port);
      trySettleFast(m.port);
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
  entryRef = entry;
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
        return send(200, { ok: true, outbound: list.slice(-100) });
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
