'use strict';

const { createServer, request: httpRequest } = require('http');
const { randomBytes } = require('crypto');
const fs = require('fs');
const Module = require('module');
const { builtinModules } = Module;
const path = require('path');
const workerThreads = require('worker_threads');
const { MessageChannel, parentPort, workerData } = workerThreads;
const { installOutputGuard } = require('./node-output-guard');
const { installNetworkSerializationGuard } = require('./node-network-serialization-guard');
const { installNestedWorkerInheritance } = require('./source-worker-child-guard');

if (!parentPort) {
  throw new Error('source worker runtime must run inside a Worker');
}

const identity = {
  sourceID: workerData.sourceID,
  runID: workerData.runID,
  generation: workerData.generation,
};
const { port1: controlPort, port2: hostControlPort } = new MessageChannel();
const postControlMessage = controlPort.postMessage.bind(controlPort);
parentPort.postMessage(
  { type: 'sourceRuntimeControlChannel', port: hostControlPort },
  [hostControlPort]
);
const servers = new Set();
let sourceModule = null;
let stopping = false;
let ready = false;
let readyServer = null;
let readyServerPort = 0;
let initialized = false;
let sourcePath = null;
let sourceCompatibilityPath = null;
let nativeServerPort = 0;
let moduleSearchPaths = null;
// 每个 Worker 独立的只读探活入口，不调用源业务，也不触发任何外部请求。
const healthProbePath = `/__catflix_source_health_${randomBytes(24).toString('hex')}`;
const healthProbeToken = randomBytes(24).toString('hex');
const managedFileNames = new Set([
  'index.js',
  'index.js.md5',
  'index.config.js',
  'index.config.js.md5',
]);
const hostManagedFileNames = new Set([
  '.source-migration.json',
  '.source.json',
  '.source-package.json',
  '.source-compatibility.json',
  '.source-legacy-entries.json',
  '.source-rename.json',
]);

function emit(event) {
  postControlMessage({ ...event, ...identity });
}

function serializeError(error) {
  const value = error && (error.stack || error.message)
    ? (error.stack || error.message)
    : String(error);
  return String(value).slice(0, 65536);
}

// Worker 拥有独立的 process，主线程上的异常监听不会继承进来。旧版源直接运行
// 在主线程时，这两类异步异常只会写日志、不会终止整个源；这里保持相同兼容语义，
// 避免第三方源的后台任务偶发异常让已经正常监听的源 Worker 直接退出。
process.on('uncaughtException', function (error) {
  console.error('Caught exception: ' + error);
});

process.on('unhandledRejection', function (error) {
  console.error('unhandledRejection: ', error);
});

function assertNativeBridgeIsHostOnly() {
  try {
    const addon = process._linkedBinding('myaddon');
    if (addon && (typeof addon.sendMessageToNative === 'function' ||
        typeof addon.registerCallback === 'function')) {
      const error = new Error('native addon bridge is exposed inside the source worker');
      error.code = 'TVBOX_NATIVE_BRIDGE_EXPOSED';
      throw error;
    }
  } catch (error) {
    // 桌面 Node 单测没有静态 linked binding；只有明确发现桥函数时才失败。
    if (error?.code === 'TVBOX_NATIVE_BRIDGE_EXPOSED') throw error;
  }
}

function maskUnavailableUndiciGlobals() {
  if (typeof globalThis.WebAssembly !== 'undefined') {
    return;
  }
  // 嵌入式 Node 禁用 Wasm 后，Response/Request 等全局仍可能是 undici 的
  // 惰性值；读取属性描述符也可能启动 undici 的异步 Wasm 编译，异常无法
  // 被同步 try/catch 捕获。直接删除属性不会求值，再置空让旧源沿用既有的
  // node-fetch 兼容回退。
  for (const name of ['fetch', 'FormData', 'Headers', 'Request', 'Response', 'WebSocket']) {
    try {
      if (delete globalThis[name]) {
        Object.defineProperty(globalThis, name, {
          configurable: true,
          enumerable: false,
          writable: true,
          value: undefined,
        });
      }
    } catch {
      // 非可配置宿主属性无法安全替换；保持原样，由运行时自身决定可用性。
    }
  }
}

function installCompatibilityGlobals() {
  // NODE_PATH 是旧源约定的数据根，不能永久改成模块搜索列表。只在初始化
  // Node 的内部全局搜索路径时临时替换，随即恢复给源读取。
  const sourceHome = process.env.NODE_PATH;
  process.env.NODE_PATH = moduleSearchPaths.join(path.delimiter);
  Module._initPaths();
  process.env.NODE_PATH = sourceHome;
  // 旧主线程在枚举全部 builtin 之前已经通过 axios 完成 HTTPS/TLS 初始化。
  // Worker 若先按 builtinModules 顺序加载 `_tls_wrap`，会在循环依赖期间把
  // `tls` 的未完成导出留进缓存，后续所有 HTTPS 都缺少 createSecureContext。
  // 先加载公开入口，保持与旧链路相同的初始化先后关系。
  require('tls');
  require('https');
  for (const name of builtinModules) {
    if (name === 'trace_events') {
      continue;
    }
    let moduleValue;
    try {
      moduleValue = require(name);
    } catch (error) {
      // iOS 嵌入式 Node 使用 --no-expose-wasm。Worker 枚举全部内置模块时，
      // 某些并非源所需的网络实验模块会在初始化阶段间接加载 undici，并因
      // WebAssembly 不存在而抛错。旧链路的目标只是尽可能暴露兼容全局，
      // 不能让一个无关内置模块阻断整个源；其他异常仍保持 fail-fast。
      if (typeof globalThis.WebAssembly === 'undefined' &&
          error instanceof ReferenceError &&
          /WebAssembly is not defined/.test(error.message || '')) {
        console.warn(`[system] 跳过依赖 WebAssembly 的内置模块: ${name}`);
        continue;
      }
      throw error;
    }
    const descriptor = Object.getOwnPropertyDescriptor(globalThis, name);
    if (!descriptor || descriptor.writable || descriptor.set) {
      globalThis[name] = moduleValue;
    } else if (descriptor.configurable) {
      Object.defineProperty(globalThis, name, {
        configurable: true,
        enumerable: descriptor.enumerable,
        writable: true,
        value: moduleValue,
      });
    }
  }

  globalThis.catDartServerPort = () => nativeServerPort;
  globalThis.catServerFactory = handler => {
    const server = createServer((request, response) => {
      if (request.method === 'HEAD' && request.url === healthProbePath) {
        response.writeHead(204, { 'x-catflix-source-health': healthProbeToken });
        response.end();
        return;
      }
      return handler(request, response);
    });
    servers.add(server);
    server.once('listening', () => {
      if (stopping) {
        return;
      }
      const address = server.address();
      const port = address && typeof address === 'object' ? address.port : 0;
      if (!Number.isSafeInteger(port) || port <= 0) {
        emit({ type: 'sourceFailed', phase: 'listen', error: 'source server returned an invalid port' });
        return;
      }
      if (!ready) {
        ready = true;
        readyServer = server;
        readyServerPort = port;
        emit({ type: 'sourceReady', port });
      }
      emit({ type: 'sourceServerListening', port });
    });
    server.once('close', () => {
      servers.delete(server);
    });
    server.once('error', error => {
      // 旧版 factory 不把单次 listen 错误升级成源失败；源可以监听 error 后
      // 自行换端口重试。最终是否启动成功只由 listening 或 Host 超时决定。
      console.warn('[source server] listen error:', serializeError(error));
    });
    return server;
  };
  // R165：路也这类源不用 catServerFactory，自己 http.createServer /
  // express / new http.Server 建服务监听。此前宿主只认 factory 的
  // listening 上报就绪，路也服务起来了宿主也看不见，一直等到超时
  // （真机 2026-12-28 09:51 切路也后 /load 无返回）。R156/R164 的
  // 端口上报补丁写在 iOS 不执行的 assets/engine/cat_host.js 里。
  // 这里在 net.Server.listen 层兜底：源自建的 HTTP 服务一监听，
  // 若端口就是业务口直接认作就绪；其他端口等 1.2 秒后探 /config，
  // 返回合法站点清单才认（管理口 /config 是 401，不会误认）。
  // factory 建的服务已在 servers 集合里，跳过不重复处理；
  // 已就绪后任何新服务都不再改判。
  try {
    const net = require('net');
    const httpMod = require('http');
    let httpsMod = null;
    try { httpsMod = require('https'); } catch {}
    const adoptExternalServer = (server, port) => {
      if (ready || stopping) return;
      ready = true;
      readyServer = server;
      readyServerPort = port;
      server.__cfExternalReady = true;
      servers.add(server);
      server.once('close', () => { servers.delete(server); });
      console.warn('[source server] external server adopted as ready port=' + port);
      emit({ type: 'sourceReady', port });
      emit({ type: 'sourceServerListening', port });
    };
    const probeCandidate = (server, port) => {
      if (ready || stopping) return;
      const isHttps = !!(httpsMod && server instanceof httpsMod.Server);
      const mod = isHttps ? httpsMod : httpMod;
      let req;
      try {
        req = mod.get({
          host: '127.0.0.1', port, path: '/config',
          timeout: 2500, rejectUnauthorized: false,
        }, (res) => {
          let body = '';
          res.setEncoding('utf8');
          res.on('data', (c) => {
            body += c;
            if (body.length > 4 * 1024 * 1024) req.destroy();
          });
          res.on('end', () => {
            if (res.statusCode !== 200) return;
            try {
              const json = JSON.parse(body);
              const sites = (json && json.video && json.video.sites)
                || (json && json.sites);
              if (Array.isArray(sites) && sites.length) {
                adoptExternalServer(server, port);
              }
            } catch {}
          });
        });
      } catch { return; }
      req.on('error', () => {});
      req.on('timeout', () => { try { req.destroy(); } catch {} });
    };
    const origListen = net.Server.prototype.listen;
    if (!origListen.__cfExternalReadyWatch) {
      const patchedListen = function (...args) {
        const server = this;
        try {
          if (!server.__cfListenWatched) {
            server.__cfListenWatched = true;
            server.once('listening', () => {
              try {
                if (ready || stopping || servers.has(server)) return;
                const isHttp = server instanceof httpMod.Server
                  || !!(httpsMod && server instanceof httpsMod.Server);
                if (!isHttp) return;
                const address = server.address();
                const port = address && typeof address === 'object'
                  ? address.port : 0;
                if (!Number.isSafeInteger(port) || port <= 0) return;
                console.warn('[source server] external listening port='
                  + port + ' nativePort=' + nativeServerPort);
                if (port === nativeServerPort) {
                  adoptExternalServer(server, port);
                  return;
                }
                setTimeout(() => probeCandidate(server, port), 1200);
              } catch {}
            });
          }
        } catch {}
        return origListen.apply(this, args);
      };
      patchedListen.__cfExternalReadyWatch = true;
      net.Server.prototype.listen = patchedListen;
    }
  } catch {}
}

function hideControlChannelFromSourceIntrospection() {
  // MessagePort 会出现在 Node 的非公开调试 API中。若不隐藏，源可从
  // process._getActiveHandles() 取得私有端口并伪造生命周期事件。
  const originalGetActiveHandles = process._getActiveHandles;
  if (typeof originalGetActiveHandles !== 'function') return;
  Object.defineProperty(process, '_getActiveHandles', {
    configurable: false,
    enumerable: false,
    writable: false,
    value: function () {
      // Worker 自身和嵌套 Worker 还会创建 Node 内部 MessagePort。把任意对象
      // postMessage 到这些端口会触发内部协议断言；它们同样不是源 API。
      return originalGetActiveHandles.call(process).filter(handle =>
        handle !== controlPort && handle?.constructor?.name !== 'MessagePort');
    },
  });
}

// 每个 Worker 都只读取自己已经校验过的不可变事务包。稳定源目录仍作为
// __dirname/__filename 暴露给旧源，但 require/fs 对四个托管文件的读取会被
// 精确映射回当前 Worker 的包，避免更新兼容副本时出现新旧文件混读。迁移标记、
// 包元数据和事务包目录属于宿主协议，源只能读取，不能修改或删除。
async function installManagedFileView(sourcePath, compatibilityPath) {
  const redirects = new Map();
  const nativeRealpath = fs.realpath.native;
  const nativeRealpathSync = fs.realpathSync.native || fs.realpathSync;
  for (const name of managedFileNames) {
    redirects.set(path.resolve(compatibilityPath, name), path.resolve(sourcePath, name));
  }
  const physicalManagedPaths = new Set();
  for (const packagePath of redirects.values()) {
    physicalManagedPaths.add(packagePath);
    try {
      physicalManagedPaths.add(nativeRealpathSync(packagePath));
    } catch {
      // 启动协议会在随后读取时报告缺失文件，这里只建立路径保护集合。
    }
  }
  const hostManagedPaths = new Set();
  for (const name of hostManagedFileNames) {
    const metadataPath = path.resolve(compatibilityPath, name);
    hostManagedPaths.add(metadataPath);
    try {
      hostManagedPaths.add(nativeRealpathSync(metadataPath));
    } catch {
      // 元数据可能尚未创建；词法路径仍然必须被保护。
    }
  }
  const packageRoots = new Set([path.resolve(compatibilityPath, '.source-packages')]);
  const protectedFileDescriptors = new Map();
  const protectedFileHandleOwners = new WeakMap();
  try {
    packageRoots.add(nativeRealpathSync(path.resolve(compatibilityPath, '.source-packages')));
  } catch {
    // 首次安装前目录可以不存在。
  }
  const isWithin = (candidate, root) =>
    candidate === root || candidate.startsWith(`${root}${path.sep}`);

  const managedPackagePath = value => {
    let candidate = value;
    if (Buffer.isBuffer(candidate)) {
      candidate = candidate.toString();
    } else if (candidate instanceof URL && candidate.protocol === 'file:') {
      candidate = require('url').fileURLToPath(candidate);
    }
    if (typeof candidate !== 'string') {
      return null;
    }
    const resolved = path.resolve(candidate);
    const redirected = redirects.get(resolved);
    if (redirected || physicalManagedPaths.has(resolved) || hostManagedPaths.has(resolved) ||
        [...packageRoots].some(root => isWithin(resolved, root))) {
      return redirected || resolved;
    }
    try {
      const canonical = nativeRealpathSync(resolved);
      if (physicalManagedPaths.has(canonical) || hostManagedPaths.has(canonical) ||
          [...packageRoots].some(root => isWithin(canonical, root))) {
        return canonical;
      }
    } catch {
      // 不存在的普通写入路径不属于托管文件。
    }
    return null;
  };
  const touchesManagedBoundary = value => {
    let candidate = value;
    if (Buffer.isBuffer(candidate)) {
      candidate = candidate.toString();
    } else if (candidate instanceof URL && candidate.protocol === 'file:') {
      candidate = require('url').fileURLToPath(candidate);
    }
    if (typeof candidate !== 'string') return false;
    const candidates = [path.resolve(candidate)];
    try {
      candidates.push(nativeRealpathSync(candidates[0]));
    } catch {
      // 目标可以尚不存在；词法路径仍足以判断它是否为托管文件的祖先。
    }
    const protectedPaths = [...redirects.keys(), ...physicalManagedPaths, ...hostManagedPaths];
    return candidates.some(current =>
      protectedPaths.some(protectedPath =>
        current === protectedPath || protectedPath.startsWith(`${current}${path.sep}`)) ||
      [...packageRoots].some(root =>
        isWithin(current, root) || isWithin(root, current)));
  };
  const blocksManagedDirectoryCreation = value => {
    let candidate = value;
    if (Buffer.isBuffer(candidate)) {
      candidate = candidate.toString();
    } else if (candidate instanceof URL && candidate.protocol === 'file:') {
      candidate = require('url').fileURLToPath(candidate);
    }
    if (typeof candidate !== 'string') return false;
    // 很多旧源会对 HOME/__dirname 做 recursive mkdir。目录已经由宿主创建，
    // 该操作是无副作用的幂等检查，不能因其包含受保护子项而拒绝。
    if (path.resolve(candidate) === path.resolve(compatibilityPath)) return false;
    return touchesManagedBoundary(candidate);
  };
  const redirectedPath = value => managedPackagePath(value) || value;
  const virtualManagedPath = value => {
    let candidate = value;
    if (Buffer.isBuffer(candidate)) {
      candidate = candidate.toString();
    } else if (candidate instanceof URL && candidate.protocol === 'file:') {
      candidate = require('url').fileURLToPath(candidate);
    }
    if (typeof candidate !== 'string') return null;
    const resolved = path.resolve(candidate);
    return redirects.has(resolved) ? resolved : null;
  };
  const encodeRealpathResult = (value, options) => {
    const encoding = typeof options === 'string' ? options : options?.encoding;
    return encoding === 'buffer' ? Buffer.from(value) : value;
  };
  const readOnlyError = value => {
    const error = new Error(`managed source file is read-only: ${String(value)}`);
    error.code = 'EROFS';
    error.errno = -30;
    error.path = String(value);
    return error;
  };

  // FileHandle 的公开方法定义在共享原型上。只覆写单个实例仍可被
  // `FileHandle.prototype.chmod.call(handle, ...)` 绕过，因此必须在加载任何
  // 源代码前统一保护原型，并以 fd 集合判断当前句柄是否属于宿主管理区。
  if (fs.promises && typeof fs.promises.open === 'function') {
    const probe = await fs.promises.open(path.resolve(sourcePath, 'index.js'), 'r');
    const fileHandlePrototype = Object.getPrototypeOf(probe);
    await probe.close();
    for (const name of [
      'chmod', 'chown', 'utimes', 'truncate',
      'write', 'writev', 'writeFile', 'appendFile',
    ]) {
      const original = fileHandlePrototype[name];
      if (typeof original !== 'function') continue;
      Object.defineProperty(fileHandlePrototype, name, {
        ...Object.getOwnPropertyDescriptor(fileHandlePrototype, name),
        value: function (...args) {
          if (protectedFileDescriptors.has(this.fd)) {
            return Promise.reject(readOnlyError(`fd:${this.fd}`));
          }
          return original.apply(this, args);
        },
      });
    }
    const protectClose = key => {
      const original = fileHandlePrototype[key];
      if (typeof original !== 'function') return;
      Object.defineProperty(fileHandlePrototype, key, {
        ...Object.getOwnPropertyDescriptor(fileHandlePrototype, key),
        value: function (...args) {
          const fd = this.fd;
          const owner = protectedFileHandleOwners.get(this);
          return Promise.resolve(original.apply(this, args)).then(value => {
            if (owner && protectedFileDescriptors.get(fd) === owner) {
              protectedFileDescriptors.delete(fd);
            }
            protectedFileHandleOwners.delete(this);
            return value;
          });
        },
      });
    };
    protectClose('close');
    if (typeof Symbol.asyncDispose === 'symbol') protectClose(Symbol.asyncDispose);
  }
  const writesWithFlags = flags => {
    if (typeof flags === 'string') {
      return /[wa+]/.test(flags);
    }
    if (typeof flags === 'number') {
      const writeMask = fs.constants.O_WRONLY | fs.constants.O_RDWR |
        fs.constants.O_APPEND | fs.constants.O_CREAT | fs.constants.O_TRUNC;
      return (flags & writeMask) !== 0;
    }
    return false;
  };

  for (const name of [
    'readFileSync', 'readFile', 'createReadStream', 'accessSync', 'access',
    'statSync', 'stat', 'lstatSync', 'lstat', 'existsSync',
  ]) {
    const original = fs[name];
    if (typeof original !== 'function') {
      continue;
    }
    fs[name] = function (file, ...args) {
      return original.call(this, redirectedPath(file), ...args);
    };
  }
  const originalRealpathSync = fs.realpathSync;
  fs.realpathSync = function (file, ...args) {
    const virtualPath = virtualManagedPath(file);
    return virtualPath
      ? encodeRealpathResult(virtualPath, args[0])
      : originalRealpathSync.call(this, redirectedPath(file), ...args);
  };
  const originalRealpath = fs.realpath;
  fs.realpath = function (file, ...args) {
    const virtualPath = virtualManagedPath(file);
    const callback = args[args.length - 1];
    if (virtualPath && typeof callback === 'function') {
      const options = args.length > 1 ? args[0] : undefined;
      process.nextTick(callback, null, encodeRealpathResult(virtualPath, options));
      return;
    }
    return originalRealpath.call(this, redirectedPath(file), ...args);
  };
  if (typeof nativeRealpath === 'function') {
    fs.realpath.native = function (file, ...args) {
      const virtualPath = virtualManagedPath(file);
      const callback = args[args.length - 1];
      if (virtualPath && typeof callback === 'function') {
        const options = args.length > 1 ? args[0] : undefined;
        process.nextTick(callback, null, encodeRealpathResult(virtualPath, options));
        return;
      }
      return nativeRealpath.call(this, redirectedPath(file), ...args);
    };
  }
  fs.realpathSync.native = function (file, ...args) {
    const virtualPath = virtualManagedPath(file);
    return virtualPath
      ? encodeRealpathResult(virtualPath, args[0])
      : nativeRealpathSync.call(this, redirectedPath(file), ...args);
  };
  if (fs.promises) {
    for (const name of ['readFile', 'access', 'stat', 'lstat']) {
      const original = fs.promises[name];
      if (typeof original !== 'function') {
        continue;
      }
      fs.promises[name] = function (file, ...args) {
        return original.call(this, redirectedPath(file), ...args);
      };
    }
    const originalPromisesRealpath = fs.promises.realpath;
    if (typeof originalPromisesRealpath === 'function') {
      fs.promises.realpath = function (file, ...args) {
        const virtualPath = virtualManagedPath(file);
        return virtualPath
          ? Promise.resolve(encodeRealpathResult(virtualPath, args[0]))
          : originalPromisesRealpath.call(this, redirectedPath(file), ...args);
      };
    }
  }

  const originalOpenSync = fs.openSync;
  fs.openSync = function (file, flags, ...args) {
    const protectedPath = managedPackagePath(file);
    if (protectedPath && writesWithFlags(flags)) {
      throw readOnlyError(file);
    }
    const fd = originalOpenSync.call(this, redirectedPath(file), flags, ...args);
    if (protectedPath) protectedFileDescriptors.set(fd, Symbol('protected fd'));
    return fd;
  };
  const originalOpen = fs.open;
  fs.open = function (file, flags, ...args) {
    const protectedPath = managedPackagePath(file);
    if (protectedPath && writesWithFlags(flags)) {
      const callback = args[args.length - 1];
      if (typeof callback === 'function') {
        process.nextTick(callback, readOnlyError(file));
        return;
      }
    }
    if (protectedPath && typeof args[args.length - 1] === 'function') {
      const callback = args[args.length - 1];
      args[args.length - 1] = function (error, fd) {
        if (!error) protectedFileDescriptors.set(fd, Symbol('protected fd'));
        return callback.apply(this, arguments);
      };
    }
    return originalOpen.call(this, redirectedPath(file), flags, ...args);
  };
  if (fs.promises && typeof fs.promises.open === 'function') {
    const originalPromisesOpen = fs.promises.open;
    fs.promises.open = async function (file, flags, ...args) {
      const protectedPath = managedPackagePath(file);
      if (protectedPath && writesWithFlags(flags)) {
        return Promise.reject(readOnlyError(file));
      }
      const handle = await originalPromisesOpen.call(this, redirectedPath(file), flags, ...args);
      if (protectedPath) {
        const protectedFD = handle.fd;
        const owner = Symbol('protected FileHandle');
        protectedFileDescriptors.set(protectedFD, owner);
        protectedFileHandleOwners.set(handle, owner);
        // Node 18 将 close 定义在 FileHandle 实例上，而较新版本可能从原型继承。
        // 无论运行时实现如何，都在把句柄交给源之前包住真实入口；只有关闭成功
        // 才解除 fd 保护，避免关闭失败或 fd 尚未关闭时出现短暂可写窗口。
        for (const key of ['close', Symbol.asyncDispose]) {
          const original = handle[key];
          if (typeof original !== 'function') continue;
          Object.defineProperty(handle, key, {
            configurable: true,
            value: function (...closeArgs) {
              return Promise.resolve(original.apply(this, closeArgs)).then(value => {
                if (protectedFileDescriptors.get(protectedFD) === owner) {
                  protectedFileDescriptors.delete(protectedFD);
                }
                protectedFileHandleOwners.delete(handle);
                return value;
              });
            },
          });
        }
      }
      return handle;
    };
  }
  const originalCloseSync = fs.closeSync;
  fs.closeSync = function (fd) {
    const owner = protectedFileDescriptors.get(fd);
    const result = originalCloseSync.call(this, fd);
    if (owner && protectedFileDescriptors.get(fd) === owner) {
      protectedFileDescriptors.delete(fd);
    }
    return result;
  };
  const originalClose = fs.close;
  fs.close = function (fd, callback) {
    if (typeof callback !== 'function') return originalClose.call(this, fd, callback);
    const owner = protectedFileDescriptors.get(fd);
    return originalClose.call(this, fd, function (error, ...args) {
      if (!error && owner && protectedFileDescriptors.get(fd) === owner) {
        protectedFileDescriptors.delete(fd);
      }
      return callback.call(this, error, ...args);
    });
  };
  for (const name of ['fchmodSync', 'fchownSync', 'futimesSync', 'ftruncateSync']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (fd, ...args) {
      if (protectedFileDescriptors.has(fd)) throw readOnlyError(`fd:${fd}`);
      return original.call(this, fd, ...args);
    };
  }
  for (const name of ['fchmod', 'fchown', 'futimes', 'ftruncate']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (fd, ...args) {
      if (protectedFileDescriptors.has(fd)) {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, readOnlyError(`fd:${fd}`));
          return;
        }
      }
      return original.call(this, fd, ...args);
    };
  }
  const originalCreateWriteStream = fs.createWriteStream;
  fs.createWriteStream = function (file, ...args) {
    if (managedPackagePath(file)) throw readOnlyError(file);
    return originalCreateWriteStream.call(this, file, ...args);
  };

  for (const name of ['writeFileSync', 'appendFileSync', 'truncateSync', 'unlinkSync']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      if (managedPackagePath(file)) throw readOnlyError(file);
      return original.call(this, file, ...args);
    };
  }
  for (const name of ['writeFile', 'appendFile', 'truncate', 'unlink']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      if (managedPackagePath(file)) {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, readOnlyError(file));
          return;
        }
      }
      return original.call(this, file, ...args);
    };
  }
  if (fs.promises) {
    for (const name of ['writeFile', 'appendFile', 'truncate', 'unlink']) {
      const original = fs.promises[name];
      if (typeof original !== 'function') continue;
      fs.promises[name] = function (file, ...args) {
        if (managedPackagePath(file)) return Promise.reject(readOnlyError(file));
        return original.call(this, file, ...args);
      };
    }
  }

  for (const name of ['rmSync', 'rmdirSync']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      if (touchesManagedBoundary(file)) throw readOnlyError(file);
      return original.call(this, file, ...args);
    };
  }
  for (const name of ['rm', 'rmdir']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      if (touchesManagedBoundary(file)) {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, readOnlyError(file));
          return;
        }
      }
      return original.call(this, file, ...args);
    };
  }
  if (fs.promises) {
    for (const name of ['rm', 'rmdir']) {
      const original = fs.promises[name];
      if (typeof original !== 'function') continue;
      fs.promises[name] = function (file, ...args) {
        if (touchesManagedBoundary(file)) return Promise.reject(readOnlyError(file));
        return original.call(this, file, ...args);
      };
    }
  }

  for (const name of ['mkdirSync', 'mkdtempSync']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      const blocked = name === 'mkdirSync'
        ? blocksManagedDirectoryCreation(file)
        : touchesManagedBoundary(file);
      if (blocked) throw readOnlyError(file);
      return original.call(this, file, ...args);
    };
  }
  for (const name of ['mkdir', 'mkdtemp']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      const blocked = name === 'mkdir'
        ? blocksManagedDirectoryCreation(file)
        : touchesManagedBoundary(file);
      if (blocked) {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, readOnlyError(file));
          return;
        }
      }
      return original.call(this, file, ...args);
    };
  }
  if (fs.promises) {
    for (const name of ['mkdir', 'mkdtemp']) {
      const original = fs.promises[name];
      if (typeof original !== 'function') continue;
      fs.promises[name] = function (file, ...args) {
        const blocked = name === 'mkdir'
          ? blocksManagedDirectoryCreation(file)
          : touchesManagedBoundary(file);
        if (blocked) return Promise.reject(readOnlyError(file));
        return original.call(this, file, ...args);
      };
    }
  }

  const originalRenameSync = fs.renameSync;
  fs.renameSync = function (oldPath, newPath) {
    if (touchesManagedBoundary(oldPath) || touchesManagedBoundary(newPath)) {
      throw readOnlyError(touchesManagedBoundary(oldPath) ? oldPath : newPath);
    }
    return originalRenameSync.call(this, oldPath, newPath);
  };
  const originalRename = fs.rename;
  fs.rename = function (oldPath, newPath, callback) {
    if (touchesManagedBoundary(oldPath) || touchesManagedBoundary(newPath)) {
      process.nextTick(callback, readOnlyError(touchesManagedBoundary(oldPath) ? oldPath : newPath));
      return;
    }
    return originalRename.call(this, oldPath, newPath, callback);
  };
  if (fs.promises && typeof fs.promises.rename === 'function') {
    const originalPromisesRename = fs.promises.rename;
    fs.promises.rename = function (oldPath, newPath) {
      if (touchesManagedBoundary(oldPath) || touchesManagedBoundary(newPath)) {
        return Promise.reject(readOnlyError(touchesManagedBoundary(oldPath) ? oldPath : newPath));
      }
      return originalPromisesRename.call(this, oldPath, newPath);
    };
  }

  const originalCopyFileSync = fs.copyFileSync;
  fs.copyFileSync = function (source, destination, ...args) {
    if (managedPackagePath(destination)) throw readOnlyError(destination);
    return originalCopyFileSync.call(this, redirectedPath(source), destination, ...args);
  };
  const originalCopyFile = fs.copyFile;
  fs.copyFile = function (source, destination, ...args) {
    if (managedPackagePath(destination)) {
      const callback = args[args.length - 1];
      if (typeof callback === 'function') {
        process.nextTick(callback, readOnlyError(destination));
        return;
      }
    }
    return originalCopyFile.call(this, redirectedPath(source), destination, ...args);
  };
  if (fs.promises && typeof fs.promises.copyFile === 'function') {
    const originalPromisesCopyFile = fs.promises.copyFile;
    fs.promises.copyFile = function (source, destination, ...args) {
      if (managedPackagePath(destination)) return Promise.reject(readOnlyError(destination));
      return originalPromisesCopyFile.call(this, redirectedPath(source), destination, ...args);
    };
  }

  for (const name of ['chmodSync', 'chownSync', 'lchownSync', 'lutimesSync', 'utimesSync']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      if (touchesManagedBoundary(file)) throw readOnlyError(file);
      return original.call(this, file, ...args);
    };
  }
  for (const name of ['chmod', 'chown', 'lchown', 'lutimes', 'utimes']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (file, ...args) {
      if (touchesManagedBoundary(file)) {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, readOnlyError(file));
          return;
        }
      }
      return original.call(this, file, ...args);
    };
  }
  if (fs.promises) {
    for (const name of ['chmod', 'chown', 'lchown', 'lutimes', 'utimes']) {
      const original = fs.promises[name];
      if (typeof original !== 'function') continue;
      fs.promises[name] = function (file, ...args) {
        if (touchesManagedBoundary(file)) return Promise.reject(readOnlyError(file));
        return original.call(this, file, ...args);
      };
    }
  }

  if (typeof fs.cpSync === 'function') {
    const originalCpSync = fs.cpSync;
    fs.cpSync = function (source, destination, ...args) {
      if (touchesManagedBoundary(destination)) throw readOnlyError(destination);
      return originalCpSync.call(this, redirectedPath(source), destination, ...args);
    };
  }
  if (typeof fs.cp === 'function') {
    const originalCp = fs.cp;
    fs.cp = function (source, destination, ...args) {
      if (touchesManagedBoundary(destination)) {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, readOnlyError(destination));
          return;
        }
      }
      return originalCp.call(this, redirectedPath(source), destination, ...args);
    };
  }
  if (fs.promises && typeof fs.promises.cp === 'function') {
    const originalPromisesCp = fs.promises.cp;
    fs.promises.cp = function (source, destination, ...args) {
      if (touchesManagedBoundary(destination)) return Promise.reject(readOnlyError(destination));
      return originalPromisesCp.call(this, redirectedPath(source), destination, ...args);
    };
  }

  for (const name of ['linkSync', 'symlinkSync']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (source, destination, ...args) {
      if (managedPackagePath(source) || managedPackagePath(destination)) {
        throw readOnlyError(managedPackagePath(source) ? source : destination);
      }
      return original.call(this, source, destination, ...args);
    };
  }
  for (const name of ['link', 'symlink']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (source, destination, ...args) {
      if (managedPackagePath(source) || managedPackagePath(destination)) {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, readOnlyError(managedPackagePath(source) ? source : destination));
          return;
        }
      }
      return original.call(this, source, destination, ...args);
    };
  }
  if (fs.promises) {
    for (const name of ['link', 'symlink']) {
      const original = fs.promises[name];
      if (typeof original !== 'function') continue;
      fs.promises[name] = function (source, destination, ...args) {
        if (managedPackagePath(source) || managedPackagePath(destination)) {
          return Promise.reject(readOnlyError(managedPackagePath(source) ? source : destination));
        }
        return original.call(this, source, destination, ...args);
      };
    }
  }

  const originalResolveFilename = Module._resolveFilename;
  Module._resolveFilename = function (request, parent, ...args) {
    if (typeof request === 'string' && parent && typeof parent.filename === 'string') {
      const unresolved = path.isAbsolute(request)
        ? path.resolve(request)
        : path.resolve(path.dirname(parent.filename), request);
      for (const candidate of [unresolved, `${unresolved}.js`]) {
        if (redirects.has(candidate)) {
          return candidate;
        }
      }
    }
    return originalResolveFilename.call(this, request, parent, ...args);
  };
}

async function loadSource() {
  assertNativeBridgeIsHostOnly();
  const packagePath = path.resolve(sourcePath);
  const sourceHome = path.resolve(sourceCompatibilityPath);
  await installManagedFileView(packagePath, sourceHome);
  // 保留旧源创建嵌套 Worker 的能力，但通过 --require 预加载把同一事务包
  // 写保护递归传给每一层子 Worker；workerData、eval、ESM 和用户 argv 均保持原语义。
  // 活动版本用于读取；写保护必须覆盖整个 .source-packages，避免嵌套
  // Worker 篡改兄弟/回退事务包后在下次启动时被接受。
  installNestedWorkerInheritance(path.dirname(packagePath), sourceHome, moduleSearchPaths);
  const compileFromPackage = (packageFileName, virtualFileName) => {
    const packageFile = path.join(packagePath, packageFileName);
    const virtualFile = path.join(sourceHome, virtualFileName);
    const runtimeModule = new Module(virtualFile, module);
    runtimeModule.filename = virtualFile;
    runtimeModule.paths = Module._nodeModulePaths(sourceHome);
    require.cache[virtualFile] = runtimeModule;
    try {
      runtimeModule._compile(fs.readFileSync(packageFile, 'utf8'), virtualFile);
      runtimeModule.loaded = true;
      return runtimeModule.exports;
    } catch (error) {
      delete require.cache[virtualFile];
      throw error;
    }
  };

  // 代码从通过 MD5 校验的不可变事务包读取，但把模块文件名映射到稳定的源 HOME。
  // 这样既不会执行被源运行时改写的活动副本，又完整保留旧源的 __dirname、
  // __filename、require('./index.config.js') 和 fs 相对路径语义。
  sourceModule = compileFromPackage('index.js', 'index.js');
  const configVirtualPath = path.join(sourceHome, 'index.config.js');
  const sourceConfig = require.cache[configVirtualPath]
    ? require.cache[configVirtualPath].exports
    : compileFromPackage('index.config.js', 'index.config.js');
  if (!sourceModule || typeof sourceModule.start !== 'function') {
    throw new TypeError('source index.js must export start(config)');
  }
  // 旧版 start() 是同步调用且不等待返回 Promise。保留这一兼容语义：同步 throw
  // 仍属于加载失败；异步 rejection 只做诊断，是否 ready 只看真实 listening。
  const startResult = sourceModule.start(sourceConfig.default || sourceConfig);
  if (startResult && typeof startResult.then === 'function') {
    Promise.resolve(startResult).catch(error => {
      console.warn('[source start] rejected:', serializeError(error));
    });
  }
}

async function stopSource() {
  if (stopping) {
    return;
  }
  stopping = true;
  try {
    if (sourceModule && typeof sourceModule.stop === 'function') {
      await sourceModule.stop();
    }
    emit({ type: 'sourceStopComplete' });
  } catch (error) {
    emit({ type: 'sourceStopFailed', error: serializeError(error) });
  }
}

function probeBusinessServer(requestId) {
  const address = readyServer?.address();
  const serverListening = readyServer?.listening === true &&
    address && typeof address === 'object' && address.port === readyServerPort;
  if (!serverListening) {
    postControlMessage({ type: 'sourceProbePong', requestId, serverListening: false });
    return;
  }
  // 系统挂起后 JS 的 listening/address 仍可能保留旧值。必须新建本机 HTTP
  // 连接并收到本 Worker 的应答，不能把控制通道仍活着当成业务端口仍可用。
  let settled = false;
  let request;
  const finish = (healthy, code) => {
    if (settled) return;
    settled = true;
    clearTimeout(timeout);
    request?.destroy();
    postControlMessage({
      type: 'sourceProbePong', requestId,
      serverListening: healthy && !stopping,
      probeError: code,
      port: readyServerPort,
    });
  };
  // 总时限覆盖连接和响应，独立于 socket 的空闲超时；不复用旧连接池。
  const timeout = setTimeout(() => finish(false, 'HTTP_PROBE_TIMEOUT'), 2000);
  try {
    request = httpRequest({
      hostname: '127.0.0.1', port: readyServerPort,
      path: healthProbePath, method: 'HEAD', agent: false,
    }, response => {
      // R165：源自建服务没有宿主注入的健康探针应答，任意 HTTP
      // 响应即证明业务口活着；factory 服务仍按令牌严格校验。
      const healthy = readyServer.__cfExternalReady
        ? response.statusCode > 0
        : response.statusCode === 204 &&
          response.headers['x-catflix-source-health'] === healthProbeToken;
      response.resume();
      finish(healthy, healthy ? '' : 'HTTP_PROBE_INVALID_RESPONSE');
    });
    request.on('error', error => finish(false, String(error.code || 'HTTP_PROBE_FAILED').slice(0, 64)));
    request.end();
  } catch {
    finish(false, 'HTTP_PROBE_FAILED');
  }
}

controlPort.on('message', message => {
  if (message && message.type === 'initialize' && !initialized) {
    if (typeof message.sourcePath !== 'string' || message.sourcePath.length === 0 ||
        typeof message.sourceCompatibilityPath !== 'string' ||
        message.sourceCompatibilityPath.length === 0 ||
        !Array.isArray(message.moduleSearchPaths) || message.moduleSearchPaths.length === 0 ||
        !message.moduleSearchPaths.every(value => typeof value === 'string' && value.length > 0) ||
        !Number.isSafeInteger(message.nativeServerPort) || message.nativeServerPort <= 0 ||
        message.nativeServerPort > 65535) {
      emit({ type: 'sourceFailed', phase: 'protocol', error: 'invalid source initialization command' });
      return;
    }
    initialized = true;
    sourcePath = message.sourcePath;
    sourceCompatibilityPath = message.sourceCompatibilityPath;
    nativeServerPort = message.nativeServerPort;
    moduleSearchPaths = message.moduleSearchPaths;
    installOutputGuard(process.stdout);
    installOutputGuard(process.stderr);
    maskUnavailableUndiciGlobals();
    installNetworkSerializationGuard();
    hideControlChannelFromSourceIntrospection();
    // v62 适配①：MiraPlay runtime 不自带 CatFlix 的出站垫片。Worker 不继承主线程的
    // --require=engine-boot.js，必须由这里补装：TLS 绕过 / 20s 超时下限 / WASM 检测 /
    // sql.js 兜底 / instanceTag 响应头 / messageToDart 兜底。必须在加载猫源前完成。
    require('./catflix-compat-shims').installWorkerShims({
      instanceTag: process.env.CATFLIX_INSTANCE_TAG || '',
    });
    installCompatibilityGlobals();
    emit({ type: 'sourceLoading' });
    void loadSource().catch(error => {
      emit({ type: 'sourceFailed', phase: 'load', error: serializeError(error) });
    });
    return;
  }
  if (message && message.type === 'stop') {
    void stopSource();
  } else if (message && message.type === 'sourceProbe' &&
      typeof message.requestId === 'string' && message.requestId.length > 0 &&
      message.requestId.length <= 128 && initialized && ready && !stopping) {
    // 应答仍走私有控制端口；HTTP 探测由宿主入口处理，不依赖源实现 /check。
    probeBusinessServer(message.requestId);
  } else if (message && message.type === 'nativeServerPort' &&
      Number.isSafeInteger(message.port) && message.port > 0 && message.port <= 65535) {
    nativeServerPort = message.port;
  }
});
controlPort.start();
