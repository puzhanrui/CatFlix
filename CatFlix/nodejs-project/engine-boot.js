/*
 * engine-boot.js — 源自 MiraPlay 的 Node 猫源保护机制，供 CatFlix 通过
 * NODE_OPTIONS=--require 在猫源 index.js 加载前预执行。
 *
 * 目的：移动端 Node 同进程运行时，猫源内部 AxiosError/Pino 会把整个
 * Socket/ClientRequest/Agent 对象图做 JSON 序列化，少量并发错误即可构造
 * 数百 MB 字符串，触发 Jetsam 强杀（表现为点猫源即闪退，无崩溃日志）。
 * 这里对 stdout/stderr 写入限流 + 给核心网络对象装小摘要 toJSON，
 * 从源头阻止巨型字符串产生。fail-open：任何失败都不影响猫源启动。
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




(function installAll() {
  try { installOutputGuard(process.stdout); } catch (e) {}
  try { installOutputGuard(process.stderr); } catch (e) {}
  try { installNetworkSerializationGuard(); } catch (e) {}
  try {
    process.on('uncaughtException', function (err) {
      console.error('[engine-boot] uncaughtException:', err && (err.stack || err.message));
    });
    process.on('unhandledRejection', function (err) {
      console.error('[engine-boot] unhandledRejection:', err && (err.stack || err.message));
    });
  } catch (e) {}
  if (process.env.CATFLIX_ENGINE_BOOT_LOG === '1') {
    console.error('[engine-boot] guards installed ok');
  }
})();
