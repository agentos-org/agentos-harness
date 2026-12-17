import assert from 'node:assert/strict';
import test from 'node:test';
import {AgentOSSDK} from 'agentos-sdk-ts';
import {createRequire} from 'node:module';
import {dirname, resolve} from 'node:path';
import {mkdirSync} from 'node:fs';
const require = createRequire(import.meta.url);
const {buildSync} = require(require.resolve('esbuild', {paths: [dirname(require.resolve('vite'))]}));
const output = resolve(dirname(new URL(import.meta.url).pathname), '../node_modules/.tmp/skill-decision-api.cjs');
mkdirSync(dirname(output), {recursive: true});
buildSync({entryPoints: [resolve(dirname(new URL(import.meta.url).pathname), '../src/api.ts')], outfile: output,
  bundle: true, platform: 'node', format: 'cjs', packages: 'external', define: {'import.meta.env': '{}'}});
globalThis.window = {location: {href: 'http://localhost/', pathname: '/', search: '', origin: 'http://localhost', hostname: 'localhost', protocol: 'http:', port: ''}};
const {submitTurn, supportsEngineProtocol} = require(output);
const settings = {source: 'manual', enabled: true, endpoint: 'http://model.test/v1', model: 'main', bearerToken: 'test',
  llms: [], disabledToolIds: [], maxTokens: 2048, contextWindowSize: 32768, temperature: 0.7, topP: 1,
  approvalMode: 'onRisk', stream: true, reasoning: false, decisionModelId: 'small-decision', systemOneToolSelectionEnabled: false};

test('decision configuration is sent only for AgentOS, independent of tool ranking', async () => {
  const original = globalThis.fetch;
  const bodies = [];
  globalThis.fetch = async (url, options) => {
    if (String(url).endsWith('/v1/access-context')) return new Response(JSON.stringify({mode: 'local'}));
    bodies.push(JSON.parse(options.body));
    return new Response(JSON.stringify({commandId: 'test', status: 'accepted'}));
  };
  try {
    for (const engine of ['agentos', 'codex', 'deepseek']) {
      await submitTurn({threadId: 'thread', input: 'Research sources', settings, harnessEngine: engine,
        decisionModelAvailable: true, decisionModel: {id: 'small-decision', contextWindowSize: 8192}});
      const body = bodies.at(-1);
      assert.equal(Object.hasOwn(body.limits, 'modelTimeoutMs'), false);
      if (engine === 'agentos') assert.deepEqual(body.decisionModelConfigOverride,
        {modelId: 'small-decision', contextWindowSize: 8192, toolSelectionEnabled: false});
      else assert.equal(body.decisionModelConfigOverride, undefined);
    }
  } finally {globalThis.fetch = original;}
});


test('a persisted decision choice survives an unavailable or still-loading model catalog', async () => {
  const original = globalThis.fetch;
  let body;
  globalThis.fetch = async (url, options) => {
    if (String(url).endsWith('/v1/access-context')) return new Response(JSON.stringify({mode: 'local'}));
    body = JSON.parse(options.body);
    return new Response(JSON.stringify({commandId: 'test', status: 'accepted'}));
  };
  try {
    await submitTurn({threadId: 'thread', input: 'Perform task', settings, harnessEngine: 'agentos', decisionModelAvailable: false});
    assert.deepEqual(body.decisionModelConfigOverride, {modelId: 'small-decision', toolSelectionEnabled: false});
    await submitTurn({threadId: 'thread', input: 'Perform task', settings: {...settings, decisionModelId: ''}, harnessEngine: 'agentos'});
    assert.equal(body.decisionModelConfigOverride, undefined);
  } finally { globalThis.fetch = original; }
});


test('routes SDK model endpoints according to the selected engine', async () => {
  const chat = '/v1/chat/completions';
  const responses = '/v1/responses';
  const sdk = new AgentOSSDK({
    baseUrl: 'http://model.test',
    fetch: async () => Response.json([
      {id: 'dual', task: 'chat', modelEndpoints: [chat, responses]},
      {id: 'responses', task: 'chat', modelEndpoints: [responses]},
      {id: 'custom-chat', task: 'chat', source: 'custom', endpointProtocol: chat},
    ]),
  });
  const [dual, responsesOnly, chatOnly] = await sdk.modelkit.listModels();
  assert.deepEqual(dual.modelEndpoints, [chat, responses]);
  for (const engine of ['agentos', 'deepseek', 'codex']) {
    assert.equal(supportsEngineProtocol({}, engine), true);
    assert.equal(supportsEngineProtocol(dual, engine), true);
    assert.equal(supportsEngineProtocol(chatOnly, engine), true);
    assert.equal(supportsEngineProtocol(responsesOnly, engine), engine === 'codex');
    assert.equal(supportsEngineProtocol({modelEndpoints: ['/v1/messages']}, engine), false);
    assert.equal(supportsEngineProtocol({modelEndpoints: []}, engine), false);
  }
  const original = globalThis.fetch;
  let command;
  globalThis.fetch = async (url, options) => {
    if (String(url).endsWith('/v1/access-context')) return Response.json({mode: 'local'});
    command = JSON.parse(options.body);
    return Response.json({commandId: 't', status: 'accepted'});
  };
  try {
    const turn = (agentosModel, harnessEngine) => submitTurn({
      threadId: 'thread', input: 'Hello', harnessEngine, agentosModel, agentosToken: 'test-account-token',
      settings: {...settings, source: 'agentos', model: agentosModel.id, agentosModelId: agentosModel.id},
    });
    await assert.rejects(turn(responsesOnly, 'deepseek'), /model protocol/);
    assert.equal(command, undefined);
    for (const [model, engine, expected] of [
      [dual, 'codex', responses],
      [dual, 'agentos', chat],
      [dual, 'deepseek', chat],
      [responsesOnly, 'codex', responses],
      [chatOnly, 'agentos', chat],
      [chatOnly, 'codex', chat],
    ]) {
      await turn(model, engine);
      assert.equal(command.llmConfigOverride.providerOptions.modelKitEndpointProtocol, expected);
      assert.equal(command.llmConfigOverride.model, model.id);
      assert.equal(command.llmConfigOverride.apiKey, 'test-account-token');
    }
  } finally {
    globalThis.fetch = original;
    await sdk.dispose();
  }
});
