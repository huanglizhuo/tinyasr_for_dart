#!/usr/bin/env node
// Browser end-to-end smoke test for the Web (WASM worker) implementation.
// Compiles tool/web_smoke.dart with dart2js and/or dart2wasm, serves real models
// and package wasm assets over HTTP, and drives headless Chrome via CDP.
//
// Usage: node tool/web_smoke.mjs [js|wasm ...]   (default: js wasm)

import { spawn, execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const modes = process.argv.slice(2).length ? process.argv.slice(2) : ['js', 'wasm'];
const dart = process.env.DART || 'dart';
const chromeBin =
  process.env.CHROME_PATH ||
  (fs.existsSync('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
    ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
    : 'google-chrome');

function mime(p) {
  if (p.endsWith('.wasm')) return 'application/wasm';
  if (p.endsWith('.mjs') || p.endsWith('.js')) return 'text/javascript';
  if (p.endsWith('.html')) return 'text/html';
  return 'application/octet-stream';
}

async function runMode(mode) {
  const outDir = path.join(root, 'build/web_smoke', mode);
  fs.rmSync(outDir, { recursive: true, force: true });
  fs.mkdirSync(outDir, { recursive: true });

  if (mode === 'js') {
    execFileSync(dart, ['compile', 'js', 'tool/web_smoke.dart', '-o', path.join(outDir, 'out.js')], {
      cwd: root,
      stdio: 'inherit',
    });
  } else if (mode === 'wasm') {
    execFileSync(dart, ['compile', 'wasm', 'tool/web_smoke.dart', '-o', path.join(outDir, 'out.wasm')], {
      cwd: root,
      stdio: 'inherit',
    });
  } else {
    throw new Error(`unknown mode ${mode}`);
  }

  const modelBuf = fs.readFileSync(path.join(root, '.cache/models/en-ru-uk.tzf'));
  const gzBuf = zlib.gzipSync(modelBuf);
  const gzSha = crypto.createHash('sha256').update(gzBuf).digest('hex');
  const cfg = JSON.stringify({ gzLen: gzBuf.length, gzSha });

  const html =
    mode === 'js'
      ? `<!doctype html><meta charset="utf-8"><script>window.__smokeCfg=${cfg};</script><body>starting</body><script src="/out.js"></script>`
      : `<!doctype html><meta charset="utf-8"><script>window.__smokeCfg=${cfg};</script><body>starting</body><script type="module">
import { compileStreaming } from '/out.mjs';
try {
  const app = await compileStreaming(fetch('/out.wasm'));
  const inst = await app.instantiate();
  inst.invokeMain();
} catch (e) {
  document.body.textContent = 'FAIL boot: ' + (e && e.stack || e);
}
</script>`;

  const staticFiles = {
    '/out.js': path.join(outDir, 'out.js'),
    '/out.wasm': path.join(outDir, 'out.wasm'),
    '/out.mjs': path.join(outDir, 'out.mjs'),
    '/models/en-ru-uk.tzf': path.join(root, '.cache/models/en-ru-uk.tzf'),
    '/models/silero_vad.onnx': path.join(root, '.cache/models/silero_vad.onnx'),
    '/models/tinylid.bin': path.join(root, '.cache/models/tinylid.bin'),
    '/models/tinypar.tpar': path.join(root, '.cache/models/tinypar.tpar'),
    '/jfk.wav': path.join(root, 'test/fixtures/jfk.wav'),
  };

  const server = http.createServer((req, res) => {
    const urlPath = decodeURIComponent((req.url || '/').split('?')[0]);
    res.setHeader('Access-Control-Allow-Origin', '*');
    if (urlPath === '/' || urlPath === '/index.html') {
      res.setHeader('Content-Type', 'text/html');
      res.end(html);
      return;
    }
    if (urlPath.startsWith('/mirror/')) {
      res.setHeader('Content-Type', 'application/octet-stream');
      const range = req.headers.range;
      if (range) {
        const m = /bytes=(\d+)-/.exec(range);
        const from = m ? Number(m[1]) : 0;
        if (from >= gzBuf.length) {
          res.statusCode = 416;
          res.end();
          return;
        }
        res.statusCode = 206;
        res.setHeader('Content-Range', `bytes ${from}-${gzBuf.length - 1}/${gzBuf.length}`);
        res.end(gzBuf.subarray(from));
      } else {
        res.end(gzBuf);
      }
      return;
    }
    let file = staticFiles[urlPath];
    if (urlPath.startsWith('/assets/packages/tinyasr_for_dart/assets/web/')) {
      file = path.join(root, 'assets/web', path.basename(urlPath));
    }
    if (!file || !fs.existsSync(file)) {
      res.statusCode = 404;
      res.end('not found: ' + urlPath);
      return;
    }
    res.setHeader('Content-Type', mime(file));
    fs.createReadStream(file).pipe(res);
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;
  const pageUrl = `http://127.0.0.1:${port}/`;
  const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tinyasr-chrome-'));
  const chrome = spawn(
    chromeBin,
    [
      '--headless=new',
      '--disable-gpu',
      '--no-sandbox',
      '--remote-debugging-port=0',
      `--user-data-dir=${profileDir}`,
      '--no-first-run',
      '--no-default-browser-check',
      pageUrl,
    ],
    { stdio: 'ignore' },
  );

  let ws;
  const cleanup = async () => {
    try { ws?.close(); } catch {}
    const exited = new Promise((resolve) => chrome.once('exit', resolve));
    chrome.kill('SIGKILL');
    await Promise.race([exited, new Promise((r) => setTimeout(r, 2000))]);
    server.closeAllConnections?.();
    server.close();
    try {
      fs.rmSync(profileDir, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
    } catch {}
  };

  try {
    const devToolsPortFile = path.join(profileDir, 'DevToolsActivePort');
    let debugPort;
    const startDeadline = Date.now() + 20000;
    while (!debugPort && Date.now() < startDeadline) {
      if (fs.existsSync(devToolsPortFile)) {
        debugPort = Number(fs.readFileSync(devToolsPortFile, 'utf8').split('\n')[0]);
      }
      if (!debugPort) await new Promise((r) => setTimeout(r, 100));
    }
    if (!debugPort) throw new Error('Chrome did not expose a debug port');

    let target;
    const targetDeadline = Date.now() + 20000;
    while (!target && Date.now() < targetDeadline) {
      const list = await fetch(`http://127.0.0.1:${debugPort}/json/list`).then((r) => r.json());
      target = list.find((t) => t.type === 'page' && t.url.startsWith(`http://127.0.0.1:${port}`));
      if (!target) await new Promise((r) => setTimeout(r, 100));
    }
    if (!target) throw new Error('Chrome page target not found');

    ws = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => {
      ws.addEventListener('open', resolve, { once: true });
      ws.addEventListener('error', reject, { once: true });
    });

    let seq = 0;
    const pending = new Map();
    const logs = [];
    ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && pending.has(msg.id)) {
        const { resolve, reject } = pending.get(msg.id);
        pending.delete(msg.id);
        msg.error ? reject(new Error(JSON.stringify(msg.error))) : resolve(msg.result);
      } else if (msg.method === 'Runtime.consoleAPICalled') {
        logs.push(msg.params.args.map((a) => a.value ?? a.description).join(' '));
      } else if (msg.method === 'Runtime.exceptionThrown') {
        logs.push(JSON.stringify(msg.params.exceptionDetails));
      }
    });
    const send = (method, params = {}) =>
      new Promise((resolve, reject) => {
        const id = ++seq;
        pending.set(id, { resolve, reject });
        ws.send(JSON.stringify({ id, method, params }));
      });

    await send('Runtime.enable');
    await send('Page.enable');

    const deadline = Date.now() + 180000;
    let text = '';
    const noBootDeadline = Date.now() + 20000;
    while (Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 300));
      const res = await send('Runtime.evaluate', {
        expression: 'document.body && document.body.textContent',
        returnByValue: true,
      });
      text = res?.result?.value || '';
      if (text.startsWith('PASS:') || text.startsWith('FAIL')) break;
      if (text === 'starting' && Date.now() > noBootDeadline) {
        throw new Error('Dart main never started; body still "starting". Logs:\n' + logs.join('\n'));
      }
    }

    if (!text.startsWith('PASS:')) {
      console.error(`[${mode}] FAILED. Body:\n${text}\nBrowser logs:\n${logs.join('\n')}`);
      throw new Error(`${mode} web smoke failed`);
    }
    console.log(`[${mode}] ${text}`);
  } finally {
    await cleanup();
  }
}

for (const mode of modes) {
  await runMode(mode);
}
