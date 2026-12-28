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
            .replace(/\s+$/, '');
          const tailNs = tail.replace(/\s+/g, '');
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
                /^\s*(node|nodejs)(\s|$)/);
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
          } else {
            // R168：文件形式子 Worker 注入 --require 本文件。
            options = Object.assign({}, options || {});
            const ea = Array.isArray(options.execArgv)
              ? options.execArgv.slice() : [];
            if (ea.indexOf(selfPath) < 0) {
              options.execArgv = ['--require', selfPath].concat(ea);
            }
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

    // R168：正则补 u 垫片本体也装进 cat-compat。cat_host 的
    // workerCode 里有一份，但源自开的文件子 Worker/子进程只经
    // --require 本文件进入，没有这份就仍是裸奔（唐三多轮同错
    // 的未覆盖路线）。globalThis.__cfCompatPath 指向本文件，
    // 供垫片给下一层子 Worker/子进程继续注入。
    try {
      globalThis.__cfCompatPath = __filename;
      __cfInstallRegexCompat();
    } catch (e) { safeLog('正则补 u 安装失败（fail-open）: ' + ((e && e.message) || e)); }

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
