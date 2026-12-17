import assert from 'node:assert/strict';
import test from 'node:test';
import {hasChangedRunModel, resolveThreadProfileId} from '../src/threadModel.ts';

const profiles = [
  {id: 'a', model: 'model-a', enabled: true},
  {id: 'b', model: 'model-b', agentosModelId: 'remote-b', enabled: true},
  {id: 'disabled', model: 'old-model', enabled: false},
];
test('each chat keeps its selection when another chat changes the default', () => {
  assert.equal(resolveThreadProfileId(profiles, 'b', 'a'), 'a');
  assert.equal(resolveThreadProfileId(profiles, 'a', 'b'), 'b');
  assert.equal(resolveThreadProfileId(profiles, 'b'), 'b');
});
test('legacy chats restore their saved execution model and ModelKit selections resolve to profiles', () => {
  assert.equal(resolveThreadProfileId(profiles, 'a', undefined, 'model-b'), 'b');
  assert.equal(resolveThreadProfileId(profiles, 'a', 'modelkit:remote-b'), 'b');
  assert.equal(resolveThreadProfileId(profiles, 'b', 'a', 'model-b'), 'a');
});
test('missing and disabled models stay unavailable instead of changing models', () => {
  assert.equal(resolveThreadProfileId(profiles, 'a', 'missing'), '');
  assert.equal(resolveThreadProfileId(profiles, 'a', 'disabled'), '');
  assert.equal(resolveThreadProfileId(profiles, 'a', undefined, 'unavailable-model'), '');
});

test('a different selected model requires a new run; the original model can resume', () => {
  assert.equal(hasChangedRunModel('deepseek-web', 'doubao-web'), true);
  assert.equal(hasChangedRunModel('deepseek-web', 'deepseek-web'), false);
  assert.equal(hasChangedRunModel('', 'doubao-web'), false);
  assert.equal(hasChangedRunModel('deepseek-web', null), false);
});
