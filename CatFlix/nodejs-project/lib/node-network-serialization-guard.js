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

module.exports = {
  MAX_COLLECTION_BUCKETS,
  MAX_COLLECTION_ENTRIES,
  installNetworkSerializationGuard,
};
