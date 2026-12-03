/*
 * cat-compat.js — CatFlix v64-R7 Worker 兼容垫片（cat_host.js 零改动）
 *
 * 用途：修复 iOS NodeMobile（--no-expose-wasm 编译）下换源 /load 返回 500
 *   {"error":"WebAssembly is not defined"} → 源池=0 → 搜索零结果的问题。
 *
 * 机制（本地已实测验证）：
 *   1. `node --require=<本文件> main.js <port> <token> <tmpDir>` 只写入
 *      process.execArgv，不污染 process.argv —— cat_host.js 的
 *      process.argv.slice(2) = [controlPort, token, tmpDir] 契约保持不变；
 *   2. Worker 自动继承父进程 process.execArgv，因此主进程带一次 --require，
 *      所有 Worker 内都会自动执行本文件，无需 patch Worker 构造函数。
 *
 * 从 v63 (9ebf0a4) CatFlix/nodejs-project/catflix-compat-shims.js 移植，
 * 只保留 Worker 内必需的最小集：sql.js/sqlite3 纯 JS 内存 stub、
 * WebAssembly 能力检测（检测但绝不伪造）、messageToDart 兜底。
 *
 * 全部 try-catch + fail-open + Symbol 幂等：任何一步失败只 console.error，
 * 绝不 abort 猫源。不触碰 fs / NODE_PATH / cat_host.js / 源 index.js 字节。
 * 模块加载即自动安装（IIFE），不需要外部调用。
 */
'use strict';

const CATFLIX_TAG = '[catflix-compat]';
// 使用独立命名空间 guard，避免与 engine-boot.js 或其他历史 shim 的 Symbol 冲突。
const CATFLIX_LOAD_GUARD = Symbol.for('catflix.compat.sql.load.guard');
const CATFLIX_MESSAGE_GUARD = Symbol.for('catflix.compat.messageToDart.guard');

function safeLog(message) {
  try {
    console.error(`${CATFLIX_TAG} ${message}`);
  } catch (_e) {}
}

/// v45/v63 明确教训：绝不伪造 WebAssembly。原生缺失/残缺都保持原样，
/// 让 undici/sql.js 自行回退纯 JS；伪造半残对象会骗过 undici 的 llhttp
/// 走 wasm 路径 → instantiate reject → unhandledRejection 崩溃。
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
/// 照搬 v63 createMemoryDatabaseStub，保持 sql.js 的 initSqlJs 函数形态。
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
      try { callback(null); } catch (_e) {}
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
    if (typeof doneCb === 'function') { try { doneCb(null); } catch (_e) {} }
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

/// Module._load hook：把 sql.js / sqlite3 降级为纯 JS 内存 stub，
/// 这样源脚本 require('sql.js') 拿到 stub 后就不会去碰 wasm。
/// Symbol 幂等 + fail-open；不触碰 fs / NODE_PATH 相关逻辑。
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
          if (r === 'sql.js' || r === 'sqlite3'
              || r.endsWith('/sql.js') || r.endsWith('/sqlite3')) {
            safeLog(`${request} 降级为纯 JS 内存 KV stub`);
            return stub;
          }
        }
      } catch (_e) {}
      return Reflect.apply(originalLoad, this, arguments);
    };
    Object.defineProperty(guardedLoad, CATFLIX_LOAD_GUARD, { value: true });
    Module._load = guardedLoad;
    return 'installed';
  } catch (e) {
    safeLog('sql.js 兜底安装失败（fail-open）: ' + (e && e.message || e));
    return 'failed';
  }
}

/// 豆儿源启动路径可能直接调用 messageToDart，补 async 兜底。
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
    safeLog('messageToDart 兜底安装失败（fail-open）: ' + (e && e.message || e));
    return 'failed';
  }
}

/**
 * 模块加载即自动安装（IIFE），不依赖外部调用。
 * 只检测 wasm 能力，从不写 globalThis.WebAssembly。
 */
(function installCatFlixWorkerCompat() {
  try {
    const states = {
      wasm: detectWebAssembly(),
      sql: installSQLModuleFallbackIfNeeded(),
      messageToDart: installMessageToDartFallback(),
    };
    safeLog(`已安装: wasm=${states.wasm}（不伪造） `
      + `sql=${states.sql} messageToDart=${states.messageToDart}`);
  } catch (e) {
    safeLog('安装异常（fail-open，绝不 abort 源）: ' + (e && e.message || e));
  }
})();

module.exports = {
  detectWebAssembly,
  createMemoryDatabaseStub,
  installSQLModuleFallbackIfNeeded,
  installMessageToDartFallback,
};
