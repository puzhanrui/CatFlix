// engine-boot.js —— 可选的 Node 启动垫片（--require 注入），保留 v63 的 stdout 限流 + 探针能力。
// 注意：本文件不属于 cat_host.js，也不属于任何源 index.js；仅做日志限流与启动探针，不改宿主/源字节。
// 使用方式（原生侧可选）：node_start argv 中加 --require <engine-boot.js>。不注入也能正常跑宿主。

const TAG = '[catflix-engine]';
const MAX_LINE = 2000;        // 单行最大长度，超出截断，防止源刷屏日志撑爆桥接。
const MAX_BURST = 120;        // 每 1s 窗口最多转发的日志行数。
let windowStart = Date.now();
let windowCount = 0;

function emit(level, args) {
  const now = Date.now();
  if (now - windowStart >= 1000) {
    windowStart = now;
    windowCount = 0;
  }
  windowCount += 1;
  if (windowCount > MAX_BURST) return; // 限流：丢弃超出窗口的行，避免 stdout 洪泛。
  let text = args
    .map((a) => {
      if (typeof a === 'string') return a;
      try {
        return JSON.stringify(a);
      } catch (_e) {
        return String(a);
      }
    })
    .join(' ')
    .replace(/[\r\n]+/g, ' ');
  if (text.length > MAX_LINE) text = text.slice(0, MAX_LINE) + '…(truncated)';
  // 结构化前缀便于原生侧解析为 EventChannel stdout 事件。
  process.stdout.write(`${TAG}${level} ${new Date(now).toISOString()} ${text}\n`);
}

const origLog = console.log;
const origWarn = console.warn;
const origError = console.error;
console.log = (...a) => emit('I', a);
console.warn = (...a) => emit('W', a);
console.error = (...a) => emit('E', a);

// 启动探针：让原生侧可通过 stdout 判断垫片是否已注入（非功能依赖）。
origLog(TAG + 'boot ready, stdout throttle=' + MAX_BURST + '/s');

// 暴露恢复函数，便于宿主/测试还原（不影响正常运行）。
module.exports = {
  restore() {
    console.log = origLog;
    console.warn = origWarn;
    console.error = origError;
  },
};
