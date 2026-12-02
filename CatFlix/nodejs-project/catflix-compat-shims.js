/*
 * catflix-compat-shims.js — CatFlix v62 Worker 兼容垫片
 *
 * MiraPlay 的 source-worker-runtime.js 运行在 Worker 内，不会继承主线程的
 * `--require=engine-boot.js`。本模块把 engine-boot.js 里那批「不改猫源一个字节、
 * 只包裹原生 API」的垫片原样搬到 Worker 进程，保证切源后新 Worker 里的猫源
 * 仍具备：TLS 校验绕过、出站请求超时下限、WASM 能力检测、sql.js 内存兜底、
 * instanceTag 响应头注入、messageToDart 兜底。
 *
 * 全部 fail-open + 全局 Symbol 幂等：任一环节失败只打日志，绝不 abort 猫源。
 * 本模块同时可供主线程 --require（engine-boot 保留自己的一份）与 Worker 使用，
 * 两侧各自维护 Symbol 守卫，互不干扰。
 */
'use strict';

const CATFLIX_PROBE_TAG = '[engine-boot][CATFLIX_PROBE]';
const CATFLIX_TLS_BYPASS_GUARD = Symbol.for('catflix.tls.bypass.guard');
const CATFLIX_TIMEOUT_FLOOR_GUARD = Symbol.for('catflix.timeout.floor.guard');
const CATFLIX_TAG_GUARD = Symbol.for('catflix.instance.tag.guard');
const CATFLIX_LOAD_GUARD = Symbol.for('catflix.sql.load.guard');
const CATFLIX_MESSAGE_GUARD = Symbol.for('catflix.messageToDart.guard');
// v62：Worker 内出站超时下限统一 20s（与「搜索 20s 超时」特性同量级）。
const CATFLIX_TIMEOUT_FLOOR_MS = 20_000;

function safeLog(message) {
  try { console.error(`${CATFLIX_PROBE_TAG} ${message}`); } catch (e) {}
}

/// v30-1：为订阅猫源绕过 TLS 证书校验（NODE_TLS_REJECT_UNAUTHORIZED=0 +
/// 双保险 Agent / https.request 入参）。仅影响出站请求，本地 /config 不受影响。
function installTLSVerificationBypass() {
  try {
    if (globalThis && globalThis[CATFLIX_TLS_BYPASS_GUARD]) { return 'already'; }
    try { process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'; } catch (e) {}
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
    safeLog('worker: 已绕过 TLS 证书校验（NODE_TLS_REJECT_UNAUTHORIZED=0）');
    return 'installed';
  } catch (e) {
    safeLog('worker: TLS 绕过安装失败 ' + (e && e.message || e));
    return 'failed';
  }
}

/// v30-2：给 Node 出站请求的 setTimeout 设 20s 下限。0/undefined 原样保留。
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
    try {
      const httpMod = require('http');
      if (patchSetTimeout(httpMod.ClientRequest && httpMod.ClientRequest.prototype)) { installed += 1; }
    } catch (e) {}
    try {
      const netMod = require('net');
      if (patchSetTimeout(netMod.Socket && netMod.Socket.prototype)) { installed += 1; }
    } catch (e) {}
    if (globalThis) { globalThis[CATFLIX_TIMEOUT_FLOOR_GUARD] = true; }
    safeLog(`worker: 出站超时下限 ${CATFLIX_TIMEOUT_FLOOR_MS}ms 已安装（${installed}/2）`);
    return installed > 0 ? 'installed' : 'no-prototype';
  } catch (e) {
    safeLog('worker: 超时下限安装失败 ' + (e && e.message || e));
    return 'failed';
  }
}

/// v45：绝不伪造 WebAssembly。原生缺失/残缺都保持原样，让 undici/sql.js 自行回退。
function isWebAssemblyUsable(wa) {
  if (wa === null || typeof wa !== 'object') { return false; }
  if (typeof wa.instantiate !== 'function') { return false; }
  if (typeof wa.compile !== 'function') { return false; }
  if (typeof wa.validate !== 'function') { return false; }
  if (typeof wa.Module === 'undefined' || typeof wa.Memory === 'undefined') { return false; }
  return true;
}
function detectWebAssembly() {
  try {
    const root = (typeof globalThis !== 'undefined') ? globalThis
      : (typeof global !== 'undefined' ? global : null);
    if (!root) { return 'no-global'; }
    if (typeof root.WebAssembly === 'undefined') { return 'native-absent'; }
    if (isWebAssemblyUsable(root.WebAssembly)) { return 'native'; }
    return 'native-partial';
  } catch (e) {
    return 'failed';
  }
}

/// 纯 JS 内存 KV stub：只用于源运行时本地缓存降级，不改猫源一个字节。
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
  function initSqlJsStub(config) {
    return Promise.resolve({ Database: MemoryDatabase });
  }
  initSqlJsStub.Database = MemoryDatabase;
  initSqlJsStub.default = initSqlJsStub;
  return initSqlJsStub;
}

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
            safeLog(`worker: ${request} 降级为纯 JS 内存 KV stub`);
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
    safeLog('worker: sql.js 兜底安装失败 ' + (e && e.message || e));
    return 'failed';
  }
}

/// 把 instanceTag 注入到 Worker 内猫源创建的所有 HTTP 响应头。
/// Swift 换源后校验 /config 的 X-CatFlix-Instance-Tag 与进程 tag 匹配，
/// 保证「新 worker 提供 /config」这一就绪判据成立。幂等 + fail-open。
function installInstanceTagHeader(tag) {
  try {
    if (!tag) { return 'no-tag'; }
    const http = require('http');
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
    safeLog('worker: instanceTag 注入失败 ' + (e && e.message || e));
    return 'failed';
  }
}

/// MiraPlay runtime 不注入 messageToDart；豆儿源启动路径可能直接调用它，补 async 兜底。
function installMessageToDartFallback() {
  try {
    const root = (typeof globalThis !== 'undefined') ? globalThis
      : (typeof global !== 'undefined' ? global : null);
    if (!root) { return 'no-global'; }
    if (root[CATFLIX_MESSAGE_GUARD]) { return 'already'; }
    if (typeof root.messageToDart !== 'function') {
      root.messageToDart = async function () { return null; };
    }
    root[CATFLIX_MESSAGE_GUARD] = true;
    return 'installed';
  } catch (e) {
    safeLog('worker: messageToDart 兜底安装失败 ' + (e && e.message || e));
    return 'failed';
  }
}

/**
 * Worker 内一次性安装全部兼容垫片。
 * 调用落点：source-worker-runtime.js 的 initialize 分支，在
 * installCompatibilityGlobals() 之前（TLS/wasm/sql/header 先于猫源加载生效）。
 * @param {{instanceTag?: string}} options
 * @returns {{tls: string, timeout: string, wasm: string, sql: string, tag: string, messageToDart: string}}
 */
function installWorkerShims(options) {
  const opts = options || {};
  const instanceTag = opts.instanceTag
    || (typeof process !== 'undefined' && process.env && process.env.CATFLIX_INSTANCE_TAG)
    || '';
  const states = {
    tls: installTLSVerificationBypass(),
    timeout: installHTTPTimeoutFloor(),
    wasm: detectWebAssembly(),
    sql: installSQLModuleFallbackIfNeeded(),
    tag: installInstanceTagHeader(instanceTag),
    messageToDart: installMessageToDartFallback(),
  };
  safeLog(`installWorkerShims: tls=${states.tls} timeout=${states.timeout} wasm=${states.wasm} `
    + `sql=${states.sql} tag=${states.tag} messageToDart=${states.messageToDart}`);
  return states;
}

module.exports = {
  installWorkerShims,
  installTLSVerificationBypass,
  installHTTPTimeoutFloor,
  detectWebAssembly,
  installSQLModuleFallbackIfNeeded,
  installInstanceTagHeader,
  installMessageToDartFallback,
};
