import assert from 'node:assert/strict';
import test from 'node:test';
import { openExternalUrl } from '../src/shellBridge.ts';

async function withWindow(value, run) {
  const previous = globalThis.window;
  globalThis.window = value;
  try { await run(); } finally { globalThis.window = previous; }
}

test('desktop links invoke the native browser command, including localhost URLs', async () => {
  const calls = [];
  await withWindow({ __TAURI_INTERNALS__: { invoke: async (...args) => calls.push(args) } }, async () => {
    for (const url of ['http://localhost:8000/index.html', 'https://example.com/a?q=1&b=2#part', 'mailto:user@example.com']) {
      await openExternalUrl(url);
      assert.deepEqual(calls.at(-1), ['open_external_url', { url }]);
    }
  });
});

test('unsafe protocols are rejected before invoking native or browser APIs', async () => {
  let calls = 0;
  await withWindow({ __TAURI_INTERNALS__: { invoke: async () => { calls++; } }, open: () => { calls++; } }, async () => {
    for (const url of ['javascript:alert(1)', 'file:///tmp/a', 'data:text/html,test']) {
      await assert.rejects(openExternalUrl(url), /Unsupported external link/);
    }
    assert.equal(calls, 0);
  });
});

test('native failures reach the caller so the menu can offer a retry', async () => {
  await withWindow({ __TAURI_INTERNALS__: { invoke: async () => { throw new Error('launch failed'); } } }, async () => {
    await assert.rejects(openExternalUrl('http://localhost:8000/'), /launch failed/);
  });
});

test('web links use a separate tab without an opener', async () => {
  const calls = [];
  await withWindow({ open: (...args) => calls.push(args) }, async () => {
    await openExternalUrl('https://example.com/');
    assert.deepEqual(calls, [['https://example.com/', '_blank', 'noopener,noreferrer']]);
  });
});
