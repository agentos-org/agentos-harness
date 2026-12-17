import assert from 'node:assert/strict';
import test from 'node:test';
import { mentionedSkillIds, skillSelectionForInput, removeSkillMention } from '../src/skills.ts';
import { applyRunTimelineEvent, createRunTimeline } from '../src/runTimeline.ts';

test('explicit skill references preserve dotted IDs, deduplicate and ignore prices or inline code', () => {
  assert.deepEqual(mentionedSkillIds('Use $research.web then $report-writer and $research.web. Cost $25; foo$bar'), ['research.web', 'report-writer']);
  assert.deepEqual(mentionedSkillIds('请用$research.web 写报告'), ['research.web']);
  assert.equal(removeSkillMention('$research $research.web $research.', 'research'), '$research.web .');
  assert.deepEqual(skillSelectionForInput('$research.web 写报告').required, [{skillId: 'research.web'}]);
});
test('activation display survives replay and adds dynamically loaded skills', () => {
  let run = createRunTimeline({id: 'timeline', threadId: 'thread', promptMessageId: 'message', prompt: 'research', startedAt: '2026-11-07T00:00:00Z'});
  const activation = (sequence, ids) => ({eventId: `e${sequence}`, threadId: 'thread', runId: 'run', sequence, timestamp: '2026-11-07T00:00:01Z', type: 'skill.activated', lifecycle: 'completed', data: {records: ids.map(skillId => ({skillId, version: '1.0.0'}))}});
  run = applyRunTimelineEvent(run, activation(1, ['research']));
  run = applyRunTimelineEvent(run, activation(2, ['research', 'writing']));
  run = applyRunTimelineEvent(run, activation(2, ['research', 'writing']));
  assert.deepEqual(run.activeSkills.map(skill => skill.skillId), ['research', 'writing']);
  const cleared = activation(3, []);
  cleared.data.routing = {reason: 'No workflow needed for this step'};
  run = applyRunTimelineEvent(run, cleared);
  assert.deepEqual(run.activeSkills, []);
  assert.equal(run.skillRoutingReason, 'No workflow needed for this step');
});
