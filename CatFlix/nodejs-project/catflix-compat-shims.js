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


/*
 * R165：Unicode 属性正则兼容（唐三）。此前 R140/R141/R156/R164 的补 u
 * 垫片全写在 assets/engine/cat_host.js，iOS 实际运行的是本目录的
 * catflix-host.js + source-worker-runtime.js，那份文件在 iPhone 上
 * 不执行，补丁等于没装，唐三真机一直同错。本段把同一套扫描/编译
 * 钩子搬到 Worker 真正加载的垫片里：Module._compile（含 loadSource
 * 直接调用的 runtimeModule._compile）、vm、Function、eval 改写、
 * ESM 加载钩子、子 Worker eval、RegExp 构造器，缺 u 的属性类
 * 正则在内存里补 u，不改源文件。
 */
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
        // R167：间接 eval 引用（const e = eval; (0, eval)(x);
        // return eval）不走直接调用改写，拿到的是裸 eval，
        // 内层代码不补 u。把这类引用换成 __cfEval（间接执行
        // + 补 u + 报错定位重试）；对象键/简写属性不碰。
        if (!isMember && code[q] !== '(' && code[q] !== '.' &&
            code[q] !== ':') {
          const tail = out.slice(Math.max(0, out.length - 12))
            .replace(/\s+$/, '');
          const assignRef = /(^|[^=!<>+\-*/%&|^])=$/.test(tail) &&
            !tail.endsWith('=>');
          const commaRef = /\(0,$/.test(tail.replace(/\s+/g, ''));
          const returnRef = /(^|[^A-Za-z0-9_$])return$/.test(tail);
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
  let from = 0;
  for (;;) {
    const pos = code.indexOf(literal, from);
    if (pos < 0) return { code: code, patched: 0 };
    const after = code[pos + literal.length] || '';
    // 后面紧跟字母说明这处已有更多标志（含已补的 u），不是
    // 报错的那处，跳过找下一处。
    if (after >= 'a' && after <= 'z') { from = pos + 1; continue; }
    return {
      code: code.slice(0, pos + literal.length) + 'u' +
        code.slice(pos + literal.length),
      patched: 1,
    };
  }
}

// R156：统一编译入口。先扫描补 u，编译报同错就按报错定位
// 补一处重试（上限 30 处防死循环）。R164：含 eval 的代码
// 也要扫（改写 eval 调用，见扫描器），既无属性类也无
// eval 时原样直通，不改变任何行为。
function __cfCompileWithPatch(code, compile) {
  const BS = String.fromCharCode(92);
  if (typeof code !== 'string' ||
      (code.indexOf(BS + 'p{') < 0 && code.indexOf('eval') < 0)) {
    return compile(code);
  }
  let cur = code;
  try {
    const r = __cfPatchUnicodeRegex(cur);
    if (r.patched) cur = r.code;
  } catch (_) {}
  for (let attempt = 0; attempt < 30; attempt++) {
    try {
      return compile(cur);
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (msg.indexOf('Invalid regular expression') < 0 ||
          msg.indexOf(BS + 'p{') < 0) throw e;
      const r2 = __cfPatchByError(cur, msg);
      if (!r2.patched) throw e;
      cur = r2.code;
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
    }
  } catch (_) {}
  // R164：源自己开子 Worker 以 eval 方式跑代码字符串时，
  // 新线程没有本垫片。包装 Worker 构造器，eval 代码先
  // 过扫描变换；文件形式的子 Worker 仍覆盖不到，靠错误
  // 堆栈诊断定位。
  try {
    const wt = require('worker_threads');
    const OrigWorker = wt.Worker;
    function CfWorker(filename, options) {
      let code = filename;
      try {
        if (options && options.eval && typeof filename === 'string' &&
            (filename.indexOf(BS + 'p{') >= 0 ||
             filename.indexOf('eval') >= 0)) {
          const r = __cfPatchUnicodeRegex(filename);
          if (r.patched) code = r.code;
        }
      } catch (_) {}
      return new OrigWorker(code, options);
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
  // R167：子进程路线。源 fork/spawn 新 Node 进程跑蜘蛛代码时，
  // 新进程没有本垫片（--require 只传给子 Worker）。包装
  // child_process：fork 注入 execArgv、spawn/execFile 目标是
  // node 时注入 --require guard（guard 无 token 时只装垫片）。
  try {
    const cp = require('child_process');
    const guardPath = require('path').join(__dirname,
      'source-worker-child-guard.js');
    const origFork = cp.fork;
    cp.fork = function (modulePath, args, options) {
      let a = args;
      let o = options;
      if (a && !Array.isArray(a)) { o = a; a = []; }
      o = { ...(o || {}) };
      const ea = Array.isArray(o.execArgv) ? o.execArgv.slice() : [];
      if (!ea.includes(guardPath)) {
        o.execArgv = ['--require', guardPath, ...ea];
      }
      return origFork.call(this, modulePath, a || [], o);
    };
    const isNodeCmd = (cmd) => {
      if (typeof cmd !== 'string') return false;
      const base = cmd.split(/[\\/]/).pop().toLowerCase();
      return cmd === process.execPath || base === 'node' ||
        base === 'nodejs' || base === 'node.exe';
    };
    for (const name of ['spawn', 'execFile']) {
      const orig = cp[name];
      if (typeof orig !== 'function') continue;
      cp[name] = function (command, args, options) {
        let a = args;
        let o = options;
        if (a && !Array.isArray(a)) { o = a; a = []; }
        if (isNodeCmd(command) && !(o && o.shell)) {
          a = ['--require', guardPath, ...(a || [])];
        }
        return orig.call(this, command, a || [], o);
      };
    }
    try {
      require('module').syncBuiltinESMExports();
    } catch (_) {}
  } catch (_) {}
  // R167：vm.SourceTextModule（ESM 动态编译）不走 Module._compile
  // 也不走加载钩子，单独包装构造器补 u。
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

/// R165：origFetch 全局兜底（此前同样只写在 iOS 不执行的
/// cat_host.js 里）。猫源惯例直接调用 origFetch，宿主未暴露
/// 会报 origFetch is not a function；指向原生 fetch。
function installOrigFetchFallback() {
  try {
    const root = (typeof globalThis !== 'undefined') ? globalThis : null;
    if (!root) { return 'no-global'; }
    if (typeof root.origFetch === 'function') { return 'already'; }
    if (typeof root.fetch !== 'function') { return 'no-fetch'; }
    root.origFetch = root.fetch;
    return 'installed';
  } catch (e) {
    return 'failed';
  }
}

function installUnicodeRegexCompat() {
  try {
    if (globalThis.__cfRegexCompat) { return 'already'; }
    __cfInstallRegexCompat();
    return globalThis.__cfRegexCompat ? 'installed' : 'failed';
  } catch (e) {
    safeLog('worker: Unicode 正则兼容安装失败 ' + (e && e.message || e));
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
    regex: installUnicodeRegexCompat(),
    origFetch: installOrigFetchFallback(),
  };
  safeLog(`installWorkerShims: tls=${states.tls} timeout=${states.timeout} wasm=${states.wasm} `
    + `sql=${states.sql} tag=${states.tag} messageToDart=${states.messageToDart} regex=${states.regex} origFetch=${states.origFetch}`);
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
  installUnicodeRegexCompat,
  installOrigFetchFallback,
};
