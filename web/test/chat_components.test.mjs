import assert from 'node:assert/strict';
import test from 'node:test';
import {createRequire} from 'node:module';
import {dirname, resolve} from 'node:path';
import {mkdirSync} from 'node:fs';
const require = createRequire(import.meta.url);
const {buildSync} = require(require.resolve('esbuild', {paths: [dirname(require.resolve('vite'))]}));
const output = resolve(dirname(new URL(import.meta.url).pathname), '../node_modules/.tmp/chat-components.cjs');
mkdirSync(dirname(output), {recursive: true});
buildSync({entryPoints: [resolve(dirname(new URL(import.meta.url).pathname), '../src/App.tsx')], outfile: output,
  bundle: true, platform: 'node', format: 'cjs', packages: 'external', jsx: 'automatic', define: {'import.meta.env': '{}'}});
const React = require('react');
const {renderToStaticMarkup} = require('react-dom/server');
globalThis.window = {location: {href: 'http://localhost/', pathname: '/', search: '', origin: 'http://localhost', hostname: 'localhost', protocol: 'http:', port: ''}};
const {Composer, ApprovalCard, HumanInputCard, RunTimelineEntry, uiCopy} = require(output);
const render = (component, props) => renderToStaticMarkup(React.createElement(component, props));
const noop = () => {};
const base = {threadId:'t',commandHistory:[],value:'new direction',onChange:noop,onSend:noop,images:[],canAttachImages:true,onAddImages:noop,onRemoveImage:noop,
  onStop:noop,onResume:noop,onPause:noop,isControlPending:false,pendingControl:null,isInputPending:false,canSend:true,canUseSelectedLlm:true,
  modelLabel:'test',llmOptions:[],llmOptionGroups:[],activeLlmId:'m',isRefreshingModels:false,onOpenLlmMenu:noop,onSelectLlm:noop,
  showPermissionSelector:false,permissionMode:'review',reviewAvailable:true,onSelectPermissionMode:noop,ui:uiCopy.zh,
  queuedDrafts:[],onSteerDraft:noop,onSteerInput:noop,onSendNext:noop,onClearDrafts:noop,queueDeliveryPending:false,onReorderDrafts:noop,onRemoveDraft:noop,onEditDraft:noop};

test('the composer keeps the chat-only hint visible for a selected model with tool calls disabled', () => {
  for (const ui of [uiCopy.zh, uiCopy.en]) {
    for (const supportsToolCall of [false, true, undefined]) {
      const html = render(Composer, {
        ...base, ui, runStatus: 'idle', activeLlmOption: { id: 'm', label: 'test', supportsToolCall },
      });
      assert.equal(html.includes(`>· ${ui.modelChatOnly}</span>`), supportsToolCall === false);
      assert.equal(html.includes(ui.modelChatOnlyHint), supportsToolCall === false);
    }
  }
});

test('one primary button remains visible and switches icon by execution state', () => {
  for (const status of ['idle','running','waitingForApproval','paused','queued','completed','failed','cancelled']) {
    for (const value of ['', 'new direction']) {
      const html = render(Composer, {...base, runStatus:status, value, canSend:Boolean(value)});
      assert.equal((html.match(/class="composer-send /g) || []).length,1);
      assert.doesNotMatch(html,/运行控制|chat-run-controls|chat-config-scope|Steer current task|Send and continue/);
    }
  }
  assert.match(render(Composer,{...base,runStatus:'running',value:''}), new RegExp(`aria-label="${uiCopy.zh.pause}"`));
  assert.match(render(Composer,{...base,runStatus:'paused',value:''}), new RegExp(`aria-label="${uiCopy.zh.resume}"`));
});
test('ordinary draft queue sends when paused and steers when running', () => {
  const html=render(Composer,{...base,runStatus:'paused',value:'',queuedDrafts:[{id:'d',content:'next'}]});
  assert.ok(html.includes(`<span>${uiCopy.zh.send}</span>`));
  assert.match(render(Composer,{...base,runStatus:'running',value:'',queuedDrafts:[{id:'d',content:'next'}]}),/>Steer</);
  assert.doesNotMatch(html,/chat-queue-status|Local drafts|Clear drafts|发送并继续|应用到当前任务/);
});
test('cancelled task exposes a retained draft and a send-next recovery action', () => {
  const html = render(Composer, {...base,runStatus:'cancelled',queuedDrafts:[{id:'d',content:'next',createdAt:'2026-11-05',deliveryError:'offline'}]});
  assert.match(html,/草稿已保留/); assert.match(html,/发送下一条/); assert.doesNotMatch(html,/>QUEUED</);
});
test('unsupported queue-head image explains why the draft cannot advance', () => {
  const html = render(Composer, {...base,runStatus:'completed',activeLlmOption:{supportsImageInput:false},queuedDrafts:[{id:'d',content:'image',images:[{id:'i'}]}]});
  assert.ok(html.includes(uiCopy.zh.modelDoesNotSupportImages));
});
test('approval submission and expiry disable both decision buttons while retaining context', () => {
  const props={approval:{callId:'c',runId:'r',functionName:'operation',functionCall:{arguments:{path:'/bounded'}}},locale:'zh',onResolve:noop,error:'Rejected by server'};
  const pending=render(ApprovalCard,{...props,submitting:true});
  assert.match(pending,/Rejected by server/); assert.match(pending,/正在确认/); assert.equal((pending.match(/disabled=""/g)||[]).length,2);
  const expired=render(ApprovalCard,{...props,submitting:false,now:1000,approval:{...props.approval,expiresAt:'1970-01-01T00:00:00Z'}});
  assert.match(expired,/审批已过期/); assert.equal((expired.match(/disabled=""/g)||[]).length,2);
});
test('required human input has a dedicated answer form instead of the draft queue', () => {
  const html=render(HumanInputCard,{request:{runId:'r',stepId:'s',prompt:'Which report?'},locale:'zh',now:1000,onSubmit:noop});
  assert.match(html,/Which report/); assert.match(html,/提交回答/); assert.match(html,/<form/);
});

test('a settled verification displays a fixed duration even while another run is active', () => {
  const startedAt = '2026-11-17T08:00:00.000Z';
  const item = {
    id: 'verification', type: 'systemDecision', content: 'verification', status: 'error',
    startedAt, finishedAt: '2026-11-17T08:00:05.000Z', collapsed: true, manuallyControlled: false,
    value: {status: 'unknown', summary: 'Completion could not be verified.', checks: []},
  };
  const props = {item, children: [], locale: 'en', settings: {llms: []}, models: [], onToggle: noop};
  const first = render(RunTimelineEntry, {...props, now: Date.parse('2026-11-17T08:00:10.000Z')});
  const later = render(RunTimelineEntry, {...props, now: Date.parse('2026-11-17T08:01:00.000Z')});
  assert.equal(first, later);
  assert.match(first, /More evidence needed/);
  assert.match(first, /5\.0s/);
  const unknownEnd = render(RunTimelineEntry, {...props, item: {...item, finishedAt: undefined}, now: Date.parse('2026-11-17T08:01:00.000Z')});
  assert.doesNotMatch(unknownEnd, /60\.0s/);
  assert.doesNotMatch(unknownEnd, /run-execution-entry-duration/);
});

test('permission change retains confirmed choice and disables new selections while pending', () => {
  const html = render(Composer, {...base,runStatus:'running',showPermissionSelector:true,permissionMode:'review',permissionPending:true});
  assert.match(html,/正在应用权限/);
  assert.match(html,new RegExp(uiCopy.zh.reviewPermission));
});

test('approval previews show host facts and remembered permission is explicit and unchecked', () => {
  const approval={callId:'c',runId:'r',functionName:'files.update',bindingHash:'binding',authorizationScopeHash:'scope',
    operationPreview:{summary:'Update report',affectedResources:['/workspace/report.md'],change:'Replace title',reversible:true,diff:'- Old\n+ New'},
    functionCall:{arguments:{path:'/workspace/report.md'}}};
  const html=render(ApprovalCard,{approval,locale:'zh',onResolve:noop,error:null,submitting:false});
  assert.match(html,/Update report/); assert.match(html,/Replace title/); assert.match(html,/工具支持撤销/);
  assert.match(html,/查看改动/); assert.match(html,/1 小时/); assert.match(html,/type="checkbox"/); assert.doesNotMatch(html,/checked=""/);
  const unsupported=render(ApprovalCard,{approval:{callId:'c',runId:'r',functionName:'remote.call'},locale:'en',onResolve:noop,error:null,submitting:false});
  assert.match(unsupported,/has not provided a preview/); assert.doesNotMatch(unsupported,/type="checkbox"/);
});
