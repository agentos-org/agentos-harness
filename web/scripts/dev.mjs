import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';

const webDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const hostDir = path.join(webDir, 'server');
const dartCommand = process.env.DART_BIN || 'dart';
const viteCli = path.join(webDir, 'node_modules', 'vite', 'bin', 'vite.js');

const children = new Map();
const finishedChildren = new WeakSet();
let shuttingDown = false;
let exitCode = 0;
let forceExitTimer;

function startChild(name, command, args, cwd) {
  const child = spawn(command, args, {
    cwd,
    env: process.env,
    stdio: 'inherit',
  });
  children.set(name, child);

  child.on('error', (error) => {
    finishedChildren.add(child);
    console.error(`[dev] ${name} failed to start: ${error.message}`);
    if (!shuttingDown) shutdown(1);
    else maybeFinishShutdown();
  });

  child.on('exit', (code, signal) => {
    finishedChildren.add(child);
    if (!shuttingDown) {
      const reason = signal ? `signal ${signal}` : `exit code ${code ?? 1}`;
      console.error(`[dev] ${name} stopped unexpectedly (${reason})`);
      shutdown(code && code !== 0 ? code : 1);
      return;
    }
    maybeFinishShutdown();
  });

  return child;
}

function stopChild(child, signal) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;

  if (process.platform === 'win32') {
    spawn('taskkill', ['/pid', String(child.pid), '/T', '/F'], {
      stdio: 'ignore',
    });
    return;
  }

  try {
    child.kill(signal);
  } catch {
    // The child may have exited between the state check and kill().
  }
}

function maybeFinishShutdown() {
  if (
    shuttingDown &&
    [...children.values()].every(
      (child) =>
        finishedChildren.has(child) ||
        child.exitCode !== null ||
        child.signalCode !== null,
    )
  ) {
    clearTimeout(forceExitTimer);
    process.exit(exitCode);
  }
}

function shutdown(code = 0) {
  if (shuttingDown) return;
  shuttingDown = true;
  exitCode = code;

  for (const child of children.values()) stopChild(child, 'SIGTERM');

  forceExitTimer = setTimeout(() => {
    for (const child of children.values()) stopChild(child, 'SIGKILL');
    process.exit(exitCode || 1);
  }, 5000);
  forceExitTimer.unref();

  maybeFinishShutdown();
}

process.on('SIGINT', () => shutdown(130));
process.on('SIGTERM', () => shutdown(143));

console.log('[dev] starting Dart Harness backend and Vite frontend');
console.log('[dev] press Ctrl+C once to stop both');

startChild(
  'backend',
  dartCommand,
  ['--suppress-analytics', 'run', 'bin/server.dart'],
  hostDir,
);
startChild('frontend', process.execPath, [viteCli, '--host', '127.0.0.1'], webDir);
