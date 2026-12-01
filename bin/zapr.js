#!/usr/bin/env node
'use strict';

// Starts the zapr binary that ships next to this file.
//
// The package's command is this script and not the binary itself, because Yarn 2 and later run
// every command of a package with Node.

const fs = require('node:fs');
const path = require('node:path');

const binary = path.join(__dirname, 'zapr-darwin');
const args = process.argv.slice(2);

if (process.platform !== 'darwin') {
  console.error('zapr works on macOS only: it reloads apps in the iOS Simulator.');
  process.exit(1);
}
if (!fs.existsSync(binary)) {
  console.error(`zapr: the binary is missing at ${binary}. Install the package again.`);
  process.exit(1);
}

// Where Node can do it, zapr takes this process's place. It then owns the terminal and gets
// every signal itself.
if (typeof process.execve === 'function') {
  try {
    process.execve(binary, [binary, ...args], process.env);
  } catch {
    // Not allowed here (a worker thread, or Node's permission model). Start a child instead.
  }
}

const child = require('node:child_process').spawn(binary, args, { stdio: 'inherit' });

// Ctrl-C in a terminal goes to zapr as well as to this process, so zapr gets that one itself.
// This process must outlive it, to report how zapr ended.
process.on('SIGINT', () => {});
for (const signal of ['SIGTERM', 'SIGHUP']) {
  process.on(signal, () => child.kill(signal));
}

child.on('error', (error) => {
  console.error(`zapr: could not start ${binary}: ${error.message}`);
  process.exit(1);
});
child.on('exit', (code, signal) => {
  if (signal) {
    process.removeAllListeners(signal);
    process.kill(process.pid, signal);
  } else {
    process.exit(code ?? 1);
  }
});
