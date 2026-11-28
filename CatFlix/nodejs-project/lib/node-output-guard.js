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

module.exports = {
  MAX_OUTPUT_BYTES,
  guardWriteArgs,
  installOutputGuard,
};
