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
 * v22 追加：顶层探针 + 分层兜底垫片（wasm stub / sql.js 内存 KV stub）。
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
/// QA 修复：残缺但存在时也必须补全；不再伪造空 exports（会让 Emscripten 的
/// cwrap("sqlite3_open") 拿到 undefined 后抛隐蔽 TypeError），而是明确 reject，
/// 由本文件已有的 uncaughtException / unhandledRejection 兜底隔离，主服务不受影响。
function installWebAssemblyStubIfNeeded() {
  try {
    const root = (typeof globalThis !== 'undefined') ? globalThis
      : (typeof global !== 'undefined' ? global : null);
    if (!root) { return 'no-global'; }
    if (isWebAssemblyUsable(root.WebAssembly)) { return 'native'; }
    const original = root.WebAssembly || {};
    function WasmStub() {}
    function cleanFail() {
      const err = new Error('[CATFLIX_PROBE] WebAssembly 不可用或残缺（iOS15 NodeMobile）：'
        + 'sql.js wasm 初始化被明确拒绝；仅影响 115 分享本地缓存，搜索/详情/播放不受影响');
      return Promise.reject(err);
    }
    root.WebAssembly = {
      // 强制走 ArrayBuffer 路径后明确失败，绝不返回假的空 exports。
      instantiateStreaming: undefined,
      instantiate: cleanFail,
      compile: cleanFail,
      validate: function () { return false; },
      Module: typeof original.Module !== 'undefined' ? original.Module : WasmStub,
      Memory: typeof original.Memory !== 'undefined' ? original.Memory : WasmStub,
      Table: typeof original.Table !== 'undefined' ? original.Table : WasmStub,
      Global: typeof original.Global !== 'undefined' ? original.Global : WasmStub,
      Instance: typeof original.Instance !== 'undefined' ? original.Instance : WasmStub,
      RuntimeError: typeof original.RuntimeError !== 'undefined' ? original.RuntimeError : Error
    };
    return 'stubbed';
  } catch (e) {
    console.error(`${CATFLIX_PROBE_TAG} wasm stub 失败:`, e && (e.stack || e.message || e));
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

(function installAll() {
  try { installOutputGuard(process.stdout); } catch (e) {}
  try { installOutputGuard(process.stderr); } catch (e) {}
  try { installNetworkSerializationGuard(); } catch (e) {}

  // 探针先打，反映垫片前的真实运行时状态。
  try { printProbeRuntime(); } catch (e) {}
  // 分层兜底：任一层失败都只降级打日志，不中断猫源启动。
  let wasmStubState = 'skipped';
  let sqlHookState = 'skipped';
  let tagState = 'skipped';
  try { wasmStubState = installWebAssemblyStubIfNeeded(); } catch (e) {}
  try { sqlHookState = installSQLModuleFallbackIfNeeded(); } catch (e) {}
  try { tagState = installInstanceTagHeader(); } catch (e) {}
  try {
    console.error(`${CATFLIX_PROBE_TAG} shims: wasmStub=${wasmStubState} sqlLoadHook=${sqlHookState} instanceTag=${tagState}`);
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
