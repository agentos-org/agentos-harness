import { skillSelectionForInput, type SkillInfo, type SkillLibrarySettings } from './skills';
import type {
  AppearanceSettings,
  CommandReceipt,
  HarnessEvent,
  HarnessEngineId,
  HarnessEngineSwitchResult,
  HarnessRuntimeInfo,
  HarnessResult,
  HarnessSettings,
  HarnessThreadSnapshot,
  HarnessWorkspace,
  ChatImageAttachment,
} from './types';
import type { ModelInfo } from 'agentos-sdk-ts';
import { consumeHarnessEventStream } from './event_stream';
import { redactHarnessError, remoteExpectedRevision } from './remote_revision';
import { remoteWindowMode } from './remote_window';
import { modelOutputBudget, type DecisionModelOption } from './modelCatalog';
import { secureRandomUuid } from './uuid';

const cloudHarnessPath = '/agentos-server/apps/harness';
export const cloudAgentOSGateway = window.location.pathname === cloudHarnessPath ||
  window.location.pathname.startsWith(`${cloudHarnessPath}/`)
  ? `${window.location.origin}/agentos-server`
  : null;

const accessTokenKey = 'access_token';
const initialCloudUserToken = cloudAgentOSGateway
  ? window.localStorage.getItem(accessTokenKey)
  : null;
let cloudSessionInvalidated = false;

// Leave the account-switch UI to the outer page. A stale iframe must not send
// requests with the next account's credentials before it is removed.
function cloudSessionChanged(): boolean {
  if (cloudAgentOSGateway &&
      window.localStorage.getItem(accessTokenKey) !== initialCloudUserToken) {
    cloudSessionInvalidated = true;
  }
  return cloudSessionInvalidated;
}

export function cloudUserToken(): string | null {
  return cloudSessionChanged() ? null : initialCloudUserToken;
}

function resolveApiRoot(): string {
  if (cloudAgentOSGateway) return `${cloudAgentOSGateway}/harnesskit`;
  const remoteMode = remoteWindowMode();
  if (remoteMode === 'harness') return '';
  if (remoteMode === 'webshell') return `${window.location.origin}/api/agentos-gateway/harnesskit`;
  if (remoteMode === 'cli') throw new Error('CLI 远程窗口不能启动 Harness');

  const configured = (import.meta.env.VITE_HARNESS_API_URL || '').trim();
  if (configured) return configured.replace(/\/+$/, '');

  const params = new URLSearchParams(window.location.search);
  const agentosBase = params.get('agentosBase') || params.get('gatewayBase');
  if (agentosBase?.trim()) {
    return `${agentosBase.trim().replace(/\/+$/, '')}/harnesskit`;
  }

  // A standalone Harness checkout keeps its original same-origin API. The
  // AgentOS adapter sets a non-root Vite base path, so only that build falls
  // back to the host Gateway when no launch URL was injected.
  if ((import.meta.env.BASE_URL || '/') === '/') return '';

  const current = new URL(window.location.href);
  if (current.protocol === 'http:' || current.protocol === 'https:') {
    return `${current.protocol}//${current.hostname}:8888/harnesskit`;
  }
  return 'http://127.0.0.1:8888/harnesskit';
}

const apiRoot = resolveApiRoot();

/** The built-in desktop Harness is authenticated by its AgentOS AppKit token. */
export function usesAgentOSGatewayAuth(): boolean {
  return apiRoot.endsWith('/harnesskit') && remoteWindowMode() !== 'webshell';
}

export function isRemoteWebShellApp(): boolean {
  return remoteWindowMode() === 'webshell';
}

const LOCAL_GATEWAY_MODEL_ENDPOINT = 'http://127.0.0.1:8888/modelkit/chat/v1';

export function agentOSModelExecutionEndpoint(gatewayUrl: string): string {
  // The browser discovers models through WebShell's authenticated proxy, but
  // the device-local Harness server executes runs against its local Gateway.
  if (isRemoteWebShellApp()) return LOCAL_GATEWAY_MODEL_ENDPOINT;
  return `${gatewayUrl.replace(/\/$/, '')}/modelkit/chat/v1`;
}

export type HarnessAccessMode = 'local' | 'remote';

export class HarnessApiError extends Error {
  readonly status: number;
  readonly code?: string;
  readonly currentRevision?: number;

  constructor(message: string, status: number, code?: string, currentRevision?: number) {
    super(message);
    this.name = 'HarnessApiError';
    this.status = status;
    this.code = code;
    this.currentRevision = currentRevision;
  }
}

let accessModeRequest: Promise<HarnessAccessMode> | null = null;

export function apiUrl(path: string): string {
  return `${apiRoot}${path}`;
}

export function getHarnessAccessMode(): Promise<HarnessAccessMode> {
  // The local AgentOS Gateway requires an AppKit token even for access-context.
  // Obtain that token by registering the bundle before making Harness requests.
  if (apiRoot.endsWith('/harnesskit')) return Promise.resolve('local');
  accessModeRequest ??= fetch(apiUrl('/v1/access-context'))
    .then((response) => readJson<{ mode: HarnessAccessMode }>(response))
    .then(({ mode }) => {
      if (mode !== 'local' && mode !== 'remote') {
        throw new Error('Harness 返回了未知的访问模式');
      }
      return mode;
    })
    .catch((error) => {
      accessModeRequest = null;
      throw error;
    });
  return accessModeRequest;
}

function authHeaders(token: string): HeadersInit {
  const credential = (cloudAgentOSGateway ? cloudUserToken() : token)?.trim();
  return credential ? { Authorization: `Bearer ${credential}` } : {};
}

async function readJson<T>(response: Response): Promise<T> {
  const text = await response.text();
  let value: unknown;
  try {
    value = text ? JSON.parse(text) : null;
  } catch {
    throw new Error(`Harness 返回了无法解析的响应（${response.status}）`);
  }

  if (!response.ok) {
    const error = value as {
      error?: { message?: string; code?: string; currentRevision?: number };
    } | null;
    const revision = error?.error?.currentRevision;
    throw new HarnessApiError(
      redactHarnessError(error?.error?.message || `Harness 请求失败（${response.status}）`),
      response.status,
      error?.error?.code,
      typeof revision === 'number' ? revision : undefined,
    );
  }
  return value as T;
}

export async function checkHealth(token: string): Promise<void> {
  const response = await fetch(apiUrl('/healthz'), {
    headers: authHeaders(token),
  });
  await readJson<{ status: string }>(response);
}

export async function listSkills(token: string): Promise<SkillInfo[]> {
  const response = await fetch(apiUrl('/v1/skills'), {headers: authHeaders(token)});
  return (await readJson<{skills: SkillInfo[]}>(response)).skills;
}
export async function cloudAppearanceSettings(
  token: string,
  update?: Partial<AppearanceSettings>,
  signal?: AbortSignal,
): Promise<AppearanceSettings> {
  const response = await fetch(apiUrl('/v1/preferences/appearance'), {
    method: update ? 'PATCH' : 'GET',
    headers: {'Content-Type': 'application/json', ...authHeaders(token)},
    body: update ? JSON.stringify(update) : undefined,
    signal,
  });
  return readJson<AppearanceSettings>(response);
}

export type CloudRuntimePreferences = Pick<
  HarnessSettings, 'approvalMode' | 'decisionModelId' | 'systemOneToolSelectionEnabled' | 'visionMode' | 'visionModelId'
>;

export async function cloudRuntimePreferences(
  token: string,
  update?: Partial<CloudRuntimePreferences>,
  signal?: AbortSignal,
): Promise<CloudRuntimePreferences> {
  const response = await fetch(apiUrl('/v1/preferences/runtime'), {
    method: update ? 'PATCH' : 'GET',
    headers: {'Content-Type': 'application/json', ...authHeaders(token)},
    body: update ? JSON.stringify(update) : undefined,
    signal,
  });
  return readJson<CloudRuntimePreferences>(response);
}

export async function skillLibrarySettings(token: string, update?: SkillLibrarySettings, previous?: SkillLibrarySettings): Promise<SkillLibrarySettings> {
  if (cloudAgentOSGateway) {
    const response = await fetch(apiUrl('/v1/preferences/skills'), {
      method: update ? 'PATCH' : 'GET',
      headers: {'Content-Type': 'application/json', ...authHeaders(token)},
      body: update ? JSON.stringify({
        ...(update.automatic !== previous?.automatic ? {automatic: update.automatic} : {}),
        ...(update.disabledSkillIds !== previous?.disabledSkillIds ? {disabledSkillIds: update.disabledSkillIds} : {}),
      }) : undefined,
    });
    return readJson<SkillLibrarySettings>(response);
  }
  const local = await getHarnessAccessMode() === 'local';
  const response = await fetch(apiUrl('/admin/api/harness/skills'), {
    method: update ? 'PUT' : 'GET',
    headers: {'Content-Type': 'application/json', ...(local ? authHeaders(token) : {})},
    ...(update ? {body: JSON.stringify(update)} : {}),
  });
  return readJson<SkillLibrarySettings>(response);
}

const toolSettingsPath = cloudAgentOSGateway
  ? '/v1/preferences/tools'
  : '/admin/api/harness/settings';

export async function getHarnessToolSettings(
  token: string,
): Promise<{ disabledToolIds: string[] }> {
  const accessMode = await getHarnessAccessMode();
  const response = await fetch(apiUrl(toolSettingsPath), {
    headers: accessMode === 'local' ? authHeaders(token) : {},
  });
  const payload = await readJson<{ disabledToolIds?: unknown }>(response);
  if (!Array.isArray(payload.disabledToolIds) ||
      payload.disabledToolIds.some((toolId) => typeof toolId !== 'string')) {
    throw new Error('Harness 返回了无效的工具设置');
  }
  return { disabledToolIds: [...new Set(payload.disabledToolIds as string[])] };
}

export async function updateHarnessToolSettings(
  token: string,
  disabledToolIds: string[],
): Promise<{ disabledToolIds: string[] }> {
  const accessMode = await getHarnessAccessMode();
  const response = await fetch(apiUrl(toolSettingsPath), {
    method: cloudAgentOSGateway ? 'PATCH' : 'PUT',
    headers: {
      'Content-Type': 'application/json',
      ...(accessMode === 'local' ? authHeaders(token) : {}),
    },
    body: JSON.stringify({ disabledToolIds: [...new Set(disabledToolIds)] }),
  });
  const payload = await readJson<{ disabledToolIds?: unknown }>(response);
  if (!Array.isArray(payload.disabledToolIds) ||
      payload.disabledToolIds.some((toolId) => typeof toolId !== 'string')) {
    throw new Error('Harness 返回了无效的工具设置');
  }
  return { disabledToolIds: [...new Set(payload.disabledToolIds as string[])] };
}

export async function getHarnessRuntime(token: string): Promise<HarnessRuntimeInfo> {
  const response = await fetch(apiUrl('/v1/runtime/harness-engine'), {
    headers: authHeaders(token),
  });
  return readJson<HarnessRuntimeInfo>(response);
}

export async function switchHarnessEngine(
  engine: HarnessEngineId,
  token: string,
): Promise<HarnessEngineSwitchResult> {
  const response = await fetch(apiUrl('/v1/runtime/harness-engine'), {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      ...authHeaders(token),
    },
    body: JSON.stringify({ engine }),
  });
  return readJson<HarnessEngineSwitchResult>(response);
}

export async function switchCloudThreadEngine(
  threadId: string,
  engine: HarnessEngineId,
  token: string,
): Promise<{ harnessEngine: HarnessEngineId }> {
  const response = await fetch(apiUrl(`/v1/threads/${encodeURIComponent(threadId)}/engine`), {
    method: 'PATCH',
    headers: { 'Content-Type': 'application/json', ...authHeaders(token) },
    body: JSON.stringify({ harnessEngine: engine }),
  });
  return readJson<{ harnessEngine: HarnessEngineId }>(response);
}

export async function listThreads(token: string): Promise<{threads: HarnessThreadSnapshot[]; summary: boolean}> {
  const response = await fetch(apiUrl('/v1/threads?summary=true'), {
    headers: authHeaders(token),
  });
  const payload = await readJson<{threads?: HarnessThreadSnapshot[]; summary?: boolean}>(response);
  return {
    threads: Array.isArray(payload.threads) ? payload.threads : [],
    summary: payload.summary === true,
  };
}

export async function forkThread(options: {
  sourceThreadId: string;
  threadId: string;
  throughTurnId: string;
  title: string;
  token: string;
}): Promise<HarnessThreadSnapshot> {
  const accessMode = await getHarnessAccessMode();
  const response = await fetch(apiUrl('/v1/threads'), {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      ...(accessMode === 'local' ? authHeaders(options.token) : {}),
    },
    body: JSON.stringify({
      sourceThreadId: options.sourceThreadId,
      threadId: options.threadId,
      throughTurnId: options.throughTurnId,
      title: options.title,
    }),
  });
  return readJson<HarnessThreadSnapshot>(response);
}

async function workspaceHeaders(token: string, json = false): Promise<HeadersInit> {
  const remote = (await getHarnessAccessMode()) === 'remote';
  return {
    ...(json ? { 'Content-Type': 'application/json' } : {}),
    ...(!remote ? authHeaders(token) : {}),
  };
}

export async function listWorkspaces(
  token: string,
  includeArchived = false,
): Promise<HarnessWorkspace[]> {
  if (cloudAgentOSGateway) return [];
  const response = await fetch(
    apiUrl(`/v1/workspaces${includeArchived ? '?includeArchived=true' : ''}`),
    { headers: await workspaceHeaders(token) },
  );
  const payload = await readJson<{ workspaces?: HarnessWorkspace[] }>(response);
  return Array.isArray(payload.workspaces) ? payload.workspaces : [];
}

export async function createWorkspace(
  folderPaths: string[] | string,
  token: string,
  name?: string,
): Promise<HarnessWorkspace> {
  const folders = typeof folderPaths === 'string' ? [folderPaths] : folderPaths;
  const response = await fetch(apiUrl('/v1/workspaces'), {
    method: 'POST',
    headers: await workspaceHeaders(token, true),
    body: JSON.stringify({
      folderPaths: folders,
      ...(name?.trim() ? { name: name.trim() } : {}),
    }),
  });
  const payload = await readJson<{ workspace: HarnessWorkspace }>(response);
  return payload.workspace;
}

export async function updateWorkspace(
  workspaceId: string,
  changes: { name?: string; folderPaths?: string[]; archived?: boolean },
  token: string,
): Promise<HarnessWorkspace> {
  const response = await fetch(apiUrl(`/v1/workspaces/${encodeURIComponent(workspaceId)}`), {
    method: 'PATCH',
    headers: await workspaceHeaders(token, true),
    body: JSON.stringify(changes),
  });
  const payload = await readJson<{ workspace: HarnessWorkspace }>(response);
  return payload.workspace;
}

export async function relinkWorkspace(
  workspaceId: string,
  rootPath: string,
  token: string,
): Promise<HarnessWorkspace> {
  const response = await fetch(
    apiUrl(`/v1/workspaces/${encodeURIComponent(workspaceId)}/relink`),
    {
      method: 'POST',
      headers: await workspaceHeaders(token, true),
      body: JSON.stringify({ rootPath }),
    },
  );
  const payload = await readJson<{ workspace: HarnessWorkspace }>(response);
  return payload.workspace;
}

export async function validateWorkspace(
  workspaceId: string,
  token: string,
): Promise<{ valid: boolean; rootPath?: string; instructionFiles: number }> {
  const response = await fetch(
    apiUrl(`/v1/workspaces/${encodeURIComponent(workspaceId)}/validate`),
    { method: 'POST', headers: await workspaceHeaders(token) },
  );
  return readJson<{ valid: boolean; rootPath?: string; instructionFiles: number }>(response);
}

export async function setThreadWorkspace(
  options: {
    threadId: string;
    workspaceId: string | null;
    expectedBindingVersion?: number;
    expectedRevision?: number;
    token: string;
  },
): Promise<CommandReceipt> {
  const { threadId, workspaceId, expectedBindingVersion, expectedRevision, token } = options;
  if ((await getHarnessAccessMode()) === 'remote') {
    const response = await fetch(
      apiUrl(`/v1/threads/${encodeURIComponent(threadId)}/commands`),
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          kind: 'write',
          version: 3,
          type: 'set_thread_workspace',
          commandId: secureRandomUuid(),
          expectedRevision: remoteExpectedRevision(expectedRevision),
          workspaceId,
          expectedBindingVersion,
        }),
      },
    );
    return readJson<CommandReceipt>(response);
  }
  return sendCommand(threadId, token, {
    type: 'set_thread_workspace',
    workspaceId,
    expectedBindingVersion,
  });
}

export async function readThread(
  threadId: string,
  token: string,
  signal?: AbortSignal,
): Promise<HarnessThreadSnapshot | null> {
  const response = await fetch(apiUrl(`/v1/threads/${encodeURIComponent(threadId)}`), {
    headers: authHeaders(token),
    signal,
  });
  if (response.status === 404) return null;
  return readJson<HarnessThreadSnapshot>(response);
}

export async function renameThread(
  threadId: string,
  title: string,
  token: string,
): Promise<void> {
  const response = await fetch(apiUrl(`/v1/threads/${encodeURIComponent(threadId)}`), {
    method: 'PATCH',
    headers: {
      'Content-Type': 'application/json',
      ...authHeaders(token),
    },
    body: JSON.stringify({ title }),
  });
  await readJson<{ threadId: string; title: string }>(response);
}

export async function deleteThread(
  threadId: string,
  token: string,
): Promise<void> {
  const response = await fetch(apiUrl(`/v1/threads/${encodeURIComponent(threadId)}`), {
    method: 'DELETE',
    headers: authHeaders(token),
  });
  await readJson<{ deleted: boolean; threadId: string }>(response);
}

function encodeInputImages(images: ChatImageAttachment[]) {
  return images.map((image) => {
    const match = /^data:([^;,]+);base64,(.*)$/s.exec(image.dataUrl);
    if (!match) throw new Error(`无法读取图片附件：${image.name}`);
    return {
      type: 'image',
      source: { kind: 'base64', mimeType: match[1], value: match[2] },
      detail: 'auto',
      metadata: { fileName: image.name },
    };
  });
}

const chatCompletionsEndpoint = '/v1/chat/completions';
const responsesEndpoint = '/v1/responses';

export function modelEndpointForEngine(
  model: Pick<ModelInfo, 'modelEndpoints'>,
  engine: HarnessEngineId = 'agentos',
) {
  // Older catalogs fall back to Chat Completions when endpoint metadata is absent.
  const endpoints = model.modelEndpoints ?? [chatCompletionsEndpoint];
  if (engine === 'codex' && endpoints.includes(responsesEndpoint)) return responsesEndpoint;
  return endpoints.includes(chatCompletionsEndpoint) ? chatCompletionsEndpoint : undefined;
}

export function supportsEngineProtocol(
  model: Pick<ModelInfo, 'modelEndpoints'>,
  engine: HarnessEngineId = 'agentos',
): boolean {
  return modelEndpointForEngine(model, engine) !== undefined;
}

export async function submitTurn(options: {
  threadId: string;
  commandId?: string;
  expectedRevision?: number;
  input: string;
  settings: HarnessSettings;
  inputImages?: ChatImageAttachment[];
  harnessEngine?: HarnessEngineId;
  agentosToken?: string | null;
  agentosModel?: ModelInfo | null;
  decisionModelAvailable?: boolean;
  decisionModel?: DecisionModelOption;
  availableModels?: ModelInfo[];
  token?: string;
  queueMode?: 'append' | 'steer';
  automaticSteerTargetRunId?: string;
  steerTargetRunId?: string;
  signal?: AbortSignal;
  dispatchDecision?: import('./steerDecision').DispatchDecision;
  workspaceId?: string | null;
  permissionMode?: 'trust' | 'review';
  desktopPanels?: boolean;
}): Promise<CommandReceipt> {
  const { threadId, input, settings, inputImages = [], harnessEngine, agentosToken, agentosModel, token } = options;
  const modelEndpoint = settings.source === 'agentos' && agentosModel
    ? modelEndpointForEngine(agentosModel, harnessEngine)
    : undefined;
  if (settings.source === 'agentos' && agentosModel && !modelEndpoint) {
    throw new Error('The selected engine does not support this model protocol.');
  }
  const selection = skillSelectionForInput(input);
  if (selection.required.length) {
    const available = new Set((await listSkills(token ?? settings.bearerToken)).map((skill) => skill.skillId));
    selection.required = selection.required.filter((reference) => available.has(reference.skillId));
  }
  const steerTarget = options.automaticSteerTargetRunId || options.steerTargetRunId;
  if (steerTarget) {
    const commandId = options.commandId ?? secureRandomUuid();
    const response = await fetch(apiUrl(`/v1/threads/${encodeURIComponent(threadId)}/commands`), {
      method: 'POST',
      signal: options.signal,
      headers: {'Content-Type': 'application/json', ...authHeaders(token ?? settings.bearerToken)},
      body: JSON.stringify({
        kind: 'write', version: 3, type: 'submit_turn',
        commandId, expectedRevision: options.expectedRevision ?? 0,
        input, skillSelection: selection, queueMode: 'steer', runId: steerTarget,
        inputContentParts: encodeInputImages(inputImages),
        ...(options.automaticSteerTargetRunId ? {
          state: {automaticSteering: true, dispatchDecision: options.dispatchDecision},
        } : {}),
      }),
    });
    if (response.status === 400) {
      const receipt = await response.clone().json().catch(() => null);
      if (receipt?.status === 'rejected' && receipt.commandId === commandId) return receipt;
    }
    return readJson<CommandReceipt>(response);
  }
  const visionAssistance = harnessEngine === 'agentos' && settings.source === 'agentos'
    ? {
        mode: settings.visionMode,
        modelId: settings.visionModelId,
        models: (options.availableModels ?? []).filter((model) =>
          supportsEngineProtocol(model) &&
          (model.capabilities.vision || model.input.includes('image')) &&
          model.output.includes('text') &&
          settings.llms.some((profile) => profile.enabled && profile.source === 'agentos' && (profile.agentosModelId || profile.model) === model.id),
        ).map((model) => ({
          id: model.id,
          contextWindowSize: model.contextWindowSize,
          maxOutputTokens: model.maxOutputTokens,
        })),
      }
    : { mode: 'off', models: [] };
  // Model metadata is safe to expose in activity and checkpoints. Credentials
  // travel separately with the trusted LLM configuration.
  const subagentModels = harnessEngine === 'agentos' ? settings.llms.flatMap((profile) => {
    if (!profile.enabled) return [];
    const model = profile.source === 'agentos'
      ? (options.availableModels ?? []).find((entry) => entry.id === (profile.agentosModelId || profile.model))
      : undefined;
    if (profile.source === 'agentos' && (!model || !supportsEngineProtocol(model) ||
        !model.input.includes('text') || !model.output.includes('text'))) return [];
    return [{
      id: profile.id,
      name: profile.name,
      source: profile.source,
      model: profile.source === 'agentos' ? model!.id : profile.model,
      baseUrl: profile.source === 'agentos' && isRemoteWebShellApp()
        ? LOCAL_GATEWAY_MODEL_ENDPOINT : profile.endpoint,
      contextWindowSize: model?.contextWindowSize || profile.contextWindowSize,
      maxTokens: modelOutputBudget(profile, model),
      temperature: profile.temperature,
      topP: profile.topP,
      supportsToolCall: model?.capabilities.tool_call ?? true,
      supportsReasoning: model?.capabilities.reasoning ?? profile.reasoning,
      supportsStreaming: model?.capabilities.stream ?? profile.stream,
      enableReasoning: profile.reasoning,
      stream: profile.stream,
    }];
  }) : [];
  const approvalMode = !cloudAgentOSGateway && harnessEngine === 'agentos'
    ? (options.permissionMode === 'review' ? 'systemOne' : 'fullAccess')
    : settings.approvalMode;
  if ((await getHarnessAccessMode()) === 'remote') {
    if (settings.source !== 'agentos' || !settings.agentosModelId) {
      throw new Error('远程任务需要设备当前账号提供的模型 ID');
    }
    const response = await fetch(apiUrl(`/v1/threads/${encodeURIComponent(threadId)}/commands`), {
      method: 'POST',
      signal: options.signal,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        kind: 'write', version: 3, type: 'submit_turn',
        commandId: options.commandId ?? secureRandomUuid(),
        expectedRevision: remoteExpectedRevision(options.expectedRevision),
        input, skillSelection: selection, modelId: settings.agentosModelId,
        visionAssistance,
        subagentModelIds: subagentModels.filter((model) => model.source === 'agentos').map((model) => model.model),
        toolPolicy: {
          allowedToolIds: null,
          deniedToolIds: [],
          approvalMode,
          requireApprovalForSideEffects: approvalMode !== 'fullAccess',
        },
        ...(harnessEngine === 'agentos' && settings.decisionModelId.trim()
          ? {
              decisionModelConfigOverride: {
                modelId: settings.decisionModelId,
                toolSelectionEnabled: settings.systemOneToolSelectionEnabled,
                contextWindowSize: options.decisionModel?.contextWindowSize,
              },
            }
          : {}),
        limits: {
          continuous: true,
          maxDurationMs: 1_800_000,
          maxTotalDurationMs: 0,
        },
        queueMode: options.queueMode ?? 'append',
        ...(options.workspaceId ? { workspaceId: options.workspaceId } : {}),
      }),
    });
    return readJson<CommandReceipt>(response);
  }
  const maxTokens = modelOutputBudget(settings, agentosModel);
  const modelKitCapabilities = agentosModel
    ? {
        contextWindowSize: agentosModel.contextWindowSize,
        maxOutputTokens: agentosModel.maxOutputTokens,
        vision: agentosModel.capabilities.vision,
        toolCall: agentosModel.capabilities.tool_call,
        stream: agentosModel.capabilities.stream,
        reasoning: agentosModel.capabilities.reasoning,
        input: agentosModel.input,
        output: agentosModel.output,
      }
    : undefined;
  const response = await fetch(
    apiUrl(`/v1/threads/${encodeURIComponent(threadId)}/commands`),
    {
      method: 'POST',
      signal: options.signal,
      headers: {
        'Content-Type': 'application/json',
        ...authHeaders(token ?? settings.bearerToken),
      },
      body: JSON.stringify({
        kind: 'write',
        version: 3,
        expectedRevision: options.expectedRevision ?? 0,
        type: 'submit_turn',
        ...(cloudAgentOSGateway ? { harnessEngine } : {}),
        commandId: options.commandId ?? secureRandomUuid(),
        threadId,
        input,
        skillSelection: selection,
        inputContentParts: encodeInputImages(inputImages),
        state: options.desktopPanels ? {desktopPanels: true} : {},
        llmConfigOverride: {
          provider: settings.source === 'agentos' ? 'agentos' : 'openai-compatible',
          baseUrl: settings.source === 'agentos' && isRemoteWebShellApp()
            ? LOCAL_GATEWAY_MODEL_ENDPOINT
            : settings.endpoint,
          apiKey: !cloudAgentOSGateway && settings.source === 'agentos'
            ? agentosToken || undefined
            : undefined,
          ...(!cloudAgentOSGateway && agentosToken && harnessEngine === 'agentos' ? {
            auxiliaryCredentials: Object.fromEntries(subagentModels
              .filter((model) => model.source === 'agentos')
              .map((model) => [model.id, agentosToken])),
          } : {}),
          model: settings.model,
          providerOptions: {
            visionAssistance,
            subagentModels,
            stream: settings.stream,
            enableReasoning: settings.reasoning,
            enableThinking: settings.reasoning,
            ...(modelEndpoint ? { modelKitEndpointProtocol: modelEndpoint } : {}),
            ...(modelKitCapabilities ? { modelKitCapabilities } : {}),
          },
          temperature: settings.temperature,
          maxTokens,
          contextWindowSize: settings.contextWindowSize,
          topP: settings.topP,
          supportsToolCall: modelKitCapabilities?.toolCall ?? true,
          supportsReasoning: modelKitCapabilities?.reasoning ?? settings.reasoning,
        },
        ...(harnessEngine === 'agentos' && settings.decisionModelId.trim()
          ? {
              decisionModelConfigOverride: {
                modelId: settings.decisionModelId,
                toolSelectionEnabled: settings.systemOneToolSelectionEnabled,
                contextWindowSize: options.decisionModel?.contextWindowSize,
              },
            }
          : {}),
        toolPolicy: {
          allowedToolIds: null,
          deniedToolIds: [],
          approvalMode,
          requireApprovalForSideEffects: approvalMode !== 'fullAccess',
        },
        limits: {
          maxDurationMs: 1_800_000,
          maxTotalDurationMs: 0,
          continuous: true,
          toolTimeoutMs: 300_000,
          maxAgentTurns: 50,
          maxToolCalls: 100,
          maxContextTokens: 0,
          maxOutputTokens: maxTokens,
          maxToolSchemaTokens: 8_192,
          maxToolResultTokens: 16_384,
          maxExposedTools: 64,
          maxParallelism: 1,
          maxPlanRevisions: 3,
          maxTotalInputTokens: 0,
          maxTotalOutputTokens: 0,
          maxTotalTokens: 0,
        },
        queueMode: options.queueMode ?? 'append',
        ...(options.workspaceId ? { workspaceId: options.workspaceId } : {}),
      }),
    },
  );
  return readJson<CommandReceipt>(response);
}

export async function sendCommand(
  threadId: string,
  token: string,
  command: Record<string, unknown>,
  signal?: AbortSignal,
): Promise<CommandReceipt> {
  const response = await fetch(
    apiUrl(`/v1/threads/${encodeURIComponent(threadId)}/commands`),
    {
      method: 'POST',
      signal,
      headers: {
        'Content-Type': 'application/json',
        ...authHeaders(token),
      },
      body: JSON.stringify({
        kind: 'write',
        version: 3,
        commandId: secureRandomUuid(),
        threadId,
        ...command,
      }),
    },
  );
  return readJson<CommandReceipt>(response);
}

export async function getRunResult(
  runId: string,
  token: string,
  signal?: AbortSignal,
): Promise<HarnessResult> {
  const response = await fetch(apiUrl(`/v1/runs/${encodeURIComponent(runId)}/result`), {
    headers: authHeaders(token),
    signal,
  });
  return readJson<HarnessResult>(response);
}

export async function streamEvents(options: {
  threadId: string;
  runId: string;
  afterSequence: number;
  token: string;
  signal: AbortSignal;
  onEvent: (event: HarnessEvent) => boolean | void;
}): Promise<void> {
  const { threadId, runId, afterSequence, token, signal, onEvent } = options;
  const response = await fetch(
    apiUrl(
      `/v1/threads/${encodeURIComponent(threadId)}/events?afterSequence=${afterSequence}&runId=${encodeURIComponent(runId)}`,
    ),
    {
      headers: { Accept: 'text/event-stream', ...authHeaders(token) },
      signal,
    },
  );
  if (!response.ok || !response.body) {
    throw new Error(`无法订阅 Harness 事件流（${response.status}）`);
  }

  await consumeHarnessEventStream(response.body, onEvent);
}
