import { Modality, ModelBillingType, ModelSource, ModelTask, type ModelInfo } from 'agentos-sdk-ts';
import type { LlmProfile } from './types';

export type DecisionModelOption = Pick<ModelInfo, 'id' | 'name' | 'alias' | 'description' | 'contextWindowSize'>;

function catalogModalities(value: unknown): Modality[] {
  const values = Array.isArray(value) ? value : [];
  const modalities = values
    .map((item: unknown) => String(item ?? '').toLowerCase())
    .filter((item): item is Modality => Object.values(Modality).some((modality) => modality === item));
  return modalities.length ? modalities : [Modality.text];
}

function nonBlankString(value: unknown): string | undefined {
  return typeof value === 'string' ? value.trim() || undefined : undefined;
}

export async function loadModelKitCatalog(gatewayUrl: string, bearerToken: string) {
  const response = await fetch(`${gatewayUrl.replace(/\/+$/, '')}/modelkit/models`, {
    headers: { Authorization: `Bearer ${bearerToken}` },
  });
  if (!response.ok) throw new Error(`AgentOS model request failed (${response.status})`);
  const payload: unknown = await response.json();
  if (!Array.isArray(payload)) throw new Error('AgentOS returned an invalid model list');

  const models: CatalogModel[] = [];
  const decisionModels: DecisionModelOption[] = [];
  for (const item of payload) {
    if (!item || typeof item !== 'object') continue;
    const model = item as Record<string, unknown>;
    const { id, task } = model;
    // Only explicitly classified models are eligible for chat or decisions.
    if (typeof id !== 'string' || !id.trim() || (task !== ModelTask.chat && task !== ModelTask.decision)) continue;
    const contextWindowSize = typeof model.contextWindowSize === 'number' && model.contextWindowSize > 0
      ? model.contextWindowSize : undefined;
    const name = typeof model.name === 'string' ? model.name : id;
    const alias = typeof model.alias === 'string' ? model.alias : '';
    const description = typeof model.description === 'string' ? model.description : undefined;
    if (task === ModelTask.decision) {
      decisionModels.push({ id, name, alias, description, contextWindowSize });
      continue;
    }

    const isRemote = model.isRemote === true;
    const isCustom = model.isCustom === true;
    const isAppModel = model.isAppModel === true;
    const reportedSource = nonBlankString(model.source)?.toLowerCase();
    const source = Object.values(ModelSource).find((value) => value === reportedSource) ??
      (isAppModel ? ModelSource.app : !isRemote ? ModelSource.local : isCustom ? ModelSource.custom : ModelSource.platform);
    const reportedBilling = nonBlankString(model.billingType)?.toLowerCase();
    const endpoints = Array.isArray(model.modelEndpoints) ? model.modelEndpoints : model.endpointProtocol;
    const singleEndpoint = nonBlankString(endpoints);
    // An explicit empty list means the gateway advertises no supported protocol.
    const modelEndpoints = Array.isArray(endpoints)
      ? [...new Set(endpoints.map(nonBlankString).filter((value) => value !== undefined))]
      : singleEndpoint ? [singleEndpoint] : undefined;
    const capabilities = model.capabilities as Partial<Record<keyof ModelInfo['capabilities'], unknown>> | undefined;
    models.push({
      id, name, alias, description, task, contextWindowSize, modelEndpoints,
      source, isRemote, isCustom, isAppModel,
      provider: nonBlankString(model.provider),
      appBundleId: nonBlankString(model.appBundleId),
      appName: nonBlankString(model.appName),
      billingType: Object.values(ModelBillingType).find((value) => value === reportedBilling),
      cardName: nonBlankString(model.cardName),
      planNameZh: nonBlankString(model.planNameZh),
      planNameEn: nonBlankString(model.planNameEn),
      maxOutputTokens: typeof model.maxOutputTokens === 'number' ? model.maxOutputTokens : undefined,
      input: catalogModalities(model.input),
      output: catalogModalities(model.output),
      declaredToolCallSupport: declaredToolCallSupport(capabilities),
      capabilities: {
        stream: capabilities?.stream === undefined || capabilities.stream === true,
        tool_call: capabilities?.tool_call === true,
        reasoning: capabilities?.reasoning === true,
        vision: capabilities?.vision === true,
      },
    });
  }
  return { models, decisionModels };
}

export const defaultMaxTokens = 4096;

export function modelOutputBudget(
  profile: Pick<LlmProfile, 'maxTokens' | 'source' | 'maxTokensMode'>,
  model?: Pick<ModelInfo, 'maxOutputTokens'> | null,
): number {
  const limit = model?.maxOutputTokens;
  if (profile.source !== 'agentos' || !Number.isSafeInteger(limit) || limit! <= 0) return profile.maxTokens;
  // Old ModelKit profiles inherited 4096 and had no editable output field.
  const inherit = profile.maxTokensMode === 'modelkit' ||
    (profile.maxTokensMode == null && profile.maxTokens === defaultMaxTokens);
  return inherit ? limit! : Math.min(profile.maxTokens, limit!);
}

export const modelOrigins = ['local', 'remote-custom', 'remote-system', 'app'] as const;
export type ModelOrigin = (typeof modelOrigins)[number];

export interface CatalogModel extends ModelInfo {
  // The SDK's normalized tool_call also becomes false for missing capabilities.
  declaredToolCallSupport?: boolean;
}

export function declaredToolCallSupport(capabilities: unknown): boolean | undefined {
  if (!capabilities || typeof capabilities !== 'object' || !('tool_call' in capabilities)) return undefined;
  return typeof capabilities.tool_call === 'boolean' ? capabilities.tool_call : undefined;
}

export interface ModelBadge {
  label: string;
  title?: string;
  benefitCard?: boolean;
}

interface ModelSubmenu {
  id: string;
  kind: 'benefit-card' | 'pay-as-you-go' | 'app';
  label: string;
  title?: string;
}

export interface ComposerLlmOption {
  id: string;
  label: string;
  detail?: string;
  description?: string;
  badge?: ModelBadge;
  submenu?: ModelSubmenu;
  modelEndpoint?: string;
  contextWindowSize?: number;
  origin: ModelOrigin;
  supportsImageInput?: boolean;
  supportsToolCall?: boolean;
  modelId?: string;
}

export interface ComposerLlmGroup {
  origin: ModelOrigin;
  label: string;
  options: ComposerLlmOption[];
}

export type ComposerModelMenuEntry =
  | { kind: 'model'; option: ComposerLlmOption }
  | { kind: 'submenu'; submenu: ModelSubmenu; options: ComposerLlmOption[] };

const originBySource: Record<ModelInfo['source'], ModelOrigin> = {
  local: 'local',
  custom: 'remote-custom',
  platform: 'remote-system',
  app: 'app',
};

const billingOrder: Record<NonNullable<ModelInfo['billingType']>, number> = {
  free: 0,
  'in plan': 1,
  'pay as you go': 2,
  'benefit card': 4,
};

export function agentOSModelOrigin(model: ModelInfo): ModelOrigin {
  return originBySource[model.source];
}

export function agentOSModelSubmenu(
  model: ModelInfo,
  labels: { benefitCardPayAsYouGo: string; payAsYouGo: string; app: string },
): ModelSubmenu | undefined {
  if (model.source === 'platform' && model.billingType === 'benefit card') {
    const name = model.cardName?.trim();
    return {
      id: `benefit-card:${name || ''}`,
      kind: 'benefit-card',
      label: name || labels.benefitCardPayAsYouGo,
      title: name ? `${name} · ${labels.benefitCardPayAsYouGo}` : undefined,
    };
  }
  if (model.source === 'platform' && model.billingType === 'pay as you go') {
    return { id: 'pay-as-you-go', kind: 'pay-as-you-go', label: labels.payAsYouGo };
  }
  if (model.source === 'app') {
    const bundle = model.appBundleId?.trim();
    const name = model.appName?.trim();
    return {
      id: `app:${bundle ? `bundle:${bundle}` : `name:${name || ''}`}`,
      kind: 'app',
      label: name || bundle || labels.app,
      title: bundle,
    };
  }
  return undefined;
}

export function composerModelMenuEntries(options: readonly ComposerLlmOption[]): ComposerModelMenuEntry[] {
  const entries: ComposerModelMenuEntry[] = [];
  const submenuOptions = new Map<string, ComposerLlmOption[]>();
  for (const option of options) {
    if (!option.submenu) {
      entries.push({ kind: 'model', option });
      continue;
    }
    const existing = submenuOptions.get(option.submenu.id);
    if (existing) {
      existing.push(option);
      continue;
    }
    const members = [option];
    submenuOptions.set(option.submenu.id, members);
    entries.push({ kind: 'submenu', submenu: option.submenu, options: members });
  }
  return entries;
}

export function matchesAgentOSModel(profile: LlmProfile, modelId: string): boolean {
  return profile.source === 'agentos' &&
    (profile.agentosModelId === modelId || profile.model === modelId);
}

export function orderedChatModels(models: readonly CatalogModel[]): CatalogModel[] {
  return models.filter((model) => model.task === ModelTask.chat).sort((left, right) => {
    const originOrder = modelOrigins.indexOf(agentOSModelOrigin(left)) -
      modelOrigins.indexOf(agentOSModelOrigin(right));
    if (originOrder !== 0) return originOrder;

    if (left.source === 'platform') {
      const leftBilling = left.billingType ? billingOrder[left.billingType] : 3;
      const rightBilling = right.billingType ? billingOrder[right.billingType] : 3;
      return leftBilling - rightBilling || (left.cardName ?? '').localeCompare(right.cardName ?? '');
    }
    if (left.source === 'app') {
      return (left.appName || left.appBundleId || '').localeCompare(right.appName || right.appBundleId || '');
    }
    return 0;
  });
}

export function selectableAgentOSModels(models: readonly CatalogModel[], profiles: readonly LlmProfile[]) {
  return models.flatMap((model) => {
    const configured = profiles.find((profile) => matchesAgentOSModel(profile, model.id));
    return configured?.enabled === false ? [] : [{ model, configured }];
  });
}
