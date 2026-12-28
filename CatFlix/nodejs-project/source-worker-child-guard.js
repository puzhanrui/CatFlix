'use strict';

// 该模块既由主源 Worker 主动安装，也通过 --require 在源创建的每一层子 Worker
// 入口执行。它只保护宿主管理的事务包与元数据，源 HOME 里的普通配置仍可读写。
const fs = require('fs');
const Module = require('module');
const path = require('path');
const workerThreads = require('worker_threads');
const { syncBuiltinESMExports } = Module;

const ARG_PREFIX = '--tvbox-source-guard=';
const managedNames = new Set([
  'index.js',
  'index.js.md5',
  'index.config.js',
  'index.config.js.md5',
  '.source-migration.json',
  '.source.json',
  '.source-package.json',
  '.source-compatibility.json',
  '.source-legacy-entries.json',
  '.source-rename.json',
]);

let installed = false;
let activeRoots = null;

function decodeGuardArgument() {
  const index = process.argv.findIndex(value =>
    typeof value === 'string' && value.startsWith(ARG_PREFIX));
  if (index < 0) return null;
  const encoded = process.argv[index].slice(ARG_PREFIX.length);
  process.argv.splice(index, 1);
  try {
    const value = JSON.parse(Buffer.from(encoded, 'base64url').toString('utf8'));
    if (typeof value.packageRoot !== 'string' || typeof value.sourceHome !== 'string') return null;
    const moduleSearchPaths = Array.isArray(value.moduleSearchPaths) &&
      value.moduleSearchPaths.every(item => typeof item === 'string' && item.length > 0)
      ? value.moduleSearchPaths
      : [];
    return { ...value, moduleSearchPaths };
  } catch {
    return null;
  }
}

function normalizePath(value) {
  if (Buffer.isBuffer(value)) value = value.toString();
  if (value instanceof URL && value.protocol === 'file:') {
    value = require('url').fileURLToPath(value);
  }
  return typeof value === 'string' ? path.resolve(value) : null;
}

function initializeModuleSearchPaths(moduleSearchPaths) {
  if (!Array.isArray(moduleSearchPaths) || moduleSearchPaths.length === 0) return;
  // NODE_PATH 是旧源约定的数据 HOME，源代码必须继续看到原值。这里只在
  // Node 初始化全局模块路径时临时注入 App 内置依赖目录，随后立即恢复。
  const previousNodePath = process.env.NODE_PATH;
  process.env.NODE_PATH = moduleSearchPaths.join(path.delimiter);
  Module._initPaths();
  if (previousNodePath === undefined) delete process.env.NODE_PATH;
  else process.env.NODE_PATH = previousNodePath;
}

function installSourceWorkerChildGuard(packageRoot, sourceHome, moduleSearchPaths = []) {
  if (installed) return;
  installed = true;
  // R166：本文件经 --require 在源自开的每一层子 Worker 入口执行，
  // 是唯一能在子线程代码编译前生效的落点。R165 把 Unicode 属性
  // 正则补 u 装进了主源 Worker，但唐三真机仍同错（2026-12-28
  // 10:45 R165 三次 /load 500 同一条正则），说明属性类正则是在
  // 子 Worker 里编译的蜘蛛代码，主线程垫片覆盖不到。这里在子
  // 线程入口补装同一套正则兼容 + origFetch，源文件不改。
  try {
    const shims = require('./catflix-compat-shims');
    shims.installUnicodeRegexCompat();
    shims.installOrigFetchFallback();
  } catch (_) {}
  initializeModuleSearchPaths(moduleSearchPaths);
  const packageBoundary = path.resolve(packageRoot);
  const homeBoundary = path.resolve(sourceHome);
  activeRoots = { packageRoot: packageBoundary, sourceHome: homeBoundary };
  const exactProtected = new Set([...managedNames].map(name => path.join(homeBoundary, name)));
  const protectedFDs = new Set();

  const isInside = (candidate, root) =>
    candidate === root || candidate.startsWith(`${root}${path.sep}`);
  const isProtectedPath = value => {
    const candidate = normalizePath(value);
    if (!candidate) return false;
    if (isInside(candidate, packageBoundary) || exactProtected.has(candidate)) return true;
    // 删除、改名或改权限到祖先目录同样会破坏受保护文件。
    if (isInside(packageBoundary, candidate)) return true;
    for (const protectedPath of exactProtected) {
      if (isInside(protectedPath, candidate)) return true;
    }
    try {
      const canonical = fs.realpathSync.native(candidate);
      return isInside(canonical, packageBoundary) || exactProtected.has(canonical);
    } catch {
      // 不存在的新文件也可能位于一个指向事务包的 symlink 目录下。解析最近
      // 存在的祖先，再拼回后缀，避免 realpath(完整目标) 失败造成绕过。
      let ancestor = path.dirname(candidate);
      const suffix = [path.basename(candidate)];
      while (ancestor !== path.dirname(ancestor)) {
        try {
          const canonicalAncestor = fs.realpathSync.native(ancestor);
          const canonical = path.join(canonicalAncestor, ...suffix.reverse());
          return isInside(canonical, packageBoundary) || exactProtected.has(canonical);
        } catch {
          suffix.push(path.basename(ancestor));
          ancestor = path.dirname(ancestor);
        }
      }
      return false;
    }
  };
  const readOnlyError = value => {
    const error = new Error(`managed source file is read-only: ${String(value)}`);
    error.code = 'EROFS';
    error.errno = -30;
    error.path = String(value);
    return error;
  };
  const writesWithFlags = flags => {
    if (typeof flags === 'string') return /[wa+]/.test(flags);
    if (typeof flags !== 'number') return false;
    const mask = fs.constants.O_WRONLY | fs.constants.O_RDWR | fs.constants.O_APPEND |
      fs.constants.O_CREAT | fs.constants.O_TRUNC;
    return (flags & mask) !== 0;
  };
  const mkdirWouldMutateProtectedPath = (file, options) => {
    if (!isProtectedPath(file)) return false;
    const recursive = options && typeof options === 'object' && options.recursive === true;
    if (!recursive) return true;
    const candidate = normalizePath(file);
    if (!candidate) return true;
    try {
      const stat = fs.lstatSync(candidate);
      // mkdir(existingDirectory, { recursive: true }) 是 Node 常见的幂等探测，
      // 不会改写目录内容或权限，必须保持旧源兼容。
      return stat.isSymbolicLink() || !stat.isDirectory();
    } catch {
      return true;
    }
  };

  const originalOpenSync = fs.openSync;
  fs.openSync = function (file, flags, ...args) {
    const protectedPath = isProtectedPath(file);
    if (protectedPath && writesWithFlags(flags)) throw readOnlyError(file);
    const fd = originalOpenSync.call(this, file, flags, ...args);
    if (protectedPath) protectedFDs.add(fd);
    return fd;
  };
  const originalOpen = fs.open;
  fs.open = function (file, flags, ...args) {
    const protectedPath = isProtectedPath(file);
    const callback = args[args.length - 1];
    if (protectedPath && writesWithFlags(flags)) {
      if (typeof callback === 'function') process.nextTick(callback, readOnlyError(file));
      return;
    }
    if (protectedPath && typeof callback === 'function') {
      args[args.length - 1] = function (error, fd) {
        if (!error) protectedFDs.add(fd);
        return callback.apply(this, arguments);
      };
    }
    return originalOpen.call(this, file, flags, ...args);
  };
  if (fs.promises && typeof fs.promises.open === 'function') {
    const original = fs.promises.open;
    let protectedFileHandlePrototype = null;
    fs.promises.open = async function (file, flags, ...args) {
      const protectedPath = isProtectedPath(file);
      if (protectedPath && writesWithFlags(flags)) throw readOnlyError(file);
      const handle = await original.call(this, file, flags, ...args);
      if (protectedPath) {
        if (!protectedFileHandlePrototype) {
          protectedFileHandlePrototype = Object.getPrototypeOf(handle);
          for (const name of ['write', 'writev', 'writeFile', 'appendFile', 'truncate', 'chmod', 'chown', 'utimes']) {
            const prototypeMethod = protectedFileHandlePrototype[name];
            if (typeof prototypeMethod !== 'function') continue;
            protectedFileHandlePrototype[name] = function (...methodArgs) {
              if (protectedFDs.has(this.fd)) return Promise.reject(readOnlyError(`fd:${this.fd}`));
              return prototypeMethod.apply(this, methodArgs);
            };
          }
        }
        protectedFDs.add(handle.fd);
        const originalClose = handle.close.bind(handle);
        handle.close = async function (...closeArgs) {
          const fd = handle.fd;
          const result = await originalClose(...closeArgs);
          protectedFDs.delete(fd);
          return result;
        };
        for (const name of ['write', 'writev', 'writeFile', 'appendFile', 'truncate', 'chmod', 'chown', 'utimes']) {
          if (typeof handle[name] === 'function') {
            handle[name] = async function () { throw readOnlyError(`fd:${handle.fd}`); };
          }
        }
      }
      return handle;
    };
  }

  const wrapPathMutation = (target, name, indexes, promiseStyle) => {
    const original = target && target[name];
    if (typeof original !== 'function') return;
    target[name] = function (...args) {
      const blocked = indexes.find(index => isProtectedPath(args[index]));
      if (blocked !== undefined) {
        const error = readOnlyError(args[blocked]);
        if (promiseStyle) return Promise.reject(error);
        const callback = args[args.length - 1];
        if (typeof callback === 'function') {
          process.nextTick(callback, error);
          return;
        }
        throw error;
      }
      return original.apply(this, args);
    };
  };
  const onePath = [0];
  const twoPaths = [0, 1];
  for (const name of [
    'writeFileSync', 'appendFileSync', 'truncateSync', 'unlinkSync', 'rmSync', 'rmdirSync',
    'mkdtempSync', 'chmodSync', 'chownSync', 'lchownSync', 'lutimesSync', 'utimesSync',
  ]) wrapPathMutation(fs, name, onePath, false);
  for (const name of ['renameSync', 'linkSync', 'symlinkSync']) {
    wrapPathMutation(fs, name, twoPaths, false);
  }
  for (const name of ['copyFileSync', 'cpSync']) wrapPathMutation(fs, name, [1], false);
  for (const name of [
    'writeFile', 'appendFile', 'truncate', 'unlink', 'rm', 'rmdir', 'mkdtemp',
    'chmod', 'chown', 'lchown', 'lutimes', 'utimes',
  ]) wrapPathMutation(fs, name, onePath, false);
  for (const name of ['rename', 'link', 'symlink']) {
    wrapPathMutation(fs, name, twoPaths, false);
  }
  for (const name of ['copyFile', 'cp']) wrapPathMutation(fs, name, [1], false);
  if (fs.promises) {
    for (const name of [
      'writeFile', 'appendFile', 'truncate', 'unlink', 'rm', 'rmdir', 'mkdtemp',
      'chmod', 'chown', 'lchown', 'lutimes', 'utimes',
    ]) wrapPathMutation(fs.promises, name, onePath, true);
    for (const name of ['rename', 'link', 'symlink']) {
      wrapPathMutation(fs.promises, name, twoPaths, true);
    }
    for (const name of ['copyFile', 'cp']) wrapPathMutation(fs.promises, name, [1], true);
  }

  const originalMkdirSync = fs.mkdirSync;
  fs.mkdirSync = function (file, options) {
    if (mkdirWouldMutateProtectedPath(file, options)) throw readOnlyError(file);
    return originalMkdirSync.call(this, file, options);
  };
  const originalMkdir = fs.mkdir;
  fs.mkdir = function (file, ...args) {
    const options = typeof args[0] === 'function' ? undefined : args[0];
    if (mkdirWouldMutateProtectedPath(file, options)) {
      const callback = args[args.length - 1];
      const error = readOnlyError(file);
      if (typeof callback === 'function') process.nextTick(callback, error);
      else throw error;
      return;
    }
    return originalMkdir.call(this, file, ...args);
  };
  if (fs.promises && typeof fs.promises.mkdir === 'function') {
    const original = fs.promises.mkdir;
    fs.promises.mkdir = function (file, options) {
      if (mkdirWouldMutateProtectedPath(file, options)) return Promise.reject(readOnlyError(file));
      return original.call(this, file, options);
    };
  }

  const originalCreateWriteStream = fs.createWriteStream;
  fs.createWriteStream = function (file, options, ...args) {
    if (isProtectedPath(file) || (options && protectedFDs.has(options.fd))) {
      throw readOnlyError(file);
    }
    return originalCreateWriteStream.call(this, file, options, ...args);
  };
  for (const name of ['writeSync', 'ftruncateSync', 'fchmodSync', 'fchownSync', 'futimesSync']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (fd, ...args) {
      if (protectedFDs.has(fd)) throw readOnlyError(`fd:${fd}`);
      return original.call(this, fd, ...args);
    };
  }
  for (const name of ['write', 'ftruncate', 'fchmod', 'fchown', 'futimes']) {
    const original = fs[name];
    if (typeof original !== 'function') continue;
    fs[name] = function (fd, ...args) {
      if (protectedFDs.has(fd)) {
        const callback = args[args.length - 1];
        const error = readOnlyError(`fd:${fd}`);
        if (typeof callback === 'function') process.nextTick(callback, error);
        else throw error;
        return;
      }
      return original.call(this, fd, ...args);
    };
  }
  for (const [name, original] of [['closeSync', fs.closeSync], ['close', fs.close]]) {
    if (typeof original !== 'function') continue;
    if (name === 'closeSync') {
      fs[name] = function (fd) {
        const result = original.call(this, fd);
        protectedFDs.delete(fd);
        return result;
      };
    } else {
      fs[name] = function (fd, callback) {
        return original.call(this, fd, function (error, ...args) {
          if (!error) protectedFDs.delete(fd);
          return callback.call(this, error, ...args);
        });
      };
    }
  }

  installNestedWorkerInheritance(packageBoundary, homeBoundary, moduleSearchPaths);
}

function installNestedWorkerInheritance(packageRoot, sourceHome, moduleSearchPaths = []) {
  const NativeWorker = workerThreads.Worker;
  if (NativeWorker && NativeWorker.__tvboxSourceGuarded) return;
  const guardPath = __filename;
  const payload = Buffer.from(JSON.stringify({
    packageRoot,
    sourceHome,
    moduleSearchPaths,
  })).toString('base64url');
  const token = `${ARG_PREFIX}${payload}`;
  let GuardedWorker;
  GuardedWorker = new Proxy(NativeWorker, {
    construct(Target, args, newTarget) {
      const [filename, rawOptions] = args;
      const options = { ...(rawOptions || {}) };
      const userArgv = Array.isArray(options.argv) ? options.argv : [];
      // 宿主 token 必须位于用户 argv 之前；否则源可伪造同前缀参数，
      // 让 preload 先解析伪 token 后放弃安装保护。
      options.argv = [token, ...userArgv];
      // 仅保留源显式指定的参数。宿主启动参数属于 App 的运行实现细节，不能显式
      // 透传给二级 Worker；NodeMobile 会拒绝其中仅允许宿主进程使用的参数
      // （例如 --security-revert），导致原本合法的源内 Worker 无法创建。
      const userExecArgv = Array.isArray(options.execArgv) ? options.execArgv : [];
      const sanitizedExecArgv = [];
      for (let index = 0; index < userExecArgv.length; index += 1) {
        const value = userExecArgv[index];
        if ((value === '--require' || value === '-r') && userExecArgv[index + 1] === guardPath) {
          index += 1;
          continue;
        }
        if (value === `--require=${guardPath}`) continue;
        sanitizedExecArgv.push(value);
      }
      // 系统 preload 必须最先执行，用户自己的 preload 保持原有顺序。
      options.execArgv = ['--require', guardPath, ...sanitizedExecArgv];
      return Reflect.construct(Target, [filename, options], newTarget);
    },
  });
  Object.defineProperty(GuardedWorker, '__tvboxSourceGuarded', { value: true });
  Object.defineProperty(NativeWorker.prototype, 'constructor', {
    configurable: true,
    writable: true,
    value: GuardedWorker,
  });
  workerThreads.Worker = GuardedWorker;
  syncBuiltinESMExports();
}

const inheritedRoots = decodeGuardArgument();
if (!inheritedRoots) {
  // R167：无 token 加载（源 fork/spawn 的子进程经 --require 本文件，
  // 或 runtime 顶层 require）也要装正则补 u + origFetch。R166 真机
  // 唐三仍同错，说明编译路线不在主源 Worker/子 Worker 内，子进程
  // 是未覆盖的一条；这里保证任何经本文件预加载的进程都有垫片。
  try {
    const shims = require('./catflix-compat-shims');
    shims.installUnicodeRegexCompat();
    shims.installOrigFetchFallback();
  } catch (_) {}
}
if (inheritedRoots) {
  installSourceWorkerChildGuard(
    inheritedRoots.packageRoot,
    inheritedRoots.sourceHome,
    inheritedRoots.moduleSearchPaths
  );
}

module.exports = { installSourceWorkerChildGuard, installNestedWorkerInheritance };
