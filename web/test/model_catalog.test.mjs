import assert from 'node:assert/strict';
import test from 'node:test';
import { agentOSModelOrigin, agentOSModelSubmenu, composerModelMenuEntries, declaredToolCallSupport, loadModelKitCatalog, orderedChatModels, selectableAgentOSModels } from '../src/modelCatalog.ts';
import { resolveThreadProfileId } from '../src/threadModel.ts';

const submenuLabels = {
  benefitCardPayAsYouGo: 'Benefit card pay as you go',
  payAsYouGo: 'Pay as you go',
  app: 'App',
};

test('only a boolean declaration determines a model’s tool call support', () => {
  assert.equal(declaredToolCallSupport({ tool_call: false }), false);
  assert.equal(declaredToolCallSupport({ tool_call: true }), true);
  for (const capabilities of [undefined, {}, { tool_call: null }, { tool_call: 'false' }]) {
    assert.equal(declaredToolCallSupport(capabilities), undefined);
  }
});

test('uses one authenticated ModelKit request per gateway and preserves catalog routing', async (t) => {
  const chatEndpoint = '/v1/chat/completions';
  const responsesEndpoint = '/v1/responses';
  const sharedModel = { name: 'Shared model', alias: 'Shared', task: 'chat', source: 'platform' };
  const payload = [
    { ...sharedModel, id: 'plan', billingType: 'in plan', planNameZh: '套餐', planNameEn: 'Plan',
      modelEndpoints: [responsesEndpoint, chatEndpoint, chatEndpoint], endpointProtocol: '/legacy', maxOutputTokens: 8192 },
    { ...sharedModel, id: 'card', billingType: 'benefit card', cardName: ' Card A ', endpointProtocol: [chatEndpoint] },
    { id: 'custom', task: 'chat', isRemote: true, isCustom: true, capabilities: { tool_call: false }, endpointProtocol: chatEndpoint },
    { id: 'explicit-empty', task: 'chat', modelEndpoints: [], endpointProtocol: chatEndpoint },
    { id: 'decision', task: 'decision', contextWindowSize: 4096 },
    { id: 'embedding', task: 'embedding' },
    { id: 'plan', task: 'unknown', alias: 'Unexpected route' },
    {},
    null,
  ];
  const request = t.mock.method(globalThis, 'fetch', async () => Response.json(payload));
  const local = await loadModelKitCatalog('http://127.0.0.1:8888', 'bundle-token');
  const cloud = await loadModelKitCatalog('https://agentos.test/agentos-server/', 'user-token');
  assert.deepEqual(request.mock.calls.map(({ arguments: [url, options] }) => [url, options.headers.Authorization]), [
    ['http://127.0.0.1:8888/modelkit/models', 'Bearer bundle-token'],
    ['https://agentos.test/agentos-server/modelkit/models', 'Bearer user-token'],
  ]);
  assert.deepEqual(local, cloud);
  assert.deepEqual(local.models.map(({ id }) => id), ['plan', 'card', 'custom', 'explicit-empty']);
  const [plan, card, custom, explicitEmpty] = local.models;
  assert.equal(custom.declaredToolCallSupport, false);
  assert.equal(plan.declaredToolCallSupport, undefined);
  assert.deepEqual([plan.billingType, plan.planNameZh, plan.planNameEn, plan.maxOutputTokens], ['in plan', '套餐', 'Plan', 8192]);
  assert.deepEqual(plan.modelEndpoints, [responsesEndpoint, chatEndpoint]);
  assert.equal(agentOSModelSubmenu(card, submenuLabels)?.label, 'Card A');
  assert.deepEqual(card.modelEndpoints, [chatEndpoint]);
  assert.equal(agentOSModelOrigin(custom), 'remote-custom');
  assert.deepEqual(custom.modelEndpoints, [chatEndpoint]);
  assert.deepEqual(explicitEmpty.modelEndpoints, []);
  assert.deepEqual(local.decisionModels.map(({ id, contextWindowSize }) => [id, contextWindowSize]), [['decision', 4096]]);
});

test('orders the chat catalog by source and preserves distinct billing records', () => {
  const sharedAlias = 'Chat model';
  const models = [
    { id: 'card', task: 'chat', source: 'platform', alias: sharedAlias, billingType: 'benefit card' },
    { id: 'paid', task: 'chat', source: 'platform', alias: sharedAlias, billingType: 'pay as you go' },
    { id: 'app', task: 'chat', source: 'app', isRemote: false },
    { id: 'decision', task: 'decision', source: 'local' },
    { id: 'custom', task: 'chat', source: 'custom' },
    { id: 'free', task: 'chat', source: 'platform', alias: sharedAlias, billingType: 'free' },
    { id: 'local', task: 'chat', source: 'local' },
  ];
  const ordered = orderedChatModels(models);
  assert.deepEqual(ordered.map((model) => model.id), ['local', 'custom', 'free', 'paid', 'card', 'app']);
  assert.equal(agentOSModelOrigin(ordered.at(-1)), 'app');
  assert.equal(models[0].id, 'card');
});

test('includes new catalog models, keeps explicit disables, and restores a first-time selection', () => {
  const models = [{ id: 'new' }, { id: 'enabled' }, { id: 'hidden' }];
  const profiles = [
    { id: 'existing', source: 'agentos', model: 'old-value', agentosModelId: 'enabled', enabled: true },
    { id: 'disabled', source: 'agentos', model: 'hidden', enabled: false },
    { id: 'manual', source: 'manual', model: 'new', enabled: false },
  ];
  const options = selectableAgentOSModels(models, profiles);
  assert.deepEqual(options.map(({ model, configured }) => [model.id, configured?.id]), [
    ['new', undefined],
    ['enabled', 'existing'],
  ]);
  assert.equal(resolveThreadProfileId([
    ...profiles,
    { id: 'new-profile', source: 'agentos', model: 'new', agentosModelId: 'new', enabled: true },
  ], 'existing', 'modelkit:new'), 'new-profile');
});

test('keeps system models in the first menu and nests the models belonging to each benefit card', () => {
  const options = [
    { id: 'free', billingType: 'free' },
    { id: 'card-a-chat', billingType: 'benefit card', cardName: 'Card A' },
    { id: 'card-b-chat', billingType: 'benefit card', cardName: 'Card B' },
    { id: 'card-a-responses', billingType: 'benefit card', cardName: ' Card A ' },
  ].map((model) => ({
    id: model.id,
    submenu: agentOSModelSubmenu({ ...model, source: 'platform' }, submenuLabels),
  }));
  const entries = composerModelMenuEntries(options);
  assert.equal(entries[0].option.id, 'free');
  assert.deepEqual(entries.slice(1).map(({ submenu, options: models }) => [
    submenu.label, models.map(({ id }) => id),
  ]), [
    ['Card A', ['card-a-chat', 'card-a-responses']],
    ['Card B', ['card-b-chat']],
  ]);
});

test('puts default and benefit card billing choices in their own submenus, even for the same model', () => {
  const models = [
    { id: 'paid', name: 'chat-model', source: 'platform', billingType: 'pay as you go', modelEndpoints: ['/v1/chat/completions', '/v1/responses'] },
    { id: 'responses', name: 'chat-model', source: 'platform', billingType: 'pay as you go', modelEndpoints: ['/v1/responses'] },
    { id: 'other-paid', name: 'another-model', source: 'platform', billingType: 'pay as you go' },
    { id: 'free', name: 'chat-model', source: 'platform', billingType: 'free' },
    { id: 'plan', name: 'chat-model', source: 'platform', billingType: 'in plan' },
    { id: 'custom', name: 'chat-model', source: 'custom', billingType: 'pay as you go' },
    { id: 'card-a', name: 'chat-model', source: 'platform', billingType: 'benefit card', cardName: 'Card A', modelEndpoints: ['/v1/chat/completions'] },
    { id: 'card-b', name: 'chat-model', source: 'platform', billingType: 'benefit card', cardName: 'Card B' },
  ];
  const buildMenu = (profiles) => composerModelMenuEntries(
    selectableAgentOSModels(models, profiles).map(({ model }) => ({
      id: model.id,
      label: model.name,
      origin: agentOSModelOrigin(model),
      submenu: agentOSModelSubmenu(model, submenuLabels),
    })),
  );
  const entries = buildMenu([]);
  assert.deepEqual(entries.flatMap((entry) => entry.kind === 'model' ? [entry.option.id] : []),
    ['free', 'plan', 'custom']);
  const submenus = entries.filter((entry) => entry.kind === 'submenu');
  assert.deepEqual(submenus.map(({ submenu, options }) => [
    submenu.label, options.map(({ id }) => id),
  ]), [
    ['Pay as you go', ['paid', 'responses', 'other-paid']],
    ['Card A', ['card-a']],
    ['Card B', ['card-b']],
  ]);
  assert.equal(submenus[1].submenu.title, 'Card A · Benefit card pay as you go');

  const disabledDefaultModels = ['paid', 'responses', 'other-paid']
    .map((id) => ({ source: 'agentos', agentosModelId: id, enabled: false }));
  assert.equal(buildMenu(disabledDefaultModels).some((entry) => entry.submenu?.kind === 'pay-as-you-go'), false);
});

test('apps with the same display name get separate submenus identified by bundle', () => {
  const model = (id, bundle) => ({
    id,
    submenu: agentOSModelSubmenu(
      { source: 'app', appName: 'Editor', appBundleId: bundle },
      submenuLabels,
    ),
  });
  const entries = composerModelMenuEntries([model('a-one', 'dev.a'), model('b-one', 'dev.b'), model('a-two', 'dev.a')]);
  assert.deepEqual(entries.map(({ submenu, options }) => [
    submenu.label, submenu.title, options.map(({ id }) => id),
  ]), [
    ['Editor', 'dev.a', ['a-one', 'a-two']],
    ['Editor', 'dev.b', ['b-one']],
  ]);
});
