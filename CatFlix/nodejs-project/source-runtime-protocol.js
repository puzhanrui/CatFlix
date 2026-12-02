'use strict';

function assertNonEmptyString(value, name) {
  if (typeof value !== 'string' || value.length === 0) {
    throw new TypeError(`${name} must be a non-empty string`);
  }
}

function validateRunIdentity(value) {
  if (!value || typeof value !== 'object') {
    throw new TypeError('run identity must be an object');
  }
  assertNonEmptyString(value.sourceID, 'sourceID');
  assertNonEmptyString(value.runID, 'runID');
  if (!Number.isSafeInteger(value.generation) || value.generation <= 0) {
    throw new TypeError('generation must be a positive safe integer');
  }
}

function validateStartCommand(command) {
  validateRunIdentity(command);
  assertNonEmptyString(command.workerEntryPath, 'workerEntryPath');
  assertNonEmptyString(command.sourcePath, 'sourcePath');
  assertNonEmptyString(command.sourceHome, 'sourceHome');
  assertNonEmptyString(command.sourceCompatibilityPath, 'sourceCompatibilityPath');
  if (!Number.isSafeInteger(command.nativeServerPort) ||
      command.nativeServerPort <= 0 ||
      command.nativeServerPort > 65535) {
    throw new TypeError('nativeServerPort must be a valid TCP port');
  }
  if (!Array.isArray(command.moduleSearchPaths) || command.moduleSearchPaths.length === 0) {
    throw new TypeError('moduleSearchPaths must be a non-empty array');
  }
  for (const moduleSearchPath of command.moduleSearchPaths) {
    assertNonEmptyString(moduleSearchPath, 'moduleSearchPaths entry');
  }
}

class RunIdentityState {
  constructor() {
    this.latestGeneration = 0;
    this.active = null;
  }

  beginStart(command) {
    validateRunIdentity(command);
    if (this.active) {
      throw new Error('a source run is already active');
    }
    if (command.generation <= this.latestGeneration) {
      throw new Error('stale source start command');
    }
    this.latestGeneration = command.generation;
    this.active = {
      sourceID: command.sourceID,
      runID: command.runID,
      generation: command.generation,
    };
  }

  beginStop(command) {
    validateRunIdentity(command);
    if (!this.active) {
      this.latestGeneration = Math.max(this.latestGeneration, command.generation);
      return false;
    }
    if (!this.matches(command)) {
      throw new Error('stop command does not match the active source run');
    }
    return true;
  }

  matches(value) {
    return Boolean(
      this.active &&
      this.active.sourceID === value.sourceID &&
      this.active.runID === value.runID &&
      this.active.generation === value.generation
    );
  }

  finish(value) {
    if (!this.matches(value)) {
      return false;
    }
    this.active = null;
    return true;
  }
}

module.exports = {
  RunIdentityState,
  validateRunIdentity,
  validateStartCommand,
};
