const fs = require('fs');
const path = require('path');
const {guardWriteArgs} = require('./node-output-guard');

const DEFAULT_MAX_FILE_BYTES = 5 * 1024 * 1024;
const MAX_BUFFERED_BYTES = 2 * 1024 * 1024;
const STREAM_HIGH_WATER_MARK = 256 * 1024;
const ROLLING_SEGMENT_COUNT = 5;
const BRIDGE_LOG_PREFIX = Buffer.from('Message from Native:');

class NodeLogCapture {
  constructor() {
    this.initialized = false;
    this.active = false;
    this.enabledRequested = false;
    this.directory = '';
    this.maxFileBytes = DEFAULT_MAX_FILE_BYTES;
    this.segmentMaxBytes = Math.floor(DEFAULT_MAX_FILE_BYTES / ROLLING_SEGMENT_COUNT);
    this.state = null;
    this.pendingSegments = [];
    this.sequence = 0;
    this.tees = [];
    this.suppressionDepth = 0;
    this.rotating = false;
    this.rotationBuffers = [];
    this.rotationBufferedBytes = 0;
    this.rotationDroppedBytes = 0;
    this.controlQueue = Promise.resolve();
  }

  setEnabled(enabled, options = {}) {
    this.enabledRequested = enabled;
    if (!enabled) {
      // 先同步退出 stdout/stderr 热路径，文件刷新继续在控制队列异步完成。
      this.active = false;
      this.uninstallTees();
    }
    return this.enqueueControl(() => this.setEnabledInternal(enabled, options));
  }

  getSizeBytes() {
    return this.enqueueControl(async () => {
      const paths = [...this.pendingSegments];
      if (this.state) {
        paths.push(this.state.filePath);
      }
      let total = 0;
      for (const filePath of new Set(paths)) {
        try {
          total += (await fs.promises.stat(filePath)).size;
        } catch (_) {
          // 文件在查询期间被系统清理时按 0 处理。
        }
      }
      return total;
    });
  }

  createExportSnapshot() {
    return this.enqueueControl(() => this.createExportSnapshotInternal());
  }

  withoutCapture(operation) {
    this.suppressionDepth += 1;
    try {
      return operation();
    } finally {
      this.suppressionDepth -= 1;
    }
  }

  enqueueControl(operation) {
    const task = this.controlQueue.then(operation, operation);
    this.controlQueue = task.catch(() => {});
    return task;
  }

  async setEnabledInternal(enabled, options) {
    if (!enabled) {
      this.active = false;
      this.uninstallTees();
      if (this.state?.stream) {
        const stream = this.state.stream;
        this.state.stream = null;
        try {
          await this.closeStream(stream);
        } catch (_) {
          // 关闭失败也必须保持采集关闭；closeStream 会销毁流并释放资源。
        }
      }
      return;
    }

    if (this.active && this.state?.stream && !this.state.failed) {
      return;
    }

    await this.initializeIfNeeded(options);
    const reusablePath = this.state ? this.state.filePath : null;
    const nextState = await this.createOpenedState(reusablePath);

    try {
      // 打开文件期间可能已经收到关闭请求，不能短暂恢复采集或遗留 FD。
      if (!this.enabledRequested) {
        await this.closeStream(nextState.stream);
        nextState.stream = null;
        this.state = nextState;
        return;
      }
      this.state = nextState;
      this.installTee(process.stdout);
      this.installTee(process.stderr);
      this.active = true;
    } catch (error) {
      this.active = false;
      this.uninstallTees();
      const stream = nextState.stream;
      nextState.stream = null;
      try {
        await this.closeStream(stream);
      } catch (_) {}
      throw error;
    }
  }

  async initializeIfNeeded(options) {
    if (this.initialized) {
      return;
    }

    const directory = options.directory || process.env.NODE_LOG_DIR;
    if (!directory) {
      throw new Error('NodeJS 日志目录不可用');
    }
    const configuredMaxBytes = Number(options.maxFileBytes ?? process.env.NODE_LOG_MAX_BYTES);
    this.maxFileBytes = Number.isSafeInteger(configuredMaxBytes) && configuredMaxBytes > 0
      ? configuredMaxBytes
      : DEFAULT_MAX_FILE_BYTES;
    this.segmentMaxBytes = Math.max(1, Math.floor(this.maxFileBytes / ROLLING_SEGMENT_COUNT));

    await fs.promises.mkdir(directory, {recursive: true});
    this.directory = directory;
    await this.removeStaleLogs();
    this.initialized = true;
  }

  installTee(output) {
    if (this.tees.some(tee => tee.output === output)) {
      return;
    }
    const originalWrite = output.write;
    const capture = this.capture.bind(this);
    const wrappedWrite = function (...args) {
      // 采集器可能在宿主保护层之后动态启用，因此这里再次执行幂等的大小检查，
      // 确保原输出与落盘路径都不会接触完整的巨型单条日志。
      const safeArgs = guardWriteArgs(args);
      // 原输出优先，并完整保留 write 的返回值、回调及异常行为。
      const result = Reflect.apply(originalWrite, output, safeArgs);
      try {
        capture(safeArgs[0], safeArgs[1]);
      } catch (_) {
        // 捕获失败不得改变 console/stdout/stderr 的旧行为。
      }
      return result;
    };
    output.write = wrappedWrite;
    this.tees.push({output, originalWrite, wrappedWrite});
  }

  uninstallTees() {
    for (const tee of this.tees) {
      // 仅恢复自己安装的包装，避免覆盖其他模块后续替换的 write。
      if (tee.output.write === tee.wrappedWrite) {
        tee.output.write = tee.originalWrite;
      }
    }
    this.tees = [];
  }

  capture(chunk, encoding) {
    if (this.suppressionDepth > 0 || !this.active || chunk == null) {
      return;
    }

    const buffer = this.toBuffer(chunk, encoding);
    if (buffer.length === 0 || this.isBridgeLog(buffer)) {
      return;
    }

    if (this.rotating) {
      this.bufferDuringRotation(buffer);
      return;
    }

    const state = this.state;
    if (!state?.stream || state.failed) {
      return;
    }

    if (state.acceptedBytes + buffer.length > state.maxFileBytes) {
      const remainingBytes = Math.max(0, state.maxFileBytes - state.acceptedBytes);
      if (remainingBytes > 0) {
        const firstPart = buffer.subarray(0, remainingBytes);
        state.acceptedBytes += firstPart.length;
        state.stream.write(firstPart);
      }
      this.startRotation(state, buffer.subarray(remainingBytes));
      return;
    }

    if (state.stream.writableLength + buffer.length > MAX_BUFFERED_BYTES) {
      state.droppedBytes += buffer.length;
      this.scheduleDropNotice(state);
      return;
    }

    state.acceptedBytes += buffer.length;
    state.stream.write(buffer);
  }

  isBridgeLog(buffer) {
    return buffer.length >= BRIDGE_LOG_PREFIX.length
      && buffer.compare(BRIDGE_LOG_PREFIX, 0, BRIDGE_LOG_PREFIX.length, 0, BRIDGE_LOG_PREFIX.length) === 0;
  }

  bufferDuringRotation(buffer) {
    const availableBytes = Math.max(0, MAX_BUFFERED_BYTES - this.rotationBufferedBytes);
    if (availableBytes === 0) {
      this.rotationDroppedBytes += buffer.length;
      return;
    }
    const accepted = Math.min(availableBytes, buffer.length);
    if (accepted > 0) {
      this.rotationBuffers.push(Buffer.from(buffer.subarray(0, accepted)));
      this.rotationBufferedBytes += accepted;
    }
    if (accepted < buffer.length) {
      this.rotationDroppedBytes += buffer.length - accepted;
    }
  }

  startRotation(state, remainder) {
    if (this.rotating) {
      this.bufferDuringRotation(remainder);
      return;
    }
    this.rotating = true;
    this.bufferDuringRotation(remainder);

    void this.enqueueControl(() => this.performRotations(state));
  }

  async performRotations(fullState) {
    let currentState = fullState;
    let bufferedChunks = [];
    let bufferedIndex = 0;
    let bufferedOffset = 0;

    try {
      while (true) {
        if (bufferedIndex >= bufferedChunks.length) {
          const droppedBytes = this.rotationDroppedBytes;
          bufferedChunks = this.rotationBuffers;
          this.rotationBuffers = [];
          this.rotationBufferedBytes = 0;
          this.rotationDroppedBytes = 0;
          bufferedIndex = 0;
          bufferedOffset = 0;
          if (droppedBytes > 0) {
            bufferedChunks.unshift(Buffer.from(
              `[NodeJS logger] Rolling buffer overflow; dropped ${droppedBytes} bytes.\n`,
            ));
          }
        }

        const hasBufferedData = bufferedIndex < bufferedChunks.length;
        if (currentState
          && currentState.acceptedBytes >= currentState.maxFileBytes
          && hasBufferedData) {
          if (currentState.stream) {
            const stream = currentState.stream;
            this.flushDropNotice(currentState);
            currentState.stream = null;
            await this.closeStream(stream);
          }
          this.pendingSegments.push(currentState.filePath);
          if (this.state === currentState) {
            this.state = null;
          }
          currentState = null;
          await this.trimPendingSegments();
        }

        if (!hasBufferedData) {
          if (!this.enabledRequested && currentState?.stream) {
            const stream = currentState.stream;
            currentState.stream = null;
            await this.closeStream(stream);
          }
          // 检查与退出在同一 JS 任务内完成；之后的新日志会直接写当前分段。
          this.rotating = false;
          return;
        }

        // 即使此时收到关闭请求，也先把关闭前已进入有界缓冲的数据落盘。
        if (!currentState) {
          currentState = await this.createOpenedState();
          this.state = currentState;
        }

        const chunk = bufferedChunks[bufferedIndex];
        const availableBytes = currentState.maxFileBytes - currentState.acceptedBytes;
        if (availableBytes <= 0) {
          continue;
        }
        const writeLength = Math.min(availableBytes, chunk.length - bufferedOffset);
        if (writeLength > 0) {
          const part = chunk.subarray(bufferedOffset, bufferedOffset + writeLength);
          currentState.acceptedBytes += part.length;
          currentState.stream.write(part);
          bufferedOffset += writeLength;
        }
        if (bufferedOffset >= chunk.length) {
          bufferedIndex += 1;
          bufferedOffset = 0;
        }
      }
    } catch (_) {
      this.clearRotationBuffer();
      this.rotating = false;
      this.active = false;
      this.enabledRequested = false;
      this.uninstallTees();
    }
  }

  clearRotationBuffer() {
    this.rotationBuffers = [];
    this.rotationBufferedBytes = 0;
    this.rotationDroppedBytes = 0;
  }

  async trimPendingSegments(reservedCurrentBytes = this.segmentMaxBytes) {
    const allowedBytes = Math.max(0, this.maxFileBytes - reservedCurrentBytes);
    while (this.pendingSegments.length > 0) {
      let totalBytes = 0;
      const existing = [];
      for (const filePath of this.pendingSegments) {
        try {
          totalBytes += (await fs.promises.stat(filePath)).size;
          existing.push(filePath);
        } catch (_) {
          // 已不存在的旧分段直接从索引移除。
        }
      }
      this.pendingSegments = existing;
      if (totalBytes <= allowedBytes) {
        return;
      }
      const oldestPath = this.pendingSegments[0];
      try {
        await fs.promises.unlink(oldestPath);
        this.pendingSegments.shift();
      } catch (error) {
        throw new Error(`无法清理旧日志分段：${error?.message || String(error)}`);
      }
    }
  }

  toBuffer(chunk, encoding) {
    if (Buffer.isBuffer(chunk)) {
      return chunk;
    }
    if (ArrayBuffer.isView(chunk)) {
      return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    }
    return Buffer.from(String(chunk), typeof encoding === 'string' ? encoding : 'utf8');
  }

  scheduleDropNotice(state) {
    if (state.drainListenerInstalled || state.failed || !state.stream) {
      return;
    }
    state.drainListenerInstalled = true;
    state.stream.once('drain', () => {
      state.drainListenerInstalled = false;
      this.flushDropNotice(state);
    });
  }

  flushDropNotice(state) {
    if (state.droppedBytes === 0 || state.failed || !state.stream) {
      return;
    }
    const droppedBytes = state.droppedBytes;
    state.droppedBytes = 0;
    this.writeNotice(
      state,
      `[NodeJS logger] 日志产生速度超过磁盘写入能力，已丢弃 ${droppedBytes} bytes。\n`,
    );
  }

  writeNotice(state, message) {
    if (state.failed || !state.stream) {
      return;
    }
    const buffer = Buffer.from(message);
    this.capture(buffer);
  }

  async createOpenedState(existingPath = null) {
    const filePath = existingPath || path.join(this.directory, this.makeFileName('current'));
    const stream = fs.createWriteStream(filePath, {
      flags: 'a',
      highWaterMark: STREAM_HIGH_WATER_MARK,
    });
    const state = {
      filePath,
      stream,
      maxFileBytes: this.segmentMaxBytes,
      acceptedBytes: 0,
      droppedBytes: 0,
      drainListenerInstalled: false,
      failed: false,
    };

    stream.on('error', () => {
      state.failed = true;
      if (this.state === state) {
        this.active = false;
        this.uninstallTees();
      }
    });

    try {
      await new Promise((resolve, reject) => {
        stream.once('open', resolve);
        stream.once('error', reject);
      });
      state.acceptedBytes = (await fs.promises.stat(filePath)).size;
      return state;
    } catch (error) {
      stream.destroy();
      throw new Error(`NodeJS 日志文件打开失败：${error?.message || String(error)}`);
    }
  }

  makeFileName(kind) {
    this.sequence += 1;
    return `nodejs-${kind}-${Date.now()}-${this.sequence}.log`;
  }

  async removeStaleLogs() {
    const names = await fs.promises.readdir(this.directory);
    await Promise.allSettled(names.map(name => {
      if (!name.startsWith('nodejs-') || (!name.endsWith('.log') && !name.endsWith('.tmp'))) {
        return Promise.resolve();
      }
      return fs.promises.unlink(path.join(this.directory, name));
    }));
  }

  async createExportSnapshotInternal() {
    if (!this.state && this.pendingSegments.length === 0) {
      throw new Error('没有可导出的引擎日志，请先打开日志开关');
    }

    const sourcePaths = [...this.pendingSegments];
    const oldState = this.state;
    let replacementState = null;

    if (oldState) {
      if (this.active) {
        // 新文件必须先成功打开，再切换状态，失败时旧采集流保持不变。
        replacementState = await this.createOpenedState();
        this.state = replacementState;
      } else {
        this.state = null;
      }
      sourcePaths.push(oldState.filePath);

      if (oldState.stream) {
        const stream = oldState.stream;
        this.flushDropNotice(oldState);
        oldState.stream = null;
        try {
          await this.closeStream(stream);
        } catch (error) {
          await this.restoreExportSources(sourcePaths);
          throw error;
        }
      }
    }

    const uniqueSources = [...new Set(sourcePaths)];
    try {
      const exportPath = await this.materializeExport(uniqueSources);
      this.pendingSegments = [];
      return exportPath;
    } catch (error) {
      await this.restoreExportSources(uniqueSources);
      throw error;
    }
  }

  async restoreExportSources(sourcePaths) {
    this.pendingSegments = [...new Set(sourcePaths)];
    // 继续采集时为当前段预留空间；关闭状态则完整保留不超过总上限的旧日志。
    const reservedCurrentBytes = this.active && this.state?.stream
      ? this.segmentMaxBytes
      : 0;
    try {
      await this.trimPendingSegments(reservedCurrentBytes);
    } catch (trimError) {
      this.active = false;
      this.enabledRequested = false;
      this.uninstallTees();
      if (this.state?.stream) {
        const stream = this.state.stream;
        this.state.stream = null;
        try {
          await this.closeStream(stream);
        } catch (_) {}
      }
      throw new Error(`导出失败且无法维持日志上限：${trimError?.message || String(trimError)}`);
    }
  }

  async materializeExport(sourcePaths) {
    const exportPath = path.join(this.directory, this.makeFileName('export'));
    if (sourcePaths.length === 1) {
      await fs.promises.rename(sourcePaths[0], exportPath);
      return exportPath;
    }

    const tempPath = `${exportPath}.tmp`;
    let handle;
    try {
      handle = await fs.promises.open(tempPath, 'wx');
      for (const sourcePath of sourcePaths) {
        const input = fs.createReadStream(sourcePath);
        for await (const chunk of input) {
          await handle.write(chunk);
        }
      }
      await handle.close();
      handle = null;
      await fs.promises.rename(tempPath, exportPath);
      await Promise.allSettled(sourcePaths.map(sourcePath => fs.promises.unlink(sourcePath)));
      return exportPath;
    } catch (error) {
      try {
        await handle?.close();
      } catch (_) {}
      try {
        await fs.promises.unlink(tempPath);
      } catch (_) {}
      throw error;
    }
  }

  closeStream(stream) {
    if (!stream || stream.closed || stream.destroyed) {
      return Promise.resolve();
    }
    return new Promise((resolve, reject) => {
      let settled = false;
      const finish = error => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimeout(timeout);
        stream.removeListener('close', onClose);
        stream.removeListener('error', onError);
        error ? reject(error) : resolve();
      };
      const onClose = () => finish();
      const onError = error => finish(error);
      const timeout = setTimeout(() => {
        stream.destroy();
        finish(new Error('日志文件刷新超时'));
      }, 3000);
      timeout.unref?.();
      stream.once('close', onClose);
      stream.once('error', onError);
      try {
        stream.end();
      } catch (error) {
        stream.destroy();
        finish(error);
      }
    });
  }
}

module.exports = new NodeLogCapture();
