import type { LlmProfile } from './types';

export function hasChangedRunModel(
  selectedModelId: string,
  runModelId?: string | null,
): boolean {
  return Boolean(selectedModelId && runModelId && selectedModelId !== runModelId);
}

export function resolveThreadProfileId(
  profiles: LlmProfile[],
  defaultId: string,
  selection?: string,
  savedModelId?: string | null,
): string {
  if (selection?.startsWith('modelkit:')) {
    const modelId = selection.slice('modelkit:'.length);
    const profile = profiles.find((item) => item.source !== 'manual' && item.agentosModelId === modelId)
      ?? profiles.find((item) => item.source === 'agentos' && item.model === modelId);
    return profile?.enabled ? profile.id : '';
  }

  const modelId = selection === undefined ? savedModelId : undefined;
  const profile = modelId
    ? profiles.find(item => item.model === modelId || item.agentosModelId === modelId)
    : profiles.find(item => item.id === (selection ?? defaultId));
  return profile?.enabled ? profile.id : '';
}
