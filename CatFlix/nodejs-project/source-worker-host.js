'use strict';

const { MessagePort, Worker } = require('worker_threads');
const {
  RunIdentityState,
  validateRunIdentity,
  validateStartCommand,
} = require('./source-runtime-protocol');

const allowedWorkerEventTypes = new Set([
  'sourceLoading',
  'sourceServerListening',
  'sourceReady',
  'sourceFailed',
  'sourceStopComplete',
  'sourceStopFailed',
  'sourceProbePong',
]);
const CONTROL_CHANNEL_MESSAGE = 'sourceRuntimeControlChannel';

function serializeError(error) {
  const value = error && (error.stack || error.message)
    ? (error.stack || error.message)
    : String(error);
  return String(value).slice(0, 65536);
}

class SourceWorkerHost {
  constructor(options = {}) {
    this.workerFactory = options.workerFactory || ((filename, workerOptions) => new Worker(filename, workerOptions));
    this.onEvent = options.onEvent || (() => {});
    this.onHostError = options.onHostError || (() => {});
    this.defaultStopGraceMs = options.stopGraceMs === undefined ? 500 : options.stopGraceMs;
    this.defaultTerminateTimeoutMs = options.terminateTimeoutMs === undefined ? 2000 : options.terminateTimeoutMs;
    this.defaultStartupTimeoutMs = options.startupTimeoutMs === undefined ? 30000 : options.startupTimeoutMs;
    this.defaultProbeTimeoutMs = options.probeTimeoutMs === undefined ? 9000 : options.probeTimeoutMs;
    this.defaultResetTimeoutMs = options.resetTimeoutMs === undefined ? 5000 : options.resetTimeoutMs;
    this.identity = new RunIdentityState();
    this.active = null;
    this.retiring = new Set();
  }

  start(command) {
    validateStartCommand(command);
    this.identity.beginStart(command);

    let worker;
    try {
      worker = this.workerFactory(command.workerEntryPath, {
        workerData: {
          sourceID: command.sourceID,
          runID: command.runID,
          generation: command.generation,
        },
        env: {
          ...process.env,
          NODE_PATH: command.sourceHome,
        },
      });
    } catch (error) {
      this.identity.finish(command);
      throw error;
    }

    const state = {
      sourceID: command.sourceID,
      runID: command.runID,
      generation: command.generation,
      worker,
      phase: 'starting',
      stopping: false,
      finished: false,
      stopAcknowledged: false,
      resolveStopAcknowledged: null,
      resolveExit: null,
      stopPromise: null,
      startupTimer: null,
      controlPort: null,
      pendingProbes: new Map(),
      sourcePath: command.sourcePath,
      sourceCompatibilityPath: command.sourceCompatibilityPath,
      nativeServerPort: command.nativeServerPort,
      moduleSearchPaths: command.moduleSearchPaths,
    };
    state.stopAcknowledgedPromise = new Promise(resolve => {
      state.resolveStopAcknowledged = resolve;
    });
    state.exitPromise = new Promise(resolve => {
      state.resolveExit = resolve;
    });
    this.active = state;
    state.startupTimer = setTimeout(() => {
      this.failAndStop(state, {
        type: 'sourceFailed',
        phase: 'startupTimeout',
        error: 'source startup timed out',
      });
    }, Math.max(1, this.defaultStartupTimeoutMs));
    if (typeof state.startupTimer.unref === 'function') {
      state.startupTimer.unref();
    }

    worker.on('online', () => {
      if (state.phase === 'starting') {
        this.emitFor(state, { type: 'sourceWorkerOnline' });
      }
    });
    // parentPort 对源代码可见，因此只允许它在源加载前交付一次私有控制端口。
    // 后续生命周期事件全部走 MessagePort；源即使直接 postMessage 也不会进入控制面。
    worker.on('message', message => this.acceptControlChannel(state, message));
    worker.on('error', error => {
      const event = {
        phase: 'worker',
        error: serializeError(error),
      };
      if (state.phase === 'starting') {
        this.failAndStop(state, { ...event, type: 'sourceFailed' });
      } else if (state.phase === 'ready') {
        this.failAndStop(state, { ...event, type: 'sourceRuntimeFailed' });
      } else if (state.phase === 'stopping') {
        this.emitFor(state, { ...event, type: 'sourceStopFailed' });
      }
    });
    worker.once('exit', exitCode => {
      this.finish(state, exitCode);
    });

    return {
      sourceID: state.sourceID,
      runID: state.runID,
      generation: state.generation,
    };
  }

  async stopForReset(sourceID, timeoutMs, canProceed = () => true) {
    if (typeof sourceID !== 'string' || !sourceID) {
      throw new TypeError('sourceID must be a non-empty string');
    }
    const active = this.active;
    if (active && (!this.isActive(active) || active.sourceID !== sourceID)) {
      throw new Error('another source worker is active');
    }
    // 旧 Worker 可能仍持有任意源目录的文件，必须等待实际退出。
    const waiting = Array.from(this.retiring);
    if (active) waiting.push(active);
    // 排队检查后线程可能被挂起；真正发出停源前再确认请求仍有效。
    if (!canProceed()) throw new Error('source reset request timed out or ended');
    await this.withTimeout(
      Promise.all([active && this.stop(active), ...waiting.map(state => state.exitPromise)]),
      Math.max(1, Math.min(timeoutMs, this.defaultResetTimeoutMs)),
      'source reset timed out waiting for worker exit'
    );
  }

  async stop(command, options = {}) {
    validateRunIdentity(command);
    if (!this.identity.beginStop(command)) {
      this.emitTrusted(command, { type: 'sourceExited', exitCode: 0, wasRunning: false });
      return;
    }

    const state = this.active;
    if (!state || !this.isActive(state)) {
      throw new Error('source worker state is inconsistent');
    }
    if (state.stopPromise) {
      return state.stopPromise;
    }
    state.stopping = true;
    state.phase = 'stopping';
    this.rejectPendingProbes(state, new Error('source worker is stopping'));
    state.stopPromise = this.performStop(state, options);
    return state.stopPromise;
  }

  probe(command, options = {}) {
    validateRunIdentity(command);
    if (typeof command.requestId !== 'string' ||
        command.requestId.length === 0 || command.requestId.length > 128) {
      return Promise.reject(new TypeError('requestId must be a non-empty bounded string'));
    }
    const state = this.active;
    if (!state || !this.isActive(state)) {
      return Promise.reject(new Error('no active source worker'));
    }
    if (state.sourceID !== command.sourceID || state.runID !== command.runID ||
        state.generation !== command.generation) {
      return Promise.reject(new Error('source worker identity does not match'));
    }
    if (state.phase !== 'ready' || state.stopping) {
      return Promise.reject(new Error(`source worker is not ready: ${state.phase}`));
    }
    if (!state.controlPort) {
      return Promise.reject(new Error('source worker control channel is unavailable'));
    }
    if (state.pendingProbes.has(command.requestId)) {
      return Promise.reject(new Error('duplicate source probe requestId'));
    }

    try {
      options.onHostAck?.();
    } catch (error) {
      this.reportHostError(error);
    }

    return new Promise((resolve, reject) => {
      const timeout = setTimeout(() => {
        const pending = state.pendingProbes.get(command.requestId);
        if (!pending) return;
        state.pendingProbes.delete(command.requestId);
        pending.reject(new Error('source worker probe timed out'));
      }, Math.max(1, this.defaultProbeTimeoutMs));
      if (typeof timeout.unref === 'function') timeout.unref();
      state.pendingProbes.set(command.requestId, { resolve, reject, timeout });
      try {
        state.controlPort.postMessage({
          type: 'sourceProbe',
          requestId: command.requestId,
        });
      } catch (error) {
        state.pendingProbes.delete(command.requestId);
        clearTimeout(timeout);
        reject(error);
      }
    });
  }

  cancelProbe(command) {
    const state = this.active;
    if (!state || !this.isActive(state) ||
        state.sourceID !== command.sourceID || state.runID !== command.runID ||
        state.generation !== command.generation) {
      return false;
    }
    const pending = state.pendingProbes.get(command.requestId);
    if (!pending) return false;
    state.pendingProbes.delete(command.requestId);
    clearTimeout(pending.timeout);
    const error = new Error('source worker probe cancelled');
    error.code = 'SOURCE_PROBE_CANCELLED';
    pending.reject(error);
    return true;
  }

  updateNativeServerPort(port) {
    if (!Number.isSafeInteger(port) || port <= 0 || port > 65535) {
      throw new TypeError('nativeServerPort must be a valid TCP port');
    }
    const state = this.active;
    if (!state || !this.isActive(state) || state.phase === 'stopping') {
      return false;
    }
    state.nativeServerPort = port;
    if (state.controlPort) {
      state.controlPort.postMessage({ type: 'nativeServerPort', port });
    }
    return true;
  }

  async performStop(state, options) {
    const graceMs = options.graceMs === undefined ? this.defaultStopGraceMs : options.graceMs;
    const terminateTimeoutMs = options.terminateTimeoutMs === undefined
      ? this.defaultTerminateTimeoutMs
      : options.terminateTimeoutMs;
    try {
      if (state.controlPort) {
        state.controlPort.postMessage({ type: 'stop' });
      }
    } catch (error) {
      this.emitFor(state, {
        type: 'sourceStopFailed',
        phase: 'postMessage',
        error: serializeError(error),
      });
    }
    await Promise.race([
      state.stopAcknowledgedPromise,
      this.delay(Math.max(0, graceMs)),
    ]);

    if (state.finished) {
      return;
    }
    Promise.resolve()
      .then(() => state.worker.terminate())
      .catch(error => {
        this.emitTrusted(state, {
          type: 'sourceStopFailed',
          phase: 'terminate',
          error: serializeError(error),
        });
      });

    // terminate() 在 nodejs-mobile 上可能很久才真正触发 exit。切源只需要旧运行实例
    // 立即退出控制面，不能让新源继续等待线程回收；实际退出在后台观察并记录。
    this.retire(state);
    void this.monitorRetirement(state, terminateTimeoutMs);
  }

  async monitorRetirement(state, terminateTimeoutMs) {
    try {
      await this.withTimeout(
        state.exitPromise,
        Math.max(1, terminateTimeoutMs),
        'source worker did not exit after terminate'
      );
    } catch (error) {
      if (state.finished) {
        return;
      }
      this.emitTrusted(state, {
        type: 'sourceStopFailed',
        phase: 'terminateTimeout',
        error: serializeError(error),
      });
      this.reportHostError(error);
    }
  }

  acceptControlChannel(state, message) {
    if (!this.isActive(state) || state.controlPort || !message ||
        message.type !== CONTROL_CHANNEL_MESSAGE || !(message.port instanceof MessagePort)) {
      return;
    }
    const controlPort = message.port;
    state.controlPort = controlPort;
    controlPort.on('message', event => this.handleControlMessage(state, event));
    controlPort.on('messageerror', error => {
      this.failAndStop(state, {
        type: 'sourceFailed',
        phase: 'protocol',
        error: error ? serializeError(error) : 'invalid source worker control message',
      });
    });
    controlPort.start?.();
    if (state.phase === 'stopping') {
      controlPort.postMessage({ type: 'stop' });
      return;
    }
    controlPort.postMessage({
      type: 'initialize',
      sourcePath: state.sourcePath,
      sourceCompatibilityPath: state.sourceCompatibilityPath,
      nativeServerPort: state.nativeServerPort,
      moduleSearchPaths: state.moduleSearchPaths,
    });
  }

  handleControlMessage(state, message) {
    if (!this.isActive(state) || !message || typeof message !== 'object' ||
        !allowedWorkerEventTypes.has(message.type)) {
      return;
    }
    if (message.type === 'sourceReady' &&
        (!Number.isSafeInteger(message.port) || message.port <= 0 || message.port > 65535)) {
      this.handleWorkerEvent(state, {
        type: 'sourceFailed',
        phase: 'protocol',
        error: 'source worker returned an invalid listening port',
      });
      return;
    }
    this.handleWorkerEvent(state, message);
  }

  handleWorkerEvent(state, message) {
    switch (message.type) {
      case 'sourceProbePong': {
        if (state.phase !== 'ready' || state.stopping ||
            typeof message.requestId !== 'string') {
          break;
        }
        const pending = state.pendingProbes.get(message.requestId);
        if (!pending) break;
        state.pendingProbes.delete(message.requestId);
        clearTimeout(pending.timeout);
        if (message.serverListening === true) {
          pending.resolve();
        } else {
          const detail = typeof message.probeError === 'string'
            ? message.probeError.slice(0, 64) : '';
          pending.reject(new Error(`source worker business server is not listening${detail ? `: ${detail}` : ''}`));
        }
        break;
      }
      case 'sourceLoading':
        if (state.phase === 'starting') {
          this.emitFor(state, message);
        }
        break;
      case 'sourceServerListening':
        if (state.phase === 'starting' || state.phase === 'ready') {
          this.emitFor(state, message);
        }
        break;
      case 'sourceReady':
        if (state.phase === 'starting') {
          this.clearStartupTimer(state);
          state.phase = 'ready';
          this.emitFor(state, message);
        }
        break;
      case 'sourceFailed':
        if (state.phase === 'starting') {
          this.failAndStop(state, message);
        } else if (state.phase === 'ready') {
          this.failAndStop(state, { ...message, type: 'sourceRuntimeFailed' });
        }
        break;
      case 'sourceStopComplete':
        if (state.phase === 'stopping') {
          state.stopAcknowledged = true;
          state.resolveStopAcknowledged();
          this.emitFor(state, message);
        }
        break;
      case 'sourceStopFailed':
        if (state.phase === 'stopping') {
          this.emitFor(state, message);
        }
        break;
      default:
        break;
    }
  }

  failAndStop(state, event) {
    if (!this.isActive(state) || state.phase === 'stopping' || state.phase === 'failed') {
      return;
    }
    this.clearStartupTimer(state);
    state.phase = 'failed';
    this.rejectPendingProbes(state, new Error('source worker failed'));
    this.emitFor(state, event);
    void this.stop(state, { graceMs: 0 }).catch(error => this.reportHostError(error));
  }

  clearStartupTimer(state) {
    if (state.startupTimer) {
      clearTimeout(state.startupTimer);
      state.startupTimer = null;
    }
  }

  isActive(state) {
    return this.active === state && !state.finished && this.identity.matches(state);
  }

  retire(state) {
    if (!this.isActive(state)) {
      return false;
    }
    this.clearStartupTimer(state);
    this.rejectPendingProbes(state, new Error('source worker retired'));
    if (!this.identity.finish(state)) {
      return false;
    }
    this.active = null;
    this.retiring.add(state);
    return true;
  }

  emitFor(state, event) {
    if (!this.isActive(state)) {
      return;
    }
    this.emitTrusted(state, event);
  }

  emitTrusted(identity, event) {
    try {
      this.onEvent({
        ...event,
        sourceID: identity.sourceID,
        runID: identity.runID,
        generation: identity.generation,
      });
    } catch (error) {
      this.reportHostError(error);
    }
  }

  finish(state, exitCode) {
    if (state.finished) {
      return;
    }
    state.finished = true;
    this.clearStartupTimer(state);
    this.rejectPendingProbes(state, new Error('source worker exited'));
    const wasActive = this.active === state && this.identity.finish(state);
    const wasRetiring = this.retiring.delete(state);
    if (wasActive) {
      this.active = null;
    }
    state.resolveStopAcknowledged();
    state.resolveExit(exitCode);
    state.controlPort?.close();
    state.controlPort = null;
    if (wasActive || wasRetiring) {
      this.emitTrusted(state, {
        type: 'sourceExited',
        exitCode,
        stopping: state.stopping,
        gracefulStopAcknowledged: state.stopAcknowledged,
      });
    }
  }

  delay(milliseconds) {
    return new Promise(resolve => setTimeout(resolve, milliseconds));
  }

  rejectPendingProbes(state, error) {
    const pendingProbes = Array.from(state.pendingProbes.values());
    state.pendingProbes.clear();
    for (const pending of pendingProbes) {
      clearTimeout(pending.timeout);
      pending.reject(error);
    }
  }

  withTimeout(promise, milliseconds, message) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(message)), milliseconds);
      promise.then(
        value => {
          clearTimeout(timer);
          resolve(value);
        },
        error => {
          clearTimeout(timer);
          reject(error);
        }
      );
    });
  }

  reportHostError(error) {
    try {
      this.onHostError(error);
    } catch (_) {
      // 外部诊断回调不能反向破坏 Host 生命周期状态。
    }
  }
}

module.exports = { SourceWorkerHost };
