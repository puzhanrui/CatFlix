// R135：洛雪 LX 音源包装器（独立文件，不进 cat_host.js /
// cat-compat.js）。作为普通源部署：index.js = 本文件，
// index.config.js = { lxScript: "<用户脚本原文>" }，由
// cat_host.js 在独立 Worker 里 require 并调 start(config)，
// 经 catServerFactory 起本地 HTTP 服务上报端口（与猫源同一
// 契约，单端口：cat_host 的 /config 探测不命中后按单端口
// settle，见 cat_host.js load()）。
//
// 端点（仅本机 127.0.0.1 动态端口，Dart 侧调用）：
//   POST /lx/init    -> { ok, sources } / { ok:false, error }
//   POST /lx/resolve -> 入参 { source, quality, musicInfo }
//                       出参 { ok, url } / { ok:false, error }
//
// 隔离：用户脚本在 vm 上下文里运行，只注入 lx 接口对象与
// 常用全局（console/定时器/btoa/URL/TextEncoder/Buffer），
// 不给 require/process/module。lx.request 受控出站：仅
// http/https、拒绝本机/内网地址（防打本机控制口与局域网）、
// 超时与响应大小上限、不带 App 的 cookie/token（只透传
// 脚本自己给的请求头）。脚本原文只来自运行时下载/导入缓存，
// 不进公开仓库。
'use strict';

const http = require('http');
const https = require('https');
const vm = require('vm');
const crypto = require('crypto');
const zlib = require('zlib');
const querystring = require('querystring');

// ------------------------------------------------------------------
// 出站地址守卫
// ------------------------------------------------------------------

function isBlockedHost(hostname) {
  if (!hostname) return true;
  let host = String(hostname).toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) host = host.slice(1, -1);
  if (host === 'localhost' || host.endsWith('.localhost')) return true;
  if (host.endsWith('.local') || host.endsWith('.internal')) return true;
  // IPv6：回环 / 未指定 / 链路本地 / 唯一本地 / IPv4 映射再判。
  if (host.includes(':')) {
    if (host === '::1' || host === '::') return true;
    if (host.startsWith('fe8') || host.startsWith('fe9') ||
        host.startsWith('fea') || host.startsWith('feb')) return true;
    if (host.startsWith('fc') || host.startsWith('fd')) return true;
    const mapped = host.match(/::ffff:(\d+\.\d+\.\d+\.\d+)$/);
    if (mapped) return isBlockedHost(mapped[1]);
    return false;
  }
  const parts = host.split('.');
  if (parts.length === 4 && parts.every((p) => /^\d+$/.test(p))) {
    const a = Number(parts[0]);
    const b = Number(parts[1]);
    if (a === 0 || a === 10 || a === 127) return true;
    if (a === 169 && b === 254) return true; // 链路本地
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 100 && b >= 64 && b <= 127) return true; // CGNAT
    if (a >= 224) return true; // 组播/保留
    return false;
  }
  // 纯数字/十六进制形态的 IP（如 2130706433、0x7f000001）
  // 一律拒绝，不给绕过字面量检查的机会。
  if (/^\d+$/.test(host) || /^0x[0-9a-f]+$/.test(host)) return true;
  return false;
}

function sanitizeError(err) {
  let msg = '';
  if (typeof err === 'string') msg = err;
  else if (err && err.message) msg = String(err.message);
  else if (err != null) msg = String(err);
  msg = msg.trim();
  if (!msg) msg = '未知错误';
  // 错误文案会进 UI 与日志：完整 URL 可能带签名参数，
  // 只留 scheme://host。
  msg = msg.replace(/https?:\/\/[^\s"'<>]+/gi, (m) => {
    try {
      const u = new URL(m);
      return u.protocol + '//' + u.host;
    } catch (_) {
      return '(url)';
    }
  });
  if (msg.length > 300) msg = msg.slice(0, 300) + '…';
  return msg;
}

// ------------------------------------------------------------------
// lx.utils（与洛雪桌面端接口面一致）
// ------------------------------------------------------------------

function toBuffer(data) {
  if (Buffer.isBuffer(data)) return data;
  if (data instanceof ArrayBuffer) return Buffer.from(data);
  if (ArrayBuffer.isView(data)) {
    return Buffer.from(data.buffer, data.byteOffset, data.byteLength);
  }
  if (Array.isArray(data)) return Buffer.from(data);
  return Buffer.from(String(data == null ? '' : data), 'utf8');
}

const lxUtils = {
  buffer: {
    from(data, encoding) {
      if (typeof data === 'string') {
        return Buffer.from(data, encoding || 'utf8');
      }
      return toBuffer(data);
    },
    bufToString(buf, encoding) {
      return toBuffer(buf).toString(encoding || 'utf8');
    },
  },
  crypto: {
    md5(str) {
      return crypto.createHash('md5').update(String(str), 'utf8').digest('hex');
    },
    aesEncrypt(buffer, mode, key, iv) {
      const cipher = crypto.createCipheriv(
        String(mode),
        toBuffer(key),
        iv == null ? null : toBuffer(iv)
      );
      return Buffer.concat([cipher.update(toBuffer(buffer)), cipher.final()]);
    },
    aesDecrypt(buffer, mode, key, iv) {
      const decipher = crypto.createDecipheriv(
        String(mode),
        toBuffer(key),
        iv == null ? null : toBuffer(iv)
      );
      return Buffer.concat([decipher.update(toBuffer(buffer)), decipher.final()]);
    },
    rsaEncrypt(buffer, key) {
      return crypto.publicEncrypt(
        { key: String(key), padding: crypto.constants.RSA_PKCS1_PADDING },
        toBuffer(buffer)
      );
    },
    randomBytes(size) {
      return crypto.randomBytes(Number(size) || 16);
    },
  },
  zlib: {
    inflate(buffer) {
      return new Promise((resolve, reject) => {
        zlib.inflate(toBuffer(buffer), (err, out) =>
          err ? reject(err) : resolve(out));
      });
    },
    deflate(buffer) {
      return new Promise((resolve, reject) => {
        zlib.deflate(toBuffer(buffer), (err, out) =>
          err ? reject(err) : resolve(out));
      });
    },
  },
};

// ------------------------------------------------------------------
// lx.request：受控出站。internal 仅供本地自测注入
// （allowPrivate），vm 内的脚本拿到的是固定 internal=null
// 的包装，无法触达。
// ------------------------------------------------------------------

const MAX_RESPONSE_BYTES = 10 * 1024 * 1024;
const DEFAULT_TIMEOUT_MS = 15000;
const MAX_TIMEOUT_MS = 60000;

function lxRequest(url, options, callback, internal) {
  if (typeof options === 'function') {
    callback = options;
    options = {};
  }
  options = options || {};
  if (typeof callback !== 'function') callback = () => {};
  let finished = false;
  const done = (err, resp, body) => {
    if (finished) return;
    finished = true;
    try {
      callback(err, resp, body);
    } catch (_) {}
  };

  let target;
  try {
    target = new URL(String(url));
  } catch (_) {
    process.nextTick(() => done(new Error('请求地址无效')));
    return { abort() {} };
  }

  const method = String(options.method || 'GET').toUpperCase();
  const headers = {};
  const rawHeaders = options.headers || {};
  for (const key of Object.keys(rawHeaders)) {
    const lower = key.toLowerCase();
    // host/content-length 由底层按实际请求重算，脚本给的
    // 旧值透传会造成请求走私式错位，一律剔除。
    if (lower === 'host' || lower === 'content-length') continue;
    const value = rawHeaders[key];
    if (value == null) continue;
    headers[key] = String(value);
  }
  const hasHeader = (name) =>
    Object.keys(headers).some((k) => k.toLowerCase() === name);

  let payload = null;
  if (options.form != null) {
    payload = typeof options.form === 'string'
      ? options.form
      : querystring.stringify(options.form);
    if (!hasHeader('content-type')) {
      headers['Content-Type'] = 'application/x-www-form-urlencoded';
    }
  } else if (options.body != null) {
    if (typeof options.body === 'string' || Buffer.isBuffer(options.body)) {
      payload = options.body;
    } else {
      payload = JSON.stringify(options.body);
      if (!hasHeader('content-type')) {
        headers['Content-Type'] = 'application/json';
      }
    }
  }
  if (payload != null && method !== 'GET' && method !== 'HEAD') {
    headers['Content-Length'] = String(
      Buffer.isBuffer(payload) ? payload.length : Buffer.byteLength(payload)
    );
  } else {
    payload = null;
  }
  if (!hasHeader('accept-encoding')) {
    headers['Accept-Encoding'] = 'gzip, deflate, br';
  }

  let timeoutMs = Number(options.timeout) || DEFAULT_TIMEOUT_MS;
  if (timeoutMs < 1000) timeoutMs = 1000;
  if (timeoutMs > MAX_TIMEOUT_MS) timeoutMs = MAX_TIMEOUT_MS;
  const followRedirect =
    options.followRedirect !== false && options.followAllRedirects !== false;
  const allowPrivate = !!(internal && internal.allowPrivate);

  let currentReq = null;
  let aborted = false;
  const deadline = setTimeout(() => {
    const err = new Error('请求超时');
    err.code = 'ETIMEDOUT';
    if (currentReq) currentReq.destroy(err);
    done(err);
  }, timeoutMs);

  const attempt = (currentUrl, currentMethod, currentPayload, hop) => {
    if (aborted) return;
    if (currentUrl.protocol !== 'http:' && currentUrl.protocol !== 'https:') {
      clearTimeout(deadline);
      done(new Error('只支持 http/https 请求'));
      return;
    }
    if (!allowPrivate && isBlockedHost(currentUrl.hostname)) {
      clearTimeout(deadline);
      done(new Error('拒绝访问本机/内网地址'));
      return;
    }
    const lib = currentUrl.protocol === 'https:' ? https : http;
    const reqHeaders = Object.assign({}, headers);
    if (currentPayload == null) {
      for (const k of Object.keys(reqHeaders)) {
        const lk = k.toLowerCase();
        if (lk === 'content-length' || lk === 'content-type') {
          delete reqHeaders[k];
        }
      }
    }
    let req;
    try {
      req = lib.request(
        currentUrl,
        { method: currentMethod, headers: reqHeaders },
        (res) => {
          const status = res.statusCode || 0;
          const location = res.headers.location;
          const isRedirect =
            status === 301 || status === 302 || status === 303 ||
            status === 307 || status === 308;
          if (followRedirect && isRedirect && location && hop < 5) {
            res.resume();
            res.on('end', () => {
              let next;
              try {
                next = new URL(location, currentUrl);
              } catch (_) {
                clearTimeout(deadline);
                done(new Error('重定向地址无效'));
                return;
              }
              let nextMethod = currentMethod;
              let nextPayload = currentPayload;
              if (status === 303 && currentMethod !== 'HEAD') {
                nextMethod = 'GET';
                nextPayload = null;
              } else if (
                (status === 301 || status === 302) &&
                currentMethod === 'POST'
              ) {
                nextMethod = 'GET';
                nextPayload = null;
              }
              attempt(next, nextMethod, nextPayload, hop + 1);
            });
            return;
          }
          const chunks = [];
          let total = 0;
          let stream = res;
          const encoding = String(res.headers['content-encoding'] || '')
            .toLowerCase();
          try {
            if (encoding.includes('gzip')) stream = res.pipe(zlib.createGunzip());
            else if (encoding.includes('deflate')) stream = res.pipe(zlib.createInflate());
            else if (encoding.includes('br')) stream = res.pipe(zlib.createBrotliDecompress());
          } catch (_) {
            stream = res;
          }
          stream.on('data', (chunk) => {
            total += chunk.length;
            if (total > MAX_RESPONSE_BYTES) {
              const err = new Error('响应过大');
              err.code = 'ERESPONSETOOBIG';
              req.destroy(err);
              clearTimeout(deadline);
              done(err);
              return;
            }
            chunks.push(chunk);
          });
          stream.on('end', () => {
            clearTimeout(deadline);
            const text = Buffer.concat(chunks).toString('utf8');
            let body = text;
            const trimmed = text.trim();
            if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
              try {
                body = JSON.parse(trimmed);
              } catch (_) {
                body = text;
              }
            }
            const resp = {
              statusCode: status,
              statusMessage: res.statusMessage || '',
              headers: res.headers,
              body,
            };
            done(null, resp, body);
          });
          stream.on('error', (err) => {
            clearTimeout(deadline);
            done(err);
          });
        }
      );
    } catch (err) {
      clearTimeout(deadline);
      done(err);
      return;
    }
    currentReq = req;
    req.on('error', (err) => {
      clearTimeout(deadline);
      done(err);
    });
    if (currentPayload != null) req.write(currentPayload);
    req.end();
  };

  attempt(target, method, payload, 0);
  return {
    abort() {
      aborted = true;
      clearTimeout(deadline);
      if (currentReq) currentReq.destroy();
    },
  };
}

// ------------------------------------------------------------------
// 脚本运行时（vm 隔离）
// ------------------------------------------------------------------

function parseScriptInfo(scriptText) {
  const info = {
    name: '',
    description: '',
    author: '',
    homepage: '',
    version: '',
    rawScript: scriptText,
  };
  const head = scriptText.slice(0, 4096);
  const grab = (key) => {
    const m = head.match(new RegExp('@' + key + '\\s+([^\\n\\r*]+)'));
    return m ? m[1].trim() : '';
  };
  info.name = grab('name');
  info.description = grab('description');
  info.author = grab('author');
  info.homepage = grab('homepage');
  info.version = grab('version');
  return info;
}

function normalizeSources(raw) {
  const out = {};
  if (!raw || typeof raw !== 'object') return out;
  for (const key of Object.keys(raw)) {
    const item = raw[key];
    if (!item || typeof item !== 'object') continue;
    // Array.from 在宿主 realm 建数组（vm 内数组的原型不同，
    // JSON 序列化无碍，但宿主侧比较/处理更干净）。
    const strList = (v) =>
      Array.isArray(v) ? Array.from(v, (x) => String(x)) : [];
    out[String(key)] = {
      name: String(item.name || key),
      type: String(item.type || 'music'),
      actions: strList(item.actions),
      qualitys: strList(item.qualitys),
    };
  }
  return out;
}

function createRuntime(scriptText) {
  let requestHandler = null;
  let initData = null;
  let initError = null;
  const initWaiters = [];

  const settleInit = () => {
    while (initWaiters.length) {
      const waiter = initWaiters.shift();
      waiter();
    }
  };

  const lx = {
    EVENT_NAMES: {
      request: 'request',
      inited: 'inited',
      updateAlert: 'updateAlert',
    },
    env: 'desktop',
    version: '2.6.0',
    currentScriptInfo: parseScriptInfo(scriptText),
    utils: lxUtils,
    request(url, options, callback) {
      // 固定 internal=null：脚本无法触达自测用的放行参数。
      return lxRequest(url, options, callback, null);
    },
    on(eventName, handler) {
      if (eventName === 'request' && typeof handler === 'function') {
        requestHandler = handler;
      }
      return Promise.resolve();
    },
    send(eventName, data) {
      if (eventName === 'inited') {
        if (!initData) {
          initData = data && typeof data === 'object' ? data : {};
          settleInit();
        }
      }
      // updateAlert 等其余事件吞掉：第一期不弹更新提示。
      return Promise.resolve();
    },
  };

  const sandbox = {
    lx,
    console,
    setTimeout,
    clearTimeout,
    setInterval,
    clearInterval,
    queueMicrotask,
    btoa: (s) => Buffer.from(String(s), 'binary').toString('base64'),
    atob: (s) => Buffer.from(String(s), 'base64').toString('binary'),
    URL,
    URLSearchParams,
    TextEncoder,
    TextDecoder,
    Buffer,
  };
  const context = vm.createContext(sandbox);

  try {
    const script = new vm.Script(scriptText, { filename: 'lx-script.js' });
    script.runInContext(context, { timeout: 10000 });
  } catch (err) {
    initError = sanitizeError(err);
    settleInit();
  }

  return {
    // 等脚本 send(inited)；脚本同步抛错或超时都给出
    // 结构化错误，Dart 侧据此提示，不假装初始化成功。
    waitInit(timeoutMs) {
      return new Promise((resolve) => {
        const finish = () => {
          if (initData) {
            resolve({
              ok: true,
              sources: normalizeSources(initData.sources),
            });
          } else {
            resolve({
              ok: false,
              error: initError || '脚本初始化超时，未声明可用平台',
            });
          }
        };
        if (initData || initError) {
          finish();
          return;
        }
        const timer = setTimeout(() => {
          const idx = initWaiters.indexOf(onSettle);
          if (idx >= 0) initWaiters.splice(idx, 1);
          finish();
        }, timeoutMs || 20000);
        const onSettle = () => {
          clearTimeout(timer);
          finish();
        };
        initWaiters.push(onSettle);
      });
    },

    async resolve(source, quality, musicInfo) {
      if (!requestHandler) {
        return { ok: false, error: '脚本未注册取链处理（on request 缺失）' };
      }
      let result;
      let timer = null;
      try {
        result = await Promise.race([
          Promise.resolve(
            requestHandler({
              source: String(source || ''),
              action: 'musicUrl',
              info: { type: String(quality || ''), musicInfo: musicInfo || {} },
            })
          ),
          new Promise((_, reject) => {
            timer = setTimeout(() => reject(new Error('取链超时')), 30000);
          }),
        ]);
      } catch (err) {
        return { ok: false, error: sanitizeError(err) };
      } finally {
        if (timer) clearTimeout(timer);
      }
      let url = '';
      if (typeof result === 'string') url = result;
      else if (result && typeof result.url === 'string') url = result.url;
      else if (result && result.data && typeof result.data.url === 'string') {
        url = result.data.url;
      }
      url = url.trim();
      if (!url) return { ok: false, error: '脚本未返回播放地址' };
      let parsed;
      try {
        parsed = new URL(url);
      } catch (_) {
        return { ok: false, error: '脚本返回的播放地址无效' };
      }
      if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
        return { ok: false, error: '脚本返回的播放地址不是 http/https' };
      }
      if (isBlockedHost(parsed.hostname)) {
        return { ok: false, error: '脚本返回的播放地址指向本机/内网，已拒绝' };
      }
      return { ok: true, url };
    },
  };
}

// ------------------------------------------------------------------
// start(config)：cat_host.js 契约入口
// ------------------------------------------------------------------

function start(config) {
  const scriptText =
    config && typeof config.lxScript === 'string' ? config.lxScript : '';
  const runtime = createRuntime(scriptText);

  const handle = (req, res) => {
    const sendJson = (code, body) => {
      const text = JSON.stringify(body);
      res.writeHead(code, { 'content-type': 'application/json' });
      res.end(text);
    };
    const path = String(req.url || '').split('?')[0];
    if (req.method !== 'POST' ||
        (path !== '/lx/init' && path !== '/lx/resolve')) {
      sendJson(404, { ok: false, error: 'not found' });
      return;
    }
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > 1024 * 1024) {
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', async () => {
      let body = {};
      try {
        const text = Buffer.concat(chunks).toString('utf8');
        body = text ? JSON.parse(text) : {};
      } catch (_) {
        sendJson(400, { ok: false, error: '请求体不是合法 JSON' });
        return;
      }
      try {
        if (path === '/lx/init') {
          sendJson(200, await runtime.waitInit(20000));
        } else {
          sendJson(
            200,
            await runtime.resolve(body.source, body.quality, body.musicInfo)
          );
        }
      } catch (err) {
        sendJson(200, { ok: false, error: sanitizeError(err) });
      }
    });
    req.on('error', () => {
      try {
        sendJson(400, { ok: false, error: '请求读取失败' });
      } catch (_) {}
    });
  };

  const factory =
    typeof globalThis.catServerFactory === 'function'
      ? globalThis.catServerFactory
      : (h) => http.createServer(h);
  const server = factory(handle);
  server.listen(0, '127.0.0.1');
  return server;
}

module.exports = {
  start,
  // 以下仅供本地自测（node 直接 require 本文件时可用；
  // vm 内的用户脚本拿不到 module，触达不到）。
  _createRuntime: createRuntime,
  _isBlockedHost: isBlockedHost,
  _lxRequest: lxRequest,
};
