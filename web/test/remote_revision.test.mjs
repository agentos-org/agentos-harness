import assert from 'node:assert/strict';
import test from 'node:test';
import {
  redactHarnessError,
  remoteExpectedRevision,
} from '../src/remote_revision.ts';

test('remote reload uses the device revision and never invents 0', () => {
  assert.equal(remoteExpectedRevision(0), 0);
  assert.equal(remoteExpectedRevision(4), 4);
  assert.throws(() => remoteExpectedRevision(undefined), /尚未从设备恢复/);
  assert.throws(() => remoteExpectedRevision(1.5), /尚未从设备恢复/);
});

test('remote errors do not display a capability key', () => {
  const key = 'ab'.repeat(32);
  const shown = redactHarnessError(`capability ${key} rejected`);
  assert.equal(shown.includes(key), false);
  assert.match(shown, /\[redacted\]/);
});
