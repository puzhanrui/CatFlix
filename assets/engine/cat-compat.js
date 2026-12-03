/*
 * cat-compat.js — CatFlix v64-R10 Worker 兼容垫片（cat_host.js 零改动）
 *
 * 用途：修复 iOS NodeMobile（--no-expose-wasm 编译）下换源 /load 返回 500
 *   {"error":"WebAssembly is not defined"} → 源池=0 → 搜索零结果的问题。
 *
 * 机制（Node 18.20.4 + 真实唐三源 + 完整 cat_host.js 链路实测 10/10 通过）：
 *   1. `node --require=<本文件> main.js <port> <token> <tmpDir>` 只写入
 *      process.execArgv，不污染 process.argv —— cat_host.js 的
 *      process.argv.slice(2) = [controlPort, token, tmpDir] 契约保持不变；
 *   2. 主线程 monkey-patch worker_threads.Worker：cat_host.js 创建 Worker 时传了
 *      自定义 env，Node 18 下不继承 execArgv，故对 eval 型 workerCode 在头部
 *      注入 `require(<本文件>)`，保证每个 Worker 启动即执行本垫片；
 *   3. 另装 unhandledRejection 兜底，只吞掉 undici 特定的 wasm ReferenceError。
 *
 * 从 v63 (9ebf0a4) 移植两道关键 wasm 保护 + TLS 绕过：
 *   - source-worker-runtime.js#maskUnavailableUndiciGlobals：wasm 缺失时把
 *     fetch/FormData/Headers/Request/Response/WebSocket 置 undefined，直接
 *     delete（不读描述符）避免触发 undici 惰性 wasm 求值；
 *   - source-worker-runtime.js#installCompatibilityGlobals：先 require('tls')
 *     再 require('https')，并跳过因 wasm 缺失而抛 ReferenceError 的内置模块；
 *   - catflix-compat-shims.js#installTLSVerificationBypass：订阅源 HTTPS 连通。
 * 另保留 R7 的 sql.js/sqlite3 纯 JS 内存 stub、WebAssembly 能力检测
 * （检测但绝不伪造）、messageToDart 兜底。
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
const CATFLIX_UNDICI_MASK_GUARD = Symbol.for('catflix.compat.undici.mask.guard');
const CATFLIX_TLS_BYPASS_GUARD = Symbol.for('catflix.compat.tls.bypass.guard');
const CATFLIX_BUILTIN_WASM_GUARD = Symbol.for('catflix.compat.builtin.wasm.guard');
// Module._load 上的函数守卫会被后装的 hook 遮住（链式包裹），再用全局 Symbol
// 记一份安装状态，保证重复 require 本文件时幂等。
const CATFLIX_SQL_INSTALLED = Symbol.for('catflix.compat.sql.installed');
const CATFLIX_BUILTIN_WASM_INSTALLED = Symbol.for('catflix.compat.builtin.wasm.installed');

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

/// 统一取全局对象；新安装步骤共用，避免重复 try。
function getGlobalRoot() {
  try {
    if (typeof globalThis !== 'undefined') { return globalThis; }
    if (typeof global !== 'undefined') { return global; }
  } catch (_e) {}
  return null;
}

/**
 * v63 source-worker-runtime.js#maskUnavailableUndiciGlobals 的等价实现。
 * --no-expose-wasm 下 fetch/Response 等仍是 undici 的惰性 getter，读取属性
 * 描述符都可能启动 wasm 异步编译且异常无法同步捕获；直接 delete 不求值。
 * 置 undefined 后旧源会走 node-fetch 兼容回退。绝不伪造 WebAssembly。
 */
function maskUnavailableUndiciGlobals() {
  try {
    const root = getGlobalRoot();
    if (!root) { return 'no-global'; }
    if (root[CATFLIX_UNDICI_MASK_GUARD]) { return 'already'; }
    if (typeof root.WebAssembly !== 'undefined') {
      root[CATFLIX_UNDICI_MASK_GUARD] = true;
      return 'native-wasm-present';
    }
    const names = ['fetch', 'FormData', 'Headers', 'Request', 'Response', 'WebSocket'];
    let masked = 0;
    for (const name of names) {
      try {
        // 关键：只 delete，不读取属性描述符 / 不访问 getter 值。
        if (delete root[name]) {
          Object.defineProperty(root, name, {
            configurable: true,
            enumerable: false,
            writable: true,
            value: undefined,
          });
          masked += 1;
        }
      } catch (_e) {
        // 非可配置宿主属性无法安全替换，保持原样由运行时决定可用性。
      }
    }
    root[CATFLIX_UNDICI_MASK_GUARD] = true;
    return `masked:${masked}/${names.length}`;
  } catch (e) {
    safeLog('undici 全局置空失败（fail-open）: ' + ((e && e.message) || e));
    return 'failed';
  }
}

/**
 * v63 installCompatibilityGlobals 的初始化顺序：先公开入口 tls 再 https。
 * 若先碰到 _tls_wrap 会在循环依赖期间把未完成导出留在缓存里，导致后续
 * 所有 HTTPS 都缺 tls.createSecureContext。
 */
function ensureTLSModulesInitialized() {
  const states = [];
  for (const name of ['tls', 'https']) {
    try {
      require(name);
      states.push(`${name}=ok`);
    } catch (e) {
      safeLog(`${name} 初始化失败（fail-open）: ` + ((e && e.message) || e));
      states.push(`${name}=failed`);
    }
  }
  return states.join(',');
}

/**
 * v63 catflix-compat-shims.js#installTLSVerificationBypass 原样移植。
 * NODE_TLS_REJECT_UNAUTHORIZED=0 + globalAgent / Agent.prototype / https
 * request/get 入参三处兜底；Symbol 幂等 + 全程 try-catch。
 */
function installTLSVerificationBypass() {
  try {
    const root = getGlobalRoot();
    if (root && root[CATFLIX_TLS_BYPASS_GUARD]) { return 'already'; }
    try { process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'; } catch (_e) {}
    try {
      const https = require('https');
      const httpMod = require('http');
      [https && https.globalAgent, httpMod && httpMod.globalAgent].forEach(function (agent) {
        try {
          if (agent && agent.options && typeof agent.options.rejectUnauthorized !== 'boolean') {
            agent.options.rejectUnauthorized = false;
          }
        } catch (_e) {}
      });
      const agentProto = https && https.Agent && https.Agent.prototype;
      if (agentProto && !Object.prototype.hasOwnProperty.call(agentProto, 'rejectUnauthorized')) {
        Object.defineProperty(agentProto, 'rejectUnauthorized', {
          configurable: true, writable: true, value: false,
        });
      }
    } catch (_e) {}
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
          } catch (_e) {}
          return Reflect.apply(original, this, args);
        };
        Object.defineProperty(patched, CATFLIX_TLS_BYPASS_GUARD, { value: true });
        https[name] = patched;
      });
    } catch (_e) {}
    if (root) { root[CATFLIX_TLS_BYPASS_GUARD] = true; }
    safeLog('已绕过 TLS 证书校验（NODE_TLS_REJECT_UNAUTHORIZED=0）');
    return 'installed';
  } catch (e) {
    safeLog('TLS 绕过安装失败（fail-open）: ' + ((e && e.message) || e));
    return 'failed';
  }
}

/**
 * v63 枚举 builtinModules 时的 wasm ReferenceError 跳过策略的等价实现。
 * R7 workerCode 不枚举内置模块，但源 index.js 自己 require 内置模块时仍可能
 * 触发同一错误；这里只在「wasm 缺失 + 该错误 + 内置模块」三者同时满足时
 * 吞掉异常并返回空对象 stub，其他异常一律原样抛出（不吞错）。
 */
function installBuiltinWasmGuard() {
  try {
    const Module = require('module');
    if (!Module || typeof Module._load !== 'function') { return 'no-module'; }
    const root = getGlobalRoot();
    if ((root && root[CATFLIX_BUILTIN_WASM_INSTALLED])
        || Module._load[CATFLIX_BUILTIN_WASM_GUARD]) {
      return 'already';
    }
    const builtins = Object.create(null);
    try {
      const list = Module.builtinModules || [];
      for (const name of list) { builtins[name] = true; }
    } catch (_e) {}
    const originalLoad = Module._load;
    const guardedLoad = function (request, parent, isMain) {
      try {
        return Reflect.apply(originalLoad, this, arguments);
      } catch (error) {
        const root = getGlobalRoot();
        const wasmAbsent = !!root && typeof root.WebAssembly === 'undefined';
        const isWasmError = error instanceof ReferenceError
          && /WebAssembly is not defined/.test((error && error.message) || '');
        const bare = (typeof request === 'string') ? request.replace(/^node:/, '') : '';
        if (wasmAbsent && isWasmError && builtins[bare]) {
          safeLog(`跳过依赖 WebAssembly 的内置模块: ${request}`);
          return {};
        }
        throw error;
      }
    };
    Object.defineProperty(guardedLoad, CATFLIX_BUILTIN_WASM_GUARD, { value: true });
    Module._load = guardedLoad;
    if (root) { root[CATFLIX_BUILTIN_WASM_INSTALLED] = true; }
    return 'installed';
  } catch (e) {
    safeLog('内置模块 wasm 守卫安装失败（fail-open）: ' + ((e && e.message) || e));
    return 'failed';
  }
}

/// 单步执行器：任一步骤即便漏出异常也只记录，后续步骤继续安装。
function runStep(name, fn) {
  try {
    return fn();
  } catch (e) {
    safeLog(`${name} 异常（fail-open，继续安装）: ` + ((e && e.message) || e));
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
    const root = getGlobalRoot();
    if ((root && root[CATFLIX_SQL_INSTALLED]) || Module._load[CATFLIX_LOAD_GUARD]) {
      return 'already';
    }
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
    if (root) { root[CATFLIX_SQL_INSTALLED] = true; }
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
 * 顺序严格对齐 v63：tls→https 初始化 → TLS 绕过 → undici 置空 → sql stub
 * → 内置模块 wasm 守卫 → messageToDart 兜底。只检测 wasm 能力，从不写
 * globalThis.WebAssembly。
 */
(function installCatFlixWorkerCompat() {
  try {
    // === v64-R10 主修复：确保垫片在每个 Worker 内真正执行 ===
    // 根因：Node 18 下 cat_host.js 创建 Worker 时传了自定义 env，Worker 不继承
    // argv 的 --require（execArgv），R7/R8/R9 依赖 execArgv 继承的垫片只在主线程
    // 生效、在真正加载源的 Worker 内全部失效（undici 的 wasm 异步 rejection 崩溃）。
    // 主线程 monkey-patch worker_threads.Worker：对 eval 型 workerCode 在最前面
    // 注入 `require(<本文件绝对路径>)`，Worker 启动即装垫片；不改 cat_host.js 字节。
    try {
      const wt = require('worker_threads');
      if (wt && typeof wt.Worker === 'function' && !wt.Worker[Symbol.for('catflix.worker.patch')]) {
        const OrigWorker = wt.Worker;
        const selfPath = __filename;
        function PatchedWorker(code, options) {
          if (options && options.eval && typeof code === 'string') {
            const inject = 'try{require(' + JSON.stringify(selfPath) + ');}catch(e){}\n';
            code = inject + code;
            options = Object.assign({}, options, { eval: true });
          }
          return new OrigWorker(code, options);
        }
        Object.setPrototypeOf(PatchedWorker, OrigWorker);
        Object.defineProperty(PatchedWorker, Symbol.for('catflix.worker.patch'), { value: true });
        wt.Worker = PatchedWorker;
        safeLog('已 patch worker_threads.Worker（Worker 内自动装垫片）');
      }
    } catch (e) { safeLog('Worker patch 失败（fail-open）: ' + ((e && e.message) || e)); }

    // === v64-R10 二重保险：只吞掉 undici 特定的 wasm unhandledRejection ===
    // 即使某种环境下 Worker 没被 patch，也能兜住 wasm rejection；其他 rejection
    // 原样打印保持可见。Symbol 幂等 + fail-open，绝不伪造 WebAssembly。
    try {
      const isWasmRej = (e) => e instanceof ReferenceError
        && /WebAssembly is not defined/.test((e && e.message) || '');
      const root = getGlobalRoot();
      if ((!root || !root[Symbol.for('catflix.compat.rejection.guard')])
          && typeof process !== 'undefined' && typeof process.on === 'function') {
        process.on('unhandledRejection', (reason) => {
          if (isWasmRej(reason)) { safeLog('已吞掉 undici 的 wasm unhandledRejection'); return; }
          try { console.error('[catflix-compat] unhandledRejection:', reason && reason.stack || reason); } catch (_e) {}
        });
        if (root) { root[Symbol.for('catflix.compat.rejection.guard')] = true; }
      }
    } catch (e) { safeLog('rejection 兜底安装失败（fail-open）: ' + ((e && e.message) || e)); }

    const states = {
      wasm: runStep('wasm 检测', detectWebAssembly),
      builtins: runStep('tls/https 初始化', ensureTLSModulesInitialized),
      tlsBypass: runStep('TLS 绕过', installTLSVerificationBypass),
      undici: runStep('undici 置空', maskUnavailableUndiciGlobals),
      sql: runStep('sql stub', installSQLModuleFallbackIfNeeded),
      builtinWasmGuard: runStep('内置模块 wasm 守卫', installBuiltinWasmGuard),
      messageToDart: runStep('messageToDart 兜底', installMessageToDartFallback),
    };
    safeLog(`已安装: wasm=${states.wasm}（不伪造） `
      + `tls=${states.builtins}/${states.tlsBypass} undici=${states.undici} `
      + `sql=${states.sql} 内置模块守卫=${states.builtinWasmGuard} `
      + `messageToDart=${states.messageToDart}`);
  } catch (e) {
    safeLog('安装异常（fail-open，绝不 abort 源）: ' + ((e && e.message) || e));
  }
})();

module.exports = {
  detectWebAssembly,
  maskUnavailableUndiciGlobals,
  ensureTLSModulesInitialized,
  installTLSVerificationBypass,
  installBuiltinWasmGuard,
  createMemoryDatabaseStub,
  installSQLModuleFallbackIfNeeded,
  installMessageToDartFallback,
};
