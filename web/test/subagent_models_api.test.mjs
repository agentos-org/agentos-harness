import assert from 'node:assert/strict';
import test from 'node:test';
import {createRequire} from 'node:module';
import {dirname, resolve} from 'node:path';
import {mkdirSync} from 'node:fs';
const require = createRequire(import.meta.url);
const {buildSync} = require(require.resolve('esbuild', {paths: [dirname(require.resolve('vite'))]}));
const output = resolve(dirname(new URL(import.meta.url).pathname), '../node_modules/.tmp/subagent-api.cjs');
mkdirSync(dirname(output), {recursive: true});
buildSync({entryPoints: [resolve(dirname(new URL(import.meta.url).pathname), '../src/api.ts')], outfile: output,
  bundle: true, platform: 'node', format: 'cjs', packages: 'external', define: {'import.meta.env': '{}'}});
globalThis.window = {location: {href: 'http://localhost/', pathname: '/', search: '', origin: 'http://localhost', hostname: 'localhost', protocol: 'http:', port: ''}};
const {submitTurn} = require(output);

test('only enabled, compatible profiles become candidates, with credentials outside public metadata', async () => {
  const profile = (id, source, enabled) => ({id, name: id, source, enabled, endpoint: 'http://model.test/v1',
    model: id, agentosModelId: source === 'agentos' ? id : undefined, maxTokens: 2048, contextWindowSize: 32768,
    temperature: 0.7, topP: 1, stream: true, reasoning: false});
  const settings = {source: 'manual', enabled: true, endpoint: 'http://model.test/v1', model: 'main', bearerToken: 'harness-token',
    llms: [profile('main', 'manual', true), profile('other', 'agentos', true), profile('disabled', 'manual', false),
      profile('no-tools', 'agentos', true)], disabledToolIds: [], maxTokens: 2048, contextWindowSize: 32768,
    temperature: 0.7, topP: 1, approvalMode: 'onRisk', stream: true, reasoning: false, decisionModelId: ''};
  const info = (id, tool_call) => ({id, contextWindowSize: 32768, input: ['text'], output: ['text'],
    capabilities: {tool_call, reasoning: false, stream: true, vision: false}});
  const original = globalThis.fetch;
  let body;
  globalThis.fetch = async (url, options) => {
    if (String(url).endsWith('/v1/access-context')) return new Response(JSON.stringify({mode: 'local'}));
    body = JSON.parse(options.body);
    return new Response(JSON.stringify({commandId: 'test', status: 'accepted'}));
  };
  try {
    await submitTurn({threadId: 'thread', input: 'Review', settings, harnessEngine: 'agentos',
      availableModels: [info('other', true), info('no-tools', false)], agentosToken: 'account-secret'});
    assert.equal(body.llmConfigOverride.model, 'main');
    assert.deepEqual(body.llmConfigOverride.providerOptions.subagentModels.map((entry) => entry.id), ['main', 'other', 'no-tools']);
    assert.equal(body.llmConfigOverride.providerOptions.subagentModels.at(-1).supportsToolCall, false);
    assert.equal(JSON.stringify(body.llmConfigOverride.providerOptions).includes('account-secret'), false);
    assert.deepEqual(body.llmConfigOverride.auxiliaryCredentials, {other: 'account-secret', 'no-tools': 'account-secret'});
  } finally {globalThis.fetch = original;}
});

test('ModelKit budgets reach the model request and the run for new and saved profiles', async () => {
  const base = {id: 'flash', source: 'agentos', model: 'flash', agentosModelId: 'flash', enabled: true,
    maxTokens: 4096, contextWindowSize: 256000, endpoint: 'http://gateway.test/v1', decisionModelId: '', bearerToken: ''};
  const model = {id: 'flash', contextWindowSize: 256000, input: ['text'], output: ['text'],
    capabilities: {tool_call: true}};
  const original = globalThis.fetch;
  let body;
  globalThis.fetch = async (url, options) => {
    if (String(url).endsWith('/v1/access-context')) return Response.json({mode: 'local'});
    body = JSON.parse(options.body);
    return Response.json({status: 'accepted'});
  };
  try {
    for (const [overrides, limit, expected] of [
      [{}, 16000, 16000], [{}, 2048, 2048], [{}, undefined, 4096], [{}, 0, 4096],
      [{maxTokensMode: 'modelkit', maxTokens: 16000}, 32000, 32000],
      [{maxTokens: 1024}, 16000, 1024], [{maxTokens: 8192}, 2048, 2048],
      [{maxTokensMode: 'custom'}, 16000, 4096],
    ]) {
      const profile = {...base, ...overrides};
      const entry = {...model, maxOutputTokens: limit};
      const reader = {...model, id: 'reader', input: ['text', 'image'], maxOutputTokens: 12000};
      const vision = {...base, id: reader.id, model: reader.id, agentosModelId: reader.id};
      await submitTurn({threadId: 'thread', input: 'Work', settings: {...profile, llms: [profile, vision],
        visionMode: 'model', visionModelId: reader.id},
        harnessEngine: 'agentos', agentosModel: entry, availableModels: [entry, reader]});
      assert.equal(body.llmConfigOverride.maxTokens, expected);
      assert.equal(body.limits.maxOutputTokens, expected);
      assert.equal(body.llmConfigOverride.providerOptions.subagentModels[0].maxTokens, expected);
      assert.deepEqual(body.llmConfigOverride.providerOptions.visionAssistance.models,
        [{id: 'reader', contextWindowSize: 256000, maxOutputTokens: 12000}]);
    }
  } finally {globalThis.fetch = original;}
});
