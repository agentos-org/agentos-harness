import assert from 'node:assert/strict';
import test from 'node:test';
import { hasComposerContent, resolveComposerAction, resolveComposerIcon } from '../src/composerAction.ts';

test('running and queued runs queue typed or image-only messages', () => {
  for (const status of ['queued', 'running']) {
    for (const [text, images] of [['new direction', 0], ['', 1], ['new direction', 1]]) {
      assert.equal(resolveComposerAction(status, hasComposerContent(text, images)), 'enqueue');
    }
  }
});

test('clearing all text and images restores pause or continue without considering the draft queue', () => {
  assert.equal(resolveComposerAction('running', hasComposerContent('  ', 0)), 'pause');
  assert.equal(resolveComposerAction('queued', false), 'stop');
  assert.equal(resolveComposerAction('paused', hasComposerContent('', 1)), 'send');
  assert.equal(resolveComposerAction('paused', hasComposerContent('', 0)), 'resume');
});

test('finished runs send a new task rather than queueing or resuming', () => {
  for (const status of ['idle', 'completed', 'cancelled', 'failed']) {
    assert.equal(resolveComposerAction(status, true), 'send');
    assert.equal(resolveComposerAction(status, false), 'send');
  }
});


test('the primary square pauses executing runs and resumes paused runs', () => {
  for (const status of ['running', 'waitingForApproval']) {
    assert.equal(resolveComposerAction(status, false), 'pause');
  }
  assert.equal(resolveComposerAction('paused', false), 'resume');
});

test('a queued instruction can be cancelled before its Run exists', () => {
  assert.equal(resolveComposerAction('queued', false), 'stop');
});


test('pending controls show a spinner; only a confirmed pause shows play', () => {
  assert.equal(resolveComposerIcon('pause', 'pause_run'), 'pending');
  assert.equal(resolveComposerIcon('resume', null), 'play');
  assert.equal(resolveComposerIcon('resume', 'resume_run'), 'pending');
  assert.equal(resolveComposerIcon('pause', null), 'square');
  assert.equal(resolveComposerIcon('send', null), 'send');
});

test('draft steering is available while paused and while waiting for approval', async () => {
  const {canSteerDraft} = await import('../src/composerAction.ts');
  for (const status of ['running', 'paused', 'waitingForApproval']) assert.equal(canSteerDraft(status), true);
  for (const status of ['queued', 'completed', 'cancelled', 'failed', 'idle']) assert.equal(canSteerDraft(status), false);
});

test('paused runs send typed and image-only messages immediately', () => {
  for (const [text, images] of [['new direction', 0], ['', 1], ['new direction', 1]]) {
    assert.equal(resolveComposerAction('paused', hasComposerContent(text, images)), 'send');
  }
});
