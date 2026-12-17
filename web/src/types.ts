export type ChatRole = 'user' | 'assistant';

export type RunStatus =
  | 'idle'
  | 'queued'
  | 'running'
  | 'waitingForApproval'
  | 'paused'
  | 'completed'
  | 'failed'
  | 'cancelled';

export interface ChatMessage {
  id: string;
  role: ChatRole;
  content: string;
  createdAt: string;
  steerCommandId?: string;
  steerDelivery?: string;
  steeredAt?: string;
  images?: ChatImageAttachment[];
  outcome?: ChatMessageOutcome;
  runId?: string;
  turnId?: string;
}

export interface ChatImageAttachment {
  id: string;
  name: string;
  mimeType: string;
  dataUrl: string;
}

export interface QueuedDraft {
  automaticSteerTargetRunId?: string;
  manualSteerTargetRunId?: string;
  manualSteerSentAt?: string;
  dispatchDecision?: import('./steerDecision').DispatchDecision;
  commandId?: string;
  deliveryError?: string;
  id: string;
  content: string;
  createdAt: string;
  images?: ChatImageAttachment[];
}

export interface EditingQueuedDraft {
  originalDraft?: QueuedDraft;
  previousInput?: string;
  previousImages?: ChatImageAttachment[];
  id: string;
  createdAt: string;
  index: number;
}

export interface ComposerDraftSnapshot {
  input: string;
  images: ChatImageAttachment[];
  queuedDrafts: QueuedDraft[];
  editingDraft: EditingQueuedDraft | null;
}

export interface ChatMessageOutcome {
  status: 'failed';
  runId: string;
  errorCode?: string;
  errorMessage?: string;
  toolFailures?: ChatMessageToolFailure[];
}

export interface ChatMessageToolFailure {
  toolId: string;
  functionName: string;
  status: string;
  errorCode?: string;
  errorMessage?: string;
  sideEffectStatus?: string;
}

export interface HarnessEvent {
  eventId: string;
  threadId: string;
  turnId?: string | null;
  runId?: string | null;
  stepId?: string | null;
  callId?: string | null;
  sequence: number;
  timestamp: string;
  type: string;
  lifecycle: string;
  data: Record<string, unknown>;
}

export interface CommandReceipt {
  commandId: string;
  revision?: number;
  status: string;
  threadId?: string | null;
  turnId?: string | null;
  runId?: string | null;
  reason?: string | null;
}

export interface HarnessResult {
  runId: string;
  status: string;
  output?: string | null;
  error?: { code?: string; message?: string } | null;
  usage?: {
    inputTokens?: number;
    outputTokens?: number;
    totalTokens?: number;
  } | null;
  toolCalls?: unknown[];
  steps?: unknown[];
  summary?: HarnessRunSummary;
  verification?: VerificationResult | null;
}

export interface VerificationResult {
  status: 'pass' | 'fail' | 'unknown';
  summary?: string | null;
  checks: {
    id: string;
    description: string;
    status: 'pass' | 'fail' | 'unknown';
    evidenceRefs: string[];
    detail?: string | null;
  }[];
}

export type LanguagePreference = 'system' | 'en' | 'zh';

export type ThemePreference = 'system' | 'light' | 'dark';

export type HarnessEngineId = 'agentos' | 'codex' | 'deepseek';

export interface HarnessRuntimeInfo {
  status: 'starting' | 'ready' | 'switching' | string;
  engine: HarnessEngineId;
  activeEngine?: HarnessEngineId;
  availableEngines: HarnessEngineId[];
  switching: boolean;
}

export interface HarnessEngineSwitchResult {
  status: 'switched' | 'unchanged' | 'failed' | string;
  engine: HarnessEngineId;
  activeEngine?: HarnessEngineId;
  previousEngine?: HarnessEngineId;
  requestedEngine?: HarnessEngineId;
  message?: string;
}

export interface AppearanceSettings {
  language: LanguagePreference;
  theme: ThemePreference;
}

export interface LlmProfile {
  id: string;
  name: string;
  source: 'manual' | 'agentos';
  enabled: boolean;
  agentosModelId?: string;
  endpoint: string;
  model: string;
  maxTokens: number;
  maxTokensMode?: 'modelkit' | 'custom';
  contextWindowSize: number;
  temperature: number;
  topP: number;
  stream: boolean;
  reasoning: boolean;
}

export interface ToolProfile {
  id: string;
  name: string;
  alias?: string;
  description?: string;
  status?: string;
  source: 'agentos';
  enabled: boolean;
}

export interface HarnessSettings {
  source: 'manual' | 'agentos';
  enabled: boolean;
  agentosModelId?: string;
  endpoint: string;
  model: string;
  maxTokens: number;
  maxTokensMode?: 'modelkit' | 'custom';
  contextWindowSize: number;
  temperature: number;
  topP: number;
  approvalMode: 'onRisk' | 'ask' | 'fullAccess';
  stream: boolean;
  reasoning: boolean;
  visionMode: 'auto' | 'model' | 'off';
  visionModelId: string;
  decisionModelId: string;
  systemOneToolSelectionEnabled: boolean;
  bearerToken: string;
  appearance: AppearanceSettings;
  llms: LlmProfile[];
  activeLlmId: string;
  tools: ToolProfile[];
  disabledToolIds: string[];
}

export interface ThreadRecord {
  harnessEngine?: HarnessEngineId;
  historyPending?: boolean;
  modelId?: string | null;
  id: string;
  revision?: number;
  title: string;
  updatedAt: string;
  messages: ChatMessage[];
  customTitle?: boolean;
  workspaceId?: string | null;
  workspaceBindingVersion?: number;
  activeRunId?: string | null;
  queuedCommandCount?: number;
  hasPausedRun?: boolean;
  runSummaries?: HarnessRunSummary[];
}

export interface HumanInputRequest {
  threadId: string;
  runId: string;
  stepId: string;
  prompt: string;
  bindingHash?: string;
  expiresAt?: string | null;
}

export interface HarnessRunSummary {
  runId: string;
  threadId?: string | null;
  turnId?: string | null;
  modelId?: string | null;
  status: string;
  createdAt?: string | null;
  startedAt?: string | null;
  completedAt?: string | null;
  lastActivityAt?: string | null;
  executionDurationMs?: number | null;
  executionActiveSince?: string | null;
  modelCalls: number;
  modelInputTokens?: number | null;
  modelOutputTokens?: number | null;
  modelTotalTokens?: number | null;
  toolCalls: number;
  toolCompleted: number;
  toolFailed: number;
  toolCancelled: number;
  hasDesktopPanelActions?: boolean;
  autoResumePending?: boolean;
  segmentIndex?: number;
  continuationReason?: string | null;
  pendingApproval?: ApprovalRequest | null;
  pendingHumanInput?: HumanInputRequest | null;
}

export interface HarnessWorkspace {
  workspaceId: string;
  name: string;
  rootPath?: string;
  folderPaths?: string[];
  revision: number;
  createdAt: string;
  updatedAt: string;
  archivedAt?: string | null;
}

export interface HarnessThreadSnapshot {
  harnessEngine?: HarnessEngineId;
  chatActivityAt?: string;
  preview?: string;
  modelId?: string | null;
  threadId: string;
  revision?: number;
  title?: string;
  updatedAt: string;
  activeRunId?: string | null;
  queuedCommandCount?: number;
  runCount?: number;
  hasPausedRun?: boolean;
  runSummaries?: HarnessRunSummary[];
  supersededTurnIds?: string[];
  workspaceContext?: {
    workspaceId: string;
    workspaceRevision?: number;
    canonicalRoot?: string;
    workingDirectory?: string;
  } | null;
  workspaceBindingVersion?: number;
  messages: Array<{
    role: string;
    content?: string;
    contentParts?: unknown[];
    metadata?: Record<string, unknown>;
  }>;
}

export interface ApprovalRequest {
  threadId?: string;
  runId: string;
  callId: string;
  toolId: string;
  functionName: string;
  riskLevel?: string;
  reason?: string;
  bindingHash?: string;
  authorizationScopeHash?: string;
  operationPreview?: {summary: string; affectedResources?: string[]; change?: string; reversible?: boolean | null; diff?: string};
  functionCall?: { arguments?: Record<string, unknown> };
  inputSchema?: Record<string, unknown>;
  expiresAt?: string | null;
  authorization?: {
    classifier?: string;
    modelId?: string;
    decision?: string;
    confidence?: number;
  };
}
