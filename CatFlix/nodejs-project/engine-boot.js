/*
 * engine-boot.js — 源自 MiraPlay 的 Node 猫源保护机制，供 CatFlix 通过
 * NODE_OPTIONS=--require 在猫源 index.js 加载前预执行。
 *
 * 目的：移动端 Node 同进程运行时，猫源内部 AxiosError/Pino 会把整个
 * Socket/ClientRequest/Agent 对象图做 JSON 序列化，少量并发错误即可构造
 * 数百 MB 字符串，触发 Jetsam 强杀（表现为点猫源即闪退，无崩溃日志）。
 * 这里对 stdout/stderr 写入限流 + 给核心网络对象装小摘要 toJSON，
 * 从源头阻止巨型字符串产生。fail-open：任何失败都不影响猫源启动。
 *
 * v22 追加：顶层探针 + 分层兜底垫片（wasm 能力检测 / sql.js 内存 KV stub）。
 * 用户要求废除内置站点，订阅脚本是唯一猫源；搜索/详情/播放为纯 HTTP+正则，
 * 不依赖 sql.js 的 WebAssembly（其只用于 115 分享本地缓存）。垫片全程 try/catch，
 * 任何失败都只打日志，绝不 abort 主进程。
 */
'use strict';

const MAX_OUTPUT_BYTES = 64 * 1024;
const PRESERVED_HEAD_BYTES = 48 * 1024;
const PRESERVED_TAIL_BYTES = 8 * 1024;
const GUARDED_WRITE = Symbol('nodeOutputGuard');

function byteLength(value, encoding) {
  if (typeof value === 'string') {
    return Buffer.byteLength(value, encoding);
  }
  // 与 Node 18 Writable.write 接受的二进制类型保持一致。不能把 Uint16Array、
  // DataView 等原本非法的输入转换成 Buffer，否则会改变旧错误语义。
  if (Buffer.isBuffer(value) || value instanceof Uint8Array) {
    return value.byteLength;
  }
  return null;
}

function trimDanglingSurrogateAtEnd(value) {
  if (value.length === 0) {
    return value;
  }
  const lastCodeUnit = value.charCodeAt(value.length - 1);
  return lastCodeUnit >= 0xD800 && lastCodeUnit <= 0xDBFF
    ? value.slice(0, -1)
    : value;
}

function trimDanglingSurrogateAtStart(value) {
  if (value.length === 0) {
    return value;
  }
  const firstCodeUnit = value.charCodeAt(0);
  return firstCodeUnit >= 0xDC00 && firstCodeUnit <= 0xDFFF
    ? value.slice(1)
    : value;
}

function stringPrefixWithinBytes(value, maxBytes, encoding) {
  let low = 0;
  let high = Math.min(value.length, maxBytes);
  while (low < high) {
    const middle = Math.ceil((low + high) / 2);
    if (Buffer.byteLength(value.slice(0, middle), encoding) <= maxBytes) {
      low = middle;
    } else {
      high = middle - 1;
    }
  }
  return trimDanglingSurrogateAtEnd(value.slice(0, low));
}

function stringSuffixWithinBytes(value, maxBytes, encoding) {
  let low = Math.max(0, value.length - maxBytes);
  let high = value.length;
  while (low < high) {
    const middle = Math.floor((low + high) / 2);
    if (Buffer.byteLength(value.slice(middle), encoding) <= maxBytes) {
      high = middle;
    } else {
      low = middle + 1;
    }
  }
  // base64/base64url 每 4 个字符、hex 每 2 个字符才是一个完整编码组。
  // 尾部若从组内开始单独解码，会改变分组起点，得到的就不是原数据尾部。
  const normalizedEncoding = String(encoding).toLowerCase();
  const quantum = normalizedEncoding === 'base64' || normalizedEncoding === 'base64url'
    ? 4
    : normalizedEncoding === 'hex'
      ? 2
      : 1;
  if (quantum > 1) {
    low += (quantum - (low % quantum)) % quantum;
  }
  return trimDanglingSurrogateAtStart(value.slice(low));
}

function truncationNotice(originalBytes, preservedBytes) {
  const droppedBytes = Math.max(0, originalBytes - preservedBytes);
  return `\n[NodeOutputGuard] oversized write truncated: original=${originalBytes} bytes, dropped=${droppedBytes} bytes.\n`;
}

function truncateString(value, originalBytes, encoding) {
  const headString = stringPrefixWithinBytes(value, PRESERVED_HEAD_BYTES, encoding);
  const tailString = stringSuffixWithinBytes(value, PRESERVED_TAIL_BYTES, encoding);
  const head = Buffer.from(headString, encoding);
  const tail = Buffer.from(tailString, encoding);
  const notice = Buffer.from(truncationNotice(originalBytes, head.length + tail.length));
  // 必须返回独立的小 Buffer。直接拼接 slice 字符串可能让 V8 的 SlicedString
  // 继续持有数百 MB 的原始 backing store，直到 stdout 写入完成才能回收。
  return Buffer.concat([head, notice, tail]);
}

function truncateBinary(value, originalBytes) {
  const source = Buffer.isBuffer(value)
    ? value
    : Buffer.from(value.buffer, value.byteOffset, value.byteLength);
  const head = source.subarray(0, PRESERVED_HEAD_BYTES);
  const tail = source.subarray(Math.max(PRESERVED_HEAD_BYTES, source.length - PRESERVED_TAIL_BYTES));
  const notice = Buffer.from(truncationNotice(originalBytes, head.length + tail.length));
  return Buffer.concat([head, notice, tail]);
}

function guardWriteArgs(args) {
  if (!Array.isArray(args) || args.length === 0) {
    return args;
  }
  const chunk = args[0];
  const encoding = typeof args[1] === 'string' ? args[1] : 'utf8';
  const originalBytes = byteLength(chunk, encoding);
  if (originalBytes === null || originalBytes <= MAX_OUTPUT_BYTES) {
    return args;
  }

  const safeArgs = args.slice();
  safeArgs[0] = typeof chunk === 'string'
    ? truncateString(chunk, originalBytes, encoding)
    : truncateBinary(chunk, originalBytes);
  return safeArgs;
}

function installOutputGuard(output) {
  if (!output || typeof output.write !== 'function') {
    throw new TypeError('output.write must be a function');
  }
  if (output.write[GUARDED_WRITE]) {
    return output.write;
  }

  const originalWrite = output.write;
  const guardedWrite = function (...args) {
    return Reflect.apply(originalWrite, this, guardWriteArgs(args));
  };
  Object.defineProperty(guardedWrite, GUARDED_WRITE, {value: true});
  output.write = guardedWrite;
  return guardedWrite;
}




const http = require('http');
const net = require('net');

const MAX_SUMMARY_STRING_LENGTH = 512;
const MAX_COLLECTION_BUCKETS = 128;
const MAX_COLLECTION_ENTRIES = 10_000;

function boundedString(value, maxLength = MAX_SUMMARY_STRING_LENGTH) {
  if (typeof value !== 'string') {
    return undefined;
  }
  return value.length <= maxLength
    ? value
    : `${value.slice(0, maxLength)}…`;
}

function safeRead(target, key) {
  try {
    return target[key];
  } catch {
    return undefined;
  }
}

function safeNumber(target, key) {
  const value = safeRead(target, key);
  return typeof value === 'number' && Number.isFinite(value) ? value : undefined;
}

function safeBoolean(target, key) {
  const value = safeRead(target, key);
  return typeof value === 'boolean' ? value : undefined;
}

function countCollectionEntries(collection) {
  if (!collection || typeof collection !== 'object') {
    return 0;
  }
  try {
    let total = 0;
    let scannedBuckets = 0;
    for (const key in collection) {
      if (!Object.prototype.hasOwnProperty.call(collection, key)) {
        continue;
      }
      if (scannedBuckets >= MAX_COLLECTION_BUCKETS) {
        return `${Math.min(total, MAX_COLLECTION_ENTRIES)}+`;
      }
      scannedBuckets += 1;
      // Agent集合正常是普通数据属性。跳过访问器，避免日志序列化主动执行
      // 第三方定义的 getter，产生副作用或额外的大对象分配。
      const descriptor = Object.getOwnPropertyDescriptor(collection, key);
      if (!descriptor || !Object.prototype.hasOwnProperty.call(descriptor, 'value')) {
        continue;
      }
      const value = descriptor.value;
      total += Array.isArray(value) ? value.length : 1;
      if (total >= MAX_COLLECTION_ENTRIES) {
        return `${MAX_COLLECTION_ENTRIES}+`;
      }
    }
    return total;
  } catch {
    return undefined;
  }
}

function agentSummary() {
  return {
    type: 'Agent',
    defaultPort: safeNumber(this, 'defaultPort'),
    keepAlive: safeBoolean(this, 'keepAlive'),
    activeSockets: countCollectionEntries(safeRead(this, 'sockets')),
    freeSockets: countCollectionEntries(safeRead(this, 'freeSockets')),
    pendingRequests: countCollectionEntries(safeRead(this, 'requests')),
  };
}

function clientRequestSummary() {
  return {
    type: 'ClientRequest',
    method: boundedString(safeRead(this, 'method'), 32),
    finished: safeBoolean(this, 'finished'),
    destroyed: safeBoolean(this, 'destroyed'),
    aborted: safeBoolean(this, 'aborted'),
    reusedSocket: safeBoolean(this, 'reusedSocket'),
  };
}

function incomingMessageSummary() {
  return {
    type: 'IncomingMessage',
    method: boundedString(safeRead(this, 'method'), 32),
    statusCode: safeNumber(this, 'statusCode'),
    complete: safeBoolean(this, 'complete'),
    aborted: safeBoolean(this, 'aborted'),
    destroyed: safeBoolean(this, 'destroyed'),
  };
}

function socketSummary() {
  return {
    type: 'Socket',
    connecting: safeBoolean(this, 'connecting'),
    destroyed: safeBoolean(this, 'destroyed'),
    encrypted: safeRead(this, 'encrypted') === true,
    authorized: safeBoolean(this, 'authorized'),
    localPort: safeNumber(this, 'localPort'),
    remotePort: safeNumber(this, 'remotePort'),
  };
}

function installBoundedToJSON(prototype, serializer) {
  if (!prototype) {
    return false;
  }
  try {
    if ('toJSON' in prototype) {
      return false;
    }
    Object.defineProperty(prototype, 'toJSON', {
      value: serializer,
      configurable: true,
      writable: true,
      enumerable: false,
    });
    return true;
  } catch {
    // 保护层必须 fail-open。未来 Node 若冻结核心原型，只跳过该类型，不能阻止源启动。
    return false;
  }
}

function installNetworkSerializationGuard() {
  // AxiosError 等异常会把 Agent/Socket/Request/Response 挂到自身可枚举字段上。
  // Pino 随后对整张网络对象图做 JSON 序列化，少量并发请求即可膨胀到数百 MB。
  // 为 Node 核心网络对象提供稳定的小摘要，使任何遵循 JSON 语义的日志库都在
  // 深度遍历之前停止；不改变请求对象本身，也不干预网络行为。
  installBoundedToJSON(http.Agent && http.Agent.prototype, agentSummary);
  installBoundedToJSON(http.ClientRequest && http.ClientRequest.prototype, clientRequestSummary);
  installBoundedToJSON(http.IncomingMessage && http.IncomingMessage.prototype, incomingMessageSummary);
  installBoundedToJSON(net.Socket && net.Socket.prototype, socketSummary);
}


// ============================================================================
// CATFLIX 订阅唯一猫源：顶层探针 + 分层兜底垫片
// 全程 fail-open：任何垫片失败都只打日志，绝不 abort 主进程。
// ============================================================================

const CATFLIX_PROBE_TAG = '[CATFLIX_PROBE]';
const CATFLIX_LOAD_GUARD = Symbol('catflixSqlLoadGuard');

/// 顶层探针：必须在注入任何垫片之前调用，反映运行时真实能力。
/// 输出形如：[CATFLIX_PROBE] wasm=undefined node=18.20.4 arch=arm64
function printProbeRuntime() {
  let wasm = 'undefined';
  try { wasm = (typeof WebAssembly === 'undefined') ? 'undefined' : 'native'; } catch (e) { wasm = 'error'; }
  let node = 'unknown';
  try {
    node = (typeof process !== 'undefined' && process.versions && process.versions.node)
      ? process.versions.node : 'unknown';
  } catch (e) {}
  let arch = 'unknown';
  try { arch = (typeof process !== 'undefined' && process.arch) ? process.arch : 'unknown'; } catch (e) {}
  try {
    console.error(`${CATFLIX_PROBE_TAG} wasm=${wasm} node=${node} arch=${arch}`);
  } catch (e) {}
  return wasm;
}

/// 原生 WebAssembly 是否完整可用：缺失 instantiate/compile/validate/Module/Memory
/// 任一关键成员都算残缺，不能只看 typeof WebAssembly !== 'undefined'。
function isWebAssemblyUsable(wa) {
  if (wa === null || typeof wa !== 'object') { return false; }
  if (typeof wa.instantiate !== 'function') { return false; }
  if (typeof wa.compile !== 'function') { return false; }
  if (typeof wa.validate !== 'function') { return false; }
  if (typeof wa.Module === 'undefined' || typeof wa.Memory === 'undefined') { return false; }
  return true;
}

/// 档2：iOS15 NodeMobile 可能没有 WebAssembly 或只有残缺实现。
/// v45 修复：绝不伪造 / 替换 globalThis.WebAssembly。Node 18 内置 undici 的
/// llhttp 解析器走 WASM，其能力检测会被“半残对象”骗过而误选 wasm 路径，
/// 旧 stub 的 instantiate 明确 reject → unhandledRejection → 引擎启动崩溃。
/// 保持原生 undefined / 残缺对象，undici 与 sql.js 会自行回退到纯 JS 路径。
function installWebAssemblyStubIfNeeded() {
  try {
    const root = (typeof globalThis !== 'undefined') ? globalThis
      : (typeof global !== 'undefined' ? global : null);
    if (!root) { return 'no-global'; }
    // 原生缺失：保持 undefined，不做任何赋值。
    if (typeof root.WebAssembly === 'undefined') { return 'native-absent'; }
    // 原生存在但残缺：同样不替换，保留残缺对象让上层自行 fallback。
    if (isWebAssemblyUsable(root.WebAssembly)) { return 'native'; }
    return 'native-partial';
  } catch (e) {
    console.error(`${CATFLIX_PROBE_TAG} wasm 能力检测失败:`, e && (e.stack || e.message || e));
    return 'failed';
  }
}

/// 档3：纯 JS 内存 KV stub。方法面按 kstore fake115share 的实际调用点裁剪：
/// new Database / run / exec / prepare(bind/step/getAsObject/free) / get / getAll /
/// all / set / each / close / export / getRowsModified。
/// 只用于本地缓存降级；搜索/详情/播放走纯 HTTP，不依赖它。
function createMemoryDatabaseStub() {
  function Statement(sql) {
    this.sql = sql;
    this.params = [];
    this._done = false;
  }
  Statement.prototype.bind = function (params) {
    this.params = Array.isArray(params) ? params.slice() : (params == null ? [] : [params]);
    this._done = false;
    return this;
  };
  Statement.prototype.step = function () { return false; };
  Statement.prototype.getAsObject = function () { return null; };
  Statement.prototype.get = function () { return []; };
  Statement.prototype.free = function () { return true; };
  Statement.prototype.reset = function () { this._done = false; return this; };
  Statement.prototype.clearBindings = function () { this.params = []; return this; };
  Statement.prototype.run = function (params) { this.bind(params); return this; };
  Statement.prototype.getSQL = function () { return this.sql; };
  Statement.prototype.getColumnNames = function () { return []; };

  function MemoryDatabase(data) {
    this._data = data;
    this._rows = Object.create(null);
    this._closed = false;
    this.changes = 0;
  }
  MemoryDatabase.prototype.run = function () { this.changes = 0; return this; };
  MemoryDatabase.prototype.exec = function (sql, params, callback) {
    if (typeof params === 'function') { callback = params; params = undefined; }
    if (typeof callback === 'function') {
      try { callback(null); } catch (e) {}
    }
    return [];
  };
  MemoryDatabase.prototype.prepare = function (sql) { return new Statement(sql); };
  MemoryDatabase.prototype.get = function () { return undefined; };
  MemoryDatabase.prototype.getAll = function () { return []; };
  MemoryDatabase.prototype.all = function () { return []; };
  MemoryDatabase.prototype.set = function () { return this; };
  MemoryDatabase.prototype.each = function (sql, params, rowCb, doneCb) {
    if (typeof params === 'function') { doneCb = rowCb; rowCb = params; params = undefined; }
    if (typeof doneCb === 'function') { try { doneCb(null); } catch (e) {} }
    return this;
  };
  MemoryDatabase.prototype.iterateStatements = function () { return []; };
  MemoryDatabase.prototype.export = function () { return new Uint8Array(0); };
  MemoryDatabase.prototype.getRowsModified = function () { return 0; };
  MemoryDatabase.prototype.handleError = function () { return this; };
  MemoryDatabase.prototype.close = function () { this._closed = true; return true; };

  // sql.js 的 initSqlJs 是可调用工厂；sqlite3 则直接用 .Database。两种形态都兼容。
  function initSqlJsStub(config) {
    return Promise.resolve({ Database: MemoryDatabase });
  }
  initSqlJsStub.Database = MemoryDatabase;
  initSqlJsStub.default = initSqlJsStub;
  return initSqlJsStub;
}

/// hook Module._load：仅在 require('sql.js'/'sqlite3') 时返回 stub，其他模块零影响。
/// 幂等：sql.js 没被 require 时不触发拦截；重复安装只装一次。
function installSQLModuleFallbackIfNeeded() {
  try {
    const Module = require('module');
    if (!Module || typeof Module._load !== 'function') { return 'no-module'; }
    if (Module._load[CATFLIX_LOAD_GUARD]) { return 'already'; }
    const originalLoad = Module._load;
    const stub = createMemoryDatabaseStub();
    const guardedLoad = function (request, parent, isMain) {
      try {
        if (typeof request === 'string') {
          const r = request.toLowerCase();
          if (r === 'sql.js' || r === 'sqlite3' || r.endsWith('/sql.js') || r.endsWith('/sqlite3')) {
            console.error(`${CATFLIX_PROBE_TAG} ${request} 降级为纯 JS 内存 KV stub（无 wasm 依赖）`);
            return stub;
          }
        }
      } catch (e) {}
      return Reflect.apply(originalLoad, this, arguments);
    };
    Object.defineProperty(guardedLoad, CATFLIX_LOAD_GUARD, { value: true });
    Module._load = guardedLoad;
    return 'installed';
  } catch (e) {
    console.error(`${CATFLIX_PROBE_TAG} sql.js 兜底安装失败:`, e && (e.stack || e.message || e));
    return 'failed';
  }
}


const CATFLIX_TAG_GUARD = Symbol('catflixInstanceTagGuard');

/// 把 Swift 传入的本次启动代号注入到所有 HTTP 响应头（X-CatFlix-Instance-Tag）。
/// Swift waitReady 只认代号匹配的 /health，避免旧进程仍占 19788 时被误判为启动成功。
/// 不改 6.6MB 猫源 index.js，只包裹 http.ServerResponse.writeHead；幂等 + fail-open。
function installInstanceTagHeader() {
  try {
    const tag = process.env.CATFLIX_INSTANCE_TAG;
    if (!tag) { return 'no-tag'; }
    const proto = http.ServerResponse && http.ServerResponse.prototype;
    if (!proto) { return 'no-prototype'; }
    if (proto[CATFLIX_TAG_GUARD]) { return 'already'; }
    const originalWriteHead = proto.writeHead;
    if (typeof originalWriteHead !== 'function') { return 'no-writeHead'; }
    const patchedWriteHead = function (statusCode, statusMessage, headers) {
      try {
        if (!this.headersSent) { this.setHeader('X-CatFlix-Instance-Tag', tag); }
      } catch (e) {}
      return Reflect.apply(originalWriteHead, this, arguments);
    };
    Object.defineProperty(patchedWriteHead, CATFLIX_TAG_GUARD, { value: true });
    proto.writeHead = patchedWriteHead;
    return 'installed';
  } catch (e) {
    console.error(`${CATFLIX_PROBE_TAG} instanceTag 注入失败:`, e && (e.stack || e.message || e));
    return 'failed';
  }
}

// ============================================================================
// v46：宿主 API 注入 + 入口模块 start() 自动调用
// 豆儿源是 CommonJS 模块（module.exports={start,...}），不导出即自启动不成立；
// 宿主（MiraPlay）注入 catServerFactory/catDartServerPort/messageToDart 并调用
// start()。CatFlix 用 --require 直接跑 index.js，缺注入且不调 start → 进程
// 执行到 module.exports 即退出（node_start=0）→ 无监听 → /health 超时。
// 老源是自启动脚本、不导出 start → 不触发本 hook → 保持单实例监听，杜绝双监听。
// 全程 fail-open + 全局标志幂等：任何异常只打日志，绝不 abort 主进程。
// 由 installAll 保证在 installInstanceTagHeader（writeHead 包裹）之后调用。
// ============================================================================
function installHostBridge() {
  try {
    const root = (typeof globalThis !== 'undefined') ? globalThis
      : (typeof global !== 'undefined' ? global : null);
    if (!root) { return 'no-global'; }
    if (root.__CATFLIX_HOST_BRIDGE__) { return 'already'; }

    // 宿主 API 注入：不覆盖宿主已注入的同名成员（|| 短路语义）。
    if (!root.catServerFactory) {
      root.catServerFactory = function (handler, opts) {
        const httpMod = require('http');
        // Fastify serverFactory 签名为 (handler, opts)；http.createServer 支持
        // (opts, handler) 与 (handler)，按实参类型归一，两种顺序都稳妥处理。
        if (typeof handler === 'function') {
          return opts ? httpMod.createServer(opts, handler) : httpMod.createServer(handler);
        }
        if (handler && typeof handler === 'object') {
          return typeof opts === 'function'
            ? httpMod.createServer(handler, opts)
            : httpMod.createServer(handler);
        }
        return typeof opts === 'function' ? httpMod.createServer(opts) : httpMod.createServer();
      };
    }
    if (!root.catDartServerPort) {
      root.catDartServerPort = function () { return 0; };
    }
    if (!root.messageToDart) {
      root.messageToDart = async function () { return null; };
    }

    // hook Module._load：仅入口模块（isMain）导出 start 且未启动时调用。
    // engine-boot.js 自身由 --require 加载，isMain=false，不会误触发 start。
    const Module = require('module');
    if (!Module || typeof Module._load !== 'function') { return 'no-module'; }
    const originalLoad = Module._load;
    const bridgedLoad = function (request, parent, isMain) {
      const m = Reflect.apply(originalLoad, this, arguments);
      try {
        if (isMain && m && typeof m.start === 'function' && !root.__CATFLIX_STARTED__) {
          root.__CATFLIX_STARTED__ = true;
          Promise.resolve(m.start()).catch(function (e) {
            console.error(`${CATFLIX_PROBE_TAG} start() 失败:`,
              e && (e.stack || e.message || e));
          });
        }
      } catch (e) {
        console.error(`${CATFLIX_PROBE_TAG} hostBridge:`,
          e && (e.stack || e.message || e));
      }
      return m; // fail-open：任何异常都不阻断模块返回。
    };
    Module._load = bridgedLoad;
    root.__CATFLIX_HOST_BRIDGE__ = true;
    try {
      console.error(`${CATFLIX_PROBE_TAG} hostBridge=installed`
        + '（宿主 API 已注入，入口模块 start() 自动调用已挂载）');
    } catch (e) {}
    return 'installed';
  } catch (e) {
    console.error(`${CATFLIX_PROBE_TAG} hostBridge 安装失败:`,
      e && (e.stack || e.message || e));
    return 'failed';
  }
}

// ============================================================================
// v30：订阅猫源出站请求保护——TLS 证书校验绕过 + 最小超时下限
// 用户已确认猫源可用（同一订阅在别催了 / MiraPlay 正常），失败根因在引擎层：
//   1) 源站证书过期 → NodeMobile 内置 CA 拒接 → CERT_HAS_EXPIRED
//   2) 猫源 index.js 内 axios 硬编码 15s → 源站稍慢即 ECONNABORTED / 请求超时
// 两项都只对 Node 出站请求生效：本地 /health 是 Swift URLSession 轮询的本机
// HTTP 服务（Node 侧为 ServerResponse），既不走 TLS 校验，也不经过
// ClientRequest/Socket.prototype.setTimeout，故就绪判定完全不受影响。
// 全程 fail-open + Symbol 幂等守卫：任一环节失败只打日志，绝不 abort 猫源启动。
// ============================================================================

// 用 Symbol.for 全局注册表：即使 engine-boot 被重复 require（模块重新执行），
// 守卫仍是同一个 Symbol，跨加载也保持幂等，绝不重复包裹原型方法。
const CATFLIX_TLS_BYPASS_GUARD = Symbol.for('catflix.tls.bypass.guard');
const CATFLIX_TIMEOUT_FLOOR_GUARD = Symbol.for('catflix.timeout.floor.guard');
const CATFLIX_TIMEOUT_FLOOR_MS = 30_000;
// v33：删除路径A（globalThis.setTimeout 白名单 hook）——真机证实被静态绑定绕过、
// 且有误伤源站自身定时器的风险。搜索超时已下沉到 Swift URLSession 每源独立 12s。
// 仅保留路径B（ClientRequest/Socket.prototype.setTimeout floor 30s）作兜底。

/// v30-1：为订阅猫源绕过 TLS 证书校验。
/// 这是用户为使用过期 / 自签名证书源站主动选择的行为，与 MiraPlay 的
/// NODE_TLS_REJECT_UNAUTHORIZED=0 等价；否则 axios 请求源站直接 CERT_HAS_EXPIRED。
/// 三重保险：全局环境变量 → Agent.prototype / globalAgent 默认 options →
/// https.request / https.get 入参兜底（覆盖 axios 显式传 agent 的情况）。
function installTLSVerificationBypass() {
  try {
    if (globalThis && globalThis[CATFLIX_TLS_BYPASS_GUARD]) { return 'already'; }

    // 1) Node 全局开关：tls.connect 读取该变量后跳过证书链 / 有效期校验。
    try { process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'; } catch (e) {}

    // 2) 双保险：globalAgent 与 Agent 原型上的默认 options 不校验。
    try {
      const https = require('https');
      const httpMod = require('http');
      [https && https.globalAgent, httpMod && httpMod.globalAgent].forEach(function (agent) {
        try {
          if (agent && agent.options && typeof agent.options.rejectUnauthorized !== 'boolean') {
            agent.options.rejectUnauthorized = false;
          }
        } catch (e) {}
      });
      const agentProto = https && https.Agent && https.Agent.prototype;
      if (agentProto && !Object.prototype.hasOwnProperty.call(agentProto, 'rejectUnauthorized')) {
        Object.defineProperty(agentProto, 'rejectUnauthorized', {
          configurable: true, writable: true, value: false
        });
      }
    } catch (e) {}

    // 3) 出站请求兜底：https.request / get 入参补默认 rejectUnauthorized=false，
    //    并同步修正显式传入的 agent.options。只做一次 Reflect.apply，绝不重复发请求。
    try {
      const https = require('https');
      ['request', 'get'].forEach(function (name) {
        const original = https[name];
        if (typeof original !== 'function' || original[CATFLIX_TLS_BYPASS_GUARD]) { return; }
        const patched = function () {
          const args = Array.prototype.slice.call(arguments);
          try {
            const first = args[0];
            const firstIsURL = (typeof URL !== 'undefined') && (first instanceof URL);
            if (first && typeof first === 'object' && !firstIsURL) {
              if (typeof first.rejectUnauthorized !== 'boolean') { first.rejectUnauthorized = false; }
              const agent = first.agent;
              if (agent && agent.options && typeof agent.options.rejectUnauthorized !== 'boolean') {
                agent.options.rejectUnauthorized = false;
              }
            } else if (typeof first === 'string' && args.length > 1) {
              const opts = args[1];
              const optsIsURL = (typeof URL !== 'undefined') && (opts instanceof URL);
              if (opts && typeof opts === 'object' && !optsIsURL
                  && typeof opts.rejectUnauthorized !== 'boolean') {
                opts.rejectUnauthorized = false;
              }
            }
          } catch (e) {}
          return Reflect.apply(original, this, args);
        };
        Object.defineProperty(patched, CATFLIX_TLS_BYPASS_GUARD, { value: true });
        https[name] = patched;
      });
    } catch (e) {}

    if (globalThis) { globalThis[CATFLIX_TLS_BYPASS_GUARD] = true; }
    console.error(`${CATFLIX_PROBE_TAG} ⚠️ 已为订阅猫源绕过 TLS 证书校验`
      + '（NODE_TLS_REJECT_UNAUTHORIZED=0 + rejectUnauthorized=false）：'
      + '用户主动选择使用证书过期 / 自签名源站；仅影响出站请求，本地 /health 不受影响');
    return 'installed';
  } catch (e) {
    console.error(`${CATFLIX_PROBE_TAG} TLS 绕过安装失败:`, e && (e.stack || e.message || e));
    return 'failed';
  }
}

/// v30-2：给 Node 出站请求的最小超时设下限（30s）。
/// 猫源 index.js 内 axios 硬编码 15s，源站稍慢即 ECONNABORTED；
/// hook ClientRequest / Socket 的 setTimeout：0 < t < 30000 → 提升到 30000。
/// 0 / undefined / 非数 / 非有限值原样保留（0 表示调用方显式不设超时）。
function installHTTPTimeoutFloor() {
  try {
    if (globalThis && globalThis[CATFLIX_TIMEOUT_FLOOR_GUARD]) { return 'already'; }

    function lift(msecs) {
      if (typeof msecs !== 'number' || !Number.isFinite(msecs) || msecs <= 0) { return msecs; }
      return msecs < CATFLIX_TIMEOUT_FLOOR_MS ? CATFLIX_TIMEOUT_FLOOR_MS : msecs;
    }
    function patchSetTimeout(proto) {
      if (!proto || typeof proto.setTimeout !== 'function') { return false; }
      if (proto.setTimeout[CATFLIX_TIMEOUT_FLOOR_GUARD]) { return false; }
      const original = proto.setTimeout;
      const patched = function () {
        const args = Array.prototype.slice.call(arguments);
        try { args[0] = lift(args[0]); } catch (e) {}
        return Reflect.apply(original, this, args);
      };
      Object.defineProperty(patched, CATFLIX_TIMEOUT_FLOOR_GUARD, { value: true });
      try { proto.setTimeout = patched; return true; } catch (e) { return false; }
    }

    let installed = 0;
    // 路径B（v30 保留）：ClientRequest / Socket.setTimeout。搜索不再依赖它，
    // 但对未打包源及详情/播放链路的慢请求仍有兜底价值，且无误伤记录。
    try {
      const httpMod = require('http');
      if (patchSetTimeout(httpMod.ClientRequest && httpMod.ClientRequest.prototype)) { installed += 1; }
    } catch (e) {}
    try {
      const netMod = require('net');
      if (patchSetTimeout(netMod.Socket && netMod.Socket.prototype)) { installed += 1; }
    } catch (e) {}

    if (globalThis) { globalThis[CATFLIX_TIMEOUT_FLOOR_GUARD] = true; }
    console.error(`${CATFLIX_PROBE_TAG} 出站请求超时下限 ${CATFLIX_TIMEOUT_FLOOR_MS}ms 已安装`
      + `（路径B ${installed}/2 个原型；搜索超时已下沉 Swift 12s）`
      + `；本地 /health 不经此路径，不受影响`);
    return installed > 0 ? 'installed' : 'no-prototype';
  } catch (e) {
    console.error(`${CATFLIX_PROBE_TAG} 超时下限安装失败:`, e && (e.stack || e.message || e));
    return 'failed';
  }
}

// ============================================================================
// v47：进程内热重载（换源不重启 App / 不二次 node_start）
//
// nodejs-mobile 的 node_start 是单进程单运行时阻塞线程：杀进程 = 杀 App。
// 唯一能"换源"的办法是保留 Node 进程，只替换它 require 的那份脚本模块。
// 本段只用 Node 内置 API（http / net / require.cache / Module._load），
// 不依赖 server.closeAllConnections()（nodejs-mobile 可能没有）。
// 全程 Symbol 幂等 + fail-open：任何失败只打日志，绝不影响猫源启动。
// ============================================================================
const CATFLIX_HOT_RELOAD_GUARD = Symbol.for('catflix.hot.reload.guard');
const CATFLIX_SERVER_GUARD = Symbol.for('catflix.hot.reload.server.guard');
const HOT_RELOAD_PING_PATH = '/__catflix_ping';
const HOT_RELOAD_RELOAD_PATH = '/__catflix_reload';
// v49：旧被动 listening 事件 waiter 保留但只作辅助日志，绝不作为就绪判据。
const SOURCE_LISTEN_TIMEOUT_MS = 5000;
// 唯一就绪判据：主动探针 GET /config，200ms 轮询、总超时 12s。
const SOURCE_PROBE_PATH = '/config';
// QA Bug4：初始探针 12s→10s，与 Swift SourceProbe.timeoutMs 保持一致。
const SOURCE_PROBE_TIMEOUT_MS = 10000;
const SOURCE_PROBE_INTERVAL_MS = 200;
// 回滚探针 2000→1000ms、重试 2→1（最多 2 次）：
// 最坏 10s + close 2s + 2×(1s+2s) + 500ms ≈ 18.5s，落在 Swift reload() 20s 内。
const ROLLBACK_PROBE_TIMEOUT_MS = 1000;
const ROLLBACK_RETRY_COUNT = 1;
const SAFE_MODE_CONFIG_BODY = JSON.stringify({ video: { sites: [] } });
const SERVER_CLOSE_TIMEOUT_MS = 2000;

// 启动时快照：engine-boot 自身 + Node 核心模块。reload 只清 nodeHome 下
// 且不在本集合的键，避免把 engine-boot / http / net 的补丁一起清掉。
const preservedCacheKeys = new Set(Object.keys(require.cache || {}));
const nodePath = require('path');

let controlServer = null;
let sourcePort = 19788;
let reloadGeneration = 0;
let reloadInProgress = false;
let listenWaiter = null;
/// 控制端点上报的进程级运行状态：ready / reloading / rolled_back / safe_mode。
let controlState = 'ready';
/// 回滚失败兜底 server；登记进 sourceServers 以便下次 reload 先关闭它。
let safeServer = null;
const sourceServers = new Set();
const liveSockets = new Set();

function hotLog(message) {
  try { console.error(`${CATFLIX_PROBE_TAG} [hotReload] ${message}`); } catch (e) {}
}

function describeHotError(err) {
  try {
    const text = (err && (err.message || String(err))) || 'unknown';
    return text.length > 500 ? text.slice(0, 500) : text;
  } catch (e) {
    return 'unknown';
  }
}

function delay(ms) {
  return new Promise(function (resolve) { setTimeout(resolve, ms); });
}

function shortTag(tag) {
  const value = String(tag || '');
  // 日志只保留 tag 前 8 位，杜绝记录完整凭证 / Cookie。
  return value.length > 8 ? value.slice(0, 8) : value;
}

function extractListenPort(args) {
  for (let i = 0; i < args.length; i += 1) {
    const value = args[i];
    if (typeof value === 'number' && Number.isFinite(value)) { return value; }
    if (value && typeof value === 'object' && typeof value.port === 'number') { return value.port; }
  }
  return null;
}

function clearListenWaiter() {
  if (!listenWaiter) { return; }
  try { clearTimeout(listenWaiter.timer); } catch (e) {}
  listenWaiter = null;
}

function createListenWaiter(timeoutMs) {
  clearListenWaiter();
  return new Promise(function (resolve, reject) {
    const state = { resolve: resolve, reject: reject, timer: null, settled: false };
    state.timer = setTimeout(function () {
      if (state.settled) { return; }
      state.settled = true;
      if (listenWaiter === state) { listenWaiter = null; }
      reject(new Error('source server did not listen within ' + timeoutMs + 'ms'));
    }, timeoutMs);
    listenWaiter = state;
  });
}

function resolveListenWaiter() {
  const waiter = listenWaiter;
  if (!waiter || waiter.settled) { return; }
  waiter.settled = true;
  try { clearTimeout(waiter.timer); } catch (e) {}
  if (listenWaiter === waiter) { listenWaiter = null; }
  waiter.resolve(true);
}

function rejectListenWaiter(err) {
  const waiter = listenWaiter;
  if (!waiter || waiter.settled) { return; }
  waiter.settled = true;
  try { clearTimeout(waiter.timer); } catch (e) {}
  if (listenWaiter === waiter) { listenWaiter = null; }
  waiter.reject(err);
}

function registerSourceServer(server) {
  if (!server || server[CATFLIX_SERVER_GUARD]) { return; }
  Object.defineProperty(server, CATFLIX_SERVER_GUARD, { value: true });
  sourceServers.add(server);
  try {
    server.on('connection', function (socket) {
      liveSockets.add(socket);
      socket.once('close', function () { liveSockets.delete(socket); });
    });
    server.once('close', function () { sourceServers.delete(server); });
  } catch (e) {
    hotLog('登记 server 事件失败: ' + describeHotError(e));
  }
}

/// 包裹 net.Server.prototype.listen：http.Server 继承它，因此猫源自启动的
/// Fastify 与 hostBridge 注入的 catServerFactory 都能被登记。控制端口 server
/// 用引用排除（赋值在 listen 之前完成），永不登记、永不关闭。
function wrapServerListen() {
  try {
    const proto = net.Server && net.Server.prototype;
    if (!proto || typeof proto.listen !== 'function') { return false; }
    if (proto.listen[CATFLIX_HOT_RELOAD_GUARD]) { return false; }
    const originalListen = proto.listen;
    const wrappedListen = function () {
      const args = Array.prototype.slice.call(arguments);
      const result = Reflect.apply(originalListen, this, args);
      try {
        if (this !== controlServer) {
          registerSourceServer(this);
          if (extractListenPort(args) === sourcePort) {
            const bound = this;
            bound.once('listening', function () { resolveListenWaiter(); });
          }
        }
      } catch (e) {
        hotLog('listen 登记失败: ' + describeHotError(e));
      }
      return result;
    };
    Object.defineProperty(wrappedListen, CATFLIX_HOT_RELOAD_GUARD, { value: true });
    proto.listen = wrappedListen;
    return true;
  } catch (e) {
    hotLog('listen 包裹失败（fail-open）: ' + describeHotError(e));
    return false;
  }
}

/// 关闭旧业务 server：先 destroy 全部 keep-alive socket 让 close() 不被挂起，
/// 2s 超时后强推。绝不调用 closeAllConnections()（高版本 API）。
async function closeSourceServers() {
  const servers = Array.from(sourceServers);
  const sockets = Array.from(liveSockets);
  for (const socket of sockets) {
    try { socket.destroy(); } catch (e) {}
  }
  liveSockets.clear();
  if (servers.length === 0) { return; }
  await Promise.race([
    Promise.all(servers.map(function (server) {
      return new Promise(function (resolve) {
        try {
          server.close(function () { resolve(); });
        } catch (e) {
          resolve();
        }
      });
    })),
    new Promise(function (resolve) { setTimeout(resolve, SERVER_CLOSE_TIMEOUT_MS); })
  ]);
  for (const server of servers) {
    try { if (server.listening) { server.close(); } } catch (e) {}
  }
  for (const socket of Array.from(liveSockets)) {
    try { socket.destroy(); } catch (e) {}
  }
  liveSockets.clear();
  sourceServers.clear();
}

/// 清 nodeHome 下所有脚本相关 require.cache（保留 engine-boot 自身与核心模块）。
function clearScriptRequireCache() {
  let removed = 0;
  const home = process.env.HOME;
  const cache = require.cache || {};
  for (const key of Object.keys(cache)) {
    if (!key || preservedCacheKeys.has(key)) { continue; }
    if (!home || key.indexOf(home) !== 0) { continue; }
    try {
      delete cache[key];
      removed += 1;
    } catch (e) {}
  }
  return removed;
}

/// 单次主动探针：GET 127.0.0.1:19788/config。
/// 借鉴架构 §1.3：/config 是所有订阅源必有的路由，/health 与 / 对订阅源均 404。
/// 永不 reject：网络错误 / 超时 / 非 JSON 都归一成一条可诊断的采样。
function probeConfigOnce(perRequestTimeoutMs) {
  return new Promise(function (resolve) {
    let settled = false;
    const sample = { route: SOURCE_PROBE_PATH, status: 0, tag: '', validJSON: false };
    function finish() {
      if (settled) { return; }
      settled = true;
      resolve(sample);
    }
    try {
      const req = http.request({
        hostname: '127.0.0.1',
        port: sourcePort,
        path: sample.route,
        method: 'GET',
        agent: false,
        headers: { Accept: 'application/json' },
        timeout: Math.max(200, perRequestTimeoutMs || 1500)
      }, function (res) {
        sample.status = res.statusCode || 0;
        sample.tag = String((res.headers && res.headers['x-catflix-instance-tag']) || '');
        const chunks = [];
        let total = 0;
        res.on('data', function (chunk) {
          total += chunk.length;
          if (total <= 2 * 1024 * 1024) { chunks.push(chunk); }
        });
        res.on('end', function () {
          try {
            JSON.parse(Buffer.concat(chunks).toString('utf8'));
            sample.validJSON = true;
          } catch (e) {
            sample.validJSON = false;
          }
          finish();
        });
        res.on('error', finish);
        res.on('aborted', finish);
        res.on('close', finish);
      });
      // 单次请求超时：销毁 socket 后由 req/res 的 error/close 归一收口。
      req.on('timeout', function () { try { req.destroy(); } catch (e) {} });
      req.on('error', finish);
      req.end();
    } catch (e) {
      finish();
    }
  });
}

/// 唯一就绪判据：statusCode==200 + tag 匹配 + body 合法 JSON（不强制非空）。
/// 总超时返回 false，永不 reject；诊断日志只含路由/状态码/tag 前8位/generation。
async function probeSourceReady(timeoutMs) {
  const total = (typeof timeoutMs === 'number' && timeoutMs > 0) ? timeoutMs : SOURCE_PROBE_TIMEOUT_MS;
  const deadline = Date.now() + total;
  const expectedTag = currentHotTag();
  let attempt = 0;
  let lastStatus = -1;
  while (true) {
    attempt += 1;
    const remaining = Math.max(1, deadline - Date.now());
    const sample = await probeConfigOnce(Math.min(1500, remaining));
    if (sample.status !== lastStatus || attempt === 1 || attempt % 20 === 0) {
      lastStatus = sample.status;
      hotLog('probe GET ' + sample.route + ' status=' + sample.status
        + ' tag=' + shortTag(sample.tag) + ' generation=' + reloadGeneration
        + ' json=' + (sample.validJSON ? 'ok' : 'bad') + ' attempt=' + attempt);
    }
    // expectedTag 为空（旧版未注入）时 fail-open，与 Swift isControlAlive 一致。
    const tagOK = !expectedTag || sample.tag === expectedTag;
    if (sample.status === 200 && tagOK && sample.validJSON) {
      hotLog('probeSourceReady=true（status=200 tag=' + shortTag(sample.tag)
        + ' generation=' + reloadGeneration + ' attempts=' + attempt + '）');
      return true;
    }
    if (Date.now() >= deadline) {
      hotLog('probeSourceReady=false（超时 ' + total + 'ms，命中 ' + sample.route
        + ' status=' + sample.status + ' tag=' + shortTag(sample.tag) + '）');
      return false;
    }
    await delay(SOURCE_PROBE_INTERVAL_MS);
  }
}

/// 统一启动入口：清 cache → 解冻 __CATFLIX_STARTED__ → 重新 require 脚本
/// → await probeSourceReady（唯一判据）。返回 Promise<boolean>。
/// 老源（无 exports.start）require 即自启动；豆儿源由 hostBridge 的
/// bridgedLoad hook 自动 start()——不改猫源脚本一个字节。
/// 原 listening 事件 waiter 保留，但只用于辅助日志对比，绝不决定成败。
function bootstrapScript(scriptPath, probeTimeoutMs) {
  const removed = clearScriptRequireCache();
  hotLog('bootstrap 清 cache ' + removed + ' 项，script=' + String(scriptPath));
  globalThis.__CATFLIX_STARTED__ = false;

  let listeningResolved = false;
  try {
    const auxiliary = createListenWaiter(SOURCE_LISTEN_TIMEOUT_MS);
    // 同时挂 fulfilled/rejected：辅助 waiter 超时也不得产生 unhandledRejection。
    auxiliary.then(function () { listeningResolved = true; }, function () {});
  } catch (e) {
    hotLog('辅助 listenWaiter 安装失败（忽略）: ' + describeHotError(e));
  }

  let loadError = null;
  try {
    const Module = require('module');
    Module._load(scriptPath, null, true);
  } catch (e) {
    loadError = e;
  }
  if (loadError) {
    hotLog('bootstrap Module._load 抛错: ' + describeHotError(loadError));
    rejectListenWaiter(loadError);
    clearListenWaiter();
    return Promise.resolve(false);
  }

  const timeout = (typeof probeTimeoutMs === 'number' && probeTimeoutMs > 0)
    ? probeTimeoutMs : SOURCE_PROBE_TIMEOUT_MS;
  return probeSourceReady(timeout).then(function (ready) {
    clearListenWaiter();
    hotLog('bootstrap 结果 probe=' + ready + ' listeningEvent=' + listeningResolved
      + ' generation=' + reloadGeneration);
    return ready === true;
  }).catch(function (e) {
    clearListenWaiter();
    hotLog('bootstrap 探针异常（按未就绪处理）: ' + describeHotError(e));
    return false;
  });
}

function currentHotTag() {
  try { return process.env.CATFLIX_INSTANCE_TAG || ''; } catch (e) { return ''; }
}

function sendControlJSON(res, status, payload) {
  try {
    // 所有控制响应统一携带 state，Swift 可将 safe_mode 如实呈现/记日志。
    const body = Object.assign({ state: controlState }, payload || {});
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    res.setHeader('X-CatFlix-Reload-Generation', String(reloadGeneration));
    res.writeHead(status);
    res.end(JSON.stringify(body));
  } catch (e) {
    try { res.end(); } catch (e2) {}
  }
}

function bindSafeServer(server) {
  return new Promise(function (resolve) {
    let done = false;
    function finish(ok) {
      if (done) { return; }
      done = true;
      resolve(ok);
    }
    server.once('error', function (e) {
      hotLog('Safe Mode 绑定失败: ' + describeHotError(e));
      finish(false);
    });
    try {
      server.listen(sourcePort, '127.0.0.1', function () { finish(true); });
    } catch (e) {
      hotLog('Safe Mode listen 抛错: ' + describeHotError(e));
      finish(false);
    }
  });
}

/// 回滚失败兜底：最小 server 常驻 19788，仅 /config 与 /health 可用，其余 404。
/// 绑定前先 closeSourceServers()（2s 强推）避免 EADDRINUSE；若仍占用则 300ms 后重试一次。
/// writeHead 包裹会自动注入 X-CatFlix-Instance-Tag，Swift 探针仍可校验进程同一性。
/// /config 返回空站点；Swift 在 ok:false 分支不拉它、不 replaceAllSources。
async function startSafeServer() {
  try { await closeSourceServers(); } catch (e) {}
  if (safeServer && safeServer.listening) {
    hotLog('Safe Mode 已在监听，复用现有 server');
    return safeServer;
  }
  const server = http.createServer(function (req, res) {
    let pathname = '';
    try { pathname = new URL(req.url, 'http://127.0.0.1').pathname; }
    catch (e) { pathname = String(req.url || '').split('?')[0]; }
    try { res.setHeader('Content-Type', 'application/json; charset=utf-8'); } catch (e) {}
    if (pathname === SOURCE_PROBE_PATH && req.method === 'GET') {
      res.writeHead(200);
      res.end(SAFE_MODE_CONFIG_BODY);
      return;
    }
    if (pathname === '/health' && req.method === 'GET') {
      res.writeHead(200);
      res.end(JSON.stringify({ ok: true }));
      return;
    }
    res.writeHead(404);
    res.end(JSON.stringify({ ok: false, error: 'not found' }));
  });
  let bound = await bindSafeServer(server);
  if (!bound) {
    await delay(300);
    bound = await bindSafeServer(server);
  }
  if (!bound) {
    hotLog('Safe Mode 无法绑定 19788（磁盘 confirmed-good 脚本仍可供冷启动恢复）');
    return null;
  }
  safeServer = server;
  // 登记进 sourceServers：下次 reload 会先关闭 Safe Mode server，杜绝假就绪/端口残留。
  registerSourceServer(server);
  hotLog('Safe Mode 已监听 127.0.0.1:' + sourcePort + '（/config 空站点 + /health）');
  return server;
}

/// reload 主流程：关旧 server → bootstrap 新脚本 → 主动探针判就绪 → 回 generation。
/// 任何失败都回滚到 pkg/index.js（唯一回滚基准）：重试 2 次仍失败则 Safe Mode，
/// 并诚实返回 ok:false + state。generation 只在探针命中后 +1。
async function processReloadRequest(res, raw) {
  let params = {};
  try { params = JSON.parse(raw || '{}'); } catch (e) {}
  const scriptPath = (params && typeof params.scriptPath === 'string' && params.scriptPath)
    ? params.scriptPath : null;
  if (!scriptPath) {
    sendControlJSON(res, 400, {
      ok: false, generation: reloadGeneration, tag: currentHotTag(), error: 'missing scriptPath'
    });
    return;
  }
  if (typeof params.expectedGeneration === 'number'
      && params.expectedGeneration !== reloadGeneration) {
    // 旧请求 / 重试：仅记录，不拒绝，避免"引擎已换但响应丢失"时谎称失败。
    hotLog('expectedGeneration=' + params.expectedGeneration
      + ' 与当前 ' + reloadGeneration + ' 不一致，按当前代继续');
  }
  if (reloadInProgress) {
    sendControlJSON(res, 409, {
      ok: false, generation: reloadGeneration, tag: currentHotTag(),
      error: 'reload already in progress'
    });
    return;
  }
  reloadInProgress = true;
  controlState = 'reloading';
  try {
    await closeSourceServers();
    const ready = await bootstrapScript(scriptPath, SOURCE_PROBE_TIMEOUT_MS);
    if (!ready) {
      throw new Error('新源就绪探针超时：GET ' + SOURCE_PROBE_PATH
        + ' 在 ' + SOURCE_PROBE_TIMEOUT_MS + 'ms 内未命中');
    }
    reloadGeneration += 1;
    controlState = 'ready';
    hotLog('热重载成功 generation=' + reloadGeneration + '（probeSourceReady=true）');
    sendControlJSON(res, 200, {
      ok: true, generation: reloadGeneration, tag: currentHotTag(), state: 'ready'
    });
  } catch (e) {
    hotLog('热重载失败，回滚旧源: ' + describeHotError(e));
    const fallback = nodePath.join(process.env.HOME || '', 'pkg', 'index.js');
    let rollbackReady = false;
    for (let attempt = 1; attempt <= ROLLBACK_RETRY_COUNT + 1; attempt += 1) {
      try {
        await closeSourceServers();
        rollbackReady = await bootstrapScript(fallback, ROLLBACK_PROBE_TIMEOUT_MS);
      } catch (e2) {
        hotLog('回滚第 ' + attempt + ' 次异常: ' + describeHotError(e2));
      }
      if (rollbackReady) {
        hotLog('回滚旧源完成（第 ' + attempt + ' 次）generation=' + reloadGeneration);
        break;
      }
      hotLog('回滚第 ' + attempt + ' 次未就绪');
      if (attempt <= ROLLBACK_RETRY_COUNT) { await delay(500); }
    }
    if (rollbackReady) {
      controlState = 'rolled_back';
    } else {
      hotLog('回滚重试均失败，进入 Safe Mode');
      await startSafeServer();
      controlState = 'safe_mode';
    }
    sendControlJSON(res, 500, {
      ok: false, generation: reloadGeneration, tag: currentHotTag(),
      state: controlState, error: describeHotError(e)
    });
  } finally {
    reloadInProgress = false;
  }
}

function handleControlRequest(req, res) {
  let pathname = '';
  try {
    pathname = new URL(req.url, 'http://127.0.0.1').pathname;
  } catch (e) {
    pathname = String(req.url || '').split('?')[0];
  }
  if (pathname === HOT_RELOAD_PING_PATH && req.method === 'GET') {
    // 进程心跳：reload / 回滚 / Safe Mode 期间控制端点永不关闭，
    // Swift 的 isControlAlive() 据此判断"Node 进程是否活着"（唯一事实源）。
    sendControlJSON(res, 200, {
      ok: true, generation: reloadGeneration, tag: currentHotTag(), state: controlState
    });
    return;
  }
  if (pathname !== HOT_RELOAD_RELOAD_PATH || req.method !== 'POST') {
    sendControlJSON(res, 404, { ok: false, error: 'not found' });
    return;
  }
  let raw = '';
  req.on('data', function (chunk) {
    if (raw.length < 1024 * 1024) { raw += chunk.toString(); }
  });
  req.on('error', function () { try { res.end(); } catch (e) {} });
  req.on('end', function () {
    processReloadRequest(res, raw).catch(function (e) {
      hotLog('reload 端点异常: ' + describeHotError(e));
      sendControlJSON(res, 500, {
        ok: false, generation: reloadGeneration, tag: currentHotTag(), error: describeHotError(e)
      });
    });
  });
}

/// 安装控制端点 + listen 包裹。Swift 只连 19789，baseURL 始终指向 19788 不变。
function installHotReload() {
  try {
    if (globalThis && globalThis.__CATFLIX_HOT_RELOAD__) { return 'already'; }
    const configuredPort = Number(process.env.CATFLIX_CONTROL_PORT || 19789);
    const controlPort = (Number.isFinite(configuredPort) && configuredPort > 0)
      ? configuredPort : 19789;
    const configuredSource = Number(process.env.PORT || process.env.DEV_HTTP_PORT || 19788);
    sourcePort = (Number.isFinite(configuredSource) && configuredSource > 0)
      ? configuredSource : 19788;

    wrapServerListen();

    // 先赋值再 listen：包裹层据此把控制端口 server 排除在 sourceServers 之外。
    controlServer = http.createServer(handleControlRequest);
    controlServer.on('clientError', function (err, socket) {
      try { socket.end('HTTP/1.1 400 Bad Request\r\n\r\n'); } catch (e) {}
    });
    controlServer.on('error', function (e) {
      // R4 兜底：端口被占用只降级打日志，fail-open 不影响猫源启动。
      hotLog('控制端点绑定失败（降级为不换源）: ' + describeHotError(e));
    });
    controlServer.listen(controlPort, '127.0.0.1', function () {
      hotLog('控制端点已监听 127.0.0.1:' + controlPort);
    });

    if (globalThis) { globalThis.__CATFLIX_HOT_RELOAD__ = true; }
    return 'installed';
  } catch (e) {
    hotLog('安装失败（fail-open）: ' + describeHotError(e));
    return 'failed';
  }
}

(function installAll() {
  try { installOutputGuard(process.stdout); } catch (e) {}
  try { installOutputGuard(process.stderr); } catch (e) {}
  try { installNetworkSerializationGuard(); } catch (e) {}

  // 探针先打，反映垫片前的真实运行时状态。
  try { printProbeRuntime(); } catch (e) {}
  // v30：出站请求保护（TLS 绕过 + 超时下限），fail-open + Symbol 幂等。
  // 由 --require 预执行顺序保证在猫源 index.js 加载前生效。
  let tlsBypassState = 'skipped';
  let timeoutFloorState = 'skipped';
  try { tlsBypassState = installTLSVerificationBypass(); } catch (e) {}
  try { timeoutFloorState = installHTTPTimeoutFloor(); } catch (e) {}
  // 分层兜底：任一层失败都只降级打日志，不中断猫源启动。
  let wasmStubState = 'skipped';
  let sqlHookState = 'skipped';
  let tagState = 'skipped';
  try { wasmStubState = installWebAssemblyStubIfNeeded(); } catch (e) {}
  try { sqlHookState = installSQLModuleFallbackIfNeeded(); } catch (e) {}
  try { tagState = installInstanceTagHeader(); } catch (e) {}
  // v46：宿主 API 注入 + 入口 start() 自动调用，必须在 writeHead 包裹之后。
  try { installHostBridge(); } catch (e) {}
  // v47：进程内热重载控制端点，必须在 hostBridge（start() hook）之后安装，
  // 这样 reload 重新 require 脚本时 bridgedLoad 才会自动调 start()。
  let hotReloadState = 'skipped';
  try { hotReloadState = installHotReload(); } catch (e) {}
  try {
    console.error(`${CATFLIX_PROBE_TAG} shims: wasmStub=${wasmStubState} sqlLoadHook=${sqlHookState} instanceTag=${tagState} tlsBypass=${tlsBypassState} timeoutFloor=${timeoutFloorState} hotReload=${hotReloadState}`);
  } catch (e) {}

  try {
    // 崩溃根因可观测：uncaughtException 打完整 stack，不再吞掉错误来源。
    process.on('uncaughtException', function (err) {
      try {
        console.error('[engine-boot][CATFLIX_PROBE] uncaughtException full stack:\n'
          + (err && (err.stack || String(err))));
      } catch (e) {}
    });
    process.on('unhandledRejection', function (err) {
      try {
        console.error('[engine-boot][CATFLIX_PROBE] unhandledRejection full stack:\n'
          + (err && (err.stack || String(err))));
      } catch (e) {}
    });
  } catch (e) {}
  if (process.env.CATFLIX_ENGINE_BOOT_LOG === '1') {
    console.error('[engine-boot] guards installed ok');
  }
})();
