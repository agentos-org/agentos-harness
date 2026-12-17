import test from 'node:test';
import assert from 'node:assert/strict';
import {ownsRunTimeline, showSteeredRun, timelineForMessage} from '../src/steerPresentation.ts';
import {applyRunTimelineEvent,createRunTimeline,settleRunTimelineFromSummary} from '../src/runTimeline.ts';
test('steered instruction links to the same execution without duplicating the inline process',()=>{
 const messages=[{id:'original',role:'user',runId:'run'},{id:'steer',role:'user',runId:'run',turnId:'turn'}];
 const run={runId:'run',promptMessageId:'original'};
 assert.equal(ownsRunTimeline(messages[0],run,messages),false);
 assert.equal(ownsRunTimeline(messages[1],run,messages),true);
});
test('resume and applied steering make new progress visible after a collapsed pause',()=>{
 for(const type of ['run.resumed','turn.steered']) {
  const paused={...createRunTimeline({id:'r',threadId:'t',promptMessageId:'m',prompt:'p'}),status:'paused',collapsed:true,manuallyControlled:true};
  const live=applyRunTimelineEvent(paused,{type,sequence:1,timestamp:'2026-11-05T04:32:52Z',data:{}});
  assert.equal(live.status,'running');assert.equal(live.collapsed,false);
  assert.equal(showSteeredRun(paused).collapsed,false);
 }
});

const at = (seconds) => new Date(Date.UTC(2026, 10, 5, 0, 0, seconds)).toISOString();
const user = (id, seconds) => ({id, role:'user',runId:'run', content:id, createdAt:at(seconds), steeredAt:at(seconds)});
const item = (id, seconds, extra={}) => ({id,type:'toolCall',status:'success',startedAt:at(seconds),content:id,collapsed:true,manuallyControlled:false,...extra});

test('old activity stays above Steer and is collapsed; new activity follows it once',()=>{
 const messages=[user('original',0),user('steer',10)];
 const run={...createRunTimeline({id:'timeline',threadId:'thread',promptMessageId:'original',prompt:'task',runId:'run'}),items:[item('old',5),item('new',11)]};
 const old=timelineForMessage(messages[0],run,messages);
 const live=timelineForMessage(messages[1],run,messages);
 assert.deepEqual(old.items.map(x=>x.id),['old']);
 assert.equal(old.collapsed,true);
 assert.equal(old.historyMessageId,'original');
 assert.deepEqual(live.items.map(x=>x.id),['new']);
 assert.equal(live.historyMessageId,undefined);
 assert.equal(live.runId,old.runId);
 assert.equal(run.items.length,2);
});

test('multiple Steers retain each section, including late tool results beside their call',()=>{
 const messages=[user('original',0),user('steer1',10),user('steer2',20)];
 const run={...createRunTimeline({id:'timeline',threadId:'thread',promptMessageId:'original',prompt:'task',runId:'run'}),expandedSteerSegments:['original'],items:[item('old',5),item('late-result',15,{type:'toolResult',parentId:'old'}),item('middle',11),item('last',22)]};
 const sections=messages.map(message=>timelineForMessage(message,run,messages));
 assert.deepEqual(sections.map(s=>s.items.map(i=>i.id)),[['old','late-result'],['middle'],['last']]);
 assert.equal(sections[0].collapsed,false);
 assert.equal(sections[1].collapsed,true);
 assert.equal(sections[2].historyMessageId,undefined);
 assert.equal(new Set(sections.flatMap(s=>s.items.map(i=>i.id))).size,run.items.length);
});

test('restored steering uses authoritative command boundaries, not snapshot update time',()=>{
 const messages=[user('original',0),{...user('same instruction',99),steeredAt:undefined,steerCommandId:'cmd'}];
 let run={...createRunTimeline({id:'timeline',threadId:'thread',promptMessageId:'original',prompt:'task',runId:'run'}),items:[item('before',5),item('after',11)]};
 run=applyRunTimelineEvent(run,{type:'turn.steered',sequence:1,timestamp:at(10),data:{commandId:'cmd',instruction:'same instruction'}});
 assert.deepEqual(timelineForMessage(messages[0],run,messages).items.map(i=>i.id),['before']);
 assert.deepEqual(timelineForMessage(messages[1],run,messages).items.map(i=>i.id),['after']);
});

test('applying Steer closes old reasoning so future chunks cannot append above the new instruction',()=>{
 let run={...createRunTimeline({id:'timeline',threadId:'thread',promptMessageId:'original',prompt:'task',runId:'run'}),items:[item('thinking',5,{type:'reasoning',status:'running'})]};
 run=applyRunTimelineEvent(run,{type:'turn.steered',sequence:1,timestamp:at(10),data:{commandId:'cmd',instruction:'new instruction'}});
 run=applyRunTimelineEvent(run,{type:'agent.chunk',lifecycle:'delta',sequence:2,timestamp:at(11),data:{reasoning:'new thinking'}});
 assert.notEqual(run.items[0].status,'running');
 assert.equal(run.items.find(i=>i.status==='running' && i.type==='reasoning').startedAt,at(11));
});

test('Steer restarts the displayed timer and freezes earlier activity across pause and resume', () => {
  const messages = [user('original', 0), {...user('steer', 10), steerCommandId: 'cmd'}];
  let run = {...createRunTimeline({
    id: 'timeline', threadId: 'thread', promptMessageId: 'original', prompt: 'task',
    startedAt: at(0),
  }), runId: 'run'};
  run = applyRunTimelineEvent(run, {
    type: 'turn.steered', sequence: 1, timestamp: at(10),
    data: {commandId: 'cmd', executionDurationMs: 7000, executionActiveSince: at(7)},
  });
  assert.equal(timelineForMessage(messages[0], run, messages, Date.parse(at(10))).steerSegmentDurationMs, 10000);
  assert.equal(timelineForMessage(messages[1], run, messages, Date.parse(at(10))).steerSegmentDurationMs, 0);
  run = applyRunTimelineEvent(run, {
    type: 'run.paused', sequence: 2, timestamp: at(12),
    data: {executionDurationMs: 12000, executionActiveSince: null},
  });
  assert.equal(timelineForMessage(messages[1], run, messages, Date.parse(at(20))).steerSegmentDurationMs, 2000);
  run = applyRunTimelineEvent(run, {
    type: 'run.resumed', sequence: 3, timestamp: at(20),
    data: {executionDurationMs: 12000, executionActiveSince: at(20)},
  });
  assert.equal(timelineForMessage(messages[1], run, messages, Date.parse(at(23))).steerSegmentDurationMs, 5000);
  assert.equal(timelineForMessage(messages[0], run, messages, Date.parse(at(23))).steerSegmentDurationMs, 10000);
});

test('stopping a second instruction uses the confirmed duration and clears history loading', () => {
  const messages = [user('original', 0), {...user('steer', 10), steerCommandId: 'cmd'}];
  const run = {...createRunTimeline({
    id: 'timeline', threadId: 'thread', promptMessageId: 'original', prompt: 'task', startedAt: at(0),
  }), runId: 'run', status: 'running', detailsLoading: true, executionDurationMs: 10000,
    executionActiveSince: at(10), executionTimingAt: at(10),
    steerBoundaries: [{commandId: 'cmd', timestamp: at(10), elapsedMs: 10000}]};
  const stopped = settleRunTimelineFromSummary(run, 'cancelled', {
    runId: 'run', status: 'cancelled', completedAt: at(12), lastActivityAt: at(12),
    executionDurationMs: 12000, executionActiveSince: null,
  });
  const first = timelineForMessage(messages[0], stopped, messages, Date.parse(at(30)));
  const second = timelineForMessage(messages[1], stopped, messages, Date.parse(at(30)));
  assert.equal(first.steerSegmentDurationMs, 10000);
  assert.equal(second.steerSegmentDurationMs, 2000);
  assert.equal(first.detailsLoading, false);
  assert.equal(second.detailsLoading, false);
});
