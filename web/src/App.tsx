import { ApprovalPreview } from './ApprovalPreview';
import { VerificationView, verificationLabel } from './VerificationView';
import { ToolProgressView } from './ToolProgressView';
import { anchoredMenuPosition } from './anchoredMenu';
import { ComposerModelPicker, ModelCatalogBadge } from './ComposerModelPicker';
import { withoutSupersededTurnMessages } from './threadReconciliation';
import { SkillLibraryPanel, useSkillPicker } from './SkillLibrary';
import { businessErrorMessage } from './errorPresentation';
import { hasChangedRunModel, resolveThreadProfileId } from './threadModel';
import { defaultMaxTokens, modelOutputBudget, agentOSModelOrigin, agentOSModelSubmenu, matchesAgentOSModel, modelOrigins, orderedChatModels, selectableAgentOSModels, type ComposerLlmGroup, type ComposerLlmOption, type ModelBadge, type ModelOrigin } from './modelCatalog';
import { canDecideSteering, sameSteeringTarget, decideSteering, steerDecisionDetail, type AutomaticSteerState, type DispatchDecision } from './steerDecision';
import { timelineForMessage, showSteeredRun } from './steerPresentation';
import { compareChatRecency, findBlankThread, isReusableBlankThread, removeBootstrapPlaceholder, selectStartupChat } from './threadLifecycle';
import { retryUntilSuccess } from './startupRecovery';
import type { HumanInputRequest } from './types';
import { queueBlockReason, requireAcceptedReceipt, deliverQueuedDraft, RejectedDelivery } from './chatInteraction';
import { DesktopFileBrowser } from './DesktopFileBrowser';
import { desktopActionFromEvent, type DesktopAction } from './desktopActions';
import { useDesktopWorkspacePanels } from './useDesktopWorkspacePanels';
import './desktopPanels.css';
import {
  Activity,
  AlertCircle,
  ArrowUp,
  Bot,
  BookOpen,
  Check,
  ChevronDown,
  ChevronRight,
  ChevronUp,
  Clock3,
  Code2,
  Copy,
  CornerDownLeft,
  Cpu,
  ExternalLink,
  FileText,
  Folder,
  FolderOpen,
  Gauge,
  GitBranch,
  Globe2,
  GripVertical,
  Image as ImageIcon,
  Laptop,
  LoaderCircle,
  Menu,
  MessageSquare,
  Moon,
  MoreHorizontal,
  Palette,
  Pencil,
  Play,
  Plus,
  RefreshCw,
  Square,
  Settings2,
  ShieldCheck,
  Shield,
  SlidersHorizontal,
  Sparkles,
  Sun,
  Terminal,
  Trash2,
  Wrench,
  X,
} from 'lucide-react';
import { Fragment, lazy, Suspense, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type PointerEvent as ReactPointerEvent } from 'react';
import { createPortal } from 'react-dom';
import { apiUrl, agentOSModelExecutionEndpoint, checkHealth, cloudAgentOSGateway, cloudAppearanceSettings, cloudRuntimePreferences, createWorkspace, deleteThread as deleteThreadApi, forkThread as forkThreadApi, getHarnessAccessMode, getHarnessRuntime, getHarnessToolSettings, getRunResult, HarnessApiError, listThreads, listWorkspaces, modelEndpointForEngine, readThread, renameThread as renameThreadApi, sendCommand, setThreadWorkspace, streamEvents, submitTurn, supportsEngineProtocol, switchCloudThreadEngine, switchHarnessEngine, updateHarnessToolSettings, updateWorkspace, usesAgentOSGatewayAuth } from './api';
import { useAgentOSConnection, type AgentOSConnectionSnapshot } from './agentos';
import { isHarnessDesktopRuntime, isShellResumeMessage, openExternalUrl, openWorkspaceDirectory, pickWorkspaceDirectory, postHarnessHostMessage } from './shellBridge';
import { waitForHarnessRunOutcome, observeRunCompletion, replayRunHistory, followRunEvents, followTraceEvents, traceStatusForEvent, confirmRunControl, isRunTransportError, recoverRunTransportFailure } from './event_stream';
import {
  applyRunTimelineEvent,
  applyRunTimelineHistoryEvent,
  applyVerificationSnapshot,
  createRunTimeline,
  groupRunTimelineItems,
  pauseRunTimeline,
  reconcileRunSummary,
  runDurationMs,
  timelineItemDurationMs,
  shouldShowThinkingPlaceholder,
  settleRunTimeline,
  settleRunTimelineFromSummary,
  toggleRunTimeline,
  toggleRunTimelineItem,
  type RunTimeline,
  type RunTimelineItem,
} from './runTimeline';
import type {
  ApprovalRequest,
  ChatMessage,
  ChatImageAttachment,
  ChatMessageOutcome,
  ChatMessageToolFailure,
  ComposerDraftSnapshot,
  HarnessEngineId,
  HarnessEvent,
  HarnessResult,
  HarnessRunSummary,
  HarnessSettings,
  HarnessThreadSnapshot,
  HarnessWorkspace,
  LanguagePreference,
  LlmProfile,
  RunStatus,
  ToolProfile,
  ThreadRecord,
  ThemePreference,
  QueuedDraft,
} from './types';
import type { ModelInfo } from 'agentos-sdk-ts';
import { createUuid } from './ids';
import { hasComposerContent, resolveComposerAction, resolveComposerIcon, canSteerDraft } from './composerAction';
import { prepareEditedResend } from './editedResend';
import { applySidebarOrder, insertSidebarEntry, parseSidebarOrder, SIDEBAR_ORDER_KEY } from './sidebarOrder';
import { useSidebarPointerDrag } from './useSidebarPointerDrag';
import { VisionModelSelect } from './VisionModelSelect';
import { deleteComposerDraft, emptyComposerDraft, readComposerDrafts, writeComposerDraft } from './composerDraftStore';

const SETTINGS_KEY = 'agentos-harness-web-settings';
const LAST_CHAT_KEY = 'agentos-harness-last-chat-v1';
const LEGACY_THREADS_KEY = 'agentos-harness-web-threads';
const UNREAD_THREADS_KEY = 'agentos-harness-unread-threads';
const THREAD_PERMISSION_MODES_KEY = 'agentos-harness-thread-permission-modes-v1';
const SIDEBAR_WORKSPACES_COLLAPSED_KEY = 'agentos-harness-sidebar-workspaces-collapsed';
const SIDEBAR_CHATS_COLLAPSED_KEY = 'agentos-harness-sidebar-chats-collapsed';
const SIDEBAR_MIN_WIDTH = 240;
const SIDEBAR_MAX_WIDTH = 480;
const TRACE_MIN_WIDTH = 280;
const TRACE_MAX_WIDTH = 560;
const MIN_CONVERSATION_WIDTH = 360;
const DEFAULT_TRACE_WIDTH = 352;
const MAX_IMAGE_COUNT = 4;
const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
const harnessLogoUrl = `${import.meta.env.BASE_URL}agentos-harness-logo.png`;
const DesktopTerminalPanel = lazy(() => import('./DesktopTerminalPanel'));

type SplitterKind = 'sidebar' | 'trace';
type PermissionMode = 'trust' | 'review';
type WorkspaceDialogState = {
  workspace?: HarnessWorkspace;
  name: string;
  folderPaths: string[];
  nameManuallyEdited: boolean;
};
type ThreadDialogState =
  | { kind: 'rename'; threadId: string; title: string }
  | { kind: 'delete'; threadId: string; title: string }
  | { kind: 'branch'; sourceThreadId: string; throughTurnId: string; targetId: string; title: string }
  | null;

function clampNumber(value: number, minimum: number, maximum: number): number {
  return Math.min(maximum, Math.max(minimum, value));
}

function readUnreadThreadIds(): Set<string> {
  try {
    const value = JSON.parse(localStorage.getItem(UNREAD_THREADS_KEY) || '[]');
    return new Set(Array.isArray(value) ? value.filter((item): item is string => typeof item === 'string') : []);
  } catch {
    return new Set();
  }
}

function readThreadPermissionModes(): Record<string, PermissionMode> {
  const stored = readStored<Record<string, unknown>>(THREAD_PERMISSION_MODES_KEY, {});
  if (!stored || typeof stored !== 'object' || Array.isArray(stored)) return {};
  return Object.fromEntries(
    Object.entries(stored).filter((entry): entry is [string, PermissionMode] =>
      entry[1] === 'trust' || entry[1] === 'review'),
  );
}

function workspaceFolderName(path: string): string {
  return path.replace(/[\\/]+$/, '').split(/[\\/]/).filter(Boolean).at(-1) || path;
}

const defaultLlmProfile: LlmProfile = {
  id: 'llm-deepseek-chat',
  name: 'DeepSeek Chat',
  source: 'manual',
  enabled: true,
  endpoint: 'https://api.deepseek.com/v1',
  model: 'deepseek-chat',
  maxTokens: defaultMaxTokens,
  contextWindowSize: 32768,
  temperature: 0.7,
  topP: 1,
  stream: true,
  reasoning: false,
};

const emptyLlmProfile: LlmProfile = {
  ...defaultLlmProfile,
  id: '',
  name: '',
  source: 'manual',
  endpoint: '',
  model: '',
};

const defaultSettings: HarnessSettings = {
  ...emptyLlmProfile,
  approvalMode: 'onRisk',
  visionMode: 'auto',
  visionModelId: '',
  decisionModelId: '',
  systemOneToolSelectionEnabled: true,
  bearerToken: '',
  appearance: {
    language: 'system',
    theme: 'light',
  },
  llms: [],
  activeLlmId: '',
  tools: [],
  disabledToolIds: [],
};

export const uiCopy = {
  zh: {
    newThread: '新聊天',
    openHarness: '在完整 Harness 中打开',
    restoringSession: '正在恢复聊天…',
    openSidebar: '打开聊天列表',
    closeSidebar: '关闭聊天列表',
    close: '关闭',
    openSettings: '打开设置',
    harnessEngine: 'Harness 引擎',
    agentosHarness: 'AgentOS Harness',
    codexEngine: 'Codex',
    deepseekHarness: 'DeepSeek Harness',
    confirmEngineSwitchTitle: '确认切换 Harness 引擎',
    confirmDeleteTitle: '确认删除模型配置',
    confirm: '确认',
    engineRestartConfirm: (next: string, current: string) => `切换到「${next}」会重启 Harness 服务，现有服务会中断。是否确认重启？`,
    engineStarting: (engine: string) => `正在启动 ${engine}…`,
    engineSwitched: (engine: string) => `已切换到 ${engine}`,
    engineStartFailed: (next: string, current: string) => `${next} 启动失败，保持原有 ${current} 继续运行。`,
    runtimeConnected: 'Runtime 已连接',
    runtimeOffline: 'Runtime 离线',
    checkingRuntime: '正在检查 Runtime',
    runTrajectory: '事件日志',
    welcomeEyebrow: 'AgentOS Harness',
    welcomeTitle: '让 Agent 在真实场景中持续工作',
    welcomeDescription: '通过事件流观察模型、计划、工具和审批，让每一次 Run 都能被追踪、暂停和复盘。',
    prompts: ['检查当前 Harness 的事件流设计', '帮我规划一个带工具调用的任务', '解释 Run、Turn、Step 的关系'],
    currentModel: '当前模型',
    modelMenuBack: '返回模型列表',
    selectModelPrompt: '请选择大模型',
    selectModelBeforeSend: '请先选择大模型，再发送任务。',
    unavailableModelId: (modelId: string) => `模型不可用 · ID ${modelId}`,
    unverifiedModelId: (modelId: string) => `无法验证模型 · ID ${modelId}`,
    imageOnlyPrompt: '请描述这张图片。',
    addImage: '添加图片',
    imageAttachment: '图片附件',
    removeImage: '移除图片',
    imageLimit: '每次最多添加 4 张图片，每张不超过 5 MB。',
    imageReadFailed: '读取图片失败，请重试。',
    unsupportedImage: '仅支持 PNG、JPEG、WebP 和 GIF 图片。',
    modelDoesNotSupportImages: '当前模型不支持图片输入，请先选择支持图片的模型。',
    loadingModels: '正在读取模型…',
    noModels: '暂无可用大模型',
    you: '你',
    agent: 'Agent',
    needApproval: '需要确认工具调用',
    approvalCallDetails: '调用内容',
    approvalNoArguments: '此调用没有参数',
    deny: '拒绝',
    allow: '允许',
    riskLevel: '风险级别',
    composerPlaceholder: '描述你想让 Harness 完成的任务…',
    stopRun: '停止 Run',
    send: '发送',
    queuedDraft: '排队中',
    steer: 'Steer',
    steerSubmitted: '已发送转向指令',
    steerExpired: '当前运行已结束，这条消息会作为下一项任务发送',
    more: '更多',
    copySessionId: '复制聊天 ID',
    sessionIdCopied: '聊天 ID 已复制',
    sessionIdCopyFailed: '复制聊天 ID 失败，请重试',
    renameSession: '重命名',
    deleteSession: '删除',
    renameSessionTitle: '重命名聊天',
    renameSessionPlaceholder: '输入聊天名称',
    renameSessionSuccess: '聊天名称已更新',
    renameSessionFailed: '重命名聊天失败',
    deleteSessionTitle: '删除聊天',
    deleteSessionConfirm: (title: string) => `确定删除“${title}”及其全部消息和运行记录吗？此操作无法撤销。`,
    deleteSessionSuccess: '聊天已删除',
    deleteSessionFailed: '删除聊天失败',
    copyMessage: '复制',
    sentAt: '发送时间',
    openEventLog: '事件日志',
    noRunLog: '暂无执行记录',
    loadingEventLog: '正在加载事件日志…',
    eventLogLoadFailed: '事件日志加载失败',
    messageCopied: '内容已复制',
    messageCopyFailed: '复制失败，请重试',
    branchMessage: '分支',
    branchDialogTitle: '创建对话分支',
    branchNamePlaceholder: '输入分支聊天名称',
    branchCreating: '创建中…',
    branchCreated: '已创建对话分支',
    branchFailed: '创建分支失败',
    editMessage: '编辑',
    turnOffQueueing: 'Turn Off Queueing',
    turnOnQueueing: 'Turn On Queueing',
    dragDraft: '拖拽调整草稿顺序',
    removeDraft: '移除草稿',
    resizeSidebar: '调整侧边栏宽度',
    resizeTrace: '调整运行轨迹面板宽度',
    workspace: '工作区',
    chats: '聊天',
    addWorkspace: '添加工作区',
    newWorkspaceThread: '在此工作区中新建聊天',
    removeWorkspace: '移除工作区',
    dropChatHere: '请先创建新聊天',
    noChats: '还没有聊天',
    showMoreChats: '查看更多',
    manageWorkspace: '管理工作区',
    workspaceName: '工作区名称',
    workspaceFolders: '已选文件夹',
    addFolder: '添加文件夹',
    removeFolder: '移除文件夹',
    openFolder: '在文件管理器中打开',
    workspaceNeedsFolder: '请至少选择一个文件夹',
    saveWorkspace: '保存工作区',
    workspaceSaved: '工作区已注册',
    workspaceSaveFailed: '无法注册工作区',
    workspaceConnectionRequired: '请先连接 AgentOS，再添加工作区',
    workspaceRemoved: '工作区已移除，文件夹仍保留',
    workspaceMoved: '聊天工作区已更新',
    workspaceMoveFailed: '无法更改聊天工作区',
    validate: '检查',
    relink: '重新关联',
    workspaceReady: '路径可用',
    workspaceMissing: '路径不可用，请重新关联',
    workspaceManageOnDevice: '请在设备上的 Harness 中管理文件夹。',
    localHarness: '本地 Harness',
    eventStreamReady: '事件流就绪',
    traceTitle: '事件日志',
    events: '事件',
    tokens: 'Tokens',
    run: 'Run',
    status: '状态',
    model: '模型',
    runFailedTitle: '任务未完成',
    runFailedSummary: '执行失败，任务未完成。',
    failureReason: '失败原因',
    failedTool: '失败的工具',
    partialResult: '已完成的部分',
    failureReasonUnavailable: 'Harness 未提供更具体的错误原因。',
    unknownSideEffect: '该操作是否已生效无法确认。',
    runFailedDefault: '这次任务没有完成，请重试；如果反复失败，可以切换模型或稍后再试。',
    runFailedToolCall: '这次任务没有完成，工具调用被中断了。请重试；如果反复失败，可以切换模型或稍后再试。',
    runFailedTimeout: '这次任务响应超时，没有完成。请重试；如果反复失败，请稍后再试。',
    runFailedContentFiltered: '模型服务拦截了这次回复。请缩小文件范围，或明确指定要查看的文件后重试。',
    retry: '重试',
    pause: '暂停',
    stop: '停止',
    stopping: '正在停止…',
    pausing: '正在暂停…',
    resuming: '正在继续…',
    resume: '继续执行',
    emptyTrace: '这个任务暂无可显示的事件。',
    settingsTitle: '设置',
    settingsDescription: '外观、模型和 Harness 运行策略',
    appearance: '外观',
    appearanceDescription: '语言和主题偏好',
    language: '语言',
    languageDescription: '控制控制台界面语言',
    followSystem: '跟随系统',
    english: 'English',
    chinese: '中文',
    theme: '主题',
    themeDescription: '控制页面颜色模式',
    light: '浅色模式',
    dark: '深色模式',
    llm: '推理模型',
    llmDescription: '管理用于对话和执行任务的模型',
    tools: '工具',
    toolsDescription: '发现并管理工具',
    openTool: 'OpenTool',
    connection: 'AgentOS 连接',
    connectionDescription: '网关注册、订阅和连接状态',
    agentosModels: 'AgentOS 模型',
    agentosModelsHint: '可用对话模型可直接从菜单选择。启用后加入模型池，供辅助任务使用。',
    modelPool: '可用模型池',
    manualModels: '手工配置',
    notInCatalog: '当前目录中不可用',
    toggleModel: (name: string) => `在模型池中使用 ${name}`,
    toggleTool: (name: string) => `使用工具 ${name}`,
    toggleDecisionModel: (name: string) => `使用决策模型 ${name}`,
    manualModel: '手工模型配置',
    configuredModels: '已配置模型',
    agentosSource: 'AgentOS',
    manualSource: '手工',
    modelOriginLocal: '本地',
    modelOriginRemoteSystem: '远端 · 系统',
    modelOriginRemoteCustom: '远端 · 自定义',
    modelOriginApp: '应用',
    modelBilling: { free: '免费', 'in plan': '套餐', 'pay as you go': '按量付费', 'benefit card': '权益卡' },
    modelBenefitCardPayAsYouGo: '权益卡按量付费',
    modelImageInput: '支持图片输入',
    modelTextInput: '仅文本输入',
    modelChatOnly: '仅聊天',
    modelChatOnlyHint: '可正常对话，无法调用本地工具读取文件或执行命令。',
    visionModel: '视觉模型',
    visionDescription: '识别本地图片和工具截图。视觉模型只分析图片。',
    visionAuto: '自动选择',
    visionFixed: '指定模型',
    visionOff: '关闭辅助视觉',
    visionAutoHint: 'Auto：按模型目录顺序，选择已启用且支持图片输入、文本输出的第一个模型。主模型支持视觉时直接读图。',
    visionFixedHint: '使用所选模型分析本地图片和工具截图。',
    visionOffHint: '关闭辅助视觉模型调用。主模型本身支持视觉时仍可直接读图。',
    visionUnavailable: '没有可用的视觉模型。请先在推理模型中启用支持图片输入的模型。',
    visionBackendHint: '辅助视觉目前用于 AgentOS Harness 引擎及 AgentOS 模型。',
    visionChoose: '选择视觉模型',
    modelInputModalities: '输入',
    modelOutputModalities: '输出',
    addToConfig: '选择',
    added: '已选择',
    refreshCatalog: '刷新目录',
    removeTool: '移除',
    selected: '使用中',
    noAgentOSModels: '连接 AgentOS 后，这里会显示可用模型。',
    noAvailableModels: '暂无可用模型。',
    noAgentOSTools: '连接 AgentOS 后会显示 OpenTool 工具。',
    toolEnabled: '已启用',
    toolDisabled: '已关闭',
    enableTool: '启用工具',
    disableTool: '关闭工具',
    saving: '保存中…',
    remoteToolsDescription: '远程聊天默认允许使用可用工具；关闭的工具仍保持不可用。',
    reconnectAgentOS: '重新连接 AgentOS',
    connected: '已连接',
    connecting: '连接中...',
    disconnected: '已断开',
    nextRetry: '下次重连',
    active: '当前使用',
    select: '选择',
    edit: '编辑',
    delete: '删除',
    noLlm: '还没有模型配置',
    llmName: '配置名称',
    llmNamePlaceholder: '例如：本地 Qwen',
    endpoint: 'API Endpoint',
    endpointDescription: 'OpenAI-Compatible API 根地址',
    modelName: '模型名称',
    modelDescription: '发送给 Harness 的模型名',
    maxTokens: '最大输出 tokens',
    contextWindow: '上下文窗口',
    temperature: 'Temperature',
    topP: 'Top P',
    streaming: '流式输出',
    reasoning: 'Reasoning',
    runtime: '运行策略',
    runtimeDescription: 'Harness 访问和工具审批',
    systemOne: '决策模型',
    systemOneDescription: '用于加速技能选择和审核具体工具调用；审核不确定或失败时转为人工审批。',
    decisionModelUnselected: '不使用决策模型',
    decisionModelUnavailable: (modelId: string) => `模型不可用：${modelId}`,
    noDecisionModels: 'AgentOS 暂无可用决策模型。',
    systemOneToolSelection: '用决策模型筛选工具',
    systemOneToolSelectionDescription: '仅在工具较多且普通检索无法全部暴露时，对候选能力排序。完整参数由推理模型生成；决策模型不可用时自动回退。',
    systemOneInactiveEngine: (engine: string) => `当前引擎为 ${engine}。决策模型仅在 AgentOS Harness 引擎中使用。`,
    bearerToken: 'Bearer Token',
    bearerTokenDescription: '仅用于访问当前 Harness HTTP API',
    approvalPolicy: '工具审批策略',
    approvalPolicyDescription: '工具副作用的默认授权策略',
    onRisk: '高风险时询问',
    ask: '每次工具调用时询问',
    fullAccess: '始终允许，不再询问',
    trustPermission: '信任',
    reviewPermission: '审核',
    permissionMode: '权限模式',
    reviewNeedsDecisionModel: '请先进入设置选择决策模型',
    cancel: '取消',
    save: '保存设置',
    deleteConfirm: '确定删除这个模型配置吗？至少保留一个配置。',
    messages: (count: number) => `${count} 条消息`,
  },
  en: {
    newThread: 'New Chat',
    openHarness: 'Open full Harness',
    restoringSession: 'Restoring chat…',
    openSidebar: 'Open Chat List',
    closeSidebar: 'Close Chat List',
    close: 'Close',
    openSettings: 'Open Settings',
    harnessEngine: 'Harness Engine',
    agentosHarness: 'AgentOS Harness',
    codexEngine: 'Codex',
    deepseekHarness: 'DeepSeek Harness',
    confirmEngineSwitchTitle: 'Confirm Harness Engine Switch',
    confirmDeleteTitle: 'Confirm Model Configuration Deletion',
    confirm: 'Confirm',
    engineRestartConfirm: (next: string, current: string) => `Switching to “${next}” will restart the Harness service and interrupt the current service. Confirm restart?`,
    engineStarting: (engine: string) => `Starting ${engine}…`,
    engineSwitched: (engine: string) => `Switched to ${engine}`,
    engineStartFailed: (next: string, current: string) => `${next} failed to start. Keeping ${current} running.`,
    runtimeConnected: 'Runtime Connected',
    runtimeOffline: 'Runtime Offline',
    checkingRuntime: 'Checking Runtime',
    runTrajectory: 'Event Log',
    welcomeEyebrow: 'AgentOS Harness',
    welcomeTitle: 'Keep agents working in real-world scenarios',
    welcomeDescription: 'Observe models, plans, tools, and approvals through the event stream so every Run can be traced, paused, and reviewed.',
    prompts: ['Inspect the current Harness event flow', 'Plan a task with a tool call', 'Explain the relationship between Run, Turn, and Step'],
    currentModel: 'Current Model',
    modelMenuBack: 'Back to model list',
    selectModelPrompt: 'Select a model',
    selectModelBeforeSend: 'Select a model before sending a task.',
    unavailableModelId: (modelId: string) => `Model unavailable · ID ${modelId}`,
    unverifiedModelId: (modelId: string) => `Model could not be verified · ID ${modelId}`,
    imageOnlyPrompt: 'Please describe this image.',
    addImage: 'Add image',
    imageAttachment: 'Image attachments',
    removeImage: 'Remove image',
    imageLimit: 'Add up to 4 images per message, each up to 5 MB.',
    imageReadFailed: 'Could not read the image. Please try again.',
    unsupportedImage: 'Only PNG, JPEG, WebP, and GIF images are supported.',
    modelDoesNotSupportImages: 'The selected model does not accept images. Select a vision-capable model first.',
    loadingModels: 'Loading models…',
    noModels: 'No chat models available',
    you: 'You',
    agent: 'Agent',
    needApproval: 'Tool Call Needs Approval',
    approvalCallDetails: 'Call details',
    approvalNoArguments: 'This call has no arguments',
    deny: 'Deny',
    allow: 'Allow',
    riskLevel: 'Risk Level',
    composerPlaceholder: 'Describe what you want Harness to complete…',
    stopRun: 'Stop Run',
    send: 'Send',
    queuedDraft: 'Queued',
    steer: 'Steer',
    steerSubmitted: 'Steering instruction sent',
    steerExpired: 'The current run has ended; this message will be sent next',
    more: 'More',
    copySessionId: 'Copy chat ID',
    sessionIdCopied: 'Chat ID copied',
    sessionIdCopyFailed: 'Could not copy chat ID. Try again.',
    renameSession: 'Rename',
    deleteSession: 'Delete',
    renameSessionTitle: 'Rename chat',
    renameSessionPlaceholder: 'Enter a chat name',
    renameSessionSuccess: 'Chat renamed',
    renameSessionFailed: 'Could not rename chat',
    deleteSessionTitle: 'Delete chat',
    deleteSessionConfirm: (title: string) => `Delete “${title}” and all of its messages and run records? This cannot be undone.`,
    deleteSessionSuccess: 'Chat deleted',
    deleteSessionFailed: 'Could not delete chat',
    copyMessage: 'Copy',
    sentAt: 'Sent at',
    openEventLog: 'Event log',
    noRunLog: 'No execution record',
    loadingEventLog: 'Loading event log…',
    eventLogLoadFailed: 'Could not load event log',
    messageCopied: 'Message copied',
    messageCopyFailed: 'Could not copy. Try again.',
    branchMessage: 'Branch',
    branchDialogTitle: 'Create chat branch',
    branchNamePlaceholder: 'Enter a branch chat name',
    branchCreating: 'Creating…',
    branchCreated: 'Chat branched',
    branchFailed: 'Could not create branch',
    editMessage: 'Edit',
    turnOffQueueing: 'Turn Off Queueing',
    turnOnQueueing: 'Turn On Queueing',
    dragDraft: 'Reorder Draft',
    removeDraft: 'Remove Draft',
    resizeSidebar: 'Resize Sidebar',
    resizeTrace: 'Resize Run Trajectory Panel',
    workspace: 'Workspace',
    chats: 'Chats',
    addWorkspace: 'Add workspace',
    newWorkspaceThread: 'New chat in this workspace',
    removeWorkspace: 'Remove workspace',
    dropChatHere: 'Create a chat first',
    noChats: 'No chats yet',
    showMoreChats: 'Show more',
    manageWorkspace: 'Manage workspace',
    workspaceName: 'Workspace name',
    workspaceFolders: 'Selected folders',
    addFolder: 'Add folder',
    removeFolder: 'Remove folder',
    openFolder: 'Open in file manager',
    workspaceNeedsFolder: 'Select at least one folder',
    saveWorkspace: 'Save workspace',
    workspaceSaved: 'Workspace registered',
    workspaceSaveFailed: 'Could not register workspace',
    workspaceConnectionRequired: 'Connect to AgentOS before adding a workspace',
    workspaceRemoved: 'Workspace removed; its folder remains on disk',
    workspaceMoved: 'Chat workspace updated',
    workspaceMoveFailed: 'Could not change chat workspace',
    validate: 'Check',
    relink: 'Relink',
    workspaceReady: 'Folder is available',
    workspaceMissing: 'Folder is unavailable. Relink it.',
    workspaceManageOnDevice: 'Manage folders in Harness on the device.',
    localHarness: 'Local Harness',
    eventStreamReady: 'Event Stream Ready',
    traceTitle: 'Event Log',
    events: 'Events',
    tokens: 'Tokens',
    run: 'Run',
    status: 'Status',
    model: 'Model',
    runFailedTitle: 'Task Not Completed',
    runFailedSummary: 'Execution failed; the task was not completed.',
    failureReason: 'Failure reason',
    failedTool: 'Failed tool',
    partialResult: 'Partial result',
    failureReasonUnavailable: 'Harness did not provide a more specific reason.',
    unknownSideEffect: 'It is unknown whether this operation took effect.',
    runFailedDefault: 'This task could not be completed. Try again; if it keeps failing, switch models or try later.',
    runFailedToolCall: 'This task could not be completed because the tool call was interrupted. Try again; if it keeps failing, switch models or try later.',
    runFailedTimeout: 'This task timed out before it could finish. Try again; if it keeps failing, try later.',
    runFailedContentFiltered: 'The model service blocked this response. Narrow the file scope or name the exact file, then try again.',
    retry: 'Retry',
    pause: 'Pause',
    stop: 'Stop',
    stopping: 'Stopping…',
    pausing: 'Pausing…',
    resuming: 'Resuming…',
    resume: 'Continue',
    emptyTrace: 'No events are available for this task.',
    settingsTitle: 'Settings',
    settingsDescription: 'Appearance, models, and Harness runtime policy',
    appearance: 'Appearance',
    appearanceDescription: 'Language and theme preferences',
    language: 'Language',
    languageDescription: 'Choose the console interface language',
    followSystem: 'Follow System',
    english: 'English',
    chinese: '中文',
    theme: 'Theme',
    themeDescription: 'Choose the page color mode',
    light: 'Light Mode',
    dark: 'Dark Mode',
    llm: 'Inference Model',
    llmDescription: 'Manage models used for chat and task execution',
    tools: 'Tools',
    toolsDescription: 'Discover and manage tools',
    openTool: 'OpenTool',
    connection: 'AgentOS Connection',
    connectionDescription: 'Gateway registration, subscription, and status',
    agentosModels: 'AgentOS Models',
    agentosModelsHint: 'Pick available chat models from the menu. Enable a model to add it to the pool for auxiliary tasks.',
    modelPool: 'Available Model Pool',
    manualModels: 'Manual Configurations',
    notInCatalog: 'Unavailable in the current catalog',
    toggleModel: (name: string) => `Use ${name} in the model pool`,
    toggleTool: (name: string) => `Use tool ${name}`,
    toggleDecisionModel: (name: string) => `Use decision model ${name}`,
    manualModel: 'Manual Model Configurations',
    configuredModels: 'Configured Models',
    agentosSource: 'AgentOS',
    manualSource: 'Manual',
    modelOriginLocal: 'Local',
    modelOriginRemoteSystem: 'Remote · System',
    modelOriginRemoteCustom: 'Remote · Custom',
    modelOriginApp: 'App',
    modelBilling: { free: 'Free', 'in plan': 'Plan', 'pay as you go': 'Pay as you go', 'benefit card': 'Benefit card' },
    modelBenefitCardPayAsYouGo: 'Benefit card pay as you go',
    modelImageInput: 'Accepts image input',
    modelTextInput: 'Text input only',
    modelChatOnly: 'Chat only',
    modelChatOnlyHint: 'You can chat with this model. It cannot use local tools to read files or run commands.',
    visionModel: 'Vision Model',
    visionDescription: 'Analyze local images and tool screenshots with a vision model.',
    visionAuto: 'Automatic',
    visionFixed: 'Choose a model',
    visionOff: 'Off',
    visionAutoHint: 'Auto uses the first enabled model in catalog order that accepts images and outputs text. Vision-capable main models receive images directly.',
    visionFixedHint: 'Use the selected model to analyze local images and tool screenshots.',
    visionOffHint: 'Auxiliary vision calls are off. Vision-capable main models can still read images directly.',
    visionUnavailable: 'No vision model is available. Enable an image-input model in Inference Model first.',
    visionBackendHint: 'Auxiliary vision currently supports the AgentOS Harness engine with AgentOS models.',
    visionChoose: 'Select a vision model',
    modelInputModalities: 'Input',
    modelOutputModalities: 'Output',
    addToConfig: 'Select',
    added: 'Selected',
    refreshCatalog: 'Refresh Catalog',
    removeTool: 'Remove',
    selected: 'In use',
    noAgentOSModels: 'Available models will appear here after AgentOS connects.',
    noAvailableModels: 'No models are currently available.',
    noAgentOSTools: 'OpenTool tools will appear after AgentOS connects.',
    toolEnabled: 'Enabled',
    toolDisabled: 'Disabled',
    enableTool: 'Enable tool',
    disableTool: 'Disable tool',
    saving: 'Saving…',
    remoteToolsDescription: 'Remote chats can use available tools by default; disabled tools stay unavailable.',
    reconnectAgentOS: 'Reconnect AgentOS',
    connected: 'Connected',
    connecting: 'Connecting...',
    disconnected: 'Disconnected',
    nextRetry: 'Next Retry',
    active: 'Active',
    select: 'Select',
    edit: 'Edit',
    delete: 'Delete',
    noLlm: 'No Model Configurations Yet',
    llmName: 'Configuration Name',
    llmNamePlaceholder: 'e.g. Local Qwen',
    endpoint: 'API Endpoint',
    endpointDescription: 'OpenAI-compatible API base URL',
    modelName: 'Model Name',
    modelDescription: 'Model name sent to Harness',
    maxTokens: 'Max Output Tokens',
    contextWindow: 'Context Window',
    temperature: 'Temperature',
    topP: 'Top P',
    streaming: 'Streaming',
    reasoning: 'Reasoning',
    runtime: 'Runtime Policy',
    runtimeDescription: 'Harness access and tool approvals',
    systemOne: 'Decision Model',
    systemOneDescription: 'Accelerates skill selection and reviews tool calls in AgentOS Harness. Uncertain reviews require approval.',
    decisionModelUnselected: 'Do not use a decision model',
    decisionModelUnavailable: (modelId: string) => `Model unavailable: ${modelId}`,
    noDecisionModels: 'AgentOS has no available decision models.',
    systemOneToolSelection: 'Use the decision model to rank tools',
    systemOneToolSelectionDescription: 'Rank candidate capabilities when the catalog is large and ordinary retrieval cannot expose them all. The inference model supplies full arguments; unavailable decision models fall back automatically.',
    systemOneInactiveEngine: (engine: string) => `${engine} is active. Decision models run only with the AgentOS Harness engine.`,
    bearerToken: 'Bearer Token',
    bearerTokenDescription: 'Used only to access the Harness HTTP API',
    approvalPolicy: 'Tool Approval Policy',
    approvalPolicyDescription: 'Default authorization for tool side effects',
    onRisk: 'On Risk · Ask for High-Risk Calls',
    ask: 'Ask · Confirm Every Tool Call',
    fullAccess: 'Full Access · Never Ask',
    trustPermission: 'Trust',
    reviewPermission: 'Review',
    permissionMode: 'Permission mode',
    reviewNeedsDecisionModel: 'Select a decision model in Settings first',
    cancel: 'Cancel',
    save: 'Save Settings',
    deleteConfirm: 'Delete this model configuration? Keep at least one configuration.',
    messages: (count: number) => `${count} messages`,
  },
} as const;

type UiLocale = keyof typeof uiCopy;

const harnessEngineOptions: HarnessEngineId[] = ['agentos', 'codex', 'deepseek'];

function isHarnessEngineId(value: unknown): value is HarnessEngineId {
  return value === 'agentos' || value === 'codex' || value === 'deepseek';
}

function harnessEngineLabel(engine: HarnessEngineId, locale: UiLocale): string {
  const ui = uiCopy[locale];
  if (engine === 'codex') return ui.codexEngine;
  if (engine === 'deepseek') return ui.deepseekHarness;
  return ui.agentosHarness;
}

type SystemTheme = 'light' | 'dark';

function isSystemTheme(value: unknown): value is SystemTheme {
  return value === 'light' || value === 'dark';
}

function uiLocaleFrom(value: unknown): UiLocale | null {
  if (typeof value !== 'string') return null;
  const normalized = value.toLowerCase();
  if (normalized.startsWith('zh')) return 'zh';
  if (normalized.startsWith('en')) return 'en';
  return null;
}

function initialAgentOsHostContext(): { theme: SystemTheme | null; locale: UiLocale | null } {
  if (typeof window === 'undefined') return { theme: null, locale: null };
  const params = new URLSearchParams(window.location.search);
  if (!['agentos-shell', 'agentos'].includes(params.get('runtime') || '')) {
    return { theme: null, locale: null };
  }
  return {
    theme: isSystemTheme(params.get('theme')) ? params.get('theme') as SystemTheme : null,
    locale: uiLocaleFrom(params.get('locale')),
  };
}

function resolveLocale(
  preference: LanguagePreference,
  hostLocale: UiLocale | null = null,
): UiLocale {
  if (preference === 'en') return 'en';
  if (preference === 'zh') return 'zh';
  return hostLocale ??
    (typeof navigator !== 'undefined' && navigator.language.toLowerCase().startsWith('zh') ? 'zh' : 'en');
}

function manualModelOrigin(profile: LlmProfile): ModelOrigin {
  try {
    const hostname = new URL(profile.endpoint).hostname.toLowerCase();
    const isLocal = hostname === 'localhost' ||
      hostname.endsWith('.localhost') ||
      hostname === '::1' ||
      hostname === '[::1]' ||
      hostname.startsWith('127.') ||
      hostname === '0.0.0.0';
    return isLocal ? 'local' : 'remote-custom';
  } catch {
    return 'remote-custom';
  }
}

function modelOriginLabel(origin: ModelOrigin, ui: (typeof uiCopy)[UiLocale]): string {
  if (origin === 'local') return ui.modelOriginLocal;
  if (origin === 'app') return ui.modelOriginApp;
  return origin === 'remote-system' ? ui.modelOriginRemoteSystem : ui.modelOriginRemoteCustom;
}

function agentOSModelBadge(model: ModelInfo, ui: (typeof uiCopy)[UiLocale]): ModelBadge | undefined {
  if (model.source === 'app') {
    const owner = model.appName?.trim() || model.appBundleId?.trim();
    return owner ? { label: owner } : undefined;
  }
  if (model.source !== 'platform' || !model.billingType) return undefined;

  const label = ui.modelBilling[model.billingType];
  if (model.billingType === 'benefit card') {
    const cardName = model.cardName?.trim();
    return { label: cardName || label, title: cardName ? `${label} · ${cardName}` : label, benefitCard: true };
  }
  if (model.billingType === 'pay as you go') return { label };

  const planName = ui === uiCopy.zh
    ? model.planNameZh?.trim() || model.planNameEn?.trim()
    : model.planNameEn?.trim() || model.planNameZh?.trim();
  return { label, title: planName ? `${label} · ${planName}` : label };
}

function supportsImageInput(model: ModelInfo): boolean {
  return model.capabilities.vision || model.input.includes('image');
}

function formatModelModalities(modalities: readonly string[], locale: UiLocale): string {
  const labels: Record<string, string> = locale === 'zh'
    ? { text: '文本', image: '图片', audio: '音频', video: '视频', decisions: '决策', file: '文件' }
    : { text: 'Text', image: 'Image', audio: 'Audio', video: 'Video', decisions: 'Decisions', file: 'File' };
  return [...new Set(modalities)].map((modality) => labels[modality] ?? modality).join(' / ')
    || (locale === 'zh' ? '未知' : 'Unknown');
}

function friendlyRunError(message: string | null | undefined, locale: UiLocale): string {
  const ui = uiCopy[locale];
  const normalized = (message || '').toLowerCase();
  if (
    normalized.includes('content filter') ||
    normalized.includes('内容安全过滤') ||
    normalized.includes('模型服务拦截')
  ) {
    return ui.runFailedContentFiltered;
  }
  if (normalized.includes('timeout') || normalized.includes('timed out') || normalized.includes('超时')) {
    return ui.runFailedTimeout;
  }
  if (
    normalized.includes('unterminated string') ||
    normalized.includes('json') ||
    normalized.includes('function call') ||
    normalized.includes('tool call') ||
    normalized.includes('tool_calls') ||
    normalized.includes('argument') ||
    normalized.includes('参数')
  ) {
    return ui.runFailedToolCall;
  }
  return ui.runFailedDefault;
}

function runFailureReason(
  message: string | null | undefined,
  locale: UiLocale,
  code?: string,
): string {
  const businessMessage = businessErrorMessage(message, locale, code);
  if (businessMessage) return businessMessage;
  if (code === 'model_content_filtered') return uiCopy[locale].runFailedContentFiltered;
  const detail = message?.trim();
  if (!detail || detail.includes("Instance of 'RemoteAccessException'")) {
    return uiCopy[locale].runFailedDefault;
  }
  return detail;
}

function resolveTheme(
  preference: ThemePreference,
  hostTheme: SystemTheme | null,
): SystemTheme {
  if (preference !== 'system') return preference;
  if (hostTheme) return hostTheme;
  return typeof window !== 'undefined' &&
    window.matchMedia?.('(prefers-color-scheme: dark)').matches
    ? 'dark'
    : 'light';
}

const terminalEventTypes = new Set([
  'run.completed',
  'run.failed',
  'run.cancelled',
  'run.paused',
]);

function id(prefix: string): string {
  return `${prefix}-${createUuid().slice(0, 8)}`;
}

function createThread(
  title: string = uiCopy.zh.newThread,
  threadId?: string,
): ThreadRecord {
  const now = new Date().toISOString();
  return {
    id: threadId || id('thread'),
    revision: 0,
    title,
    updatedAt: now,
    messages: [],
  };
}

function nextBranchTitle(title: string, existingTitles: Iterable<string>): string {
  const normalized = title.trim() || uiCopy.zh.newThread;
  const numbered = /^(.*)\((\d+)\)$/u.exec(normalized);
  const base = numbered ? numbered[1] : normalized;
  let sequence = numbered ? BigInt(numbered[2]) + 1n : 1n;
  const existing = new Set(existingTitles);
  let candidate = '';
  do {
    const suffix = `(${sequence.toString()})`;
    const prefix = base.slice(0, Math.max(1, 120 - suffix.length));
    candidate = `${prefix}${suffix}`;
    sequence += 1n;
  } while (existing.has(candidate));
  return candidate;
}

function readStored<T>(key: string, fallback: T): T {
  try {
    const value = localStorage.getItem(key);
    return value ? (JSON.parse(value) as T) : fallback;
  } catch {
    return fallback;
  }
}

function numericValue(value: unknown, fallback: number): number {
  return typeof value === 'number' && Number.isFinite(value) ? value : fallback;
}

function normalizeSettings(value: Partial<HarnessSettings> | null | undefined): HarnessSettings {
  const profiles = Array.isArray(value?.llms)
      ? value.llms.map((profile, index) => ({
        ...defaultLlmProfile,
        ...profile,
        id: profile.id || id(`llm-${index}`),
        name: profile.name || `Model ${index + 1}`,
        source: profile.source || 'manual',
        enabled: profile.enabled ?? true,
        maxTokens: numericValue(profile.maxTokens, defaultLlmProfile.maxTokens),
        contextWindowSize: numericValue(profile.contextWindowSize, defaultLlmProfile.contextWindowSize),
        temperature: numericValue(profile.temperature, defaultLlmProfile.temperature),
        topP: numericValue(profile.topP, defaultLlmProfile.topP),
      }))
    : [];
  const requestedActiveLlmId = profiles.some((profile) => profile.id === value?.activeLlmId)
    ? value?.activeLlmId as string
    : '';
  const requestedActiveLlm = profiles.find((profile) => profile.id === requestedActiveLlmId);
  const activeLlmId = requestedActiveLlm?.enabled
    ? requestedActiveLlm.id
    : requestedActiveLlm
      ? profiles.find((profile) => profile.enabled)?.id || ''
      : '';
  const active = profiles.find((profile) => profile.id === activeLlmId) || emptyLlmProfile;

  return {
    ...active,
    approvalMode: value?.approvalMode || defaultSettings.approvalMode,
    visionMode: value?.visionMode === 'off' ? 'off' : value?.visionMode === 'model' && value?.visionModelId?.trim() ? 'model' : 'auto',
    visionModelId: typeof value?.visionModelId === 'string' ? value.visionModelId : '',
    decisionModelId: typeof value?.decisionModelId === 'string' ? value.decisionModelId : '',
    systemOneToolSelectionEnabled:
      typeof value?.systemOneToolSelectionEnabled === 'boolean'
        ? value.systemOneToolSelectionEnabled
        : defaultSettings.systemOneToolSelectionEnabled,
    bearerToken: value?.bearerToken || '',
    appearance: {
      language: value?.appearance?.language || defaultSettings.appearance.language,
      theme: value?.appearance?.theme || defaultSettings.appearance.theme,
    },
    llms: profiles,
    activeLlmId,
    tools: Array.isArray(value?.tools)
      ? value.tools.map((tool) => ({
          ...tool,
          source: 'agentos' as const,
          enabled: tool.enabled ?? true,
        }))
      : [],
    disabledToolIds: Array.isArray(value?.disabledToolIds)
      ? [...new Set(value.disabledToolIds.filter((toolId): toolId is string => typeof toolId === 'string'))]
      : Array.isArray(value?.tools)
        ? [...new Set(value.tools.filter((tool) => tool?.enabled === false).map((tool) => tool.id).filter((toolId): toolId is string => typeof toolId === 'string'))]
        : [],
  };
}

function agentOSToolPreferenceId(tool: AgentOSConnectionSnapshot['tools'][number]): string {
  const serverName = tool.server?.name?.trim();
  const alias = tool.alias?.trim();
  return serverName && alias
    ? `agentos:${JSON.stringify([serverName, alias])}`
    : tool.id;
}

function migrateAgentOSToolPreferences(
  settings: HarnessSettings,
  availableTools: AgentOSConnectionSnapshot['tools'],
): HarnessSettings {
  const disabledToolIds = new Set(settings.disabledToolIds);
  let changed = false;
  for (const tool of availableTools) {
    if (!disabledToolIds.has(tool.id)) continue;
    disabledToolIds.delete(tool.id);
    disabledToolIds.add(agentOSToolPreferenceId(tool));
    changed = true;
  }
  return changed ? { ...settings, disabledToolIds: [...disabledToolIds] } : settings;
}

function activeLlm(settings: HarnessSettings): LlmProfile {
  return settings.llms.find((profile) => profile.id === settings.activeLlmId) || emptyLlmProfile;
}

function isSelectedLlm(profile: LlmProfile): boolean {
  return Boolean(profile.id && profile.model.trim());
}

function agentOSModelAlias(model: ModelInfo): string {
  return model.alias.trim() || model.name.trim() || model.id;
}

function agentOSModelName(model: ModelInfo): string | undefined {
  const name = model.name.trim();
  return name && name !== agentOSModelAlias(model) ? name : undefined;
}

function agentOSModelDisplayName(model: ModelInfo): string {
  const alias = agentOSModelAlias(model);
  const name = agentOSModelName(model);
  return name ? `${alias} (${name})` : alias;
}

function modelLogDisplayName(
  modelId: string,
  settings: HarnessSettings,
  models: ModelInfo[],
  locale: UiLocale,
): string {
  const genericName = locale === 'zh' ? '自定义模型' : 'Custom model';
  const profile = settings.llms.find((item) =>
    item.agentosModelId === modelId || item.model === modelId,
  );
  const profileName = profile?.name.trim();
  if (profileName && profileName !== modelId) return profileName;
  const catalogModel = models.find((model) => model.id === modelId);
  if (catalogModel) {
    const alias = catalogModel.alias.trim();
    if (alias && alias !== modelId) return alias;
    const name = catalogModel.name.trim();
    if (name && name !== modelId) return name;
  }
  const activeProfile = settings.llms.find((item) => item.id === settings.activeLlmId);
  const activeName = activeProfile?.name.trim();
  return activeName && activeName !== modelId ? activeName : genericName;
}

function profileForAgentOSModel(model: ModelInfo, endpoint: string, idPrefix = 'llm-agentos'): LlmProfile {
  return {
    ...defaultLlmProfile,
    id: id(idPrefix),
    name: agentOSModelAlias(model),
    source: 'agentos',
    agentosModelId: model.id,
    endpoint,
    model: model.id,
    maxTokensMode: 'modelkit',
    maxTokens: modelOutputBudget({...defaultLlmProfile, source: 'agentos'}, model),
    contextWindowSize: model.contextWindowSize || defaultLlmProfile.contextWindowSize,
    stream: model.capabilities.stream,
    reasoning: model.capabilities.reasoning,
  };
}

function complexityTraceSummary(data: Record<string, unknown>, locale: UiLocale): string {
  const duration = typeof data.durationMs === 'number' && Number.isFinite(data.durationMs)
    ? formatToolDuration(data.durationMs)
    : '';
  const timed = (summary: string) => duration ? `${summary} · ${duration}` : summary;
  const complexity = typeof data.complexity === 'string' ? data.complexity : '';
  const complexityLabel = (locale === 'en'
    ? { simple: 'Simple', standard: 'Standard', complex: 'Complex' }
    : { simple: '简单', standard: '标准', complex: '复杂' }
  )[complexity as 'simple' | 'standard' | 'complex'] || complexity || '—';
  const confidence = typeof data.systemOneConfidence === 'number' &&
      Number.isFinite(data.systemOneConfidence)
    ? `${Math.round(data.systemOneConfidence * 100)}%`
    : '';

  if (data.classifier === 'system_one') {
    return locale === 'en'
      ? timed(`Decision model classified ${complexityLabel}${confidence ? ` · ${confidence} confidence` : ''}`)
      : timed(`决策模型判定：${complexityLabel}${confidence ? ` · 置信度 ${confidence}` : ''}`);
  }

  const fallbackReason = typeof data.fallbackReason === 'string'
    ? data.fallbackReason
    : '';
  if (!fallbackReason || fallbackReason === 'model_not_selected') {
    return locale === 'en'
      ? timed(`Heuristic classification · ${complexityLabel}`)
      : timed(`规则判定：${complexityLabel}`);
  }

  if (fallbackReason === 'heuristic_fast_path') {
    return locale === 'en'
      ? timed(`Fast-path heuristic · ${complexityLabel} · Decision model skipped`)
      : timed(`规则快速判定：${complexityLabel} · 跳过决策模型`);
  }

  const reasonLabels: Record<string, { en: string; zh: string }> = {
    timeout: { en: 'Decision model timed out', zh: '决策模型请求超时' },
    request_failed: { en: 'Decision model request failed', zh: '决策模型请求失败' },
    invalid_answer: { en: 'Decision model returned an invalid answer', zh: '决策模型返回结果无效' },
    unknown_complexity: { en: 'Decision model returned an unknown tier', zh: '决策模型返回了未知分类' },
    low_confidence: { en: 'Decision model confidence was too low', zh: '决策模型置信度不足' },
  };
  const reason = reasonLabels[fallbackReason];
  const reasonLabel = reason ? reason[locale] : fallbackReason;
  return locale === 'en'
    ? timed(`Heuristic fallback · ${complexityLabel} · ${reasonLabel}${confidence ? ` (${confidence})` : ''}`)
    : timed(`已回退到规则判定：${complexityLabel} · ${reasonLabel}${confidence ? `（${confidence}）` : ''}`);
}

function toolSelectionTraceSummary(data: Record<string, unknown>, locale: UiLocale): string {
  const selection = asObject(data.toolSelection);
  if (selection?.selector !== 'system_one' ||
      selection.fallbackReason === 'decision_model_not_selected' ||
      selection.fallbackReason === 'disabled_by_user') {
    const count = Array.isArray(data.functionNames) ? data.functionNames.length : 0;
    return locale === 'en' ? `Selected ${count} tools` : `已选择 ${count} 个工具`;
  }
  const durationMs = typeof data.selectionDurationMs === 'number' && Number.isFinite(data.selectionDurationMs)
    ? data.selectionDurationMs
    : undefined;
  const selectedCount = Array.isArray(selection?.selectedToolIds)
    ? selection.selectedToolIds.length
    : Array.isArray(data.toolIds)
      ? data.toolIds.length
      : undefined;
  const candidateCount = typeof selection?.candidateCount === 'number'
    ? selection.candidateCount
    : undefined;
  const used = selection?.used === true;
  const fallbackReason = typeof selection?.fallbackReason === 'string'
    ? selection.fallbackReason
    : '';
  const countLabel = selectedCount === undefined
    ? ''
    : candidateCount === undefined
      ? `${selectedCount} ${locale === 'en' ? 'tools' : '个工具'}`
      : `${locale === 'en' ? 'loaded' : '已加载'} ${selectedCount} · ${locale === 'en' ? 'candidates' : '候选'} ${candidateCount} ${locale === 'en' ? 'functions' : '个函数'}`;
  const scoredCount = typeof selection?.scoredFunctionCount === 'number'
    ? selection.scoredFunctionCount : used ? candidateCount : undefined;
  const scoredLabel = scoredCount === undefined ? ''
    : `${locale === 'en' ? 'scored' : '已评分'} ${scoredCount}`;
  const scoreLabel = selection?.method === 'relevance_score'
    ? (locale === 'en' ? 'relevance ranked' : '相关度排序')
    : '';
  const durationLabel = durationMs === undefined ? '' : formatToolDuration(durationMs);
  const fallbackLabel = fallbackReason === 'timeout'
    ? (locale === 'en' ? 'Decision model timed out' : '决策模型超时')
    : fallbackReason
      ? `${locale === 'en' ? 'fallback' : '回退'}: ${fallbackReason}`
      : '';
  const title = locale === 'en'
    ? `Decision model ${used ? 'ranked tools' : 'tool ranking skipped'}`
    : `决策模型${used ? '已排序工具' : '跳过工具排序'}`;
  return [title, scoreLabel, countLabel, scoredLabel, durationLabel, fallbackLabel]
    .filter(Boolean)
    .join(' · ');
}

function eventText(event: HarnessEvent, locale: UiLocale): string {
  const data = event.data;
  if (event.type === 'run.complexity_classified') {
    return complexityTraceSummary(data, locale);
  }
  if (event.type === 'context.selected') {
    return toolSelectionTraceSummary(data, locale);
  }
  if (event.type === 'tool.authorization_decided') {
    const decision = typeof data.decision === 'string' ? data.decision : 'uncertain';
    const reason = typeof data.reason === 'string' ? data.reason : '';
    const label = locale === 'en'
      ? ({ allow: 'Allowed by the decision model', requireApproval: 'Requires approval', uncertain: 'Uncertain · approval required' } as Record<string, string>)[decision]
      : ({ allow: '决策模型允许', requireApproval: '需要人工审批', uncertain: '无法判断 · 需要人工审批' } as Record<string, string>)[decision];
    return `${label || decision}${reason ? ` · ${reason}` : ''}`;
  }
  if (event.type === 'model.request_timing') {
    const duration = typeof data.durationMs === 'number' ? formatToolDuration(data.durationMs) : '—';
    const firstOutput = typeof data.timeToFirstVisibleOutputMs === 'number'
      ? formatToolDuration(data.timeToFirstVisibleOutputMs)
      : '';
    const model = typeof data.model === 'string' ? data.model : '';
    const summary = event.lifecycle === 'failed'
      ? (locale === 'en' ? 'Model request failed' : '主模型请求失败')
      : (locale === 'en' ? 'Model request' : '主模型请求');
    return `${summary}${model ? ` · ${model}` : ''} · ${duration}${firstOutput ? `${locale === 'en' ? ' · first output ' : ' · 首个输出 '}${firstOutput}` : ''}`;
  }
  if (typeof data.text === 'string' && data.text) return data.text;
  if (typeof data.output === 'string' && data.output) return data.output;
  if (typeof data.message === 'string' && data.message) return data.message;
  if (typeof data.error === 'string' && data.error) return data.error;
  if (typeof data.toolId === 'string') return data.toolId;
  if (typeof data.functionName === 'string') return data.functionName;
  return '';
}

interface TraceItem {
  event: HarnessEvent;
  eventCount: number;
}

interface TraceSelection {
  threadId: string;
  threadTitle: string;
  runId: string;
  prompt: string;
  createdAt: string;
  status: RunStatus;
}

function compactTraceEvents(events: HarnessEvent[]): TraceItem[] {
  const items: TraceItem[] = [];
  for (const event of events) {
    const previous = items[items.length - 1];
    const previousEvent = previous?.event;
    const canMerge =
      event.type === 'agent.chunk' &&
      event.lifecycle === 'delta' &&
      previousEvent?.type === 'agent.chunk' &&
      previousEvent.lifecycle === 'delta' &&
      previousEvent.runId === event.runId &&
      previousEvent.turnId === event.turnId;

    if (!canMerge || !previous) {
      items.push({ event, eventCount: 1 });
      continue;
    }

    const data: Record<string, unknown> = { ...previousEvent.data };
    for (const key of Object.keys(event.data)) {
      const nextValue = event.data[key];
      if (key === 'text' || key === 'reasoning') {
        const previousValue = typeof data[key] === 'string' ? data[key] : '';
        if (typeof nextValue === 'string') data[key] = previousValue + nextValue;
      } else {
        data[key] = nextValue;
      }
    }
    data.streamChunkCount = previous.eventCount + 1;
    items[items.length - 1] = {
      event: {
        ...previousEvent,
        sequence: event.sequence,
        timestamp: event.timestamp,
        data,
      },
      eventCount: previous.eventCount + 1,
    };
  }
  return items;
}

function prettyEvent(event: HarnessEvent, locale: UiLocale): string {
  const labels: Record<string, string> = locale === 'en'
    ? {
        'command.accepted': 'Command Accepted',
        'command.queued': 'Command Queued',
        'command.rejected': 'Command Rejected',
        'command.dead_lettered': 'Command Quarantined',
        'command.replayed': 'Command Replayed',
        'run.started': 'Run Started',
        'run.paused': 'Run Paused',
        'run.resumed': 'Run Resumed',
        'run.cancelled': 'Run Stopped',
        'run.completed': 'Run Completed',
        'run.failed': 'Run Failed',
        'plan.started': 'Planning Started',
        'plan.updated': 'Plan Updated',
        'plan.completed': 'Plan Completed',
        'plan.revised': 'Plan Revised',
        'plan.critique_started': 'Plan Review Started',
        'plan.critiqued': 'Plan Review Completed',
        'plan.replanning': 'Replanning',
        'turn.started': 'Turn Started',
        'turn.paused': 'Turn Paused',
        'turn.resumed': 'Turn Resumed',
        'turn.cancelled': 'Turn Cancelled',
        'turn.superseded': 'Turn Replaced',
        'turn.forked': 'Turn Branched',
        'turn.drafted': 'Draft Turn Created',
        'turn.promoted': 'Draft Turn Promoted',
        'turn.discarded': 'Draft Turn Discarded',
        'turn.reordered': 'Turns Reordered',
        'step.started': 'Step Started',
        'step.attempt': 'Step Attempted',
        'step.completed': 'Step Completed',
        'step.failed': 'Step Failed',
        'agent.message': 'Agent Message',
        'agent.chunk': 'Model Output',
        'agent.function_call': 'Tool Request',
        'agent.done': 'Agent Completed',
        'agent.error': 'Agent Error',
        'model.retry': 'Model Retry',
        'model.request_timing': 'Model Timing',
        'model.failure': 'Model Call Failed',
        'model.failover': 'Switched to Backup Model',
        'model.action_required': 'Model Action Required',
        'tool.started': 'Tool Started',
        'tool.data': 'Tool Output',
        'tool.completed': 'Tool Completed',
        'tool.failed': 'Tool Failed',
        'tool.cancelled': 'Tool Cancelled',
        'tool.authorization_decided': 'Tool Authorization Decision',
        'model.receipt_reconciliation_required': 'Model Usage Reconciliation Required',
        'tool.receipt_reconciliation_required': 'Tool Usage Reconciliation Required',
        'model.receipt_reconciled': 'Model Usage Reconciled',
        'tool.receipt_reconciled': 'Tool Usage Reconciled',
        'context.selected': 'Context Selected',
        'context.compacted': 'Context Compacted',
        'context.externalized': 'Context Archived',
        'context.retrieved': 'Context Retrieved',
        'context.budget_exceeded': 'Context Budget Exceeded',
        'skill.resolution_started': 'Finding Skills',
        'skill.selected': 'Skill Selected',
        'skill.loaded': 'Skill Loaded',
        'skill.activated': 'Skill Activated',
        'skill.resolution_failed': 'Skill Resolution Failed',
        'approval.required': 'Approval Required',
        'approval.resolved': 'Approval Resolved',
        'human_input.required': 'Human Input Required',
        'human_input.resolved': 'Human Input Received',
        'config.updated': 'Configuration Updated',
        'tool_policy.updated': 'Tool Policy Updated',
        'config.resolved': 'Configuration Resolved',
        'config.bound': 'Config Bound',
        'model.selected': 'Model Selected',
        'run.model_rebound': 'Run Model Switched',
        'run.complexity_classified': 'Complexity Classification',
        'run.admission_waiting': 'Waiting for Run Capacity',
        'run.admission_acquired': 'Run Capacity Acquired',
        'run.contract_drift_detected': 'Run Configuration Changed',
        'run.ownership_acquired': 'Run Ownership Acquired',
        'run.ownership_lost': 'Run Ownership Lost',
      }
    : {
        'command.accepted': '命令已接收',
        'command.queued': '命令已排队',
        'command.rejected': '命令被拒绝',
        'command.dead_lettered': '命令已隔离',
        'command.replayed': '命令已重新投递',
        'run.started': '任务已启动',
        'run.paused': '任务已暂停',
        'run.resumed': '任务已恢复',
        'run.cancelled': '任务已停止',
        'run.completed': '任务已完成',
        'run.failed': '任务失败',
        'plan.started': '开始规划',
        'plan.updated': '计划已更新',
        'plan.completed': '计划完成',
        'plan.revised': '计划修订',
        'plan.critique_started': '开始检查计划',
        'plan.critiqued': '计划检查完成',
        'plan.replanning': '正在重新规划',
        'turn.started': '执行轮次已开始',
        'turn.paused': '执行轮次已暂停',
        'turn.resumed': '执行轮次已恢复',
        'turn.cancelled': '执行轮次已取消',
        'turn.superseded': '执行轮次已被替换',
        'turn.forked': '已创建执行分支',
        'turn.drafted': '已创建草稿轮次',
        'turn.promoted': '草稿轮次已启用',
        'turn.discarded': '草稿轮次已删除',
        'turn.reordered': '执行轮次顺序已调整',
        'step.started': '步骤已开始',
        'step.attempt': '正在尝试步骤',
        'step.completed': '步骤已完成',
        'step.failed': '步骤失败',
        'agent.message': 'Agent 消息',
        'agent.chunk': '模型输出',
        'agent.function_call': '工具调用请求',
        'agent.done': 'Agent 完成',
        'agent.error': 'Agent 错误',
        'model.retry': '正在重试模型请求',
        'model.request_timing': '主模型耗时',
        'model.failure': '模型调用失败',
        'model.failover': '已切换备用模型',
        'model.action_required': '模型需要处理',
        'tool.started': '工具开始',
        'tool.data': '工具输出',
        'tool.completed': '工具完成',
        'tool.failed': '工具失败',
        'tool.cancelled': '工具已取消',
        'tool.authorization_decided': '工具授权判断',
        'model.receipt_reconciliation_required': '模型用量待核对',
        'tool.receipt_reconciliation_required': '工具用量待核对',
        'model.receipt_reconciled': '模型用量已核对',
        'tool.receipt_reconciled': '工具用量已核对',
        'context.selected': '已选择上下文',
        'context.compacted': '上下文已压缩',
        'context.externalized': '上下文已存档',
        'context.retrieved': '已检索相关上下文',
        'context.budget_exceeded': '上下文超出可用额度',
        'skill.resolution_started': '正在查找技能',
        'skill.selected': '已选择技能',
        'skill.loaded': '技能已加载',
        'skill.activated': '技能已启用',
        'skill.resolution_failed': '技能查找失败',
        'approval.required': '等待审批',
        'approval.resolved': '审批已处理',
        'human_input.required': '等待人工输入',
        'human_input.resolved': '已收到人工输入',
        'config.updated': '配置已更新',
        'tool_policy.updated': '工具策略已更新',
        'config.resolved': '配置已确认',
        'config.bound': '配置已绑定',
        'model.selected': '已选择模型',
        'run.model_rebound': '任务模型已切换',
        'run.complexity_classified': '复杂度判定',
        'run.admission_waiting': '等待运行资源',
        'run.admission_acquired': '已获得运行许可',
        'run.contract_drift_detected': '任务配置发生变化',
        'run.ownership_acquired': '任务执行权已取得',
        'run.ownership_lost': '任务执行权已移交',
      };
  return labels[event.type] || event.type;
}

function statusLabel(status: RunStatus, locale: UiLocale): string {
  return (locale === 'en'
    ? {
        idle: 'Idle',
        queued: 'Queued',
        running: 'Running',
        waitingForApproval: 'Waiting for approval',
        paused: 'Paused',
        completed: 'Completed',
        failed: 'Failed',
        cancelled: 'Stopped',
      }
    : {
        idle: '待命',
        queued: '排队中',
        running: '运行中',
        waitingForApproval: '等待审批',
        paused: '已暂停',
        completed: '已完成',
        failed: '失败',
        cancelled: '已停止',
      })[status];
}

function statusTone(status: RunStatus): string {
  return `status-tone status-tone--${status}`;
}

function formatTime(value: string | null | undefined, locale: UiLocale = 'zh'): string {
  if (!value) return '--:--';
  return new Intl.DateTimeFormat(locale === 'zh' ? 'zh-CN' : 'en-US', {
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
  }).format(new Date(value));
}

function formatFullDateTime(value: string, locale: UiLocale): string {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  return new Intl.DateTimeFormat(locale === 'zh' ? 'zh-CN' : 'en-US', {
    dateStyle: 'medium',
    timeStyle: 'medium',
  }).format(date);
}

function compactId(value?: string | null): string {
  if (!value) return '—';
  return value.length > 20 ? `${value.slice(0, 8)}…${value.slice(-6)}` : value;
}

function messageToText(messages: ChatMessage[]): string {
  return messages.map((message) => `${message.role}: ${message.content}`).join('\n');
}

function asObject(value: unknown): Record<string, unknown> | null {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return null;
  return value as Record<string, unknown>;
}

function schemaLocalizedText(value: unknown, locale: UiLocale): string | undefined {
  if (typeof value === 'string') return value.trim() || undefined;
  const localized = asObject(value);
  if (!localized) return undefined;
  const keys = locale === 'zh'
    ? ['zh-CN', 'zh', 'zh-Hans', 'zh_Hans', 'default', 'en-US', 'en']
    : ['en-US', 'en', 'default', 'zh-CN', 'zh'];
  for (const key of keys) {
    const text = localized[key];
    if (typeof text === 'string' && text.trim()) return text.trim();
  }
  return undefined;
}

function approvalSchemaText(
  schema: Record<string, unknown>,
  property: 'title' | 'description',
  locale: UiLocale,
): string | undefined {
  const direct = schemaLocalizedText(schema[property], locale);
  if (direct) return direct;
  const translations = asObject(schema['x-i18n']);
  const localizedSchema = translations
    ? asObject(locale === 'zh'
      ? translations['zh-CN'] ?? translations.zh
      : translations['en-US'] ?? translations.en)
    : null;
  return localizedSchema ? schemaLocalizedText(localizedSchema[property], locale) : undefined;
}

function approvalArgumentValue(value: unknown): string {
  if (typeof value === 'string') return value;
  try {
    return JSON.stringify(value, null, 2) ?? String(value);
  } catch {
    return String(value);
  }
}

function readImageFile(file: File): Promise<ChatImageAttachment> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(reader.error || new Error('Image read failed'));
    reader.onload = () => {
      if (typeof reader.result !== 'string') {
        reject(new Error('Image read failed'));
        return;
      }
      resolve({ id: id('image'), name: file.name, mimeType: file.type, dataUrl: reader.result });
    };
    reader.readAsDataURL(file);
  });
}

function imageAttachmentsFromParts(parts: unknown[] | undefined, prefix: string): ChatImageAttachment[] {
  if (!parts) return [];
  return parts.flatMap((value, index) => {
    const part = asObject(value);
    if (part?.type !== 'image') return [];
    const source = asObject(part.source);
    const metadata = asObject(part.metadata);
    if (typeof source?.value !== 'string') return [];
    const mimeType = typeof source.mimeType === 'string' ? source.mimeType : 'image/jpeg';
    const dataUrl = source.value.startsWith('data:')
      ? source.value
      : source.kind === 'base64'
        ? `data:${mimeType};base64,${source.value}`
        : source.value;
    return [{
      id: `${prefix}:image:${index}`,
      name: typeof metadata?.fileName === 'string' ? metadata.fileName : `image-${index + 1}`,
      mimeType,
      dataUrl,
    }];
  });
}

function toolFailureDetails(value: unknown): ChatMessageToolFailure[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const call = asObject(item);
    if (!call || !['failed', 'rejected', 'blocked'].includes(String(call.status))) return [];
    const error = asObject(call.error);
    return [{
      toolId: typeof call.toolId === 'string' ? call.toolId : 'unknown-tool',
      functionName: typeof call.functionName === 'string' ? call.functionName : 'unknown-function',
      status: String(call.status),
      ...(typeof error?.code === 'string' ? { errorCode: error.code } : {}),
      ...(typeof error?.message === 'string' ? { errorMessage: error.message } : {}),
      ...(typeof call.sideEffectStatus === 'string' ? { sideEffectStatus: call.sideEffectStatus } : {}),
    }];
  });
}

function chatMessagesFromSnapshot(snapshot: HarnessThreadSnapshot): ChatMessage[] {
  const messages = snapshot.messages
    .filter((message): message is {
      role: 'user' | 'assistant';
      content: string;
      contentParts?: unknown[];
      metadata?: Record<string, unknown>;
    } =>
      (message.role === 'user' || message.role === 'assistant') && typeof message.content === 'string',
    );
  return messages.map((message, index) => {
    const metadata = asObject(message.metadata);
    const rawOutcome = asObject(metadata?.harnessOutcome);
    const rawError = asObject(rawOutcome?.error);
    const toolFailures = toolFailureDetails(rawOutcome?.toolFailures);
    const outcome: ChatMessageOutcome | undefined =
      rawOutcome?.status === 'failed' && typeof rawOutcome.runId === 'string'
        ? {
            status: 'failed',
            runId: rawOutcome.runId,
            ...(typeof rawError?.code === 'string' ? { errorCode: rawError.code } : {}),
            ...(typeof rawError?.message === 'string' ? { errorMessage: rawError.message } : {}),
            ...(toolFailures.length ? { toolFailures } : {}),
          }
        : undefined;
    const runId = typeof metadata?.harnessRunId === 'string'
      ? metadata.harnessRunId
      : outcome?.runId;
    const turnId = typeof metadata?.harnessTurnId === 'string'
      ? metadata.harnessTurnId
      : undefined;
    const images = imageAttachmentsFromParts(message.contentParts, `${snapshot.threadId}:${index}`);
    return {
      id: outcome
        ? `${snapshot.threadId}:run-outcome:${outcome.runId}`
        : `${snapshot.threadId}:message:${index}`,
      role: message.role,
      content: message.content,
      createdAt: typeof metadata?.harnessSteeredAt === 'string' ? metadata.harnessSteeredAt : snapshot.updatedAt,
      ...(typeof metadata?.steerCommandId === 'string' ? {steerCommandId: metadata.steerCommandId} : {}),
      ...(typeof metadata?.harnessSteeredAt === 'string' ? {steeredAt: metadata.harnessSteeredAt} : {}),
      ...(images.length ? { images } : {}),
      ...(outcome ? { outcome } : {}),
      ...(runId ? { runId } : {}),
      ...(turnId ? { turnId } : {}),
    };
  });
}

function threadFromSnapshot(
  snapshot: HarnessThreadSnapshot,
  local?: ThreadRecord,
): ThreadRecord {
  const messages = chatMessagesFromSnapshot(snapshot);
  const firstUser = messages.find((message) => message.role === 'user');
  const serverTitle = snapshot.title?.trim();
  return {
    id: snapshot.threadId,
    harnessEngine: snapshot.harnessEngine ?? local?.harnessEngine,
    modelId: snapshot.modelId ?? local?.modelId,
    revision: typeof snapshot.revision === 'number' ? snapshot.revision : local?.revision,
    title:
      serverTitle ||
      (local?.customTitle ? local.title : '') ||
      snapshot.preview ||
      (firstUser && Array.from(firstUser.content.trim()).slice(0, 34).join('')) ||
      local?.title ||
      uiCopy.zh.newThread,
    updatedAt: snapshot.chatActivityAt || snapshot.updatedAt,
    messages,
    workspaceId: snapshot.workspaceContext?.workspaceId ?? null,
    workspaceBindingVersion: snapshot.workspaceBindingVersion ?? 0,
    activeRunId: snapshot.activeRunId,
    queuedCommandCount: snapshot.queuedCommandCount,
    hasPausedRun: snapshot.hasPausedRun,
    runSummaries: Array.isArray(snapshot.runSummaries) ? snapshot.runSummaries : [],
    customTitle: Boolean(serverTitle) || local?.customTitle,
  };
}

function mergeThreadSnapshot(
  local: ThreadRecord | undefined,
  snapshot: HarnessThreadSnapshot,
): ThreadRecord {
  const refreshed = threadFromSnapshot(snapshot, local);
  if (!local) return refreshed;
  local = {
    ...local,
    messages: withoutSupersededTurnMessages(local.messages, snapshot),
  };
  const confirmedRuns = new Set((snapshot.runSummaries || [])
    .filter((summary) => summary.status !== 'failed').map((summary) => summary.runId));
  local = { ...local, messages: local.messages.filter((message) => !(
    message.outcome?.status === 'failed' && !message.outcome.errorCode &&
    confirmedRuns.has(message.outcome.runId) && isRunTransportError(message.outcome.errorMessage)
  )) };
  const previousMessagesByContent = new Map<string, ChatMessage[]>();
  for (const message of local.messages) {
    const key = message.steerCommandId || JSON.stringify([message.role, message.content]);
    const matches = previousMessagesByContent.get(key) || [];
    matches.push(message);
    previousMessagesByContent.set(key, matches);
  }
  return {
    ...refreshed,
    activeRunId: refreshed.activeRunId ?? null,
    messages: refreshed.messages.length < local.messages.length
      ? local.messages
      : refreshed.messages.map((message) => {
          // Server message IDs are snapshot-position based. Keep the local ID
          // for matching role/content pairs even if the server inserted or
          // regrouped assistant messages, so execution timelines stay linked
          // to their original user prompt after switching chats.
          const key = message.steerCommandId || JSON.stringify([message.role, message.content]);
          const previous = previousMessagesByContent.get(key)?.shift();
          if (!previous) return message;
          return {
            ...message,
            id: previous.id,
            createdAt: previous.createdAt,
            ...(message.images?.length ? {} : previous.images?.length ? { images: previous.images } : {}),
            ...(message.outcome ? {} : previous.outcome ? { outcome: previous.outcome } : {}),
          };
        }),
  };
}

function runStatusFromSummary(status: string): RunStatus {
  if (status === 'completed' || status === 'failed' || status === 'cancelled') return status;
  if (status === 'waitingForApproval') return 'waitingForApproval';
  if (status === 'paused') return 'paused';
  if (status === 'created' || status === 'preparing' || status === 'waitingForAdmission') return 'queued';
  return 'running';
}

function isTerminalRunStatus(status: RunStatus): status is Extract<RunStatus, 'completed' | 'failed' | 'cancelled'> {
  return status === 'completed' || status === 'failed' || status === 'cancelled';
}

function mergeServerThreads(
  localThreads: ThreadRecord[],
  snapshots: HarnessThreadSnapshot[],
  summary = false,
): ThreadRecord[] {
  if (!snapshots.length) return localThreads;
  const localById = new Map(localThreads.map((thread) => [thread.id, thread]));
  const remoteIds = new Set(snapshots.map((snapshot) => snapshot.threadId));
  const remoteThreads = snapshots.map((snapshot) => {
    const local = localById.get(snapshot.threadId);
    if (!summary) return mergeThreadSnapshot(local, snapshot);
    if (!local || local.historyPending) {
      return {...threadFromSnapshot(snapshot, local), historyPending: true};
    }
    const updated = threadFromSnapshot(snapshot, local);
    return {
      ...local,
      title: updated.title,
      customTitle: updated.customTitle,
      modelId: updated.modelId,
      workspaceId: updated.workspaceId,
      workspaceBindingVersion: updated.workspaceBindingVersion,
      updatedAt: updated.updatedAt,
    };
  });
  return [
    ...remoteThreads,
    ...localThreads.filter((thread) => !remoteIds.has(thread.id)),
  ];
}

function SettingRow({
  label,
  description,
  children,
  className,
}: {
  label: string;
  description?: string;
  children: React.ReactNode;
  className?: string;
}) {
  return (
    <label className={`grid min-w-0 gap-3 border-b border-white/[0.06] py-4 last:border-0 md:grid-cols-[minmax(15rem,1.15fr)_minmax(14rem,0.85fr)] md:items-center ${className ?? ''}`}>
      <span className="min-w-0">
        <span className="block text-sm font-medium text-slate-200">{label}</span>
        {description && <span className="mt-1 block text-xs leading-5 text-slate-500">{description}</span>}
      </span>
      {children}
    </label>
  );
}

function agentOSStatusLabel(status: AgentOSConnectionSnapshot['status'], locale: UiLocale): string {
  const ui = uiCopy[locale];
  if (status === 'connected') return ui.connected;
  if (status === 'connecting') return ui.connecting;
  return ui.disconnected;
}

function AgentOSIndicator({
  connection,
  locale,
  onReconnect,
  placement = 'below',
}: {
  connection: AgentOSConnectionSnapshot;
  locale: UiLocale;
  onReconnect: () => void | Promise<void>;
  placement?: 'above' | 'below';
}) {
  const [open, setOpen] = useState(false);
  const rootRef = useRef<HTMLDivElement | null>(null);
  const ui = uiCopy[locale];
  const label = agentOSStatusLabel(connection.status, locale);
  const color = connection.status === 'connected'
    ? 'connection-dot connection-dot--connected'
    : connection.status === 'connecting'
      ? 'connection-dot connection-dot--connecting'
      : 'connection-dot connection-dot--disconnected';

  useEffect(() => {
    if (!open) return;
    const handleOutsidePointerDown = (event: PointerEvent) => {
      if (rootRef.current && !rootRef.current.contains(event.target as Node)) {
        setOpen(false);
      }
    };
    document.addEventListener('pointerdown', handleOutsidePointerDown);
    return () => document.removeEventListener('pointerdown', handleOutsidePointerDown);
  }, [open]);

  return (
    <div ref={rootRef} className={placement === 'below' ? 'relative' : undefined}>
      <button
        type="button"
        className="icon-button rounded-lg p-1.5 text-slate-400 hover:bg-white/[0.06] hover:text-slate-100"
        onClick={() => setOpen((current) => !current)}
        aria-label={`${ui.connection}: ${label}`}
        title={`${ui.connection}: ${label}`}
      >
        <span className={`${color} ${connection.status === 'connecting' ? 'animate-pulse' : ''}`} />
      </button>
      {open && (
        <div className={`connection-popover absolute right-0 z-50 w-72 rounded-xl border border-white/[0.1] bg-[#17191f] p-3 shadow-2xl shadow-black/30 ${placement === 'above' ? 'connection-popover--above' : 'connection-popover--below'}`}>
          <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
            <span className={`h-2.5 w-2.5 rounded-full ${color}`} />
            {label}
          </div>
          <div className="mt-3 space-y-2 border-t border-white/[0.07] pt-3 text-[10px] text-slate-500">
            <div className="flex items-center justify-between gap-3"><span>{ui.agentosModels}</span><span className="font-mono text-slate-300">{connection.models.length}</span></div>
            <div className="flex items-center justify-between gap-3"><span>{ui.tools}</span><span className="font-mono text-slate-300">{connection.tools.length}</span></div>
            {connection.nextRetryAt && <div className="flex items-center justify-between gap-3"><span>{ui.nextRetry}</span><span className="font-mono text-amber-200">{new Intl.DateTimeFormat(locale === 'zh' ? 'zh-CN' : 'en-US', { hour: '2-digit', minute: '2-digit', second: '2-digit' }).format(connection.nextRetryAt)}</span></div>}
            {connection.error && <div className="break-words rounded-lg border border-rose-300/10 bg-rose-300/[0.06] p-2 leading-4 text-rose-200/80">{connection.error}</div>}
          </div>
          <button
            type="button"
            className="mt-3 flex w-full items-center justify-center gap-1.5 rounded-lg border border-cyan-200/15 bg-cyan-300/[0.08] px-3 py-2 text-xs font-semibold text-cyan-100 hover:bg-cyan-300/[0.14]"
            onClick={() => { setOpen(false); void onReconnect(); }}
          >
            <RefreshCw size={13} />
            {ui.reconnectAgentOS}
          </button>
        </div>
      )}
    </div>
  );
}

function HarnessEngineSelector({
  engine,
  locale,
  isSwitching,
  options = harnessEngineOptions,
  readOnly = false,
  onSelect,
}: {
  engine: HarnessEngineId;
  locale: UiLocale;
  isSwitching: boolean;
  options?: readonly HarnessEngineId[];
  readOnly?: boolean;
  onSelect: (engine: HarnessEngineId) => void;
}) {
  const [open, setOpen] = useState(false);
  const rootRef = useRef<HTMLDivElement | null>(null);
  const ui = uiCopy[locale];
  const label = harnessEngineLabel(engine, locale);

  useEffect(() => {
    if (!open) return;
    const handleOutsidePointerDown = (event: PointerEvent) => {
      if (rootRef.current && !rootRef.current.contains(event.target as Node)) {
        setOpen(false);
      }
    };
    document.addEventListener('pointerdown', handleOutsidePointerDown);
    return () => document.removeEventListener('pointerdown', handleOutsidePointerDown);
  }, [open]);

  useEffect(() => {
    if (isSwitching || readOnly) setOpen(false);
  }, [isSwitching, readOnly]);

  return (
    <div ref={rootRef} className="harness-engine-selector relative min-w-0">
      <button
        type="button"
        className="harness-engine-button flex min-w-0 items-center gap-1 rounded-lg px-1.5 py-1 text-xs"
        onClick={() => setOpen((current) => !current)}
        disabled={isSwitching || readOnly}
        aria-busy={isSwitching}
        aria-label={ui.harnessEngine}
        title={ui.harnessEngine}
        aria-haspopup="menu"
        aria-expanded={open}
      >
        {isSwitching ? <RefreshCw size={14} className="shrink-0 animate-spin" aria-hidden="true" /> : <Cpu size={14} className="shrink-0" aria-hidden="true" />}
        <span className="harness-engine-button-label min-w-0 flex-1 truncate">{label}</span>
        {!readOnly && (open ? <ChevronUp size={12} className="shrink-0" aria-hidden="true" /> : <ChevronDown size={12} className="shrink-0" aria-hidden="true" />)}
      </button>
      {open && !readOnly && (
        <div className="harness-menu harness-engine-popover absolute bottom-[calc(100%+0.375rem)] left-0 z-50 w-52 rounded-lg border p-1 shadow-2xl" role="menu" aria-label={ui.harnessEngine}>
          <div className="harness-menu-title">{ui.harnessEngine}</div>
          <div className="harness-menu-group">
            {options.map((option) => {
              const optionLabel = harnessEngineLabel(option, locale);
              const active = option === engine;
              return (
                <button
                  key={option}
                  type="button"
                  className="harness-engine-option"
                  onClick={() => { setOpen(false); onSelect(option); }}
                  role="menuitemradio"
                  aria-checked={active}
                >
                  <span className="min-w-0 truncate">{optionLabel}</span>
                  {active && <Check size={12} className="shrink-0" aria-hidden="true" />}
                </button>
              );
            })}
          </div>
        </div>
      )}
    </div>
  );
}

async function copyTextToClipboard(text: string): Promise<void> {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return;
    }
  } catch {
    // Embedded HTTP WebViews may not expose the asynchronous Clipboard API.
  }

  const textarea = document.createElement('textarea');
  textarea.value = text;
  textarea.setAttribute('readonly', '');
  textarea.style.position = 'fixed';
  textarea.style.opacity = '0';
  document.body.appendChild(textarea);
  textarea.select();
  let copied = false;
  try {
    copied = document.execCommand('copy');
  } finally {
    textarea.remove();
  }
  if (!copied) throw new Error('Clipboard copy was rejected');
}

function App() {
  const isSidebarSurface = new URLSearchParams(window.location.search).get('surface') === 'sidebar';
  const [globalSettings, setSettings] = useState<HarnessSettings>(() => {
    const stored = readStored<Partial<HarnessSettings>>(SETTINGS_KEY, defaultSettings);
    return normalizeSettings(cloudAgentOSGateway ? {
      ...stored, appearance: defaultSettings.appearance, disabledToolIds: [],
      approvalMode: defaultSettings.approvalMode,
      visionMode: defaultSettings.visionMode,
      visionModelId: defaultSettings.visionModelId,
      decisionModelId: defaultSettings.decisionModelId,
      systemOneToolSelectionEnabled: defaultSettings.systemOneToolSelectionEnabled,
    } : stored);
  });
  const [cloudAppearanceState, setCloudAppearanceState] = useState<'loading' | 'ready' | 'error'>(
    cloudAgentOSGateway ? 'loading' : 'ready',
  );
  const [cloudToolSettingsState, setCloudToolSettingsState] = useState<'loading' | 'ready' | 'error'>(
    cloudAgentOSGateway ? 'loading' : 'ready',
  );
  const [cloudRuntimeState, setCloudRuntimeState] = useState<'loading' | 'ready' | 'error'>(
    cloudAgentOSGateway ? 'loading' : 'ready',
  );
  const [initialHostContext] = useState(initialAgentOsHostContext);
  const [hostTheme, setHostTheme] = useState<SystemTheme | null>(
    () => initialHostContext.theme,
  );
  const [hostLocale, setHostLocale] = useState<UiLocale | null>(
    () => initialHostContext.locale,
  );
  const [threads, setThreads] = useState<ThreadRecord[]>(() =>
    isSidebarSurface ? [] : [createThread()],
  );
  const threadsRef = useRef(threads);
  threadsRef.current = threads;
  const [unreadThreadIds, setUnreadThreadIds] = useState<Set<string>>(readUnreadThreadIds);
  const [permissionModesByThread, setPermissionModesByThread] = useState<Record<string, PermissionMode>>(readThreadPermissionModes);
  const [workspaces, setWorkspaces] = useState<HarnessWorkspace[]>([]);
  const [workspaceDialog, setWorkspaceDialog] = useState<WorkspaceDialogState | null>(null);
  const [isSavingWorkspace, setIsSavingWorkspace] = useState(false);
  const [isRemoteWorkspaceMode, setIsRemoteWorkspaceMode] = useState(false);
  const [activeThreadId, setActiveThreadId] = useState('');
  const bootstrapThreadIdRef = useRef(threads[0]?.id);
  const serverChatIdsRef = useRef(new Set<string>());
  const activeThreadIdRef = useRef(activeThreadId);
  const [isSidebarHistoryReady, setIsSidebarHistoryReady] = useState(
    () => !isSidebarSurface,
  );
  const [composerDraftsByThread, setComposerDraftsByThread] = useState<Record<string, ComposerDraftSnapshot>>({});
  const composerDraftsRef = useRef(composerDraftsByThread);
  const [composerDraftStorageReady, setComposerDraftStorageReady] = useState(false);
  const pendingComposerDraftSnapshotsRef = useRef(new Map<string, ComposerDraftSnapshot>());
  const composerDraftWriteTimersRef = useRef(new Map<string, number>());
  const [pendingImageReadsByThread, setPendingImageReadsByThread] = useState<Record<string, number>>({});
  const [runStatus, setRunStatus] = useState<RunStatus>('idle');
  const [pendingRunControl, setPendingRunControl] = useState<'pause_run' | 'resume_run' | 'stop_turn' | null>(null);
  const runControlRef = useRef<AbortController | null>(null);
  const [runId, setRunId] = useState<string | null>(null);
  const displayedRunIdRef = useRef(runId);
  displayedRunIdRef.current = runId;
  const [turnId, setTurnId] = useState<string | null>(null);
  const [lastSequence, setLastSequence] = useState(0);
  const [assistantDraft, setAssistantDraft] = useState('');
  const assistantDraftRef = useRef('');
  const assistantOutputBoundaryRef = useRef(false);
  const [executionRunsByThread, setExecutionRunsByThread] = useState<Record<string, RunTimeline[]>>({});
  const runDetailControllersRef = useRef<Map<string, AbortController>>(new Map());
  const [currentExecutionId, setCurrentExecutionId] = useState<string | null>(null);
  const [clockNow, setClockNow] = useState(() => Date.now());
  const [editingMessage, setEditingMessage] = useState<{ id: string; value: string; saving: boolean } | null>(null);
  const isEditingSentMessage = editingMessage !== null;
  const [isQueueingEnabled, setIsQueueingEnabled] = useState(true);
  const [result, setResult] = useState<HarnessResult | null>(null);
  const [approval, setApproval] = useState<ApprovalRequest | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [isSettingsOpen, setIsSettingsOpen] = useState(false);
  const [isRefreshingModels, setIsRefreshingModels] = useState(false);
  const [traceSelection, setTraceSelection] = useState<TraceSelection | null>(null);
  const [traceEvents, setTraceEvents] = useState<HarnessEvent[]>([]);
  const [traceStatus, setTraceStatus] = useState<RunStatus>('idle');
  const [traceLoading, setTraceLoading] = useState(false);
  const [traceError, setTraceError] = useState<string | null>(null);
  const [traceLoadAttempt, setTraceLoadAttempt] = useState(0);
  const [isMobileSidebarOpen, setIsMobileSidebarOpen] = useState(false);
  const [isConnected, setIsConnected] = useState<boolean | null>(null);
  const [hostEngine, setHarnessEngine] = useState<HarnessEngineId>('agentos');
  const [cloudEngines, setCloudEngines] = useState<HarnessEngineId[]>(['agentos']);
  const [pendingEngineSwitch, setPendingEngineSwitch] = useState<HarnessEngineId | null>(null);
  const [isSwitchingHarnessEngine, setIsSwitchingHarnessEngine] = useState(false);
  const [runtimeToast, setRuntimeToast] = useState<{
    message: string;
    tone: 'info' | 'success' | 'error';
  } | null>(null);
  const [threadDialog, setThreadDialog] = useState<ThreadDialogState>(null);
  const threadDeletionsInFlightRef = useRef(new Set<string>());
  const [branchingMessageId, setBranchingMessageId] = useState<string | null>(null);
  const [expandedEvents, setExpandedEvents] = useState<Record<string, boolean>>({});
  const [sidebarWidth, setSidebarWidth] = useState(() => {
    if (typeof window === 'undefined') return SIDEBAR_MIN_WIDTH;
    return clampNumber(Math.round(window.innerWidth * 0.25), SIDEBAR_MIN_WIDTH, SIDEBAR_MAX_WIDTH);
  });
  const [traceWidth, setTraceWidth] = useState(() => {
    const stored = readStored<number>('harness.desktop.right-pane-width', DEFAULT_TRACE_WIDTH);
    return typeof stored === 'number' && Number.isFinite(stored) ? clampNumber(stored, TRACE_MIN_WIDTH, TRACE_MAX_WIDTH) : DEFAULT_TRACE_WIDTH;
  });
  const [draggingSplitter, setDraggingSplitter] = useState<SplitterKind | null>(null);
  const streamController = useRef<AbortController | null>(null);
  const suspendedRunObservers = useRef(new Set<string>());
  const traceControllerRef = useRef<AbortController | null>(null);
  const toolSettingsLoadRevision = useRef(0);
  const toolSettingsWriteQueue = useRef<Promise<void>>(Promise.resolve());

  const streamRunRef = useRef<(
    runId: string,
    afterSequence: number,
    threadId: string,
    timelineId: string,
  ) => Promise<void>>(async () => undefined);
  const executionIdRef = useRef<string | null>(null);
  const executionThreadRef = useRef<string | null>(null);
  const runtimeToastTimer = useRef<number | null>(null);
  const workspaceMovesInFlightRef = useRef(new Map<string, Promise<void>>());
  const threadSubmissionsInFlightRef = useRef(new Map<string, Promise<void>>());
  const pendingSidebarResumeSessionRef = useRef<string | null>(null);
  const focusComposerThreadIdRef = useRef<string | null>(null);
  const messageScrollRef = useRef<HTMLDivElement | null>(null);
  const messageFollowRef = useRef(true);
  const steerScrollTargetRef = useRef<{threadId: string; messageId: string; commandId: string} | null>(null);
  const messageElementsRef = useRef(new Map<string, HTMLDivElement>());
  const bottomRef = useRef<HTMLDivElement | null>(null);
  const sidebarWidthRef = useRef(sidebarWidth);
  const traceWidthRef = useRef(traceWidth);
  const agentos = useAgentOSConnection();
  const activeThread = threads.find((thread) => thread.id === activeThreadId) || threads[0];
  const harnessEngine = cloudAgentOSGateway ? activeThread?.harnessEngine ?? hostEngine : hostEngine;
  const engineModels = useMemo(
    () => orderedChatModels(agentos.models.filter((model) => supportsEngineProtocol(model, harnessEngine))),
    [agentos.models, harnessEngine],
  );
  const agentosToken = agentos.getBearerToken();
  const harnessToken = agentosToken || (usesAgentOSGatewayAuth() ? '' : globalSettings.bearerToken);

  useEffect(() => {
    if (
      agentos.status !== 'connected' ||
      agentos.modelsStatus !== 'ready' ||
      agentos.error !== null ||
      agentos.toolCatalogError !== null ||
      cloudAgentOSGateway
    ) return;
    setSettings((current) => migrateAgentOSToolPreferences(current, agentos.tools));
  }, [agentos.error, agentos.modelsStatus, agentos.status, agentos.toolCatalogError, agentos.tools]);

  const showRuntimeToast = (
    message: string,
    tone: 'info' | 'success' | 'error' = 'info',
  ) => {
    if (runtimeToastTimer.current !== null) {
      window.clearTimeout(runtimeToastTimer.current);
    }
    setRuntimeToast({ message, tone });
    runtimeToastTimer.current = window.setTimeout(() => {
      runtimeToastTimer.current = null;
      setRuntimeToast(null);
    }, tone === 'error' ? 5500 : 3500);
  };

  const dismissRuntimeToast = () => {
    if (runtimeToastTimer.current !== null) {
      window.clearTimeout(runtimeToastTimer.current);
      runtimeToastTimer.current = null;
    }
    setRuntimeToast(null);
  };

  const replaceAssistantDraft = (content: string) => {
    assistantDraftRef.current = content;
    assistantOutputBoundaryRef.current = false;
    setAssistantDraft(content);
  };

  const appendAssistantDraft = (text: string) => {
    if (!text) return;
    const current = assistantDraftRef.current;
    const separator =
      assistantOutputBoundaryRef.current &&
      current.trim().length > 0 &&
      !current.endsWith('\n') &&
      !text.startsWith('\n')
        ? '\n'
        : '';
    const next = current + separator + text;
    assistantDraftRef.current = next;
    assistantOutputBoundaryRef.current = false;
    setAssistantDraft(next);
  };

  const markAssistantOutputBoundary = () => {
    if (assistantDraftRef.current.trim().length > 0) {
      assistantOutputBoundaryRef.current = true;
    }
  };

  const desktopPanelsEnabled = isHarnessDesktopRuntime() && !isSidebarSurface && !isRemoteWorkspaceMode;
  const desktopPanels = useDesktopWorkspacePanels({
    enabled: desktopPanelsEnabled,
    threadId: activeThread?.id,
    workspaceId: activeThread?.workspaceId,
    workspaces,
    closeTrace: () => handleCloseEventLog(),
    reportError: (message) => showRuntimeToast(message, 'error'),
  });
  const [threadModelIds, setThreadModelIds] = useState<Record<string, string>>(
    () => readStored<Record<string, string>>('harness.thread-models.v1', {}),
  );
  const settingsForThread = (thread: ThreadRecord | undefined): HarnessSettings => {
    const activeLlmId = resolveThreadProfileId(
      globalSettings.llms, globalSettings.activeLlmId,
      thread ? threadModelIds[thread.id] : undefined, thread?.modelId,
    );
    return normalizeSettings({...globalSettings, activeLlmId});
  };
  const settings = settingsForThread(activeThread);
  useEffect(() => {
    localStorage.setItem('harness.thread-models.v1', JSON.stringify(threadModelIds));
  }, [threadModelIds]);
  useEffect(() => {
    setThreadModelIds(current => {
      const next = {...current};
      let changed = false;
      for (const thread of threads) {
        if (current[thread.id] !== undefined) continue;
        const profile = thread.modelId
          ? globalSettings.llms.find(item => item.model === thread.modelId || item.agentosModelId === thread.modelId)
          : globalSettings.llms.find(item => item.id === globalSettings.activeLlmId);
        if (profile) { next[thread.id] = profile.id; changed = true; }
      }
      return changed ? next : current;
    });
  }, [threads, globalSettings.llms, globalSettings.activeLlmId]);

  useEffect(() => {
    const pending = activeThread?.runSummaries?.find((summary) =>
      summary.status === 'waitingForApproval' && summary.pendingApproval,
    )?.pendingApproval;
    if (pending) {
      setApproval(pending);
    } else {
      setApproval((current) => current?.threadId !== activeThread?.id ? null : current);
    }
  }, [activeThread?.id, activeThread?.runSummaries]);
  const composerThreadId = activeThread?.id || '';
  const [humanInputs, setHumanInputs] = useState<Record<string, HumanInputRequest | null>>({});
  useEffect(() => {
    if (!activeThread?.runSummaries?.length) return;
    const summaries = activeThread.runSummaries;
    const pending = [...summaries].reverse().find((summary) => !isTerminalRunStatus(runStatusFromSummary(summary.status)) && summary.pendingHumanInput)?.pendingHumanInput;
    setHumanInputs((current) => ({...current, [activeThread.id]: pending || null}));
  }, [activeThread?.id, activeThread?.runSummaries]);
  const humanInput = humanInputs[composerThreadId] !== undefined ? humanInputs[composerThreadId]
    : [...(activeThread?.runSummaries || [])].reverse().find((summary) => !isTerminalRunStatus(runStatusFromSummary(summary.status)) && summary.pendingHumanInput)?.pendingHumanInput;

  const commandHistory = useMemo(() => activeThread?.messages
    .filter((message) => message.role === 'user' && message.content.trim().length > 0)
    .map((message) => message.content) ?? [], [activeThread?.id, activeThread?.messages]);
  const decisionModelSelected = !cloudAgentOSGateway && Boolean(settings.decisionModelId.trim());
  const decisionModelAvailable = harnessEngine === 'agentos' && agentos.decisionModels.some(
    (model) => model.id === settings.decisionModelId,
  );
  const activePermissionMode = activeThread
    ? permissionModesByThread[activeThread.id] ??
      (activeThread.workspaceId
        ? 'trust'
        : decisionModelSelected ? 'review' : 'trust')
    : 'trust';
  const activeComposerDraft = composerDraftsByThread[composerThreadId] || emptyComposerDraft();
  const input = activeComposerDraft.input;
  const selectedImages = activeComposerDraft.images;
  const queuedDrafts = activeComposerDraft.queuedDrafts;
  const editingDraft = activeComposerDraft.editingDraft;
  const pendingImageReads = pendingImageReadsByThread[composerThreadId] || 0;

  const flushComposerDraft = (threadId: string) => {
    const timer = composerDraftWriteTimersRef.current.get(threadId);
    if (timer !== undefined) window.clearTimeout(timer);
    composerDraftWriteTimersRef.current.delete(threadId);
    const snapshot = pendingComposerDraftSnapshotsRef.current.get(threadId);
    if (!snapshot) return;
    pendingComposerDraftSnapshotsRef.current.delete(threadId);
    void writeComposerDraft(threadId, snapshot).catch(() => undefined);
  };

  const updateComposerDraftForThread = (
    threadId: string,
    update: (draft: ComposerDraftSnapshot) => ComposerDraftSnapshot,
  ) => {
    if (!threadId) return;
    const currentDraft = composerDraftsRef.current[threadId] || emptyComposerDraft();
    const nextDraft = update(currentDraft);
    const nextDrafts = { ...composerDraftsRef.current, [threadId]: nextDraft };
    composerDraftsRef.current = nextDrafts;
    setComposerDraftsByThread(nextDrafts);
    pendingComposerDraftSnapshotsRef.current.set(threadId, nextDraft);
    const previousTimer = composerDraftWriteTimersRef.current.get(threadId);
    if (previousTimer !== undefined) window.clearTimeout(previousTimer);
    composerDraftWriteTimersRef.current.set(
      threadId,
      window.setTimeout(() => flushComposerDraft(threadId), 300),
    );
  };

  const removeComposerDraftForThread = (threadId: string) => {
    const timer = composerDraftWriteTimersRef.current.get(threadId);
    if (timer !== undefined) window.clearTimeout(timer);
    composerDraftWriteTimersRef.current.delete(threadId);
    pendingComposerDraftSnapshotsRef.current.delete(threadId);
    const nextDrafts = { ...composerDraftsRef.current };
    delete nextDrafts[threadId];
    composerDraftsRef.current = nextDrafts;
    setComposerDraftsByThread(nextDrafts);
    void deleteComposerDraft(threadId).catch(() => undefined);
  };

  const isRestoringSidebarSession = isSidebarSurface && !isSidebarHistoryReady;
  const locale = resolveLocale(settings.appearance.language, hostLocale);
  const ui = uiCopy[locale];
  useEffect(() => {
    if (focusComposerThreadIdRef.current !== activeThreadId) return;
    focusComposerThreadIdRef.current = null;
    requestAnimationFrame(() => {
      document.querySelector<HTMLTextAreaElement>('.composer-input')?.focus();
    });
  }, [activeThreadId]);
  const handleCopySessionId = async (threadId: string) => {
    try {
      await copyTextToClipboard(threadId);
      showRuntimeToast(ui.sessionIdCopied, 'success');
    } catch {
      showRuntimeToast(ui.sessionIdCopyFailed, 'error');
    }
  };
  const refreshWorkspaces = async () => {
    const items = await listWorkspaces(harnessToken, true);
    setWorkspaces(items);
    return items;
  };
  const workspaceMovePreconditions = async (thread: ThreadRecord) => {
    const snapshot = await readThread(thread.id, harnessToken);
    if (!snapshot) throw new Error('无法读取远程聊天的最新状态');
    return {
      revision: snapshot.revision,
      bindingVersion: snapshot.workspaceBindingVersion ?? 0,
      workspaceId: snapshot.workspaceContext?.workspaceId ?? null,
    };
  };
  const handleAddWorkspace = async (): Promise<void> => {
    if (isRemoteWorkspaceMode) {
      showRuntimeToast(ui.workspaceManageOnDevice, 'info');
      return;
    }
    if (usesAgentOSGatewayAuth() && (!harnessToken || agentos.status !== 'connected')) {
      showRuntimeToast(ui.workspaceConnectionRequired, 'error');
      return;
    }
    setWorkspaceDialog({ name: '', folderPaths: [], nameManuallyEdited: false });
  };
  const handleManageWorkspace = (workspace: HarnessWorkspace) => {
    if (isRemoteWorkspaceMode) {
      showRuntimeToast(ui.workspaceManageOnDevice, 'info');
      return;
    }
    setWorkspaceDialog({
      workspace,
      name: workspace.name,
      folderPaths: workspace.folderPaths?.length
        ? [...workspace.folderPaths]
        : workspace.rootPath ? [workspace.rootPath] : [],
      nameManuallyEdited: true,
    });
  };
  const handleAddWorkspaceFolder = async () => {
    let folderPath: string | null = null;
    try {
      folderPath = await pickWorkspaceDirectory();
    } catch (cause) {
      const detail = cause instanceof Error ? `: ${cause.message}` : '';
      showRuntimeToast(`${ui.workspaceSaveFailed}${detail}`, 'error');
      return;
    }
    const normalized = folderPath?.trim();
    if (!normalized) return;
    setWorkspaceDialog((current) => {
      if (!current || current.folderPaths.includes(normalized)) return current;
      const folderPaths = [...current.folderPaths, normalized];
      const name = !current.nameManuallyEdited || !current.name.trim()
        ? workspaceFolderName(folderPaths[0])
        : current.name;
      return { ...current, folderPaths, name };
    });
  };
  const handleSaveWorkspace = async (name: string, folderPaths: string[]) => {
    if (!folderPaths.length) {
      showRuntimeToast(ui.workspaceNeedsFolder, 'error');
      return;
    }
    const normalizedName = name.trim() || workspaceFolderName(folderPaths[0]);
    setIsSavingWorkspace(true);
    try {
      if (workspaceDialog?.workspace) {
        await updateWorkspace(workspaceDialog.workspace.workspaceId, {
          name: normalizedName,
          folderPaths,
        }, harnessToken);
      } else {
        await createWorkspace(folderPaths, harnessToken, normalizedName);
      }
      await refreshWorkspaces();
      setWorkspaceDialog(null);
      showRuntimeToast(ui.workspaceSaved, 'success');
    } catch (cause) {
      const detail = cause instanceof Error ? `: ${cause.message}` : '';
      showRuntimeToast(`${ui.workspaceSaveFailed}${detail}`, 'error');
    } finally {
      setIsSavingWorkspace(false);
    }
  };
  const handleOpenWorkspaceFolder = async (folderPath: string) => {
    try {
      if (await openWorkspaceDirectory(folderPath)) return;
      showRuntimeToast(ui.workspaceManageOnDevice, 'info');
    } catch (cause) {
      const detail = cause instanceof Error ? `: ${cause.message}` : '';
      showRuntimeToast(`${ui.openFolder}${detail}`, 'error');
    }
  };
  const handleMoveThread = async (
    thread: ThreadRecord,
    workspaceId: string | null,
  ) => {
    if ((thread.workspaceId ?? null) === workspaceId) return;
    const pendingSubmission = threadSubmissionsInFlightRef.current.get(thread.id);
    const wasUnsaved = (thread.revision ?? 0) === 0 && !thread.activeRunId &&
      thread.messages.length === 0 && !pendingSubmission;
    const previousWorkspaceId = thread.workspaceId ?? null;
    setThreads((current) => current.map((item) => item.id === thread.id
      ? { ...item, workspaceId }
      : item));
    if (wasUnsaved) return;
    try {
      await pendingSubmission;
      const preconditions = await workspaceMovePreconditions(thread);
      const receipt = await setThreadWorkspace({
        threadId: thread.id,
        workspaceId,
        expectedBindingVersion: preconditions.bindingVersion,
        expectedRevision: preconditions.revision,
        token: harnessToken,
      });
      if (receipt.status === 'rejected') {
        throw new Error(receipt.reason || 'Harness 拒绝更改工作区');
      }
      setThreads((current) => current.map((item) => item.id === thread.id
        ? {
            ...item,
            workspaceId,
            workspaceBindingVersion: preconditions.bindingVersion +
              (preconditions.workspaceId === workspaceId ? 0 : 1),
            ...(typeof receipt.revision === 'number' ? { revision: receipt.revision } : {}),
          }
        : item));
      showRuntimeToast(ui.workspaceMoved, 'success');
    } catch (cause) {
      setThreads((current) => current.map((item) => item.id === thread.id
        ? { ...item, workspaceId: previousWorkspaceId }
        : item));
      const detail = cause instanceof Error ? `: ${cause.message}` : '';
      showRuntimeToast(`${ui.workspaceMoveFailed}${detail}`, 'error');
    }
  };
  const handleRemoveWorkspace = async (workspace: HarnessWorkspace) => {
    try {
      const boundThreads = threads.filter((thread) => thread.workspaceId === workspace.workspaceId);
      for (const thread of boundThreads) {
        const pendingSubmission = threadSubmissionsInFlightRef.current.get(thread.id);
        if ((thread.revision ?? 0) === 0 && !thread.activeRunId &&
            thread.messages.length === 0 && !pendingSubmission) {
          setThreads((current) => current.map((item) => item.id === thread.id
            ? { ...item, workspaceId: null }
            : item));
          continue;
        }
        await pendingSubmission;
        const preconditions = await workspaceMovePreconditions(thread);
        const receipt = await setThreadWorkspace({
          threadId: thread.id,
          workspaceId: null,
          expectedBindingVersion: preconditions.bindingVersion,
          expectedRevision: preconditions.revision,
          token: harnessToken,
        });
        if (receipt.status === 'rejected') {
          throw new Error(receipt.reason || `无法移出聊天 ${thread.title}`);
        }
        setThreads((current) => current.map((item) => item.id === thread.id
          ? {
              ...item,
              workspaceId: null,
              workspaceBindingVersion: preconditions.bindingVersion +
                (preconditions.workspaceId === null ? 0 : 1),
              ...(typeof receipt.revision === 'number' ? { revision: receipt.revision } : {}),
            }
          : item));
      }
      await updateWorkspace(workspace.workspaceId, { archived: true }, harnessToken);
      await refreshWorkspaces();
      showRuntimeToast(ui.workspaceRemoved, 'success');
    } catch (cause) {
      const detail = cause instanceof Error ? `: ${cause.message}` : '';
      showRuntimeToast(`${ui.workspaceSaveFailed}${detail}`, 'error');
    }
  };
  const handleRenameThread = async (threadId: string, title: string) => {
    const normalizedTitle = title.trim();
    if (!normalizedTitle) return;
    try {
      await renameThreadApi(threadId, normalizedTitle, harnessToken);
      setThreads((current) => current.map((thread) => thread.id === threadId
        ? { ...thread, title: normalizedTitle, customTitle: true }
        : thread));
      setThreadDialog(null);
      showRuntimeToast(ui.renameSessionSuccess, 'success');
    } catch (error) {
      const detail = error instanceof Error ? `: ${error.message}` : '';
      showRuntimeToast(`${ui.renameSessionFailed}${detail}`, 'error');
    }
  };
  const handleDeleteThread = async (threadId: string) => {
    const deletionsInFlight = threadDeletionsInFlightRef.current;
    if (deletionsInFlight.has(threadId)) return;
    deletionsInFlight.add(threadId);
    setThreadDialog(null);
    try {
      await deleteThreadApi(threadId, harnessToken);
      removeComposerDraftForThread(threadId);
      setPermissionModesByThread((current) => {
        if (!(threadId in current)) return current;
        const next = { ...current };
        delete next[threadId];
        return next;
      });
      const remaining = threadsRef.current.filter((thread) => thread.id !== threadId);
      const isDeletingActiveThread = threadId === activeThreadIdRef.current;
      const replacement = isDeletingActiveThread && !remaining.length ? createThread(ui.newThread) : null;
      if (replacement) remaining.push(replacement);
      threadsRef.current = remaining;
      setThreads((current) => {
        const updated = current.filter((thread) => thread.id !== threadId);
        return !updated.length && replacement ? [replacement] : updated;
      });
      if (isDeletingActiveThread) {
        const nextThread = remaining[0];
        activeThreadIdRef.current = nextThread.id;
        setActiveThreadId(nextThread.id);
        resetRunView();
      }
      setExecutionRunsByThread((current) => {
        const next = { ...current };
        delete next[threadId];
        return next;
      });
      setUnreadThreadIds((current) => {
        if (!current.has(threadId)) return current;
        const next = new Set(current);
        next.delete(threadId);
        return next;
      });
      showRuntimeToast(ui.deleteSessionSuccess, 'success');
    } catch (error) {
      const detail = error instanceof Error ? `: ${error.message}` : '';
      showRuntimeToast(`${ui.deleteSessionFailed}${detail}`, 'error');
    } finally {
      deletionsInFlight.delete(threadId);
    }
  };
  const confirmedMessages = activeThread?.messages || [];
  const [pendingSteerId, setPendingSteerId] = useState<string | null>(null);
  const pendingSteerMessages: ChatMessage[] = queuedDrafts.flatMap(draft => {
    if (!draft.manualSteerTargetRunId || !draft.commandId ||
        confirmedMessages.some(message => message.steerCommandId === draft.commandId)) return [];
    const sending = draft.commandId === pendingSteerId;
    return [{
      id: `steer-${draft.id}`, role: 'user', content: draft.content,
      createdAt: draft.manualSteerSentAt || draft.createdAt, images: draft.images,
      steerCommandId: draft.commandId,
      steerDelivery: sending
        ? (locale === 'zh' ? '发送中…' : 'Sending…')
        : (locale === 'zh' ? '发送状态未确认' : 'Delivery unconfirmed'),
    }];
  });
  const messages = pendingSteerMessages.length ? [...confirmedMessages, ...pendingSteerMessages] : confirmedMessages;
  const executionRuns = activeThread ? executionRunsByThread[activeThread.id] || [] : [];
  const currentExecution = executionRuns.find((run) => run.id === currentExecutionId);
  const hasActiveExecution = Object.values(executionRunsByThread).some((runs) =>
    runs.some((run) => run.status === 'queued' || run.status === 'running' || run.status === 'waitingForApproval' || run.status === 'paused'),
  );
  const hasDraftToSend = hasComposerContent(input, selectedImages.length);
  const isBusy = runStatus === 'queued' || runStatus === 'running' || runStatus === 'waitingForApproval';
  const selectedLlm = activeLlm(settings);
  const hasSelectedLlm = isSelectedLlm(selectedLlm);
  const agentOSModelOptions: ComposerLlmOption[] = selectableAgentOSModels(engineModels, settings.llms)
    .map(({ model, configured }) => {
      const submenu = agentOSModelSubmenu(model, {
        benefitCardPayAsYouGo: ui.modelBenefitCardPayAsYouGo,
        payAsYouGo: ui.modelBilling['pay as you go'],
        app: ui.modelOriginApp,
      });
      return {
        id: configured?.id || `modelkit:${model.id}`,
        label: agentOSModelAlias(model),
        detail: agentOSModelName(model),
        description: model.description?.trim(),
        badge: submenu ? undefined : agentOSModelBadge(model, ui),
        submenu,
        modelEndpoint: modelEndpointForEngine(model, harnessEngine),
        contextWindowSize: model.contextWindowSize,
        origin: agentOSModelOrigin(model),
        supportsImageInput: supportsImageInput(model),
        supportsToolCall: model.declaredToolCallSupport,
        modelId: model.id,
      };
    });
  const manualOptions: ComposerLlmOption[] = settings.llms
    .filter((profile) => profile.enabled && profile.source === 'manual' && isSelectedLlm(profile))
    .map((profile) => ({
      id: profile.id,
      label: profile.name || profile.model,
      detail: profile.name && profile.name !== profile.model ? profile.model : undefined,
      contextWindowSize: profile.contextWindowSize,
      origin: manualModelOrigin(profile),
    }));
  const llmOptions = [...agentOSModelOptions, ...manualOptions];
  const llmOptionGroups: ComposerLlmGroup[] = modelOrigins
    .map((origin) => ({
      origin,
      label: modelOriginLabel(origin, ui),
      options: llmOptions.filter((option) => option.origin === origin),
    }))
    .filter((group) => group.options.length > 0);
  const activeLlmOption = llmOptions.find((option) => option.id === settings.activeLlmId);
  const selectedAgentOSModel = hasSelectedLlm && selectedLlm.source === 'agentos'
    ? engineModels.find((model) => matchesAgentOSModel(selectedLlm, model.id))
    : undefined;
  const isAgentOSModelVerified = agentos.status === 'connected' &&
    agentos.modelsStatus === 'ready' && selectedAgentOSModel !== undefined;
  const hasUsableLlm = hasSelectedLlm && (
    selectedLlm.source !== 'agentos' ||
    isAgentOSModelVerified
  );
  const canSend = hasDraftToSend && hasUsableLlm;
  const staleAgentOSModelId = selectedLlm.agentosModelId?.trim() || selectedLlm.model.trim();
  const modelLabel = !hasSelectedLlm
    ? ui.selectModelPrompt
    : selectedLlm.source !== 'agentos'
      ? selectedLlm.model
      : agentos.modelsStatus === 'loading' || agentos.status === 'connecting'
        ? ui.loadingModels
        : isAgentOSModelVerified && selectedAgentOSModel
          ? agentOSModelDisplayName(selectedAgentOSModel)
          : agentos.modelsStatus === 'error' || agentos.status !== 'connected'
            ? ui.unverifiedModelId(staleAgentOSModelId)
            : ui.unavailableModelId(staleAgentOSModelId);
  const runSummary = activeThread?.runSummaries?.find((summary) => summary.runId === runId);
  const displayedRun = currentExecution?.runId === runId ? currentExecution : undefined;
  const runModelId = displayedRun?.summary?.modelId ?? runSummary?.modelId
    ?? displayedRun?.modelId ?? activeThread?.modelId;
  const restartWithSelectedModel = runStatus === 'paused' && hasChangedRunModel(settings.model, runModelId);

  const updateExecutionRun = (
    threadId: string,
    timelineId: string,
    updater: (run: RunTimeline) => RunTimeline,
  ) => {
    setExecutionRunsByThread((current) => {
      const runs = current[threadId] || [];
      if (!runs.some((run) => run.id === timelineId)) return current;
      return {
        ...current,
        [threadId]: runs.map((run) => run.id === timelineId ? updater(run) : run),
      };
    });
  };

  useEffect(() => {
    setExecutionRunsByThread((current) => {
      let changed = false;
      const next = { ...current };
      for (const thread of threads) {
        if (!thread.runSummaries?.length) continue;
        const runs = [...(current[thread.id] || [])];
        let threadChanged = false;
        for (const summary of thread.runSummaries) {
          const prompt = thread.messages.find((message) =>
            message.role === 'user' && (
              message.runId === summary.runId ||
              Boolean(summary.turnId && message.turnId === summary.turnId)
            ),
          );
          if (!prompt) continue;
          const answer = thread.messages.find((message) =>
            message.role === 'assistant' && (
              message.runId === summary.runId ||
              message.outcome?.runId === summary.runId
            ),
          );
          const existingIndex = runs.findIndex((run) => run.runId === summary.runId);
          const status = runStatusFromSummary(summary.status);
          const summaryWillAutoResume = summary.autoResumePending === true;
          if (existingIndex >= 0) {
            const original = runs[existingIndex];
            const suspended = suspendedRunObservers.current.has(summary.runId);
            let reconciled = reconcileRunSummary(original, summary, status, suspended);
            const existing = reconciled.stale ? original : recoverRunTransportFailure(original, status);
            if (existing !== original) reconciled = reconcileRunSummary(existing, summary, status, suspended);
            const effectiveStatus = reconciled.status;
            let updated: RunTimeline = {
              ...existing,
              promptMessageId: prompt.id,
              prompt: prompt.content,
              runId: summary.runId,
              summary: reconciled.summary,
              status: effectiveStatus,
              continuationPending: reconciled.continuationPending,
              startedAt: summary.startedAt || summary.createdAt || existing.startedAt,
              finishedAt: reconciled.stale ? existing.finishedAt : summary.completedAt || existing.finishedAt,
              answer: existing.answer || answer?.content || '',
              finalAnswerReady: existing.finalAnswerReady ||
                (isTerminalRunStatus(effectiveStatus) && Boolean(answer?.content.trim())),
            };
            if (!reconciled.stale && effectiveStatus === 'paused') {
              updated = pauseRunTimeline(updated, summary.lastActivityAt || updated.startedAt);
            } else if (!reconciled.stale && isTerminalRunStatus(effectiveStatus) &&
                status === effectiveStatus && existing.status !== effectiveStatus) {
              updated = settleRunTimelineFromSummary(updated, effectiveStatus, summary, answer?.content);
            }
            if (JSON.stringify(original) !== JSON.stringify(updated)) {
              runs[existingIndex] = updated;
              threadChanged = true;
            }
            continue;
          }
          const startedAt = summary.startedAt || summary.createdAt || prompt.createdAt;
          runs.push({
            ...createRunTimeline({
              id: `server-run:${summary.runId}`,
              threadId: thread.id,
              promptMessageId: prompt.id,
              prompt: prompt.content,
              startedAt,
            }),
            runId: summary.runId,
            lastSequence: 0,
            status: summaryWillAutoResume && status === 'paused' ? 'running' : status,
            continuationPending: summaryWillAutoResume,
            startedAt,
            finishedAt: summary.completedAt || undefined,
            answer: answer?.content || '',
            finalAnswerReady: isTerminalRunStatus(status) && Boolean(answer?.content.trim()),
            collapsed: true,
            summary,
          });
          threadChanged = true;
        }
        if (threadChanged) {
          next[thread.id] = runs;
          changed = true;
        }
      }
      return changed ? next : current;
    });
  }, [threads]);

  const loadRunDetails = (run: RunTimeline) => {
    if (!run.runId || run.detailsLoaded || run.detailsLoading) return;
    // Active runs already have a live observer, even before the first item.
    // A second replay stream duplicates deltas and waits for completion.
    if (run.status !== 'paused' && !isTerminalRunStatus(run.status)) return;
    const key = `${run.threadId}:${run.runId}`;
    if (runDetailControllersRef.current.has(key)) return;
    const controller = new AbortController();
    runDetailControllersRef.current.set(key, controller);
    updateExecutionRun(run.threadId, run.id, (current) => ({
      ...current,
      detailsLoading: true,
      detailsLoadError: undefined,
    }));
    let history: RunTimeline = {...run, items: [], desktopActions: [], answer: '',
      appliedSequenceRanges: [], lastSequence: 0, steerBoundaries: [], reasoningCompletionItemId: undefined};
    void replayRunHistory(
      (afterSequence, onEvent) => streamEvents({
        threadId: run.threadId,
        runId: run.runId!,
        afterSequence,
        token: harnessToken,
        signal: controller.signal,
        onEvent,
      }),
      (event) => { history = applyRunTimelineHistoryEvent(history, event); },
      controller.signal,
      run.status === 'paused' ? run.summary?.lastActivityAt || run.finishedAt || run.startedAt : undefined,
    ).then(() => {
      if (controller.signal.aborted) return;
      updateExecutionRun(run.threadId, run.id, (current) => {
        if ((current.lastSequence || 0) > (history.lastSequence || 0)) {
          return {...current, detailsLoading: false};
        }
        return {
          ...current,
          items: history.items,
          desktopActions: history.desktopActions,
          appliedSequenceRanges: history.appliedSequenceRanges,
          lastSequence: history.lastSequence,
          steerBoundaries: history.steerBoundaries,
          pauseError: history.pauseError || current.pauseError,
          detailsLoading: false,
          detailsLoaded: true,
        };
      });
    }).catch((cause: unknown) => {
      if (controller.signal.aborted) return;
      updateExecutionRun(run.threadId, run.id, (current) => ({
        ...current,
        detailsLoading: false,
        detailsLoadError: cause instanceof Error ? cause.message : 'Unable to load run details',
      }));
    }).finally(() => {
      if (runDetailControllersRef.current.get(key) === controller) {
        runDetailControllersRef.current.delete(key);
      }
    });
  };

  useEffect(() => {
    if (!desktopPanelsEnabled) return;
    for (const run of executionRuns.filter((item) => item.summary?.hasDesktopPanelActions).slice(-8)) {
      if (!run.desktopActions?.length && !run.detailsLoadError) loadRunDetails(run);
    }
  }, [desktopPanelsEnabled, executionRuns, harnessToken]);

  const toggleExecutionTimeline = (run: RunTimeline) => {
    // Expanding execution details is a manual inspection action. Keep the
    // current viewport in place instead of following the newly taller chat.
    messageFollowRef.current = false;
    const opening = run.collapsed;
    if (run.historyMessageId) {
      const messageId = run.historyMessageId;
      updateExecutionRun(run.threadId, run.id, (current) => ({...current,
        expandedSteerSegments: opening
          ? [...(current.expandedSteerSegments || []), messageId]
          : (current.expandedSteerSegments || []).filter((id) => id !== messageId),
      }));
      const source = (executionRunsByThread[run.threadId] || []).find((item) => item.id === run.id);
      if (opening && source) loadRunDetails(source);
      return;
    }
    updateExecutionRun(run.threadId, run.id, (current) => {
      const toggled = toggleRunTimeline(current);
      if (toggled.collapsed || !toggled.detailsLoadError) return toggled;
      return { ...toggled, detailsLoadError: undefined };
    });
    if (opening && !run.detailsLoaded) loadRunDetails(run);
  };

  const toggleExecutionTimelineItem = (run: RunTimeline, itemId: string) => {
    // A manual expand/collapse changes the Run object too. Treat it as
    // inspection rather than streamed output so the conversation does not
    // jump to the bottom when a detail panel closes.
    messageFollowRef.current = false;
    updateExecutionRun(run.threadId, run.id, (current) =>
      toggleRunTimelineItem(current, itemId),
    );
  };

  const handleOpenEventLog = (message: ChatMessage, run: RunTimeline | undefined) => {
    if (!activeThread) return;
    const selectedRunId = run?.runId || message.runId;
    if (!selectedRunId) return;
    desktopPanels.hideFiles();
    traceControllerRef.current?.abort();
    setTraceEvents([]);
    setTraceError(null);
    setTraceStatus(run?.status || (selectedRunId === runId ? runStatus : 'idle'));
    setExpandedEvents({});
    setTraceSelection({
      threadId: activeThread.id,
      threadTitle: activeThread.title,
      runId: selectedRunId,
      prompt: message.content,
      createdAt: message.createdAt,
      status: run?.status || (selectedRunId === runId ? runStatus : 'idle'),
    });
  };

  const handleCloseEventLog = () => {
    traceControllerRef.current?.abort();
    traceControllerRef.current = null;
    setTraceSelection(null);
    setTraceEvents([]);
    setTraceLoading(false);
    setTraceError(null);
  };

  const syncDisplayedRunSnapshot = (threadId: string, targetRunId: string, snapshot: HarnessResult) => {
    if (activeThreadIdRef.current !== threadId || displayedRunIdRef.current !== targetRunId) return;
    const status = snapshot.status === 'paused' && snapshot.summary?.autoResumePending === true
      ? 'running' : runStatusFromSummary(snapshot.status);
    setRunStatus(status);
    setApproval(status === 'waitingForApproval' ? snapshot.summary?.pendingApproval || null : null);
    if (isTerminalRunStatus(status)) setResult(snapshot);
  };

  const activeRunSignature = JSON.stringify(threads
    .filter((thread) => thread.activeRunId)
    .map((thread) => ({ threadId: thread.id, runId: thread.activeRunId })));

  useEffect(() => {
    if (!activeRunSignature || activeRunSignature === '[]') return;
    let cancelled = false;
    let polling = false;
    const trackedRuns = JSON.parse(activeRunSignature) as Array<{ threadId: string; runId: string }>;

    const pollActiveRuns = async () => {
      if (polling || cancelled) return;
      polling = true;
      try {
        await Promise.all(trackedRuns.map(async ({ threadId, runId: trackedRunId }) => {
          try {
            const snapshot = await readThread(threadId, harnessToken);
            if (!snapshot || cancelled) return;
            const runResult = await getRunResult(trackedRunId, harnessToken);
            if (cancelled) return;
            if (suspendedRunObservers.current.has(trackedRunId) &&
                runResult.status !== 'paused' && !isTerminalRunStatus(runStatusFromSummary(runResult.status))) return;
            if (runResult.verification) setExecutionRunsByThread((current) => ({
              ...current,
              [threadId]: (current[threadId] || []).map((run) => run.runId === trackedRunId
                ? applyVerificationSnapshot(run, runResult.verification) : run),
            }));
            syncDisplayedRunSnapshot(threadId, trackedRunId, runResult);
            if (runResult.status === 'paused') {
              const autoResumePending = runResult.summary?.autoResumePending === true;
              setExecutionRunsByThread((current) => {
                const runs = current[threadId] || [];
                return {
                  ...current,
                  [threadId]: runs.map((run) => run.runId === trackedRunId
                    ? autoResumePending
                      ? { ...run, status: 'running', continuationPending: true, summary: runResult.summary || run.summary }
                      : pauseRunTimeline(run, runResult.summary?.lastActivityAt || new Date().toISOString(),
                        runResult.summary, runResult.error?.message)
                    : run),
                };
              });
            } else if (runResult.status === 'queued' || runResult.status === 'running' || runResult.status === 'waitingForApproval') {
              setThreads((current) => current.map((thread) =>
                thread.id === threadId && thread.activeRunId === trackedRunId
                  ? { ...mergeThreadSnapshot(thread, snapshot), activeRunId: trackedRunId, hasPausedRun: false }
                  : thread,
              ));
              return;
            } else if (runResult.status === 'completed' || runResult.status === 'failed' || runResult.status === 'cancelled') {
              const terminalStatus = runResult.status as Extract<RunStatus, 'completed' | 'failed' | 'cancelled'>;
              setExecutionRunsByThread((current) => {
                const runs = current[threadId] || [];
                return {
                  ...current,
                  [threadId]: runs.map((run) => run.runId === trackedRunId
                    ? settleRunTimelineFromSummary(
                        run,
                        terminalStatus,
                        runResult.summary,
                        runResult.output || undefined,
                        runResult.error ? runFailureReason(runResult.error.message, locale, runResult.error.code) : undefined,
                      )
                    : run),
                };
              });
              if ((terminalStatus === 'completed' || terminalStatus === 'failed') &&
                  activeThreadIdRef.current !== threadId) {
                setUnreadThreadIds((current) => {
                  if (current.has(threadId)) return current;
                  const next = new Set(current);
                  next.add(threadId);
                  return next;
                });
              }
            } else {
              setThreads((current) => current.map((thread) =>
                thread.id === threadId && thread.activeRunId === trackedRunId
                  ? { ...mergeThreadSnapshot(thread, snapshot), activeRunId: trackedRunId }
                  : thread,
              ));
              return;
            }

            setThreads((current) => current.map((thread) => {
              if (thread.id !== threadId || thread.activeRunId !== trackedRunId) return thread;
              return {
                ...mergeThreadSnapshot(thread, snapshot),
                activeRunId: runResult.status === 'paused' &&
                    runResult.summary?.autoResumePending === true
                  ? trackedRunId
                  : snapshot.activeRunId === trackedRunId
                  ? null
                  : snapshot.activeRunId ?? null,
                ...(runResult.status === 'paused'
                  ? { hasPausedRun: runResult.summary?.autoResumePending !== true }
                  : runResult.status === 'completed' || runResult.status === 'failed' || runResult.status === 'cancelled'
                    ? { hasPausedRun: false }
                    : {}),
              };
            }));
          } catch {
            // Keep the active marker until a later poll can confirm the outcome.
          }
        }));
      } finally {
        polling = false;
      }
    };

    void pollActiveRuns();
    const timer = window.setInterval(() => void pollActiveRuns(), 1500);
    return () => {
      cancelled = true;
      window.clearInterval(timer);
    };
  }, [activeRunSignature, harnessToken, locale]);

  useEffect(() => {
    sidebarWidthRef.current = sidebarWidth;
  }, [sidebarWidth]);

  useEffect(() => {
    traceWidthRef.current = traceWidth;
    if (desktopPanelsEnabled) {
      try { localStorage.setItem('harness.desktop.right-pane-width', JSON.stringify(traceWidth)); } catch { /* preferences are optional */ }
    }
  }, [traceWidth, desktopPanelsEnabled]);

  useEffect(() => {
    if (!draggingSplitter) return;

    const previousCursor = document.body.style.cursor;
    const previousUserSelect = document.body.style.userSelect;
    const handlePointerMove = (event: PointerEvent) => {
      const viewportWidth = window.innerWidth;
      if (draggingSplitter === 'sidebar') {
        const maximum = Math.max(
          SIDEBAR_MIN_WIDTH,
          Math.min(SIDEBAR_MAX_WIDTH, viewportWidth - traceWidthRef.current - MIN_CONVERSATION_WIDTH),
        );
        const nextWidth = clampNumber(event.clientX, SIDEBAR_MIN_WIDTH, maximum);
        sidebarWidthRef.current = nextWidth;
        setSidebarWidth(nextWidth);
        return;
      }

      const maximum = Math.max(
        TRACE_MIN_WIDTH,
        Math.min(TRACE_MAX_WIDTH, viewportWidth - sidebarWidthRef.current - MIN_CONVERSATION_WIDTH),
      );
      const nextWidth = clampNumber(viewportWidth - event.clientX, TRACE_MIN_WIDTH, maximum);
      traceWidthRef.current = nextWidth;
      setTraceWidth(nextWidth);
    };
    const stopDragging = () => setDraggingSplitter(null);

    document.body.style.cursor = 'col-resize';
    document.body.style.userSelect = 'none';
    window.addEventListener('pointermove', handlePointerMove);
    window.addEventListener('pointerup', stopDragging);
    window.addEventListener('pointercancel', stopDragging);

    return () => {
      document.body.style.cursor = previousCursor;
      document.body.style.userSelect = previousUserSelect;
      window.removeEventListener('pointermove', handlePointerMove);
      window.removeEventListener('pointerup', stopDragging);
      window.removeEventListener('pointercancel', stopDragging);
    };
  }, [draggingSplitter]);

  const startSplitterDrag = (kind: SplitterKind) => (event: ReactPointerEvent<HTMLDivElement>) => {
    if (window.innerWidth < 1024) return;
    event.preventDefault();
    event.currentTarget.setPointerCapture(event.pointerId);
    setDraggingSplitter(kind);
  };

  useEffect(() => {
    const stored = cloudAgentOSGateway
      ? {
        ...globalSettings, appearance: undefined, disabledToolIds: undefined,
        approvalMode: undefined, decisionModelId: undefined, systemOneToolSelectionEnabled: undefined,
        visionMode: undefined, visionModelId: undefined,
      }
      : globalSettings;
    localStorage.setItem(SETTINGS_KEY, JSON.stringify(stored));
  }, [globalSettings]);

  useEffect(() => {
    if (!cloudAgentOSGateway || !harnessToken) return;
    const controller = new AbortController();
    setCloudAppearanceState('loading');
    void cloudAppearanceSettings(harnessToken, undefined, controller.signal)
      .then((appearance) => {
        if (controller.signal.aborted) return;
        setSettings((current) => ({...current, appearance}));
        setCloudAppearanceState('ready');
      })
      .catch(() => {
        if (!controller.signal.aborted) setCloudAppearanceState('error');
      });
    return () => controller.abort();
  }, [harnessToken]);

  useEffect(() => {
    if (!cloudAgentOSGateway || !harnessToken) return;
    const controller = new AbortController();
    setCloudRuntimeState('loading');
    void cloudRuntimePreferences(harnessToken, undefined, controller.signal)
      .then((preferences) => {
        if (controller.signal.aborted) return;
        setSettings((current) => ({...current, ...preferences}));
        setCloudRuntimeState('ready');
      })
      .catch(() => {
        if (!controller.signal.aborted) setCloudRuntimeState('error');
      });
    return () => controller.abort();
  }, [harnessToken]);

  useEffect(() => {
    localStorage.setItem(THREAD_PERMISSION_MODES_KEY, JSON.stringify(permissionModesByThread));
  }, [permissionModesByThread]);

  useEffect(() => {
    let active = true;
    const revision = ++toolSettingsLoadRevision.current;
    if (cloudAgentOSGateway) {
      if (!harnessToken) return;
      setCloudToolSettingsState('loading');
    }
    void getHarnessToolSettings(harnessToken)
      .then((toolSettings) => {
        if (!active || revision !== toolSettingsLoadRevision.current) return;
        setSettings((current) => ({
          ...current,
          disabledToolIds: toolSettings.disabledToolIds,
        }));
        if (cloudAgentOSGateway) setCloudToolSettingsState('ready');
      })
      .catch(() => {
        if (cloudAgentOSGateway && active && revision === toolSettingsLoadRevision.current) {
          setCloudToolSettingsState('error');
        }
      });
    return () => { active = false; };
  }, [harnessToken]);

  useEffect(() => {
    let cancelled = false;
    void readComposerDrafts()
      .then((storedDrafts) => {
        if (cancelled) return;
        const mergedDrafts = { ...storedDrafts, ...composerDraftsRef.current };
        composerDraftsRef.current = mergedDrafts;
        setComposerDraftsByThread(mergedDrafts);
      })
      .catch(() => undefined)
      .finally(() => {
        if (!cancelled) setComposerDraftStorageReady(true);
      });
    return () => {
      cancelled = true;
    };
  }, []);

  const previousComposerThreadIdRef = useRef('');
  useEffect(() => {
    const previousThreadId = previousComposerThreadIdRef.current;
    if (previousThreadId && previousThreadId !== activeThreadId) {
      flushComposerDraft(previousThreadId);
    }
    previousComposerThreadIdRef.current = activeThreadId;
  }, [activeThreadId]);

  useEffect(() => {
    const flushPendingComposerDrafts = () => {
      for (const threadId of pendingComposerDraftSnapshotsRef.current.keys()) {
        flushComposerDraft(threadId);
      }
    };
    window.addEventListener('pagehide', flushPendingComposerDrafts);
    return () => {
      window.removeEventListener('pagehide', flushPendingComposerDrafts);
      flushPendingComposerDrafts();
    };
  }, []);

  useEffect(() => {
    activeThreadIdRef.current = activeThreadId;
  }, [activeThreadId]);

  useEffect(() => {
    localStorage.setItem(UNREAD_THREADS_KEY, JSON.stringify([...unreadThreadIds]));
  }, [unreadThreadIds]);

  useEffect(() => {
    localStorage.removeItem('agentos-harness-active-workspace');
  }, []);

  useLayoutEffect(() => {
    const resolved = resolveTheme(settings.appearance.theme, hostTheme);
    document.documentElement.dataset.theme = resolved;
    document.documentElement.style.colorScheme = resolved;
    document.querySelector('meta[name="theme-color"]')
      ?.setAttribute('content', resolved === 'dark' ? '#1b1b1b' : '#fdfdfd');
  }, [settings.appearance.theme, hostTheme]);

  useEffect(() => {
    if (settings.appearance.theme !== 'system') return;
    const media = window.matchMedia?.('(prefers-color-scheme: dark)');
    if (!media) return;
    const applySystemTheme = () => {
      setHostTheme(media.matches ? 'dark' : 'light');
    };
    media.addEventListener('change', applySystemTheme);
    return () => media.removeEventListener('change', applySystemTheme);
  }, [settings.appearance.theme]);

  useEffect(() => {
    const applyHostContext = (event: MessageEvent<unknown>) => {
      if (event.source !== window || !event.data || typeof event.data !== 'object') return;
      const value = event.data as Record<string, unknown>;
      if (
        value.channel !== 'agentos:host' ||
        value.type !== 'context-changed' ||
        (value.schemaVersion !== undefined && value.schemaVersion !== 1) ||
        !['agentos-shell', 'agentos'].includes(String(value.runtime || ''))
      ) return;
      if (isSystemTheme(value.theme)) setHostTheme(value.theme);
      const nextLocale = uiLocaleFrom(value.locale);
      if (nextLocale) setHostLocale(nextLocale);
    };
    window.addEventListener('message', applyHostContext);
    return () => window.removeEventListener('message', applyHostContext);
  }, []);

  useEffect(() => {
    // Conversation data now belongs to the Harness Host. Remove the old
    // browser-side session database once when this build is opened.
    localStorage.removeItem(LEGACY_THREADS_KEY);
  }, []);

  useEffect(() => {
    const selected = threads.find((thread) => thread.id === activeThreadId);
    if (!selected || (!serverChatIdsRef.current.has(selected.id) && !selected.messages.length)) return;
    try {
      localStorage.setItem(LAST_CHAT_KEY, selected.id);
    } catch {
      // Chat selection still works when local storage is unavailable.
    }
  }, [activeThreadId, threads]);

  useEffect(() => {
    const emptyThread = createThread(uiCopy.zh.newThread);
    const bootstrapThreadId = bootstrapThreadIdRef.current || emptyThread.id;
    let cancelled = false;
    if (isSidebarSurface) setIsSidebarHistoryReady(false);
    setIsConnected(null);

    const refreshRuntimeStatus = async () => {
      try {
        await checkHealth(harnessToken);
        if (!cancelled) {
          setIsConnected(true);
          void loadThreads();
          void loadWorkspaces();
        }
        try {
          const runtime = await getHarnessRuntime(harnessToken);
          const active = runtime.activeEngine || runtime.engine;
          if (!cancelled && isHarnessEngineId(active)) {
            setHarnessEngine(active);
            if (cloudAgentOSGateway) setCloudEngines(runtime.availableEngines.filter(isHarnessEngineId));
          }
        } catch {
          // Older hosts may not expose runtime engine control yet. Health is
          // still authoritative for the existing Harness connection state.
        }
        return true;
      } catch {
        if (!cancelled) setIsConnected(false);
        return false;
      }
    };

    const loadThreads = retryUntilSuccess(async () => {
      let savedChatId: string | null = null;
      try {
        savedChatId = localStorage.getItem(LAST_CHAT_KEY);
      } catch {
        // Fall back to the most recently updated chat.
      }
      const fallbackId = bootstrapThreadId;
      try {
        const {threads: snapshots, summary} = await listThreads(harnessToken);
        if (cancelled) return;
        if (snapshots.length) {
          serverChatIdsRef.current = new Set(snapshots.map((snapshot) => snapshot.threadId));
          const restoredId = selectStartupChat(snapshots, savedChatId);
          const currentId = activeThreadIdRef.current;
          const currentThread = threadsRef.current.find(thread => thread.id === currentId);
          const selectedId = currentId && currentId !== bootstrapThreadId
            ? currentId
            : currentThread && !isReusableBlankThread(currentThread, composerDraftsRef.current[currentId])
              ? currentId
              : restoredId;
          const detail = summary && selectedId && serverChatIdsRef.current.has(selectedId)
            ? await readThread(selectedId, harnessToken)
            : null;
          if (cancelled) return;
          setThreads((current) => {
            const merged = mergeServerThreads(
              removeBootstrapPlaceholder(current, bootstrapThreadId, snapshots.map((snapshot) => snapshot.threadId), composerDraftsRef.current),
              snapshots,
              summary,
            );
            return detail ? merged.map(thread => thread.id === detail.threadId
              ? mergeThreadSnapshot(thread, detail) : thread) : merged;
          });
          setActiveThreadId((current) => {
            const bootstrapThread = threadsRef.current.find((thread) => thread.id === bootstrapThreadId);
            const canReplaceBootstrap = !bootstrapThread || isReusableBlankThread(
              bootstrapThread, composerDraftsRef.current[bootstrapThreadId],
            );
            if (!current || (current === bootstrapThreadId && canReplaceBootstrap)) return restoredId || fallbackId;
            return current;
          });
        }
      } finally {
        if (!cancelled) {
          setThreads((current) => current.length ? current : [emptyThread]);
          setActiveThreadId((current) => current || fallbackId);
          if (isSidebarSurface && pendingSidebarResumeSessionRef.current === null) {
            setIsSidebarHistoryReady(true);
          }
        }
      }
    });

    const loadWorkspaces = retryUntilSuccess(async () => {
      const [items, accessMode] = await Promise.all([
        listWorkspaces(harnessToken, true),
        getHarnessAccessMode(),
      ]);
      if (cancelled) return;
      setWorkspaces(items);
      setIsRemoteWorkspaceMode(accessMode === 'remote');
    });

    void refreshRuntimeStatus();
    void loadThreads();
    void loadWorkspaces();
    const healthTimer = window.setInterval(() => void refreshRuntimeStatus(), 10_000);
    return () => {
      cancelled = true;
      window.clearInterval(healthTimer);
    };
  }, [harnessToken, isSidebarSurface]);

  const handleMessageScroll = () => {
    const element = messageScrollRef.current;
    if (!element) return;
    messageFollowRef.current = element.scrollHeight - element.scrollTop - element.clientHeight < 80;
  };

  useEffect(() => {
    if (!traceSelection) return;
    // A log belongs to the conversation where it was opened. All navigation
    // paths (including restored sessions and branches) must release it.
    if (traceSelection.threadId !== activeThreadId) {
      traceControllerRef.current?.abort();
      traceControllerRef.current = null;
      setTraceSelection(null);
      setTraceEvents([]);
      setTraceStatus('idle');
      setTraceLoading(false);
      setTraceError(null);
      setExpandedEvents({});
      return;
    }
    const controller = new AbortController();
    traceControllerRef.current = controller;
    setTraceEvents([]);
    setTraceError(null);
    setTraceLoading(true);
    setTraceStatus(traceSelection.status);
    void followTraceEvents((afterSequence, onEvent) => streamEvents({
      threadId: traceSelection.threadId,
      runId: traceSelection.runId,
      afterSequence,
      token: harnessToken,
      signal: controller.signal,
      onEvent,
    }), (event) => {
      // Ignore callbacks from a subscription replaced by navigation or by
      // opening another run, even if its next chunk was already queued.
      if (controller.signal.aborted || traceControllerRef.current !== controller) return;
      setTraceLoading(false);
      setTraceEvents((current) => [...current, event]);
      setTraceStatus((current) => traceStatusForEvent(current, event));
    }, controller.signal).catch((cause: unknown) => {
      if (controller.signal.aborted) return;
      const detail = cause instanceof Error ? `: ${cause.message}` : '';
      setTraceError(`${ui.eventLogLoadFailed}${detail}`);
    }).finally(() => {
      if (!controller.signal.aborted) setTraceLoading(false);
      if (traceControllerRef.current === controller) traceControllerRef.current = null;
    });

    return () => {
      controller.abort();
      if (traceControllerRef.current === controller) traceControllerRef.current = null;
    };
  }, [activeThreadId, harnessToken, traceLoadAttempt, traceSelection, ui.eventLogLoadFailed]);

  useLayoutEffect(() => {
    const element = messageScrollRef.current;
    if (!element) return;
    const target = steerScrollTargetRef.current;
    if (target?.threadId === activeThreadId) {
      const targetMessage = messages.find((message) => message.steerCommandId === target.commandId);
      const messageElement = messageElementsRef.current.get(targetMessage?.id || target.messageId);
      if (messageElement) {
        element.scrollTop += messageElement.getBoundingClientRect().top - element.getBoundingClientRect().top - 12;
      }
      return;
    }
    if (messageFollowRef.current && (messages.length || assistantDraft || executionRuns.length)) {
      element.scrollTop = element.scrollHeight;
    }
  }, [activeThreadId, messages, assistantDraft, error, result, runStatus, executionRuns]);

  const releaseSteerScrollAnchor = () => {
    if (steerScrollTargetRef.current?.threadId !== activeThreadId) return;
    steerScrollTargetRef.current = null;
    messageFollowRef.current = false;
  };

  useEffect(() => {
    if (!hasActiveExecution) return;
    const timer = window.setInterval(() => setClockNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [hasActiveExecution]);

  useEffect(() => () => {
    streamController.current?.abort();
    for (const controller of runDetailControllersRef.current.values()) {
      controller.abort();
    }
    runDetailControllersRef.current.clear();
  }, []);

  useEffect(() => () => {
    if (runtimeToastTimer.current !== null) {
      window.clearTimeout(runtimeToastTimer.current);
    }
  }, []);

  const updateActiveThread = (updater: (thread: ThreadRecord) => ThreadRecord) => {
    setThreads((current) => current.map((thread) => (thread.id === activeThreadId ? updater(thread) : thread)));
  };

  const noteRemoteFailure = (cause: unknown): string => {
    if (cause instanceof HarnessApiError && typeof cause.currentRevision === 'number') {
      const revision = cause.currentRevision;
      updateActiveThread((thread) => ({ ...thread, revision }));
    }
    if (cause instanceof HarnessApiError) return cause.message;
    return friendlyRunError(cause instanceof Error ? cause.message : null, locale);
  };

  const resetRunView = () => {
    setEditingMessage(null);
    runControlRef.current?.abort();
    runControlRef.current = null;
    setPendingRunControl(null);
    executionIdRef.current = null;
    executionThreadRef.current = null;
    setCurrentExecutionId(null);
    setRunId(null);
    setTurnId(null);
    setLastSequence(0);
    replaceAssistantDraft('');
    setResult(null);
    setApproval(null);
    setError(null);
    setRunStatus('idle');
    steerScrollTargetRef.current = null;
    messageFollowRef.current = true;
  };

  const handleBranchTurn = (throughTurnId: string, targetId: string) => {
    const sourceThread = threads.find((thread) => thread.id === activeThreadId);
    if (!sourceThread || !throughTurnId || branchingMessageId) return;

    setThreadDialog({
      kind: 'branch',
      sourceThreadId: sourceThread.id,
      throughTurnId,
      targetId,
      title: nextBranchTitle(sourceThread.title, threads.map((thread) => thread.title)),
    });
  };

  const handleConfirmBranch = async (title: string) => {
    if (threadDialog?.kind !== 'branch' || branchingMessageId) return;

    const sourceThread = threads.find((thread) => thread.id === threadDialog.sourceThreadId);
    const throughTurnId = threadDialog.throughTurnId;
    const targetId = threadDialog.targetId;
    const normalizedTitle = title.trim().slice(0, 120);
    if (!sourceThread || !throughTurnId || !normalizedTitle) return;

    const threadId = `thread-${createUuid()}`;
    setBranchingMessageId(targetId);
    try {
      const snapshot = await forkThreadApi({
        sourceThreadId: sourceThread.id,
        threadId,
        throughTurnId,
        title: normalizedTitle,
        token: harnessToken,
      });
      const resolvedTitle = snapshot.title?.trim() || normalizedTitle;
      const branch = {
        ...threadFromSnapshot(snapshot),
        title: resolvedTitle,
        customTitle: true,
      };
      streamController.current?.abort();
      pendingSidebarResumeSessionRef.current = null;
      setIsSidebarHistoryReady(true);
      setThreads((current) => [branch, ...current.filter((thread) => thread.id !== branch.id)]);
      focusComposerThreadIdRef.current = branch.id;
      setActiveThreadId(branch.id);
      updateComposerDraftForThread(threadId, (current) => ({
        ...current,
        input: '',
        images: [],
      }));
      resetRunView();
      setIsMobileSidebarOpen(false);
      setThreadDialog(null);
      showRuntimeToast(ui.branchCreated, 'success');
    } catch (cause) {
      const detail = cause instanceof Error ? `: ${cause.message}` : '';
      showRuntimeToast(`${ui.branchFailed}${detail}`, 'error');
    } finally {
      setBranchingMessageId(null);
    }
  };

  const handleCopyAssistantAnswer = async (markdown: string) => {
    try {
      await copyTextToClipboard(markdown);
      showRuntimeToast(ui.messageCopied, 'success');
    } catch {
      showRuntimeToast(ui.messageCopyFailed, 'error');
    }
  };

  const handleSelectThread = (threadId: string) => {
    if (threadId === activeThreadIdRef.current) {
      setUnreadThreadIds((current) => {
        if (!current.has(threadId)) return current;
        const next = new Set(current);
        next.delete(threadId);
        return next;
      });
      return;
    }
    if (activeThreadIdRef.current) flushComposerDraft(activeThreadIdRef.current);
    streamController.current?.abort();
    activeThreadIdRef.current = threadId;
    setActiveThreadId(threadId);
    setUnreadThreadIds((current) => {
      if (!current.has(threadId)) return current;
      const next = new Set(current);
      next.delete(threadId);
      return next;
    });
    resetRunView();
    setIsMobileSidebarOpen(false);
    void readThread(threadId, harnessToken)
      .then((snapshot) => {
        if (!snapshot) {
          setThreads((current) => current.some((thread) => thread.id === threadId)
            ? current
            : [createThread(ui.newThread, threadId), ...current]);
          return;
        }
        setThreads((current) => current.map((thread) => {
          if (thread.id !== threadId) return thread;
          return mergeThreadSnapshot(thread, snapshot);
        }));
      })
      .catch(() => {
        // Keep the in-memory copy visible if a refresh is unavailable.
      });
  };

  const handleNewThread = (workspaceId: string | null = null) => {
    const reusableThread = findBlankThread(threads, activeThreadId, workspaceId, composerDraftsRef.current);
    if (reusableThread) {
      if (reusableThread.id !== activeThreadId) handleSelectThread(reusableThread.id);
      else setIsMobileSidebarOpen(false);
      return;
    }

    if (activeThreadIdRef.current) flushComposerDraft(activeThreadIdRef.current);
    streamController.current?.abort();
    pendingSidebarResumeSessionRef.current = null;
    setIsSidebarHistoryReady(true);
    const thread = { ...createThread(ui.newThread), workspaceId };
    setThreads((current) => [thread, ...current]);
    activeThreadIdRef.current = thread.id;
    setActiveThreadId(thread.id);
    resetRunView();
    setIsMobileSidebarOpen(false);
  };

  const handleResumeShellSession = (threadId: string) => {
    if (isSidebarSurface) {
      pendingSidebarResumeSessionRef.current = threadId;
      setIsSidebarHistoryReady(false);
    }
    setThreads((current) => current.some((thread) => thread.id === threadId)
      ? current
      : [createThread(ui.newThread, threadId), ...current]);
    if (threadId !== activeThreadIdRef.current) {
      if (activeThreadIdRef.current) flushComposerDraft(activeThreadIdRef.current);
      streamController.current?.abort();
      activeThreadIdRef.current = threadId;
      setActiveThreadId(threadId);
      resetRunView();
      setIsMobileSidebarOpen(false);
    }
    setUnreadThreadIds((current) => {
      if (!current.has(threadId)) return current;
      const next = new Set(current);
      next.delete(threadId);
      return next;
    });
    void readThread(threadId, harnessToken)
      .then((snapshot) => {
        if (!snapshot) {
          setThreads((current) => current.some((thread) => thread.id === threadId)
            ? current
            : [createThread(ui.newThread, threadId), ...current]);
          return;
        }
        setThreads((current) => {
          const existing = current.find((thread) => thread.id === threadId);
          const refreshed = mergeThreadSnapshot(existing, snapshot);
          if (!existing) return [refreshed, ...current];
          return current.map((thread) => thread.id === threadId ? refreshed : thread);
        });
      })
      .catch(() => {
        // Keep the local thread visible if the Harness API is temporarily unavailable.
      })
      .finally(() => {
        if (
          isSidebarSurface &&
          pendingSidebarResumeSessionRef.current === threadId
        ) {
          pendingSidebarResumeSessionRef.current = null;
          setIsSidebarHistoryReady(true);
        }
        postHarnessHostMessage({
          type: 'shell:sidebar-resume-consumed',
          sessionId: threadId,
        });
      });
  };

  useEffect(() => {
    const handleShellMessage = (event: MessageEvent<unknown>) => {
      if (
        (event.source !== window && event.source !== window.parent) ||
        !isShellResumeMessage(event.data)
      ) return;
      handleResumeShellSession(event.data.sessionId);
    };
    window.addEventListener('message', handleShellMessage);
    return () => window.removeEventListener('message', handleShellMessage);
  }, [activeThreadId, harnessToken, isSidebarSurface]);

  const handleEvent = (event: HarnessEvent, threadId: string, timelineId: string) => {
    let visibleEvent = event;
    if (visibleEvent.type === 'model.request_timing') {
      const modelId = typeof visibleEvent.data.model === 'string'
        ? visibleEvent.data.model
        : '';
      if (modelId) {
        visibleEvent = {
          ...visibleEvent,
          data: {
            ...visibleEvent.data,
            displayModelName: modelLogDisplayName(modelId, settings, agentos.models, locale),
          },
        };
      }
    }
    updateExecutionRun(threadId, timelineId, (current) => applyRunTimelineEvent(current, visibleEvent));
    const isDisplayedRun = activeThreadIdRef.current === threadId &&
      executionThreadRef.current === threadId && executionIdRef.current === timelineId;

    if (visibleEvent.type === 'human_input.required') {
      const request = visibleEvent.data;
      if (typeof request.prompt === 'string' && typeof request.stepId === 'string') {
        setHumanInputs((current) => ({...current, [threadId]: {...request,
          threadId, runId: visibleEvent.runId, prompt: request.prompt, stepId: request.stepId} as HumanInputRequest}));
      }
    }
    if (visibleEvent.type === 'human_input.resolved' || ['run.completed', 'run.failed', 'run.cancelled'].includes(visibleEvent.type)) {
      setHumanInputs((current) => ({...current, [threadId]: null}));
    }
    if (visibleEvent.type === 'approval.required') {
      const functionCall = visibleEvent.data.functionCall &&
        typeof visibleEvent.data.functionCall === 'object' &&
        !Array.isArray(visibleEvent.data.functionCall)
        ? visibleEvent.data.functionCall as { arguments?: Record<string, unknown> }
        : undefined;
      const authorization = visibleEvent.data.authorization &&
        typeof visibleEvent.data.authorization === 'object' &&
        !Array.isArray(visibleEvent.data.authorization)
        ? visibleEvent.data.authorization as ApprovalRequest['authorization']
        : undefined;
      const pendingApproval: ApprovalRequest = {
        threadId,
        runId: event.runId || String(visibleEvent.data.runId || (isDisplayedRun ? runId : '') || ''),
        callId: event.callId || String(visibleEvent.data.callId || ''),
        toolId: String(visibleEvent.data.toolId || 'unknown-tool'),
        functionName: String(visibleEvent.data.functionName || 'tool call'),
        riskLevel: String(visibleEvent.data.riskLevel || 'review'),
        reason: String(visibleEvent.data.reason || visibleEvent.data.message || '此工具调用需要人工确认'),
        functionCall,
        inputSchema: asObject(visibleEvent.data.inputSchema) || undefined,
        expiresAt: typeof visibleEvent.data.expiresAt === 'string' ? visibleEvent.data.expiresAt : null,
        authorization,
        bindingHash: typeof visibleEvent.data.bindingHash === 'string' ? visibleEvent.data.bindingHash : undefined,
        authorizationScopeHash: typeof visibleEvent.data.authorizationScopeHash === 'string' ? visibleEvent.data.authorizationScopeHash : undefined,
        operationPreview: asObject(visibleEvent.data.operationPreview) as ApprovalRequest['operationPreview'],
      };
      if (pendingApproval.runId) {
        setThreads((current) => current.map((thread) => thread.id !== threadId ? thread : {
          ...thread,
          runSummaries: (thread.runSummaries || []).map((summary) => summary.runId === pendingApproval.runId
            ? { ...summary, status: 'waitingForApproval', pendingApproval }
            : summary),
        }));
      }
      if (activeThreadIdRef.current === threadId) {
        setApproval(pendingApproval);
        setRunStatus('waitingForApproval');
      }
    }

    if (visibleEvent.type === 'approval.resolved') {
      const resolvedRunId = event.runId || String(visibleEvent.data.runId || '');
      const resolvedCallId = event.callId || String(visibleEvent.data.callId || '');
      if (resolvedRunId) {
        setThreads((current) => current.map((thread) => thread.id !== threadId ? thread : {
          ...thread,
          runSummaries: (thread.runSummaries || []).map((summary) => summary.runId === resolvedRunId
            ? { ...summary, pendingApproval: null }
            : summary),
        }));
      }
      setApproval((current) => current?.threadId === threadId &&
        (!resolvedRunId || current.runId === resolvedRunId) &&
        (!resolvedCallId || current.callId === resolvedCallId)
        ? null
        : current);
    }

    if (!isDisplayedRun) return;

    const desktopAction = desktopActionFromEvent(event);
    if (desktopAction) desktopPanels.presentLive(desktopAction);

    setLastSequence((current) => Math.max(current, event.sequence));
    if (event.runId) setRunId(event.runId);
    if (event.turnId) setTurnId(event.turnId);

    if (event.type === 'command.queued') setRunStatus('queued');
    if (event.type === 'run.started' || event.type === 'run.resumed' || event.type === 'turn.started' || event.type === 'turn.resumed') setRunStatus('running');
    if (event.type === 'run.paused') {
      const autoResumePending = visibleEvent.data.autoResumePending === true;
      setRunStatus(autoResumePending ? 'running' : 'paused');
      if (autoResumePending && event.runId) {
        setThreads((current) => current.map((thread) => thread.id === threadId
          ? { ...thread, activeRunId: event.runId, hasPausedRun: false }
          : thread));
      }
    }
    if (event.type === 'run.completed') setRunStatus('completed');
    if (event.type === 'run.failed') setRunStatus('failed');
    if (event.type === 'run.cancelled') setRunStatus('cancelled');

    const chunkKind = typeof visibleEvent.data.kind === 'string' ? visibleEvent.data.kind : '';
    const isReasoningChunk = chunkKind === 'thought' || chunkKind === 'reasoning';
    const isToolUpdateChunk = chunkKind === 'tool_call' || chunkKind === 'tool_call_update';
    if (
      event.type === 'agent.chunk' &&
      event.lifecycle === 'delta' &&
      typeof visibleEvent.data.text === 'string' &&
      !isReasoningChunk &&
      !isToolUpdateChunk
    ) {
      appendAssistantDraft(String(visibleEvent.data.text));
    }
    // Agent messages mark response boundaries; provider chunk lifecycle events
    // may complete individual items within one streamed response.
    if (
      event.type === 'agent.message' &&
      event.lifecycle === 'completed' &&
      typeof visibleEvent.data.content === 'string' &&
      visibleEvent.data.content.trim().length > 0
    ) {
      markAssistantOutputBoundary();
    }
    if (visibleEvent.type === 'agent.function_call' && assistantDraftRef.current) {
      replaceAssistantDraft('');
    }
  };

  const appendFailedOutcome = (
    threadId: string,
    currentRunId: string,
    content: string,
    errorCode?: string,
    errorMessage?: string,
    failedTools: ChatMessageToolFailure[] = [],
  ) => {
    const createdAt = new Date().toISOString();
    const outcomeId = `${threadId}:run-outcome:${currentRunId}`;
    const outcome: ChatMessageOutcome = {
      status: 'failed',
      runId: currentRunId,
      ...(errorCode ? { errorCode } : {}),
      ...(errorMessage ? { errorMessage } : {}),
      ...(failedTools.length ? { toolFailures: failedTools } : {}),
    };
    setThreads((current) => current.map((thread) => {
      if (thread.id !== threadId || thread.messages.some((message) => message.id === outcomeId)) {
        return thread;
      }
      return {
        ...thread,
        messages: [
          ...thread.messages,
          {
            id: outcomeId,
            role: 'assistant',
            content: content.trim() || errorMessage || ui.runFailedDefault,
            createdAt,
            outcome,
          },
        ],
      };
    }));
  };

  const finishRun = async (
    currentRunId: string,
    threadId: string,
    timelineId: string,
    settledResult?: HarnessResult,
  ) => {
    try {
      const nextResult = settledResult || await getRunResult(currentRunId, harnessToken);
      if (nextResult.verification) updateExecutionRun(threadId, timelineId,
        (current) => applyVerificationSnapshot(current, nextResult.verification));
      const isDisplayedRun = activeThreadIdRef.current === threadId &&
        executionThreadRef.current === threadId && executionIdRef.current === timelineId;
      if (isDisplayedRun) {
        setResult(nextResult);
        if (typeof nextResult.output === 'string' && nextResult.output) {
          replaceAssistantDraft(nextResult.output);
        }
      }
      if (nextResult.status === 'completed' || nextResult.status === 'failed' || nextResult.status === 'cancelled') {
        if (isDisplayedRun) setRunStatus(nextResult.status as RunStatus);
        const resultError = nextResult.error
          ? runFailureReason(nextResult.error.message, locale, nextResult.error.code)
          : undefined;
        updateExecutionRun(threadId, timelineId, (current) => settleRunTimelineFromSummary(
          current,
          nextResult.status as 'completed' | 'failed' | 'cancelled',
          nextResult.summary,
          nextResult.output || undefined,
          resultError,
        ));
        setThreads((current) => current.map((thread) => thread.id === threadId && thread.activeRunId === currentRunId
          ? { ...thread, activeRunId: null, queuedCommandCount: 0, hasPausedRun: false }
          : thread));
        if ((nextResult.status === 'completed' || nextResult.status === 'failed') &&
            activeThreadIdRef.current !== threadId) {
          setUnreadThreadIds((current) => {
            if (current.has(threadId)) return current;
            const next = new Set(current);
            next.add(threadId);
            return next;
          });
        }
      }
      if (nextResult.status === 'paused') {
        const autoResumePending = nextResult.summary?.autoResumePending === true;
        if (isDisplayedRun) setRunStatus(autoResumePending ? 'running' : 'paused');
        updateExecutionRun(threadId, timelineId, (current) => autoResumePending
          ? { ...current, status: 'running', continuationPending: true, summary: nextResult.summary || current.summary }
          : pauseRunTimeline(current, nextResult.summary?.lastActivityAt || new Date().toISOString(),
            nextResult.summary, nextResult.error?.message));
        setThreads((current) => current.map((thread) => thread.id === threadId && thread.activeRunId === currentRunId
          ? {
              ...thread,
              activeRunId: autoResumePending ? currentRunId : null,
              hasPausedRun: !autoResumePending,
              runSummaries: (thread.runSummaries || []).map((summary) =>
                summary.runId === currentRunId
                  ? nextResult.summary || {...summary, status: 'paused', autoResumePending}
                  : summary),
            }
          : thread));
      }
      if (nextResult.status === 'failed') {
        const failureOutput = (isDisplayedRun ? assistantDraftRef.current : '') || nextResult.output || '';
        appendFailedOutcome(
          threadId,
          currentRunId,
          failureOutput,
          nextResult.error?.code,
          nextResult.error?.message,
          toolFailureDetails(nextResult.toolCalls),
        );
        const resultError = nextResult.error
          ? runFailureReason(nextResult.error.message, locale, nextResult.error.code)
          : null;
        if (isDisplayedRun) setError(friendlyRunError(resultError, locale));
      }
    } catch (cause) {
      const failureMessage = cause instanceof Error ? cause.message : '';
      appendFailedOutcome(
        threadId,
        currentRunId,
        activeThreadIdRef.current === threadId ? assistantDraftRef.current : '',
        undefined,
        failureMessage,
      );
      const isDisplayedRun = activeThreadIdRef.current === threadId &&
        executionThreadRef.current === threadId && executionIdRef.current === timelineId;
      if (isDisplayedRun) {
        setRunStatus('failed');
        setError(friendlyRunError(failureMessage, locale));
      }
      updateExecutionRun(threadId, timelineId, (current) => settleRunTimeline(
        current,
        'failed',
        new Date().toISOString(),
        undefined,
        failureMessage || ui.failureReasonUnavailable,
      ));
      if (activeThreadIdRef.current !== threadId) {
        setUnreadThreadIds((current) => {
          if (current.has(threadId)) return current;
          const next = new Set(current);
          next.add(threadId);
          return next;
        });
      }
    }
  };

  const streamRun = async (
    currentRunId: string,
    afterSequence: number,
    threadId: string,
    timelineId: string,
    resumedAfter?: string,
  ) => {
    if (suspendedRunObservers.current.has(currentRunId)) return;
    streamController.current?.abort();
    const controller = new AbortController();
    streamController.current = controller;
    try {
      let terminalEventReceived = false;
      const eventStream = followRunEvents((cursor, onEvent) => streamEvents({
        threadId,
        runId: currentRunId,
        afterSequence: cursor,
        token: harnessToken,
        signal: controller.signal,
        onEvent,
      }), afterSequence, (event) => {
          if (controller.signal.aborted || streamController.current !== controller) return false;
          // Recovery may replay an older pause after the resume was accepted.
          // Keep consuming history until events from this resume arrive.
          if (resumedAfter && terminalEventTypes.has(event.type) &&
              Date.parse(event.timestamp) < Date.parse(resumedAfter)) return true;
          handleEvent(event, threadId, timelineId);
          terminalEventReceived = terminalEventTypes.has(event.type);
          return !terminalEventReceived;
        }, controller.signal);
      const terminalResult = waitForHarnessRunOutcome(
        () => getRunResult(currentRunId, harnessToken, controller.signal),
        controller.signal,
      );
      const settledResult = await observeRunCompletion(
        eventStream, terminalResult, () => terminalEventReceived, controller.signal,
      );
      if (controller.signal.aborted || streamController.current !== controller) return;
      const confirmedResult = settledResult || await getRunResult(currentRunId, harnessToken, controller.signal);
      if (controller.signal.aborted || streamController.current !== controller) return;
      controller.abort();
      await finishRun(currentRunId, threadId, timelineId, confirmedResult);
    } catch (cause) {
      if (controller.signal.aborted || (cause instanceof DOMException && cause.name === 'AbortError')) return;
      const failureMessage = cause instanceof Error ? cause.message : '';
      if (threadId) {
        appendFailedOutcome(
          threadId,
          currentRunId,
          activeThreadIdRef.current === threadId ? assistantDraftRef.current : '',
          undefined,
          failureMessage,
        );
        updateExecutionRun(threadId, timelineId, (current) => settleRunTimeline(
          current,
          'failed',
          new Date().toISOString(),
          undefined,
          failureMessage || ui.failureReasonUnavailable,
        ));
      }
      const isDisplayedRun = activeThreadIdRef.current === threadId &&
        executionThreadRef.current === threadId && executionIdRef.current === timelineId;
      if (isDisplayedRun) {
        setRunStatus('failed');
        setError(friendlyRunError(failureMessage, locale));
      }
    } finally {
      controller.abort();
      if (streamController.current === controller) streamController.current = null;
    }
  };

  streamRunRef.current = streamRun;

  useEffect(() => {
    if (!activeThread) return;
    const thread = activeThread;
    let trackedRunId = thread.activeRunId || null;
    let timeline = trackedRunId
      ? (executionRunsByThread[thread.id] || []).find((run) => run.runId === trackedRunId)
      : undefined;

    if (!trackedRunId && thread.hasPausedRun) {
      timeline = [...(executionRunsByThread[thread.id] || [])]
        .reverse()
        .find((run) => run.status === 'paused' && run.runId);
      trackedRunId = timeline?.runId || null;
    }
    if (!trackedRunId) return;
    if (
      executionThreadRef.current === thread.id &&
      executionIdRef.current === timeline?.id
    ) return;

    if (!timeline) {
      const promptMessage = [...thread.messages].reverse().find((message) => message.role === 'user');
      if (!promptMessage) return;
      timeline = {
        ...createRunTimeline({
          id: id('execution'),
          threadId: thread.id,
          promptMessageId: promptMessage.id,
          prompt: promptMessage.content,
          startedAt: promptMessage.createdAt,
        }),
        runId: trackedRunId,
        status: thread.hasPausedRun ? 'paused' : 'running',
      };
      setExecutionRunsByThread((current) => ({
        ...current,
        [thread.id]: [...(current[thread.id] || []), timeline!],
      }));
    }

    const restoredTimeline = timeline;
    if (!restoredTimeline) return;
    const isPaused = restoredTimeline.status === 'paused' || (!thread.activeRunId && thread.hasPausedRun);
    executionThreadRef.current = thread.id;
    executionIdRef.current = restoredTimeline.id;
    setCurrentExecutionId(restoredTimeline.id);
    setRunId(trackedRunId);
    setTurnId(null);
    setLastSequence(restoredTimeline.lastSequence || 0);
    assistantDraftRef.current = restoredTimeline.answer || '';
    assistantOutputBoundaryRef.current = false;
    setAssistantDraft(assistantDraftRef.current);
    setResult(null);
    const pendingApproval = thread.runSummaries?.find((summary) => summary.runId === trackedRunId)?.pendingApproval || null;
    setApproval(pendingApproval);
    setError(null);
    setRunStatus(isPaused ? 'paused' : restoredTimeline.status === 'queued' || restoredTimeline.status === 'waitingForApproval'
      ? restoredTimeline.status
      : 'running');
    messageFollowRef.current = true;
    if (isPaused) return;
    if (restoredTimeline.status === 'paused') {
      setExecutionRunsByThread((current) => ({
        ...current,
        [thread.id]: (current[thread.id] || []).map((run) => run.id === restoredTimeline.id
          ? { ...run, status: 'running' }
          : run),
      }));
    }
    void streamRunRef.current(trackedRunId, restoredTimeline.lastSequence || 0, thread.id, restoredTimeline.id);
  }, [activeThread, executionRunsByThread]);

  const refreshComposerModels = () => {
    setIsRefreshingModels(true);
    void agentos.refreshModels()
      .catch(() => undefined)
      .finally(() => setIsRefreshingModels(false));
  };

  const handleSelectComposerModel = (optionId: string) => {
    const option = llmOptions.find((item) => item.id === optionId);
    if (!option) return;
    if (activeThread) setThreadModelIds(current => ({...current, [activeThread.id]: option.id}));
    if (!option.modelId) {
      setSettings((current) => current.llms.some((profile) => profile.id === optionId)
        ? normalizeSettings({ ...current, activeLlmId: optionId })
        : current);
      return;
    }

    const model = engineModels.find((item) => item.id === option.modelId);
    if (!model) return;
    const endpoint = agentOSModelExecutionEndpoint(agentos.gatewayUrl);

    setSettings((current) => {
      const existing = current.llms.find((profile) => matchesAgentOSModel(profile, model.id));
      const nextProfile = existing
        ? {
            ...existing,
            name: agentOSModelAlias(model),
            source: 'agentos' as const,
            agentosModelId: model.id,
            endpoint,
            model: model.id,
            contextWindowSize: model.contextWindowSize || existing.contextWindowSize,
            stream: model.capabilities.stream,
            reasoning: model.capabilities.reasoning,
          }
        : profileForAgentOSModel(model, endpoint);
      const llms = existing
        ? current.llms.map((profile) => profile.id === existing.id ? nextProfile : profile)
        : [...current.llms, nextProfile];
      return normalizeSettings({ ...current, llms, activeLlmId: nextProfile.id });
    });
  };

  const automaticSteeringRef = useRef(new Map<string, AbortController>());
  const steeringStateRef = useRef<AutomaticSteerState>({engine: '', permission: '', status: 'idle', modelAvailable: false, hasImages: false, editing: false, blocked: true});
  const automaticSteerHandlerRef = useRef<(draftId: string, options: {targetRunId: string; decision?: DispatchDecision; reconcile?: boolean}) => Promise<void>>(async () => {});
  useEffect(() => () => { for (const controller of automaticSteeringRef.current.values()) controller.abort(); }, []);
  const deliveryLocksRef = useRef(new Set<string>());
  const startTurn = async (
    text: string,
    appendUserMessage = true,
    images: ChatImageAttachment[] = [],
    targetThread = activeThread,
    queuedDraft?: QueuedDraft,
  ) => {
    if (!targetThread || (!text.trim() && images.length === 0)) return;
    const settings = settingsForThread(targetThread);
    const profile = activeLlm(settings);
    const targetEngine = cloudAgentOSGateway ? targetThread.harnessEngine ?? hostEngine : hostEngine;
    const targetModels = targetEngine === harnessEngine
      ? engineModels
      : orderedChatModels(agentos.models.filter((model) => supportsEngineProtocol(model, targetEngine)));
    const targetModel = profile.source === 'agentos'
      ? targetModels.find(model => matchesAgentOSModel(profile, model.id)) : undefined;
    const usable = isSelectedLlm(profile) && (profile.source !== 'agentos' ||
      agentos.status === 'connected' && agentos.modelsStatus === 'ready' && Boolean(targetModel));
    const supportsImages = targetModel ? supportsImageInput(targetModel) : false;
    const requestedWorkspaceId = targetThread.workspaceId ?? null;
    if (!usable) {
      showRuntimeToast(ui.selectModelBeforeSend, 'error');
      return;
    }
    if (images.length && !supportsImages) {
      showRuntimeToast(ui.modelDoesNotSupportImages, 'error');
      return;
    }
    if (deliveryLocksRef.current.has(targetThread.id)) return;
    deliveryLocksRef.current.add(targetThread.id);
    const startedAt = new Date().toISOString();
    const userMessage: ChatMessage | null = appendUserMessage
      ? {
          id: queuedDraft ? `draft-message-${queuedDraft.id}` : id('message'),
          role: 'user',
          content: text,
          createdAt: startedAt,
          ...(images.length ? { images } : {}),
        }
      : null;
    const promptMessageId = userMessage?.id || [...targetThread.messages].reverse().find((message) => message.role === 'user')?.id || id('message-prompt');
    const timeline = {
      ...createRunTimeline({
      id: queuedDraft ? `draft-execution-${queuedDraft.id}` : id('execution'),
      threadId: targetThread.id,
      promptMessageId,
      prompt: text,
      startedAt,
      }),
      modelId: settings.model,
      ...(userMessage?.turnId ? { turnId: userMessage.turnId } : {}),
    };
    if (activeThreadIdRef.current === targetThread.id) {
      executionIdRef.current = timeline.id;
      executionThreadRef.current = targetThread.id;
      setCurrentExecutionId(timeline.id);
    }
    setExecutionRunsByThread((current) => ({
      ...current,
      [targetThread.id]: [...(current[targetThread.id] || []).filter((run) => run.id !== timeline.id), timeline],
    }));

    if (userMessage) {
      setThreads((threads) => threads.map((thread) => thread.id !== targetThread.id ? thread : ({
        ...thread,
        title: thread.customTitle || thread.messages.length ? thread.title : Array.from(text.trim()).slice(0, 34).join(''),
        updatedAt: new Date().toISOString(),
        messages: [...thread.messages.filter((message) => message.id !== userMessage.id), userMessage],
      })));
    }
    if (activeThreadIdRef.current === targetThread.id) {
    setError(null);
    setResult(null);
    setRunId(null);
    setTurnId(null);
    replaceAssistantDraft('');
    setApproval(null);
    setLastSequence(0);
    setRunStatus('queued');
    steerScrollTargetRef.current = null;
    messageFollowRef.current = true;
    }

    let rejected = false;
    try {
      await workspaceMovesInFlightRef.current.get(targetThread.id);
      const send = () => submitTurn({
        threadId: targetThread.id,
        commandId: queuedDraft?.commandId,
        expectedRevision: targetThread.revision,
        input: text,
        inputImages: images,
        settings,
        harnessEngine: targetEngine,
        desktopPanels: desktopPanelsEnabled,
        token: harnessToken,
        agentosToken: agentos.getBearerToken(),
        agentosModel: settings.source === 'agentos'
          ? targetModels.find((model) => model.id === settings.agentosModelId || model.id === settings.model)
          : undefined,
        availableModels: targetModels,
        decisionModel: agentos.decisionModels.find((model) => model.id === settings.decisionModelId),
        decisionModelAvailable: agentos.decisionModels.some(
          (model) => model.id === settings.decisionModelId,
        ),
        permissionMode: permissionModesByThread[targetThread.id] ?? (targetThread.workspaceId ? 'trust' : decisionModelSelected ? 'review' : 'trust'),
        workspaceId: (targetThread.revision ?? 0) === 0
          ? requestedWorkspaceId
          : undefined,
      });
      const submission = queuedDraft ? deliverQueuedDraft(
        () => writeComposerDraft(targetThread.id, composerDraftsRef.current[targetThread.id]), send,
        () => updateComposerDraftForThread(targetThread.id, (draft) => ({
          ...draft, queuedDrafts: draft.queuedDrafts.filter((item) => item.id !== queuedDraft.id),
        })),
      ) : send();
      const settledSubmission = submission.then(() => undefined, () => undefined);
      threadSubmissionsInFlightRef.current.set(targetThread.id, settledSubmission);
      let receipt: Awaited<typeof submission>;
      try {
        receipt = await submission;
      } finally {
        if (threadSubmissionsInFlightRef.current.get(targetThread.id) === settledSubmission) {
          threadSubmissionsInFlightRef.current.delete(targetThread.id);
        }
      }
      if (receipt.status === 'rejected' || !receipt.runId) {
        rejected = receipt.status === 'rejected';
        throw new Error(receipt.reason || 'Harness 拒绝了本次 Run');
      }
      if (cloudAgentOSGateway) serverChatIdsRef.current.add(targetThread.id);
      setThreads((current) => current.map((thread) => thread.id === targetThread.id
        ? {
            ...thread,
            activeRunId: receipt.runId,
            queuedCommandCount: 0,
            hasPausedRun: false,
            ...(typeof receipt.revision === 'number' ? { revision: receipt.revision } : {}),
            ...(receipt.turnId
              ? { messages: thread.messages.map((message) => message.id === promptMessageId
                ? { ...message, turnId: receipt.turnId || undefined, runId: receipt.runId || undefined }
                : message) }
              : {}),
            ...((thread.revision ?? 0) === 0 && thread.workspaceId === requestedWorkspaceId
              ? {
                  workspaceId: requestedWorkspaceId,
                  workspaceBindingVersion: requestedWorkspaceId ? 1 : 0,
                }
              : {}),
          }
        : thread));
      const isStillSelected = activeThreadIdRef.current === targetThread.id;
      if (isStillSelected) {
        executionThreadRef.current = targetThread.id;
        executionIdRef.current = timeline.id;
        setCurrentExecutionId(timeline.id);
        setRunId(receipt.runId);
        setTurnId(receipt.turnId || null);
        setRunStatus('queued');
      }
      updateExecutionRun(targetThread.id, timeline.id, (current) => ({
        ...current,
        turnId: receipt.turnId || current.turnId,
        runId: receipt.runId || undefined,
      }));
      if (isStillSelected) void streamRun(receipt.runId, 0, targetThread.id, timeline.id);
    } catch (cause) {
      if (cause instanceof DOMException && cause.name === 'AbortError') return;
      if (queuedDraft) updateComposerDraftForThread(targetThread.id, (draft) => ({
        ...draft, queuedDrafts: draft.queuedDrafts.map((item) => item.id === queuedDraft.id
          ? { ...item,
              commandId: rejected || cause instanceof RejectedDelivery || (cause instanceof HarnessApiError && cause.status >= 400 && cause.status < 500 && cause.status !== 408) ? undefined : item.commandId,
              deliveryError: cause instanceof Error ? cause.message : ui.runFailedDefault } : item),
      }));
      if (cause instanceof HarnessApiError && typeof cause.currentRevision === 'number') {
        setThreads((threads) => threads.map((thread) => thread.id === targetThread.id ? {...thread, revision: cause.currentRevision} : thread));
      }
      const failureMessage = cause instanceof HarnessApiError
        ? cause.message
        : cause instanceof Error ? cause.message : ui.runFailedDefault;
      if (activeThreadIdRef.current === targetThread.id) {
        setRunStatus('failed');
        setError(noteRemoteFailure(cause));
      }
      updateExecutionRun(targetThread.id, timeline.id, (current) => settleRunTimeline(
        current,
        'failed',
        new Date().toISOString(),
        undefined,
        failureMessage,
      ));
    } finally {
      deliveryLocksRef.current.delete(targetThread.id);
      // streamRun owns its controller; an aborted submission may overlap a later thread's stream.
    }
  };

  const handleAddImages = async (files: File[]) => {
    const threadId = composerThreadId;
    if (!threadId) return;
    let available = MAX_IMAGE_COUNT - selectedImages.length;
    if (available <= 0) {
      showRuntimeToast(ui.imageLimit, 'error');
      return;
    }
    const accepted: File[] = [];
    for (const file of files) {
      if (!['image/png', 'image/jpeg', 'image/webp', 'image/gif'].includes(file.type)) {
        showRuntimeToast(ui.unsupportedImage, 'error');
        continue;
      }
      if (file.size > MAX_IMAGE_BYTES) {
        showRuntimeToast(ui.imageLimit, 'error');
        continue;
      }
      if (available <= 0) {
        showRuntimeToast(ui.imageLimit, 'error');
        break;
      }
      accepted.push(file);
      available -= 1;
    }
    if (!accepted.length) return;
    setPendingImageReadsByThread((current) => ({
      ...current,
      [threadId]: (current[threadId] || 0) + 1,
    }));
    try {
      const attachments = await Promise.all(accepted.map(readImageFile));
      updateComposerDraftForThread(threadId, (draft) => ({
        ...draft,
        images: [...draft.images, ...attachments].slice(0, MAX_IMAGE_COUNT),
      }));
    } catch {
      showRuntimeToast(ui.imageReadFailed, 'error');
    } finally {
      setPendingImageReadsByThread((current) => {
        const nextCount = Math.max(0, (current[threadId] || 0) - 1);
        if (nextCount === 0) {
          const next = { ...current };
          delete next[threadId];
          return next;
        }
        return { ...current, [threadId]: nextCount };
      });
    }
  };

  const handleSend = async () => {
    if (isEditingSentMessage || !activeThread || activeThread.historyPending || deliveryLocksRef.current.has(activeThread.id) || !hasDraftToSend || pendingImageReads > 0 || runControlRef.current) return;
    if (!hasUsableLlm) {
      showRuntimeToast(ui.selectModelBeforeSend, 'error');
      return;
    }
    if (selectedImages.length && activeLlmOption?.supportsImageInput !== true) {
      showRuntimeToast(ui.modelDoesNotSupportImages, 'error');
      return;
    }
    const images = selectedImages;
    const text = input.trim() || (images.length ? ui.imageOnlyPrompt : '');
    const shouldQueue = runStatus === 'paused' || Boolean(editingDraft) || resolveComposerAction(runStatus, true) === 'enqueue';
    const editingDraftSnapshot = editingDraft;
    if (shouldQueue) {
      const nextDraft: QueuedDraft = {
        id: editingDraftSnapshot?.id || id('draft'),
        content: text,
        createdAt: editingDraftSnapshot?.createdAt || new Date().toISOString(),
        ...(images.length ? { images } : {}),
      };
      const routeState = {...steeringStateRef.current, hasImages: images.length > 0, editing: Boolean(editingDraftSnapshot)};
      const skipReason = routeState.engine !== 'agentos' ? undefined
        : routeState.status !== 'running' ? 'not_running'
        : routeState.permission !== 'trust' ? 'review_mode'
        : routeState.editing ? 'edited_draft'
        : routeState.hasImages ? 'has_images'
        : routeState.blocked ? 'controls_pending'
        : !routeState.modelAvailable ? 'model_unavailable'
        : automaticSteeringRef.current.size > 0 ? 'decision_busy'
        : !canDecideSteering(routeState) || currentExecution?.runId !== routeState.runId ? 'run_context_missing'
        : undefined;
      if (skipReason) nextDraft.dispatchDecision = {decision: 'queue', reason: skipReason, durationMs: 0};
      const decisionController = routeState.engine === 'agentos' && !skipReason ? new AbortController() : null;
      if (decisionController) automaticSteeringRef.current.set(nextDraft.id, decisionController);
      const queueDraft = () => updateComposerDraftForThread(composerThreadId, (current) => {
        const queuedDrafts = [...current.queuedDrafts];
        if (!editingDraftSnapshot) queuedDrafts.push(nextDraft);
        else {
          const insertAt = Math.max(0, Math.min(editingDraftSnapshot.index, queuedDrafts.length));
          queuedDrafts.splice(insertAt, 0, nextDraft);
        }
        const isSameInput = current.input === input && current.images === images &&
          (current.editingDraft ?? null) === (editingDraftSnapshot ?? null);
        return { ...current, queuedDrafts, ...(isSameInput ? {
          input: editingDraftSnapshot?.previousInput || '',
          images: editingDraftSnapshot?.previousImages || [],
          editingDraft: null,
        } : {}) };
      });
      if (restartWithSelectedModel) {
        await restartPausedRun(images, (thread) => {
          queueDraft();
          void dispatchDraft(thread, nextDraft);
        });
        return;
      }
      queueDraft();
      if (runStatus === 'paused') {
        await handleSteerDraft(nextDraft.id);
        return;
      }
      if (decisionController && currentExecution) {
        const threadId = activeThread.id;
        const context = {newMessage: text, messages: activeThread.messages, run: {...currentExecution, threadId},
          queuedDrafts, modelId: settings.decisionModelId,
          contextWindowSize: agentos.decisionModels.find(model => model.id === settings.decisionModelId)?.contextWindowSize};
        void (async () => {
          const recordDecision = (decision: DispatchDecision) => {
            updateComposerDraftForThread(threadId, draft => ({...draft,
              queuedDrafts: draft.queuedDrafts.map(item => item === nextDraft ? {...item, dispatchDecision: decision} : item)}));
          };
          try {
            await writeComposerDraft(threadId, composerDraftsRef.current[threadId]);
            const decision = await decideSteering(context, {harnessUrl: apiUrl(`/v1/threads/${encodeURIComponent(threadId)}/decisions/steering`),
              token: harnessToken, signal: decisionController.signal});
            if (!composerDraftsRef.current[threadId]?.queuedDrafts.includes(nextDraft)) return;
            if (decision.decision === 'steer' && !decisionController.signal.aborted &&
                sameSteeringTarget(routeState, steeringStateRef.current)) {
              recordDecision({...decision, decision: 'queue', reason: 'automatic_send_skipped'});
              await automaticSteerHandlerRef.current(nextDraft.id, {targetRunId: routeState.runId!, decision});
            } else {
              recordDecision(decision.decision === 'steer'
                ? {...decision, decision: 'queue', reason: 'target_changed'} : decision);
            }
          } catch {
            recordDecision({decision: 'queue', reason: 'decision_not_confirmed', durationMs: 0});
          } finally {
            automaticSteeringRef.current.delete(nextDraft.id);
            setDraftDispatchRevision(revision => revision + 1);
          }
        })();
      }
      return;
    }
    updateComposerDraftForThread(composerThreadId, (current) => ({
      ...current,
      input: '',
      images: [],
      editingDraft: null,
    }));
    await startTurn(text, true, images);
  };

  const handleCopyMessage = async (message: ChatMessage) => {
    try {
      await copyTextToClipboard(message.content);
      showRuntimeToast(ui.messageCopied, 'success');
    } catch {
      showRuntimeToast(ui.messageCopyFailed, 'error');
    }
  };

  const canEditMessage = (message: ChatMessage) =>
    message.role === 'user' && message.id === lastUserMessage?.id &&
    Boolean(message.turnId) && !isBusy && pendingRunControl === null;

  const handleEditMessage = (message: ChatMessage) => {
    if (!canEditMessage(message)) return;
    setEditingMessage({ id: message.id, value: message.content, saving: false });
  };

  const handleCancelEditMessage = () => setEditingMessage(null);

  const handleSaveEditedMessage = async (message: ChatMessage) => {
    if (!activeThread || !editingMessage || editingMessage.id !== message.id || editingMessage.saving || !canEditMessage(message)) return;
    if (!message.turnId) {
      showRuntimeToast(ui.branchFailed, 'error');
      return;
    }
    const newInput = editingMessage.value.trim();
    const images = message.images || [];
    if (!newInput && images.length === 0) return;
    if (images.length && activeLlmOption?.supportsImageInput !== true) {
      showRuntimeToast(ui.modelDoesNotSupportImages, 'error');
      return;
    }
    const thread = activeThread;
    const messageIndex = thread.messages.findIndex((item) => item.id === message.id);
    if (messageIndex < 0) return;
    const previousRunIds = new Set([
      ...(thread.runSummaries || []).map((summary) => summary.runId),
      ...(executionRunsByThread[thread.id] || []).map((run) => run.runId).filter((value): value is string => Boolean(value)),
    ]);
    const startedAt = new Date().toISOString();
    const timeline = createRunTimeline({
      id: id('execution'),
      threadId: thread.id,
      promptMessageId: message.id,
      prompt: newInput,
      startedAt,
    });
    setEditingMessage({ ...editingMessage, saving: true });
    try {
      const inputContentParts = images.map((image) => {
        const match = /^data:([^;,]+);base64,(.*)$/s.exec(image.dataUrl);
        if (!match) throw new Error(`无法读取图片附件：${image.name}`);
        return {
          type: 'image',
          source: { kind: 'base64', mimeType: match[1], value: match[2] },
          detail: 'auto',
          metadata: { fileName: image.name },
        };
      });
      const receipt = await sendCommand(thread.id, harnessToken, {
        type: 'edit_latest_and_resend',
        ...(harnessEngine === 'agentos' && settings.decisionModelId.trim()
          ? { decisionModelConfigOverride: {
              modelId: settings.decisionModelId,
              toolSelectionEnabled: settings.systemOneToolSelectionEnabled,
              contextWindowSize: agentos.decisionModels.find((model) => model.id === settings.decisionModelId)?.contextWindowSize,
            } }
          : {}),
        expectedRevision: thread.revision ?? 0,
        expectedTurnId: message.turnId,
        newInput,
        inputContentParts,
      });
      if (receipt.status === 'rejected') throw new Error(receipt.reason || ui.runFailedDefault);

      setEditingMessage(null);
      setThreads((current) => current.map((item) => item.id !== thread.id ? item :
        prepareEditedResend(item, message.id, newInput, startedAt, receipt.revision),
      ));
      if (traceSelection?.threadId === thread.id) handleCloseEventLog();
      setExecutionRunsByThread((current) => {
        const runs = current[thread.id] || [];
        const matchedIndex = runs.findIndex((run) =>
          run.promptMessageId === message.id || run.turnId === message.turnId || run.summary?.turnId === message.turnId,
        );
        return {
          ...current,
          [thread.id]: [...(matchedIndex >= 0 ? runs.slice(0, matchedIndex) : runs), timeline],
        };
      });
      if (activeThreadIdRef.current === thread.id) {
        executionThreadRef.current = thread.id;
        executionIdRef.current = timeline.id;
        setCurrentExecutionId(timeline.id);
        setRunId(null);
        setTurnId(null);
        setLastSequence(0);
        replaceAssistantDraft('');
        setResult(null);
        setApproval(null);
        setError(null);
        setRunStatus('queued');
        steerScrollTargetRef.current = null;
        messageFollowRef.current = true;
      }

      for (let attempt = 0; attempt < 24; attempt += 1) {
        if (attempt > 0) await new Promise((resolve) => window.setTimeout(resolve, 150));
        let snapshot: HarnessThreadSnapshot | null;
        try {
          snapshot = await readThread(thread.id, harnessToken);
        } catch {
          continue;
        }
        if (!snapshot) continue;
        const newSummary = [...(snapshot.runSummaries || [])]
          .reverse()
          .find((summary) => !previousRunIds.has(summary.runId));
        if (!newSummary) continue;
        const status = runStatusFromSummary(newSummary.status);
        const refreshed = threadFromSnapshot(snapshot, thread);
        refreshed.messages = refreshed.messages.map((item) =>
          item.role === 'user' && item.turnId === newSummary.turnId
            ? { ...item, id: message.id }
            : item,
        );
        setThreads((current) => current.map((item) => item.id === thread.id ? refreshed : item));
        const answer = refreshed.messages.find((item) =>
          item.role === 'assistant' && item.turnId === newSummary.turnId,
        );
        const trackedTimeline: RunTimeline = {
          ...timeline,
          turnId: newSummary.turnId || undefined,
          runId: newSummary.runId,
          summary: newSummary,
          status,
          answer: answer?.content || '',
          finalAnswerReady: isTerminalRunStatus(status) && Boolean(answer?.content.trim()),
          finishedAt: newSummary.completedAt || undefined,
        };
        setExecutionRunsByThread((current) => ({
          ...current,
          [thread.id]: (current[thread.id] || []).map((run) => run.id === timeline.id ? trackedTimeline : run),
        }));
        if (activeThreadIdRef.current === thread.id) {
          executionThreadRef.current = thread.id;
          executionIdRef.current = timeline.id;
          setCurrentExecutionId(timeline.id);
          setRunId(newSummary.runId);
          setTurnId(newSummary.turnId || null);
          setRunStatus(status);
          if (snapshot.activeRunId) {
            await streamRun(snapshot.activeRunId, 0, thread.id, timeline.id);
          }
        }
        return;
      }
    } catch (cause) {
      setEditingMessage((current) => current?.id === message.id ? { ...current, saving: false } : current);
      if (cause instanceof HarnessApiError) noteRemoteFailure(cause);
      showRuntimeToast(cause instanceof Error ? cause.message : ui.runFailedDefault, 'error');
    }
  };

  const handleEditDraft = (draft: QueuedDraft) => {
    if (draft.deliveryError && draft.commandId) {
      showRuntimeToast(locale === 'zh' ? '这条指令的受理结果尚未确认。请先用同一提交标识重试确认，避免重复执行。' : 'Delivery is unconfirmed. Retry with the same submission ID before editing to avoid duplicate execution.', 'info');
      return;
    }
    const draftIndex = queuedDrafts.findIndex((item) => item.id === draft.id);
    if (draftIndex < 0 || dispatchingDraftsRef.current.has(composerThreadId) || editingDraft) return;
    updateComposerDraftForThread(composerThreadId, (current) => ({
      ...current,
      editingDraft: { id: draft.id, createdAt: draft.createdAt, index: draftIndex, originalDraft: draft, previousInput: current.input, previousImages: current.images },
      queuedDrafts: current.queuedDrafts.filter((item) => item.id !== draft.id),
      input: draft.content,
      images: draft.images || [],
    }));
  };

  const steeringDraftRef = useRef(false);
  const [isSteeringDraft, setIsSteeringDraft] = useState(false);
  const handleSteerDraft = async (draftId: string, inlineDraft?: QueuedDraft,
    automatic?: {targetRunId: string; decision?: DispatchDecision; reconcile?: boolean}) => {
    const draft = inlineDraft || composerDraftsRef.current[activeThread?.id || '']?.queuedDrafts.find((item) => item.id === draftId);
    if (!draft || !activeThread || steeringDraftRef.current || runControlRef.current) return;
    const previousAttempt = draft.manualSteerTargetRunId && draft.commandId
      ? {runId: draft.manualSteerTargetRunId, commandId: draft.commandId}
      : undefined;
    if (!automatic?.reconcile && !previousAttempt && (!runId || !canSteerDraft(runStatus))) return;
    if (!automatic && draft.automaticSteerTargetRunId && draft.commandId) {
      return handleSteerDraft(draftId, draft, {
        targetRunId: draft.automaticSteerTargetRunId, decision: draft.dispatchDecision, reconcile: true,
      });
    }
    if (restartWithSelectedModel && !automatic && !previousAttempt) {
      await restartPausedRun(draft.images || [], (thread) => void dispatchDraft(thread, draft));
      return;
    }
    if (!automatic) {
      for (const controller of automaticSteeringRef.current.values()) controller.abort();
    }
    const threadId = activeThread.id;
    if (draft.images?.length && activeLlmOption?.supportsImageInput !== true) {
      showRuntimeToast(ui.modelDoesNotSupportImages, 'error');
      return;
    }
    const steeredRunId = automatic?.targetRunId || previousAttempt?.runId || runId!;
    const wasPaused = !automatic && runId === steeredRunId && runStatus === 'paused';
    const steerSentAt = draft.manualSteerSentAt || new Date().toISOString();
    const timelineId = automatic?.reconcile || previousAttempt
      ? (executionRuns.find(run => run.runId === steeredRunId)?.id || null)
      : executionIdRef.current || currentExecutionId;
    const commandId = automatic
      ? draft.commandId || crypto.randomUUID()
      : previousAttempt?.commandId || crypto.randomUUID();
    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort(), 15_000);
    steeringDraftRef.current = true;
    setIsSteeringDraft(true);
    try {
      if (!automatic && harnessEngine === 'agentos') {
        setPendingSteerId(commandId);
        steerScrollTargetRef.current = {threadId, messageId: `steer-${draftId}`, commandId};
        messageFollowRef.current = true;
        updateComposerDraftForThread(threadId, snapshot => ({...snapshot,
          queuedDrafts: snapshot.queuedDrafts.map(item => item.id === draftId
            ? {...item, commandId, manualSteerTargetRunId: steeredRunId, manualSteerSentAt: steerSentAt, deliveryError: undefined}
            : item),
        }));
        await writeComposerDraft(threadId, composerDraftsRef.current[threadId]);
      }
      if (automatic) {
        updateComposerDraftForThread(threadId, snapshot => ({...snapshot,
          queuedDrafts: snapshot.queuedDrafts.map(item => item.id === draftId
            ? {...item, commandId, automaticSteerTargetRunId: steeredRunId, dispatchDecision: automatic.decision, deliveryError: undefined} : item)}));
        await writeComposerDraft(threadId, composerDraftsRef.current[threadId]);
        if (!automatic.reconcile && (!canDecideSteering(steeringStateRef.current) ||
            steeringStateRef.current.runId !== steeredRunId ||
            steeringStateRef.current.threadId !== threadId ||
            !composerDraftsRef.current[threadId]?.queuedDrafts.some(item => item.id === draftId))) {
          updateComposerDraftForThread(threadId, snapshot => ({...snapshot,
            queuedDrafts: snapshot.queuedDrafts.map(item => item.id === draftId
              ? {...item, commandId: undefined, automaticSteerTargetRunId: undefined,
                dispatchDecision: {decision: 'queue', reason: 'target_changed', durationMs: automatic.decision?.durationMs ?? 0}} : item),
          }));
          return;
        }
      }
      const receipt = await submitTurn({
        commandId,
        automaticSteerTargetRunId: automatic ? steeredRunId : undefined,
        steerTargetRunId: steeredRunId,
        signal: controller.signal,
        dispatchDecision: automatic?.decision,
        threadId: activeThread.id,
        expectedRevision: activeThread.revision,
        input: draft.content,
        inputImages: draft.images || [],
        settings,
        harnessEngine,
        token: harnessToken,
        agentosToken: agentos.getBearerToken(),
        agentosModel: settings.source === 'agentos'
          ? engineModels.find((model) => model.id === settings.agentosModelId || model.id === settings.model)
          : undefined,
        availableModels: engineModels,
        decisionModel: agentos.decisionModels.find((model) => model.id === settings.decisionModelId),
        decisionModelAvailable: agentos.decisionModels.some(
          (model) => model.id === settings.decisionModelId,
        ),
        permissionMode: activePermissionMode,
        queueMode: 'steer',
      });
      if (receipt.status === 'rejected') {
        if (automatic) updateComposerDraftForThread(threadId, snapshot => ({...snapshot,
          queuedDrafts: snapshot.queuedDrafts.map(item => item.id === draftId
            ? {...item, commandId: undefined, automaticSteerTargetRunId: undefined, deliveryError: undefined,
              dispatchDecision: {decision: 'queue', reason: 'automatic_send_rejected', durationMs: automatic.decision?.durationMs ?? 0}} : item)}));
        else {
          updateComposerDraftForThread(threadId, snapshot => ({...snapshot,
            queuedDrafts: snapshot.queuedDrafts.map(item => item.id === draftId
              ? {...item, commandId: undefined, manualSteerTargetRunId: undefined, manualSteerSentAt: undefined,
                deliveryError: receipt.reason || ui.steerExpired} : item),
          }));
          showRuntimeToast(receipt.reason || ui.steerExpired, 'info');
        }
        return;
      }
      if (receipt.status !== 'duplicate') requireAcceptedReceipt(receipt);
      if (receipt.runId !== steeredRunId) {
        throw new Error(locale === 'zh' ? '未能确认目标任务已收到指令。' : 'Could not confirm delivery to the target run.');
      }
      const steeredAt = steerSentAt;
      if (!automatic?.reconcile && activeThreadIdRef.current === threadId) {
        steerScrollTargetRef.current = {threadId, messageId: `steer-${draftId}`, commandId: receipt.commandId};
        messageFollowRef.current = true;
      }
      setThreads((threads) => threads.map((thread) => thread.id !== threadId ? thread : ({
        ...thread,
        ...(typeof receipt.revision === 'number' ? { revision: receipt.revision } : {}),
        updatedAt: steeredAt,
        messages: thread.messages.some((message) => message.id === `steer-${draftId}` || message.steerCommandId === receipt.commandId)
          ? thread.messages
          : [
              ...thread.messages,
              {
                id: `steer-${draftId}`,
                runId: receipt.runId || steeredRunId,
                turnId: receipt.turnId || turnId || undefined,
                role: 'user',
                content: draft.content,
                createdAt: steeredAt,
                steeredAt,
                steerCommandId: receipt.commandId,
                ...(draft.images?.length ? { images: draft.images } : {}),
              },
            ],
      })));
      updateComposerDraftForThread(threadId, (current) => ({
        ...current,
        queuedDrafts: current.queuedDrafts.filter((item) => item.id !== draftId),
        ...(inlineDraft && current.input.trim() === draft.content && current.images.map((image) => image.id).join() === (draft.images || []).map((image) => image.id).join()
          ? {input: current.editingDraft?.previousInput || '', images: current.editingDraft?.previousImages || [], editingDraft: null} : {}),
      }));
      if (automatic && receipt.status === 'duplicate') {
        const snapshot = await readThread(threadId, harnessToken);
        if (snapshot) setThreads(current => current.map(thread => thread.id === threadId ? threadFromSnapshot(snapshot, thread) : thread));
        if (activeThreadIdRef.current === threadId && runId === steeredRunId) {
          const latest = await getRunResult(steeredRunId, harnessToken);
          setRunStatus(latest.status as RunStatus);
        }
        return;
      }
      if (timelineId) updateExecutionRun(threadId, timelineId, (current) => isTerminalRunStatus(current.status) ? current : showSteeredRun(current, {
        commandId: receipt.commandId,
        input: draft.content,
        timestamp: steeredAt,
      }));
      if (wasPaused) {
        suspendedRunObservers.current.delete(steeredRunId);
        setThreads((threads) => threads.map((thread) => thread.id === threadId
          ? { ...thread, activeRunId: receipt.runId || steeredRunId, hasPausedRun: false }
          : thread));
        if (activeThreadIdRef.current === threadId) {
          setRunStatus('running');
          if (timelineId) void streamRun(receipt.runId || steeredRunId, lastSequence, threadId, timelineId, steerSentAt);
        }
      }

    } catch (cause) {
      const message = controller.signal.aborted
        ? (locale === 'zh' ? 'Steer 发送超时，请确认后重试。' : 'Steer timed out. Check delivery before trying again.')
        : noteRemoteFailure(cause);
      updateComposerDraftForThread(threadId, snapshot => ({...snapshot,
        queuedDrafts: snapshot.queuedDrafts.map(item => item.id === draftId
          ? {...item, deliveryError: message} : item)}));
      showRuntimeToast(message, 'error');
    } finally {
      window.clearTimeout(timeout);
      steeringDraftRef.current = false;
      setIsSteeringDraft(false);
      setPendingSteerId(null);
    }
  };

  automaticSteerHandlerRef.current = (draftId, options) => handleSteerDraft(draftId, undefined, options);

  const handleReorderDrafts = (draftId: string, targetDraftId: string, placeAfter: boolean) => {
    updateComposerDraftForThread(composerThreadId, (currentDraft) => {
      const current = currentDraft.queuedDrafts;
      const draftIndex = current.findIndex((draft) => draft.id === draftId);
      const targetIndex = current.findIndex((draft) => draft.id === targetDraftId);
      if (draftIndex < 0 || targetIndex < 0 || draftId === targetDraftId) return currentDraft;
      const move = (after: boolean) => {
        const next = [...current];
        const [draft] = next.splice(draftIndex, 1);
        const adjustedTargetIndex = next.findIndex((item) => item.id === targetDraftId);
        next.splice(adjustedTargetIndex + (after ? 1 : 0), 0, draft);
        return next;
      };
      const next = move(placeAfter);
      return {
        ...currentDraft,
        queuedDrafts: next.some((draft, index) => draft.id !== current[index]?.id)
          ? next
          : move(!placeAfter),
      };
    });
  };

  const controlRun = async (
    type: 'stop_turn' | 'pause_run' | 'resume_run',
    afterStop?: (thread: ThreadRecord) => void,
  ) => {
    if (!activeThread || !runId || runControlRef.current) return;
    const controller = new AbortController();
    runControlRef.current = controller;
    setPendingRunControl(type);
    const threadId = activeThread.id;
    const controlledRunId = runId;
    const controlStartedAt = new Date().toISOString();
    const timelineId = executionIdRef.current || currentExecutionId;
    const targetTurnId = displayedRun?.summary?.turnId || runSummary?.turnId || turnId ||
      activeThread.messages.find((message) => message.runId === controlledRunId)?.turnId;
    let accepted = false;
    const timeout = window.setTimeout(() => controller.abort(), 60000);
    if (type !== 'resume_run') {
      suspendedRunObservers.current.add(controlledRunId);
      streamController.current?.abort();
    }
    try {
      const expected = type === 'pause_run' ? 'paused' : type === 'resume_run' ? 'running' : 'cancelled';
      const snapshot = await confirmRunControl(async () => {
        const receipt = await sendCommand(threadId, harnessToken, {
          type,
          expectedRevision: activeThread.revision,
          ...(type === 'stop_turn' ? { targetTurnId } : { targetRunId: controlledRunId }),
          ...(type === 'resume_run' && !isRemoteWorkspaceMode && selectedAgentOSModel?.maxOutputTokens &&
            await getHarnessAccessMode() === 'local' ? {
              modelKitOutputBudget: {
                model: selectedAgentOSModel.id,
                maxTokens: modelOutputBudget(settings, selectedAgentOSModel),
              },
            } : {}),
        }, controller.signal);
        accepted = receipt.status !== 'rejected';
        if (!controller.signal.aborted && typeof receipt.revision === 'number') {
          setThreads((current) => current.map((thread) => thread.id === threadId ? { ...thread, revision: receipt.revision } : thread));
        }
        return receipt;
      }, () => getRunResult(controlledRunId, harnessToken, controller.signal), expected, controller.signal);
      if (controller.signal.aborted || runControlRef.current !== controller) return;
      const displayed = activeThreadIdRef.current === threadId && executionIdRef.current === timelineId;
      if (displayed) streamController.current?.abort();
      if (['completed', 'failed', 'cancelled'].includes(snapshot.status)) {
        const detailKey = `${threadId}:${controlledRunId}`;
        runDetailControllersRef.current.get(detailKey)?.abort();
        runDetailControllersRef.current.delete(detailKey);
        if (timelineId) await finishRun(controlledRunId, threadId, timelineId, snapshot);
        suspendedRunObservers.current.delete(controlledRunId);
        if (afterStop && snapshot.status === 'cancelled') {
          try {
            const fresh = await readThread(threadId, harnessToken, controller.signal);
            if (controller.signal.aborted) return;
            if (!fresh) throw new Error(ui.runFailedDefault);
            setThreads((current) => current.map((thread) => thread.id === threadId
              ? mergeThreadSnapshot(thread, fresh)
              : thread));
            if (activeThreadIdRef.current === threadId) {
              afterStop(mergeThreadSnapshot(activeThread, fresh));
            }
          } catch (cause) {
            if (!controller.signal.aborted) showRuntimeToast(noteRemoteFailure(cause), 'error');
          }
        }
        return;
      }
      syncDisplayedRunSnapshot(threadId, controlledRunId, snapshot);
      const status = snapshot.status === 'paused' && snapshot.summary?.autoResumePending === true ? 'running' : runStatusFromSummary(snapshot.status);
      if (timelineId) updateExecutionRun(threadId, timelineId, (current) => status === 'paused'
        ? pauseRunTimeline(current, snapshot.summary?.lastActivityAt || new Date().toISOString(),
          snapshot.summary, snapshot.error?.message)
        : { ...current, status, summary: snapshot.summary || current.summary, pauseError: undefined });
      setThreads((current) => current.map((thread) => thread.id === threadId
        ? { ...thread, activeRunId: status === 'paused' ? null : controlledRunId, hasPausedRun: status === 'paused' }
        : thread));
      if (status !== 'paused') {
        suspendedRunObservers.current.delete(controlledRunId);
        if (displayed && timelineId) void streamRun(controlledRunId, lastSequence, threadId, timelineId, controlStartedAt);
      }
      // Refresh the ledger revision even when state confirmation beat the receipt.
      void readThread(threadId, harnessToken).then((fresh) => {
        if (fresh) setThreads((current) => current.map((thread) => thread.id === threadId
          ? { ...thread, revision: fresh.revision }
          : thread));
      }).catch(() => undefined);
    } catch (cause) {
      if (runControlRef.current !== controller) return;
      if (type !== 'resume_run' && runStatus !== 'paused') {
        suspendedRunObservers.current.delete(controlledRunId);
        if (timelineId && activeThreadIdRef.current === threadId && executionIdRef.current === timelineId) {
          void streamRun(controlledRunId, lastSequence, threadId, timelineId);
        }
      }
      const action = type === 'stop_turn' ? (locale === 'zh' ? '停止' : 'Stop') : type === 'pause_run' ? (locale === 'zh' ? '暂停' : 'Pause') : (locale === 'zh' ? '继续' : 'Resume');
      showRuntimeToast(locale === 'zh'
        ? `${action}请求${accepted ? '已发送，尚未确认结果' : '未确认送达'}，请稍后重试`
        : `${action} request ${accepted ? 'sent; result not confirmed' : 'delivery not confirmed'}. Please retry.`, 'error');
    } finally {
      window.clearTimeout(timeout);
      controller.abort();
      if (runControlRef.current === controller) {
        runControlRef.current = null;
        setPendingRunControl(null);
      }
    }
  };

  const restartPausedRun = async (
    images: ChatImageAttachment[],
    send: (thread: ThreadRecord) => void,
    retry = false,
  ) => {
    if (!activeThread || !runId || runControlRef.current || steeringDraftRef.current ||
        deliveryLocksRef.current.has(activeThread.id)) return;
    if (!hasUsableLlm) {
      showRuntimeToast(ui.selectModelBeforeSend, 'error');
      return;
    }
    if (images.length && activeLlmOption?.supportsImageInput !== true) {
      showRuntimeToast(ui.modelDoesNotSupportImages, 'error');
      return;
    }
    const confirmText = locale === 'zh'
      ? `停止已暂停的任务，并用 ${modelLabel}${retry ? '重新发送上一条消息' : '发送这条消息'}？已执行的操作会保留。`
      : `Stop the paused task and ${retry ? 'resend the previous message' : 'send this message'} with ${modelLabel}? Any actions already taken will remain in effect.`;
    if (window.confirm(confirmText)) await controlRun('stop_turn', send);
  };

  const approvalSubmissionRef = useRef<string | null>(null);
  const [approvalSubmitting, setApprovalSubmitting] = useState(false);
  const [approvalError, setApprovalError] = useState<string | null>(null);
  useEffect(() => { setApprovalError(null); }, [approval?.threadId, approval?.callId]);
  const latestApprovalRef = useRef(approval);
  latestApprovalRef.current = approval;
  const resolveApproval = async (approved: boolean, rememberForThread = false) => {
    if (!activeThread || !approval || approvalSubmissionRef.current) return;
    const request = approval;
    const threadId = activeThread.id;
    const key = `${threadId}:${request.callId}`;
    approvalSubmissionRef.current = key;
    setApprovalSubmitting(true);
    setApprovalError(null);
    try {
      const receipt = await sendCommand(threadId, harnessToken, {
        type: 'resolve_approval', expectedRevision: activeThread.revision,
        targetRunId: request.runId, callId: request.callId, approved,
        bindingHash: request.bindingHash, rememberForThread: approved && rememberForThread,
        reason: approved ? 'Approved from Harness web console' : 'Denied from Harness web console',
      });
      requireAcceptedReceipt(receipt);
      if (typeof receipt.revision === 'number') setThreads((threads) => threads.map((thread) =>
        thread.id === threadId ? {...thread, revision: receipt.revision} : thread));
      setApproval((current) => current?.threadId === threadId && current.callId === request.callId ? null : current);
    } catch (cause) {
      if (activeThreadIdRef.current === threadId && latestApprovalRef.current?.callId === request.callId) setApprovalError(noteRemoteFailure(cause));
    } finally {
      approvalSubmissionRef.current = null;
      setApprovalSubmitting(false);
    }
  };
  const humanInputSubmissionRef = useRef(false);
  const resolveHumanInput = async (request: HumanInputRequest, value: string) => {
    if (humanInputSubmissionRef.current) throw new Error(locale === 'zh' ? '正在提交，请稍候。' : 'Submission in progress.');
    humanInputSubmissionRef.current = true;
    try {
      const thread = threads.find((item) => item.id === request.threadId);
      if (!thread) throw new Error('Chat is unavailable');
      const receipt = await sendCommand(thread.id, harnessToken, {
        type: 'resolve_human_input', expectedRevision: thread.revision,
        targetRunId: request.runId, stepId: request.stepId, bindingHash: request.bindingHash, value,
      });
      requireAcceptedReceipt(receipt);
      setThreads((current) => current.map((item) => item.id === thread.id ? {...item, revision: receipt.revision ?? item.revision} : item));
      setHumanInputs((current) => current[thread.id]?.stepId === request.stepId || current[thread.id] === undefined
        ? {...current, [thread.id]: null} : current);
    } finally { humanInputSubmissionRef.current = false; }
  };

  const permissionUpdateRef = useRef(false);
  const [permissionPending, setPermissionPending] = useState(false);
  steeringStateRef.current = {engine: harnessEngine, permission: activePermissionMode, status: runStatus,
    runId, threadId: activeThread?.id, modelAvailable: !cloudAgentOSGateway && decisionModelAvailable,
    hasImages: false, editing: false, blocked: permissionPending || isSwitchingHarnessEngine || Boolean(runControlRef.current || humanInput || approval)};
  useEffect(() => {
    for (const controller of automaticSteeringRef.current.values()) controller.abort();
  }, [harnessEngine, activeThread?.id, runId, runStatus, activePermissionMode, permissionPending, isSwitchingHarnessEngine, settings.decisionModelId]);
  const handlePermissionModeChange = async (mode: PermissionMode) => {
    if (!activeThread || permissionUpdateRef.current || mode === activePermissionMode) return;
    const threadId = activeThread.id;
    permissionUpdateRef.current = true;
    setPermissionPending(true);
    try {
      // Unsaved conversations have no execution to update yet.
      if (activeThread.activeRunId || activeThread.hasPausedRun || activeThread.messages.length || activeThread.runSummaries?.length) {
        const receipt = await sendCommand(threadId, harnessToken, {
          type: 'update_default_tool_policy', expectedRevision: activeThread.revision,
          scope: 'currentAndFutureTurns',
          toolPolicy: {approvalMode: mode === 'review' ? 'systemOne' : 'fullAccess'},
        });
        requireAcceptedReceipt(receipt);
        setThreads((threads) => threads.map((thread) => thread.id === threadId
          ? {...thread, revision: receipt.revision ?? thread.revision} : thread));
      }
      setPermissionModesByThread((current) => ({...current, [threadId]: mode}));
    } catch (cause) {
      showRuntimeToast(noteRemoteFailure(cause), 'error');
    } finally {
      permissionUpdateRef.current = false;
      setPermissionPending(false);
    }
  };

  const persistDisabledToolIds = (disabledToolIds: string[]) => {
    const requestedIds = [...new Set(disabledToolIds)].sort();
    const previousIds = settings.disabledToolIds;
    const revision = ++toolSettingsLoadRevision.current;
    setSettings((current) => ({ ...current, disabledToolIds: requestedIds }));
    const operation = toolSettingsWriteQueue.current
      .catch(() => undefined)
      .then(async () => {
        const saved = await updateHarnessToolSettings(harnessToken, requestedIds);
        if (revision === toolSettingsLoadRevision.current) {
          setSettings((current) => ({ ...current, disabledToolIds: saved.disabledToolIds }));
        }
      });
    toolSettingsWriteQueue.current = operation;
    return operation.catch(async (cause) => {
      if (revision === toolSettingsLoadRevision.current) {
        try {
          const stored = await getHarnessToolSettings(harnessToken);
          setSettings((current) => ({ ...current, disabledToolIds: stored.disabledToolIds }));
        } catch {
          setSettings((current) => ({ ...current, disabledToolIds: previousIds }));
        }
      }
      throw cause;
    });
  };

  const handleSetToolEnabled = (
    _tool: AgentOSConnectionSnapshot['tools'][number],
    _enabled: boolean,
    disabledToolIds: string[],
  ) => {
    return persistDisabledToolIds(disabledToolIds);
  };

  const handleSaveSettings = async (next: HarnessSettings) => {
    const normalized = normalizeSettings(next);
    const previousDisabledIds = [...new Set(settings.disabledToolIds)].sort();
    const nextDisabledIds = [...new Set(normalized.disabledToolIds)].sort();
    const toolSettingsChanged = previousDisabledIds.length !== nextDisabledIds.length ||
      previousDisabledIds.some((toolId, index) => toolId !== nextDisabledIds[index]);
    if (toolSettingsChanged) {
      await persistDisabledToolIds(normalized.disabledToolIds);
    }
    if (cloudAgentOSGateway && cloudAppearanceState === 'ready') {
      const {language, theme} = normalized.appearance;
      const patch = {
        ...(language !== globalSettings.appearance.language ? {language} : {}),
        ...(theme !== globalSettings.appearance.theme ? {theme} : {}),
      };
      if (Object.keys(patch).length) {
        normalized.appearance = await cloudAppearanceSettings(harnessToken, patch);
      }
    }
    if (cloudAgentOSGateway && cloudRuntimeState === 'ready') {
      const {approvalMode, decisionModelId, systemOneToolSelectionEnabled, visionMode, visionModelId} = normalized;
      const patch = {
        ...(approvalMode !== globalSettings.approvalMode ? {approvalMode} : {}),
        ...(decisionModelId !== globalSettings.decisionModelId ? {decisionModelId} : {}),
        ...(visionMode !== globalSettings.visionMode || visionModelId !== globalSettings.visionModelId
          ? {visionMode, visionModelId} : {}),
        ...(systemOneToolSelectionEnabled !== globalSettings.systemOneToolSelectionEnabled
          ? {systemOneToolSelectionEnabled} : {}),
      };
      if (Object.keys(patch).length) {
        Object.assign(normalized, await cloudRuntimePreferences(harnessToken, patch));
      }
    }
    setSettings(normalized);
    if (activeThread && normalized.activeLlmId !== settings.activeLlmId) {
      setThreadModelIds(current => ({...current, [activeThread.id]: normalized.activeLlmId}));
    }
    setIsSettingsOpen(false);
    void checkHealth(agentos.getBearerToken() || normalized.bearerToken)
      .then(() => setIsConnected(true))
      .catch(() => setIsConnected(false));
  };

  const handleSwitchHarnessEngine = (next: HarnessEngineId) => {
    if (next === harnessEngine || isSwitchingHarnessEngine) return;
    setPendingEngineSwitch(next);
  };

  const confirmHarnessEngineSwitch = async () => {
    const next = pendingEngineSwitch;
    if (!next) return;
    setPendingEngineSwitch(null);
    if (next === harnessEngine || isSwitchingHarnessEngine) return;
    const currentLabel = harnessEngineLabel(harnessEngine, locale);
    const nextLabel = harnessEngineLabel(next, locale);

    setIsSwitchingHarnessEngine(true);
    showRuntimeToast(ui.engineStarting(nextLabel), 'info');
    try {
      const outcome = await switchHarnessEngine(next, harnessToken);
      if (outcome.status !== 'switched' && outcome.status !== 'unchanged') {
        const detail = outcome.message?.trim();
        showRuntimeToast(
          `${ui.engineStartFailed(nextLabel, currentLabel)}${detail ? ` ${detail}` : ''}`,
          'error',
        );
        return;
      }

      const active = outcome.activeEngine || outcome.engine;
      if (isHarnessEngineId(active)) setHarnessEngine(active);
      streamController.current?.abort();
      if (isBusy) {
        setRunStatus('cancelled');
        setApproval(null);
        setError(null);
      }
      setIsConnected(true);
      showRuntimeToast(ui.engineSwitched(nextLabel), 'success');
    } catch (cause) {
      const detail = cause instanceof Error ? cause.message.trim() : '';
      showRuntimeToast(
        `${ui.engineStartFailed(nextLabel, currentLabel)}${detail ? ` ${detail}` : ''}`,
        'error',
      );
    } finally {
      setIsSwitchingHarnessEngine(false);
    }
  };

  const lastUserMessage = [...confirmedMessages].reverse().find((message) => message.role === 'user');
  const handleResume = () => {
    if (!restartWithSelectedModel) {
      void controlRun('resume_run');
      return;
    }
    const previous = [...confirmedMessages].reverse().find((message) => message.role === 'user' &&
      (message.runId === runId || message.id === displayedRun?.promptMessageId));
    if (!previous) {
      showRuntimeToast(locale === 'zh' ? '找不到上一条消息，请输入一条新消息。' : 'The previous message could not be found. Enter a new message.', 'info');
      return;
    }
    const images = previous.images || [];
    void restartPausedRun(images, (thread) => void startTurn(previous.content, true, images, thread), true);
  };
  const handleRetry = () => {
    if (!lastUserMessage || isBusy || runStatus !== 'failed') return;
    if (!window.confirm(locale === 'zh' ? '重新执行会创建新一轮任务；此前已经完成的文件或外部操作不会自动撤销，可能重复执行。是否继续？' : 'Retry starts a new turn. Earlier effects are not undone and may be repeated. Continue?')) return;
    void startTurn(lastUserMessage.content, false, lastUserMessage.images || []);
  };

  const resultError = result?.error
    ? runFailureReason(result.error.message, locale, result.error.code)
    : null;
  const visibleError = error || (runStatus === 'failed' ? friendlyRunError(resultError, locale) : null);
  const currentFailureOutcome = messages.find(
    (message) => message.outcome?.runId === runId,
  );
  const currentExecutionFailed = currentExecution?.status === 'failed';

  useEffect(() => {
    if (!result || !assistantDraft || !activeThread || runStatus !== 'completed') return;
    const last = activeThread.messages[activeThread.messages.length - 1];
    if (last?.role === 'assistant' && last.content === assistantDraft) return;
    updateActiveThread((thread) => ({
      ...thread,
      messages: [
        ...thread.messages,
        {
          id: `${runId || id('run')}-assistant-final`,
          role: 'assistant',
          content: assistantDraft,
          createdAt: new Date().toISOString(),
        },
      ],
    }));
  }, [activeThread, assistantDraft, result, runId, runStatus]);

  const dispatchingDraftsRef = useRef(new Set<string>());
  const [draftDispatchRevision, setDraftDispatchRevision] = useState(0);
  const dispatchDraft = async (thread: ThreadRecord, draft: QueuedDraft) => {
    if (draft.manualSteerTargetRunId) {
      if (activeThreadIdRef.current === thread.id) await handleSteerDraft(draft.id, draft);
      return;
    }
    if (draft.automaticSteerTargetRunId && draft.commandId) {
      if (activeThreadIdRef.current === thread.id) await handleSteerDraft(draft.id, draft,
        {targetRunId: draft.automaticSteerTargetRunId, decision: draft.dispatchDecision, reconcile: true});
      return;
    }
    if (dispatchingDraftsRef.current.has(thread.id) || threadSubmissionsInFlightRef.current.has(thread.id)) return;
    dispatchingDraftsRef.current.add(thread.id);
    const prepared = { ...draft, commandId: draft.commandId || crypto.randomUUID(), deliveryError: undefined };
    updateComposerDraftForThread(thread.id, (snapshot) => ({ ...snapshot,
      queuedDrafts: snapshot.queuedDrafts.map((item) => item.id === draft.id ? prepared : item),
    }));
    try {
      await startTurn(prepared.content, true, prepared.images || [], thread, prepared);
    } catch (cause) {
      updateComposerDraftForThread(thread.id, (snapshot) => ({...snapshot,
        queuedDrafts: snapshot.queuedDrafts.map((item) => item.id === draft.id
          ? {...item, deliveryError: String(cause)} : item)}));
    } finally {
      dispatchingDraftsRef.current.delete(thread.id);
      setDraftDispatchRevision((revision) => revision + 1);
    }
  };
  useEffect(() => {
    if (!composerDraftStorageReady || isSwitchingHarnessEngine || permissionUpdateRef.current || isSteeringDraft) return;
    for (const thread of threads) {
      const draft = composerDraftsByThread[thread.id]?.queuedDrafts[0];
      if (!draft || draft.manualSteerTargetRunId || draft.automaticSteerTargetRunId || automaticSteeringRef.current.has(draft.id) || composerDraftsByThread[thread.id]?.editingDraft || thread.activeRunId || thread.hasPausedRun ||
          (thread.id === activeThread?.id && (isEditingSentMessage || runControlRef.current))) continue;
      const runs = executionRunsByThread[thread.id] || [];
      const latest = runs[runs.length - 1];
      const summaries = thread.runSummaries || [];
      const status = latest?.status || (summaries.length ? runStatusFromSummary(summaries[summaries.length - 1].status) : 'idle');
      const threadSettings = settingsForThread(thread);
      const profile = activeLlm(threadSettings);
      const model = engineModels.find(item => matchesAgentOSModel(profile, item.id));
      const usable = isSelectedLlm(profile) && (profile.source !== 'agentos' || Boolean(model));
      if (queueBlockReason(status, Boolean(draft.images?.length), Boolean(model && supportsImageInput(model)), usable, draft.deliveryError)) continue;
      void dispatchDraft(thread, draft);
    }
  }, [threads, composerDraftsByThread, executionRunsByThread, composerDraftStorageReady, isEditingSentMessage, isSwitchingHarnessEngine, activeLlmOption, hasUsableLlm, draftDispatchRevision, permissionPending, isSteeringDraft, pendingRunControl]);

  return (
    <div className={`noise app-shell flex h-dvh max-h-dvh min-h-0 overflow-hidden bg-[#0b0c0f] text-slate-100 ${isSidebarSurface ? 'app-shell--sidebar' : ''}`}>
      {runtimeToast && (
        <div
          className={`app-toast app-toast--${runtimeToast.tone}`}
          role={runtimeToast.tone === 'error' ? 'alert' : 'status'}
          aria-live="polite"
        >
          {runtimeToast.tone === 'error' ? <AlertCircle size={15} aria-hidden="true" /> : runtimeToast.tone === 'success' ? <Check size={15} aria-hidden="true" /> : <RefreshCw size={15} className="animate-spin" aria-hidden="true" />}
          <span className="min-w-0 flex-1">{runtimeToast.message}</span>
          <button
            type="button"
            className="app-toast-dismiss"
            aria-label={ui.close}
            title={ui.close}
            onClick={dismissRuntimeToast}
          >
            <X size={14} aria-hidden="true" />
          </button>
        </div>
      )}
      {pendingEngineSwitch && (
        <WebConfirmDialog
          title={ui.confirmEngineSwitchTitle}
          message={ui.engineRestartConfirm(
            harnessEngineLabel(pendingEngineSwitch, locale),
            harnessEngineLabel(harnessEngine, locale),
          )}
          confirmLabel={ui.confirm}
          cancelLabel={ui.cancel}
          onCancel={() => setPendingEngineSwitch(null)}
          onConfirm={() => void confirmHarnessEngineSwitch()}
        />
      )}
      {workspaceDialog && (
        <WorkspaceManagerDialog
          locale={locale}
          name={workspaceDialog.name}
          folders={workspaceDialog.folderPaths}
          isSaving={isSavingWorkspace}
          onNameChange={(name) => setWorkspaceDialog((current) => current
            ? { ...current, name, nameManuallyEdited: Boolean(name.trim()) }
            : current)}
          onAddFolder={() => void handleAddWorkspaceFolder()}
          onRemoveFolder={(folderPath) => setWorkspaceDialog((current) => {
            if (!current) return current;
            const folderPaths = current.folderPaths.filter((item) => item !== folderPath);
            return {
              ...current,
              folderPaths,
              name: !current.nameManuallyEdited || !current.name.trim()
                ? (folderPaths[0] ? workspaceFolderName(folderPaths[0]) : '')
                : current.name,
            };
          })}
          onCancel={() => {
            if (!isSavingWorkspace) setWorkspaceDialog(null);
          }}
          onSave={() => void handleSaveWorkspace(workspaceDialog.name, workspaceDialog.folderPaths)}
        />
      )}
      {threadDialog?.kind === 'rename' && (
        <ThreadRenameDialog
          locale={locale}
          initialTitle={threadDialog.title}
          onCancel={() => setThreadDialog(null)}
          onConfirm={(title) => void handleRenameThread(threadDialog.threadId, title)}
        />
      )}
      {threadDialog?.kind === 'branch' && (
        <ThreadRenameDialog
          locale={locale}
          initialTitle={threadDialog.title}
          dialogTitle={ui.branchDialogTitle}
          inputPlaceholder={ui.branchNamePlaceholder}
          isSubmitting={Boolean(branchingMessageId)}
          onCancel={() => {
            if (!branchingMessageId) setThreadDialog(null);
          }}
          onConfirm={(title) => void handleConfirmBranch(title)}
        />
      )}
      {threadDialog?.kind === 'delete' && (
        <WebConfirmDialog
          title={ui.deleteSessionTitle}
          message={ui.deleteSessionConfirm(threadDialog.title)}
          confirmLabel={ui.deleteSession}
          cancelLabel={ui.cancel}
          tone="danger"
          onCancel={() => setThreadDialog(null)}
          onConfirm={() => void handleDeleteThread(threadDialog.threadId)}
        />
      )}
      <Sidebar
        threads={threads}
        unreadThreadIds={unreadThreadIds}
        activeThreadId={activeThread?.id || ''}
        workspaces={workspaces}
        locale={locale}
        connection={agentos}
        onReconnect={agentos.reconnect}
        onOpenSettings={() => setIsSettingsOpen(true)}
        onMoveThread={(thread, workspaceId) => {
          const operation = handleMoveThread(thread, workspaceId);
          workspaceMovesInFlightRef.current.set(thread.id, operation);
          void operation.finally(() => {
            if (workspaceMovesInFlightRef.current.get(thread.id) === operation) {
              workspaceMovesInFlightRef.current.delete(thread.id);
            }
          });
        }}
        onAddWorkspace={handleAddWorkspace}
        onManageWorkspace={handleManageWorkspace}
        onOpenWorkspaceFolder={handleOpenWorkspaceFolder}
        onRemoveWorkspace={handleRemoveWorkspace}
        isRemoteWorkspaceMode={isRemoteWorkspaceMode}
        harnessEngine={harnessEngine}
        isSwitchingHarnessEngine={isSwitchingHarnessEngine}
        engineOptions={cloudAgentOSGateway ? cloudEngines : undefined}
        engineReadOnly={Boolean(cloudAgentOSGateway && (!activeThread || isBusy || runStatus === 'paused'))}
        onSelectHarnessEngine={(engine) => {
          if (!cloudAgentOSGateway) {
            handleSwitchHarnessEngine(engine);
            return;
          }
          if (!activeThread || engine === harnessEngine) return;
          const threadId = activeThread.id;
          const select = (next: HarnessEngineId) => setThreads((current) =>
            current.map((thread) => thread.id === threadId ? { ...thread, harnessEngine: next } : thread));
          if (!serverChatIdsRef.current.has(threadId)) {
            select(engine);
            return;
          }
          setIsSwitchingHarnessEngine(true);
          void switchCloudThreadEngine(threadId, engine, harnessToken)
            .then(({ harnessEngine: next }) => select(next))
            .catch((cause: unknown) => showRuntimeToast(
              cause instanceof Error ? cause.message : String(cause),
              'error',
            ))
            .finally(() => setIsSwitchingHarnessEngine(false));
        }}
        isOpen={isMobileSidebarOpen}
        onClose={() => setIsMobileSidebarOpen(false)}
        onNew={handleNewThread}
        onSelect={handleSelectThread}
        onCopySessionId={handleCopySessionId}
        onRenameThread={(thread) => setThreadDialog({
          kind: 'rename',
          threadId: thread.id,
          title: thread.title,
        })}
        onDeleteThread={(thread) => {
          if (threadDeletionsInFlightRef.current.has(thread.id)) return;
          setThreadDialog({ kind: 'delete', threadId: thread.id, title: thread.title });
        }}
        onRevokeAuthorizations={(thread) => {
          void sendCommand(thread.id, harnessToken, {type: 'revoke_authorization_grants', expectedRevision: thread.revision})
            .then(receipt => { requireAcceptedReceipt(receipt); if (typeof receipt.revision === 'number') setThreads(current => current.map(item => item.id === thread.id ? {...item, revision: receipt.revision} : item)); showRuntimeToast(locale === 'zh' ? '已撤销此会话记住的授权' : 'Remembered approvals revoked', 'success'); })
            .catch(cause => showRuntimeToast(noteRemoteFailure(cause), 'error'));
        }}
        width={sidebarWidth}
      />
      <LayoutSplitter
        kind="sidebar"
        isDragging={draggingSplitter === 'sidebar'}
        ariaLabel={ui.resizeSidebar}
        onPointerDown={startSplitterDrag('sidebar')}
      />

      <main className="app-main flex min-h-0 min-w-0 flex-1 flex-col">
        <header className={`app-header flex h-[4.5rem] shrink-0 items-center justify-between border-b border-white/[0.07] px-4 sm:px-7 ${isSidebarSurface ? 'app-header--sidebar' : ''}${desktopPanelsEnabled ? ' desktop-workspace-header' : ''}`}>
          <div className="flex min-w-0 items-center gap-3">
            <button
              className="rounded-lg p-2 text-slate-400 hover:bg-white/[0.06] hover:text-slate-100 lg:hidden"
              onClick={() => setIsMobileSidebarOpen(true)}
              aria-label={ui.openSidebar}
            >
              <Menu size={18} />
            </button>
            <div className="min-w-0">
              <div className="flex items-center text-sm font-semibold text-slate-100">
                <span className="app-header-title truncate">
                  {isRestoringSidebarSession
                    ? ui.restoringSession
                    : activeThread?.title || 'Harness 聊天'}
                </span>
              </div>
            </div>
          </div>
          <div className="flex items-center gap-1.5">
            {desktopPanelsEnabled && <>
              <button type="button" className="desktop-icon" aria-pressed={desktopPanels.terminalVisible} aria-label={locale === 'zh' ? '终端' : 'Terminal'} title={locale === 'zh' ? '终端' : 'Terminal'} onClick={desktopPanels.toggleTerminal}><Terminal size={17} /></button>
              <button type="button" className="desktop-icon" aria-pressed={desktopPanels.filesVisible} aria-label={locale === 'zh' ? '文件管理器' : 'File Manager'} title={locale === 'zh' ? '文件管理器' : 'File Manager'} onClick={desktopPanels.toggleFiles}>{desktopPanels.filesVisible ? <FolderOpen size={17} /> : <Folder size={17} />}</button>
            </>}
            {isSidebarSurface && (
              <>
                <button
                  className="rounded-lg p-2 text-slate-400 transition hover:bg-white/[0.06] hover:text-slate-100"
                  onClick={() => handleNewThread()}
                  aria-label={ui.newThread}
                  title={ui.newThread}
                >
                  <Plus size={17} />
                </button>
                <button
                  className="rounded-lg p-2 text-slate-400 transition hover:bg-white/[0.06] hover:text-slate-100"
                  onClick={() => postHarnessHostMessage({
                    type: 'shell:open-app',
                    appKey: 'harness',
                    ...(activeThread?.id ? { sessionId: activeThread.id } : {}),
                  })}
                  aria-label={ui.openHarness}
                  title={ui.openHarness}
                >
                  <ExternalLink size={16} />
                </button>
                <button
                  className="rounded-lg p-2 text-slate-400 transition hover:bg-white/[0.06] hover:text-slate-100"
                  onClick={() => postHarnessHostMessage({ type: 'shell:sidebar-close' })}
                  aria-label={ui.close}
                  title={ui.close}
                >
                  <X size={17} />
                </button>
              </>
            )}
          </div>
        </header>

        <div className={`app-content flex min-h-0 min-w-0 flex-1 overflow-hidden${desktopPanelsEnabled ? ' desktop-workspace-content' : ''}`}>
          <section className="conversation-pane relative flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden">
            {isConnected === false && (
              <div
                className="runtime-toast pointer-events-none absolute left-1/2 top-4 z-20 flex -translate-x-1/2 items-center gap-2 rounded-xl border border-rose-300/20 bg-rose-400/[0.1] px-3 py-2 text-xs font-medium text-rose-100 shadow-lg shadow-black/20"
                role="alert"
              >
                <AlertCircle size={14} />
                {ui.runtimeOffline}
              </div>
            )}
            <div ref={messageScrollRef} onScroll={handleMessageScroll}
              onWheel={releaseSteerScrollAnchor}
              onTouchMove={releaseSteerScrollAnchor}
              onPointerDown={(event) => {
                if (event.target === event.currentTarget) releaseSteerScrollAnchor();
              }}
              onKeyDown={(event) => {
                if (['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' '].includes(event.key)) {
                  releaseSteerScrollAnchor();
                }
              }}
              className="message-scroll min-h-0 flex-1 overflow-y-auto overscroll-contain px-4 py-8 sm:px-8 lg:px-14">
              <div className="mx-auto flex min-h-full w-full max-w-3xl flex-col">
                {isRestoringSidebarSession ? (
                  <div
                    className="flex flex-1 items-center justify-center gap-2 text-xs text-slate-500"
                    role="status"
                    aria-live="polite"
                  >
                    <RefreshCw size={14} className="animate-spin" aria-hidden="true" />
                    <span>{ui.restoringSession}</span>
                  </div>
                ) : messages.length === 0 && !executionRuns.length ? (
                  <Welcome
                    model={modelLabel}
                    locale={locale}
                    onPrompt={(prompt) => updateComposerDraftForThread(composerThreadId, (draft) => ({ ...draft, input: prompt }))}
                  />
                ) : (
                  <div className="space-y-5">
                    {messages.map((message) => {
                      const isRunAnswer = message.role === 'assistant' && executionRuns.some((run) =>
                        Boolean(run.runId) && (
                          message.runId === run.runId ||
                          message.outcome?.runId === run.runId ||
                          message.id.startsWith(`${run.runId}-assistant`)
                        ),
                      );
                      if (isRunAnswer) return null;
                      const linkedRuns = message.role === 'user' && !message.steerDelivery
                        ? executionRuns.map((run) => timelineForMessage(message, run, confirmedMessages, clockNow))
                            .filter((run): run is RunTimeline => Boolean(run))
                        : [];
                      const latestLinkedRun = linkedRuns[linkedRuns.length - 1];
                      return (
                        <Fragment key={message.id}>
                          <div className="conversation-turn" ref={(element) => {
                            if (element) messageElementsRef.current.set(message.id, element);
                            else messageElementsRef.current.delete(message.id);
                          }}>
                            <MessageBubble
                              message={message}
                              locale={locale}
                              onCopy={() => void handleCopyMessage(message)}
                              onBranch={message.role === 'assistant' && message.turnId
                                ? () => void handleBranchTurn(message.turnId!, message.id)
                                : undefined}
                              isBranching={branchingMessageId === message.id}
                              isEditing={editingMessage?.id === message.id}
                              editValue={editingMessage?.id === message.id ? editingMessage.value : undefined}
                              isSavingEdit={editingMessage?.id === message.id && editingMessage.saving}
                              onEditValueChange={(value) => setEditingMessage((current) =>
                                current?.id === message.id ? { ...current, value } : current)}
                              onSaveEdit={() => void handleSaveEditedMessage(message)}
                              onCancelEdit={handleCancelEditMessage}
                              onEdit={canEditMessage(message)
                                ? () => handleEditMessage(message)
                                : undefined}
                              onOpenTrace={message.role === 'user' && (latestLinkedRun?.runId || message.runId)
                                ? () => handleOpenEventLog(message, latestLinkedRun)
                                : undefined}
                            />
                            {linkedRuns.map((run) => (
                              <RunExecutionView
                                key={run.id}
                                run={run}
                                locale={locale}
                                settings={settings}
                                models={agentos.models}
                                now={clockNow}
                                onRetry={!run.historyMessageId && run.id === currentExecutionId ? handleRetry : undefined}
                                onStop={!run.historyMessageId && run.id === currentExecutionId ? () => void controlRun('stop_turn') : undefined}
                                onCopyAnswer={() => void handleCopyAssistantAnswer(run.answer)}
                                onBranchAnswer={run.turnId || run.summary?.turnId
                                  ? () => void handleBranchTurn(run.turnId || run.summary!.turnId!, run.id)
                                  : undefined}
                                isBranching={branchingMessageId === run.id}
                                onToggleTimeline={() => toggleExecutionTimeline(run)}
                                onToggleItem={(itemId) => toggleExecutionTimelineItem(run, itemId)}
                                onToggleActivityGroup={() => { messageFollowRef.current = false; }}
                                onDesktopAction={desktopPanelsEnabled ? (action) => { void desktopPanels.present(action); } : undefined}
                              />
                            ))}
                          </div>
                        </Fragment>
                      );
                    })}
                    {visibleError && !currentExecutionFailed && (
                      <div className="system-row flex items-start gap-3">
                        <Avatar kind="system" />
                        <div className="error-bubble max-w-xl rounded-2xl rounded-tl-md border border-rose-300/20 bg-rose-400/[0.07] px-4 py-3 text-sm text-rose-100" role="alert">
                          {!currentFailureOutcome && (
                            <>
                              <div className="mb-1 flex items-center gap-2 font-semibold"><AlertCircle size={15} /> {ui.runFailedTitle}</div>
                              <p className="leading-6 text-rose-100/75">{visibleError}</p>
                            </>
                          )}
                          {currentFailureOutcome && <p className="leading-6 text-rose-100/75">{ui.runFailedDefault}</p>}
                          <div className="mt-3 flex flex-wrap gap-2">
                            {runStatus === 'failed' && lastUserMessage && (
                              <button type="button" className="button-primary flex items-center gap-1.5" onClick={handleRetry}>
                                <RefreshCw size={13} />
                                {ui.retry}
                              </button>
                            )}
                          </div>
                        </div>
                      </div>
                    )}
                  </div>
                )}
                <div ref={bottomRef} />
              </div>
            </div>

            {editingDraft && <div className="chat-queue-status mx-auto max-w-3xl" role="status">
              <span>{locale === 'zh' ? '正在编辑待发送草稿；保存会放回原位置。' : 'Editing a draft; saving returns it to its original position.'}</span>
              <button type="button" onClick={() => updateComposerDraftForThread(composerThreadId, (current) => {
                const edit = current.editingDraft;
                if (!edit) return current;
                const queue = [...current.queuedDrafts];
                if (edit.originalDraft && !queue.some((item) => item.id === edit.id)) queue.splice(Math.min(edit.index, queue.length), 0, edit.originalDraft);
                return {...current, input: edit.previousInput || '', images: edit.previousImages || [], queuedDrafts: queue, editingDraft: null};
              })}>{locale === 'zh' ? '取消编辑' : 'Cancel editing'}</button>
            </div>}
            {humanInput && <HumanInputCard key={`${humanInput.runId}:${humanInput.stepId}`} request={humanInput} locale={locale} now={clockNow} onSubmit={resolveHumanInput} />}
            {approval && (
              <ApprovalCard key={`${approval.threadId}:${approval.runId}:${approval.callId}:${approval.bindingHash || ""}`} approval={approval} locale={locale} onResolve={resolveApproval} submitting={approvalSubmitting} error={approvalError} now={clockNow} onRefresh={() => { if (activeThread) void readThread(activeThread.id, harnessToken).then((snapshot) => { if (snapshot) setThreads((current) => current.map((thread) => thread.id === snapshot.threadId ? mergeThreadSnapshot(thread, snapshot) : thread)); }).catch((cause) => setApprovalError(noteRemoteFailure(cause))); }} />
            )}

            {!isRestoringSidebarSession && composerDraftStorageReady && <Composer
              skillToken={harnessToken}
              threadId={composerThreadId}
              commandHistory={commandHistory}
              value={input}
              onChange={(value) => updateComposerDraftForThread(composerThreadId, (draft) => ({ ...draft, input: value }))}
              onSend={handleSend}
              images={selectedImages}
              canAttachImages={activeLlmOption?.supportsImageInput === true}
              onAddImages={handleAddImages}
              onRemoveImage={(imageId) => updateComposerDraftForThread(composerThreadId, (draft) => ({
                ...draft,
                images: draft.images.filter((image) => image.id !== imageId),
              }))}
              onStop={() => void controlRun('stop_turn')}
              onPause={() => void controlRun('pause_run')}
              onResume={handleResume}
              restartWithSelectedModel={restartWithSelectedModel}
              pendingControl={pendingRunControl}
              isControlPending={permissionPending || isSteeringDraft || pendingRunControl !== null || ((isBusy || runStatus === 'paused') && !runId)}
              isInputPending={pendingImageReads > 0}
              runStatus={runStatus}
              canSend={canSend && !isEditingSentMessage}
              canUseSelectedLlm={hasUsableLlm}
              modelLabel={modelLabel}
              llmOptionGroups={llmOptionGroups}
              activeLlmOption={activeLlmOption}
              activeLlmId={settings.activeLlmId}
              isRefreshingModels={isRefreshingModels || agentos.modelsStatus === 'loading'}
              onOpenLlmMenu={refreshComposerModels}
              onSelectLlm={handleSelectComposerModel}
              showPermissionSelector={!cloudAgentOSGateway && harnessEngine === 'agentos'}
              permissionMode={activePermissionMode}
              reviewAvailable={decisionModelSelected}
              onSelectPermissionMode={handlePermissionModeChange}
              permissionPending={permissionPending}
              ui={ui}
              queuedDrafts={queuedDrafts.filter(draft => draft.commandId === undefined || draft.commandId !== pendingSteerId)}
              onSendNext={() => {
                if (!activeThread || !queuedDrafts[0] || !hasUsableLlm) return;
                if (queuedDrafts[0].images?.length && activeLlmOption?.supportsImageInput !== true) {
                  showRuntimeToast(ui.modelDoesNotSupportImages, 'error'); return;
                }
                void dispatchDraft(activeThread, queuedDrafts[0]);
              }}
              queueDeliveryPending={isSteeringDraft || Boolean(activeThread && dispatchingDraftsRef.current.has(activeThread.id))}
              decidingDrafts={automaticSteeringRef.current}
              onSteerDraft={handleSteerDraft}
              onReorderDrafts={handleReorderDrafts}
              onRemoveDraft={(draftId) => updateComposerDraftForThread(composerThreadId, (draft) => ({
                ...draft,
                queuedDrafts: draft.queuedDrafts.filter((item) => item.id !== draftId),
              }))}
              onEditDraft={handleEditDraft}
            />}
          </section>

          {desktopPanelsEnabled && desktopPanels.filesVisible && <LayoutSplitter
            kind="trace"
            isDragging={draggingSplitter === 'trace'}
            ariaLabel={locale === 'zh' ? '调整文件栏宽度' : 'Resize File Manager'}
            onPointerDown={startSplitterDrag('trace')}
          />}
          {desktopPanelsEnabled && <DesktopFileBrowser
            locale={locale}
            scope={desktopPanels.scope}
            roots={desktopPanels.roots}
            visible={desktopPanels.filesVisible}
            width={traceWidth}
            presentation={desktopPanels.presentation}
            onClose={desktopPanels.hideFiles}
          />}

          {traceSelection && traceSelection.threadId === activeThreadId && (
            <>
              <LayoutSplitter
                kind="trace"
                isDragging={draggingSplitter === 'trace'}
                ariaLabel={ui.resizeTrace}
                onPointerDown={startSplitterDrag('trace')}
              />
              <TracePanel
                selection={traceSelection}
                events={traceEvents}
                runStatus={traceStatus}
                isLoading={traceLoading}
                error={traceError}
                locale={locale}
                expandedEvents={expandedEvents}
                width={traceWidth}
                onToggleEvent={(eventId) => setExpandedEvents((current) => ({ ...current, [eventId]: !current[eventId] }))}
                onClose={handleCloseEventLog}
                onRetry={() => setTraceLoadAttempt((attempt) => attempt + 1)}
                onStop={() => void controlRun('stop_turn')}
                canStop={traceSelection.runId === runId && ['running', 'queued', 'waitingForApproval', 'paused'].includes(traceStatus)}
              />
            </>
          )}
        </div>
        {desktopPanelsEnabled && (desktopPanels.terminalVisible || desktopPanels.sessions.length > 0) && <Suspense fallback={null}>
          <DesktopTerminalPanel locale={locale} sessions={desktopPanels.sessions} activeId={desktopPanels.activeId}
            visible={desktopPanels.terminalVisible} height={desktopPanels.height} canAdd={desktopPanels.roots.length > 0}
            onAdd={desktopPanels.addTerminal} onChange={desktopPanels.setActiveId} onClose={desktopPanels.closeTerminal}
            onHide={desktopPanels.hideTerminal} onClearDraft={desktopPanels.clearDraft} onResize={desktopPanels.resize} />
        </Suspense>}
      </main>

      {isSettingsOpen && (
        <SettingsModal
          cloudAppearanceState={cloudAppearanceState}
          cloudToolSettingsState={cloudToolSettingsState}
          cloudRuntimeState={cloudRuntimeState}
          harnessToken={harnessToken}
          settings={settings}
          hostLocale={hostLocale}
          agentos={agentos}
          harnessEngine={harnessEngine}
          onReconnect={agentos.reconnect}
          onRefreshCatalog={agentos.refreshToolCatalog}

          onRefreshModels={refreshComposerModels}
          isRefreshingModels={isRefreshingModels || agentos.modelsStatus === 'loading'}
          onClose={() => setIsSettingsOpen(false)}
          onSetToolEnabled={handleSetToolEnabled}
          onSave={handleSaveSettings}
        />
      )}
    </div>
  );
}

function Sidebar({
  threads,
  unreadThreadIds,
  activeThreadId,
  workspaces,
  locale,
  connection,
  onReconnect,
  onOpenSettings,
  onMoveThread,
  onAddWorkspace,
  onManageWorkspace,
  onOpenWorkspaceFolder,
  onRemoveWorkspace,
  isRemoteWorkspaceMode,
  harnessEngine,
  isSwitchingHarnessEngine,
  engineOptions,
  engineReadOnly,
  onSelectHarnessEngine,
  isOpen,
  onClose,
  onNew,
  onSelect,
  onCopySessionId,
  onRenameThread,
  onDeleteThread,
  onRevokeAuthorizations,
  width,
}: {
  threads: ThreadRecord[];
  unreadThreadIds: ReadonlySet<string>;
  activeThreadId: string;
  workspaces: HarnessWorkspace[];
  locale: UiLocale;
  connection: AgentOSConnectionSnapshot;
  onReconnect: () => void | Promise<void>;
  onOpenSettings: () => void;
  onMoveThread: (thread: ThreadRecord, workspaceId: string | null) => void;
  onAddWorkspace: () => void | Promise<void>;
  onManageWorkspace: (workspace: HarnessWorkspace) => void;
  onOpenWorkspaceFolder: (folderPath: string) => void | Promise<void>;
  onRemoveWorkspace: (workspace: HarnessWorkspace) => void | Promise<void>;
  isRemoteWorkspaceMode: boolean;
  harnessEngine: HarnessEngineId;
  isSwitchingHarnessEngine: boolean;
  engineOptions?: readonly HarnessEngineId[];
  engineReadOnly: boolean;
  onSelectHarnessEngine: (engine: HarnessEngineId) => void;
  isOpen: boolean;
  onClose: () => void;
  onNew: (workspaceId?: string | null) => void;
  onSelect: (id: string) => void;
  onCopySessionId: (id: string) => void | Promise<void>;
  onRenameThread: (thread: ThreadRecord) => void;
  onDeleteThread: (thread: ThreadRecord) => void;
  onRevokeAuthorizations: (thread: ThreadRecord) => void;
  width: number;
}) {
  const ui = uiCopy[locale];
  const [workspaceSectionOpen, setWorkspaceSectionOpen] = useState(
    () => localStorage.getItem(SIDEBAR_WORKSPACES_COLLAPSED_KEY) !== 'true',
  );
  const [chatsSectionOpen, setChatsSectionOpen] = useState(
    () => localStorage.getItem(SIDEBAR_CHATS_COLLAPSED_KEY) !== 'true',
  );
  const [collapsedWorkspaceIds, setCollapsedWorkspaceIds] = useState<string[]>(() => {
    try {
      return JSON.parse(localStorage.getItem('agentos-harness-collapsed-workspaces') || '[]') as string[];
    } catch {
      return [];
    }
  });
  const [openMenuId, setOpenMenuId] = useState<string | null>(null);
  const [workspaceMenuPosition, setWorkspaceMenuPosition] = useState({ left: 0, top: 0 });
  const [expandedWorkspaceChatIds, setExpandedWorkspaceChatIds] = useState<string[]>([]);
  const sidebarRootRef = useRef<HTMLElement | null>(null);
  const [sidebarOrder, setSidebarOrder] = useState(() => parseSidebarOrder(localStorage.getItem(SIDEBAR_ORDER_KEY)));
  const openMenuRef = useRef<HTMLDivElement | null>(null);
  const workspaceMenuPanelRef = useRef<HTMLDivElement | null>(null);
  const activeWorkspaces = applySidebarOrder(
    workspaces.filter((workspace) => !workspace.archivedAt), sidebarOrder.workspaces, (workspace) => workspace.workspaceId,
  );
  const openWorkspaceMenu = activeWorkspaces.find((workspace) => openMenuId === `workspace:${workspace.workspaceId}`);
  const activeWorkspaceIds = new Set(activeWorkspaces.map((workspace) => workspace.workspaceId));
  const displayWorkspaceId = (thread: ThreadRecord) => thread.workspaceId && activeWorkspaceIds.has(thread.workspaceId) ? thread.workspaceId : null;
  const orderedThreads = (workspaceId: string | null) => threads
    .filter((thread) => displayWorkspaceId(thread) === workspaceId)
    .sort(compareChatRecency);
  const chats = orderedThreads(null);

  useEffect(() => {
    localStorage.setItem(SIDEBAR_ORDER_KEY, JSON.stringify(sidebarOrder));
  }, [sidebarOrder]);

  useEffect(() => {
    localStorage.setItem(SIDEBAR_WORKSPACES_COLLAPSED_KEY, String(!workspaceSectionOpen));
  }, [workspaceSectionOpen]);
  useEffect(() => {
    localStorage.setItem(SIDEBAR_CHATS_COLLAPSED_KEY, String(!chatsSectionOpen));
  }, [chatsSectionOpen]);
  useEffect(() => {
    localStorage.setItem('agentos-harness-collapsed-workspaces', JSON.stringify(collapsedWorkspaceIds));
  }, [collapsedWorkspaceIds]);
  useEffect(() => {
    if (!openMenuId) return;
    const closeOnOutsidePointer = (event: PointerEvent) => {
      const target = event.target;
      if (target instanceof Node && (
        openMenuRef.current?.contains(target) || workspaceMenuPanelRef.current?.contains(target)
      )) return;
      setOpenMenuId(null);
    };
    const closeOnEscape = (event: KeyboardEvent) => {
      if (event.key === 'Escape') setOpenMenuId(null);
    };
    document.addEventListener('pointerdown', closeOnOutsidePointer);
    document.addEventListener('keydown', closeOnEscape);
    return () => {
      document.removeEventListener('pointerdown', closeOnOutsidePointer);
      document.removeEventListener('keydown', closeOnEscape);
    };
  }, [openMenuId]);

  useLayoutEffect(() => {
    if (!openWorkspaceMenu) return;
    const trigger = openMenuRef.current?.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]');
    const panel = workspaceMenuPanelRef.current;
    if (!trigger || !panel) return;

    const triggerRect = trigger.getBoundingClientRect();
    const panelRect = panel.getBoundingClientRect();
    const margin = 12;
    const left = Math.min(
      Math.max(margin, triggerRect.left),
      window.innerWidth - panelRect.width - margin,
    );
    const below = triggerRect.bottom + 6;
    const top = below + panelRect.height <= window.innerHeight - margin
      ? below
      : triggerRect.top - panelRect.height - 6 >= margin
        ? triggerRect.top - panelRect.height - 6
        : Math.max(margin, window.innerHeight - panelRect.height - margin);
    setWorkspaceMenuPosition((current) => current.left === left && current.top === top
      ? current
      : { left, top });
  }, [openMenuId, openWorkspaceMenu?.workspaceId, openWorkspaceMenu?.folderPaths?.length]);

  const toggleWorkspace = (workspaceId: string) => {
    const isCollapsed = collapsedWorkspaceIds.includes(workspaceId);
    if (isCollapsed) {
      setCollapsedWorkspaceIds((current) => current.filter((item) => item !== workspaceId));
    } else {
      setExpandedWorkspaceChatIds((expanded) => expanded.filter((item) => item !== workspaceId));
      setCollapsedWorkspaceIds((current) => current.includes(workspaceId)
        ? current
        : [...current, workspaceId]);
    }
  };
  const sidebarDrag = useSidebarPointerDrag(sidebarRootRef, (source, target) => {
    if (source.kind === 'workspace' && target.kind === 'workspace') {
      setSidebarOrder((current) => ({ ...current,
        workspaces: insertSidebarEntry(activeWorkspaces.map((item) => item.workspaceId), source.id, target.id, target.after),
      }));
    } else if (source.kind === 'thread' && target.kind !== 'workspace') {
      const thread = threads.find((item) => item.id === source.id);
      if (thread && displayWorkspaceId(thread) !== target.workspaceId) {
        onMoveThread(thread, target.workspaceId);
      }
    }
  });
  const draggedThreadId = sidebarDrag.source?.kind === 'thread' ? sidebarDrag.source.id : null;
  const draggedWorkspaceId = sidebarDrag.source?.kind === 'workspace' ? sidebarDrag.source.id : null;
  const dropTarget = sidebarDrag.target?.kind === 'group' ? sidebarDrag.target.workspaceId ?? 'chats' : null;
  const insertionTarget = sidebarDrag.target?.kind === 'workspace'
    ? { id: `${sidebarDrag.target.kind}:${sidebarDrag.target.id}`, after: sidebarDrag.target.after } : null;
  const insertionClass = (kind: 'thread' | 'workspace', id: string) =>
    insertionTarget?.id === `${kind}:${id}`
      ? `sidebar-insertion-${insertionTarget.after ? 'after' : 'before'}`
      : '';
  const renderThread = (thread: ThreadRecord) => {
    const menuId = `thread:${thread.id}`;
    const isExecuting = Boolean(thread.activeRunId || thread.queuedCommandCount) && !thread.hasPausedRun;
    const hasUnreadResponse = unreadThreadIds.has(thread.id);
    return (
      <div
        key={thread.id}
        data-sidebar-thread-id={thread.id}
        draggable={false}
        onPointerDown={(event) => {
          if (sidebarDrag.start(event, { kind: 'thread', id: thread.id })) setOpenMenuId(null);
        }}
        className={`session-item group relative flex w-full items-start gap-2 rounded-lg px-2.5 py-1 text-left transition ${insertionClass('thread', thread.id)} ${draggedThreadId === thread.id ? 'opacity-45' : ''} ${thread.id === activeThreadId ? 'session-item--active bg-white/[0.08] text-slate-100' : 'text-slate-400 hover:bg-white/[0.045] hover:text-slate-200'}`}
      >
        <button
          type="button"
          className="flex min-w-0 flex-1 items-start text-left focus-visible:outline-none"
          data-sidebar-drag-label
          onClick={() => onSelect(thread.id)}
        >
          <span className="min-w-0 flex-1">
            <span className="block truncate text-xs font-medium">{thread.title}</span>
          </span>
        </button>
        {isExecuting ? (
          <RefreshCw
            size={12}
            className="session-status-icon mt-1 shrink-0 animate-spin"
            role="img"
            aria-label={locale === 'zh' ? '正在执行' : 'Running'}
          />
        ) : hasUnreadResponse ? (
          <span
            className="session-unread-dot mt-1.5 shrink-0"
            role="img"
            aria-label={locale === 'zh' ? '有未读回复' : 'Unread response'}
            title={locale === 'zh' ? '有未读回复' : 'Unread response'}
          />
        ) : null}
        <div
          ref={openMenuId === menuId ? openMenuRef : null}
          className="relative shrink-0"
        >
          <button
            type="button"
            className="flex h-6 w-6 items-center justify-center rounded-md text-slate-500 opacity-0 transition hover:bg-transparent hover:text-[var(--text-secondary)] focus-visible:opacity-100 focus-visible:outline-none group-hover:opacity-100"
            aria-label={ui.more}
            title={ui.more}
            aria-haspopup="menu"
            aria-expanded={openMenuId === menuId}
            onClick={() => setOpenMenuId((current) => current === menuId ? null : menuId)}
          >
            <MoreHorizontal size={14} aria-hidden="true" />
          </button>
          {openMenuId === menuId && (
            <div className="harness-menu composer-draft-menu" role="menu" aria-label={ui.more}>
              <button type="button" role="menuitem" onClick={() => {
                setOpenMenuId(null);
                void onCopySessionId(thread.id);
              }}>
                <Copy size={14} aria-hidden="true" />
                <span>{ui.copySessionId}</span>
              </button>
              {thread.workspaceId && (
                <button type="button" role="menuitem" onClick={() => {
                  setOpenMenuId(null);
                  onMoveThread(thread, null);
                }}>
                  <MessageSquare size={14} aria-hidden="true" />
                  <span>{ui.chats}</span>
                </button>
              )}
              <button type="button" role="menuitem" onClick={() => {
                setOpenMenuId(null);
                onRenameThread(thread);
              }}>
                <Pencil size={14} aria-hidden="true" />
                <span>{ui.renameSession}</span>
              </button>
              {harnessEngine === 'agentos' && <button type="button" role="menuitem" onClick={() => {
                setOpenMenuId(null); onRevokeAuthorizations(thread);
              }}><Shield size={14} aria-hidden="true" /><span>{locale === 'zh' ? '撤销授权' : 'Revoke approvals'}</span></button>}
              <button type="button" role="menuitem" className="composer-draft-menu-danger" onClick={() => {
                setOpenMenuId(null);
                onDeleteThread(thread);
              }}>
                <Trash2 size={14} aria-hidden="true" />
                <span>{ui.deleteSession}</span>
              </button>
            </div>
          )}
        </div>
      </div>
    );
  };

  return (
    <>
      {isOpen && <button className="fixed inset-0 z-30 bg-black/60 lg:hidden" onClick={onClose} aria-label={ui.closeSidebar} />}
      <aside
        ref={sidebarRootRef}
        onClickCapture={sidebarDrag.suppressClick}
        data-sidebar-dragging={sidebarDrag.source ? '' : undefined}
        className={`app-sidebar fixed inset-y-0 left-0 z-40 flex w-[17rem] shrink-0 flex-col border-r border-white/[0.07] bg-[#101115] transition-transform lg:static lg:translate-x-0 ${isOpen ? 'translate-x-0' : '-translate-x-full'}`}
        style={{ width }}
      >
        <div className="flex h-[3.75rem] items-center justify-between px-5">
          <div className="flex items-center gap-2.5">
            <div className="brand-mark flex h-8 w-8 shrink-0 items-center justify-center overflow-hidden rounded-xl bg-[#262626]">
              <img className="h-full w-full object-cover" src={harnessLogoUrl} alt="AgentOS Harness" />
            </div>
            <div>
              <div className="brand-name whitespace-nowrap text-sm font-semibold text-slate-100">AgentOS Harness</div>
            </div>
          </div>
          <button className="rounded-lg p-2 text-slate-500 hover:bg-white/[0.06] hover:text-slate-100 lg:hidden" onClick={onClose} aria-label={ui.close}>
            <X size={17} />
          </button>
        </div>

        <div className="px-3">
          <button className="new-thread-button group flex w-full items-center justify-center gap-2 rounded-xl border border-cyan-200/15 bg-cyan-300/[0.08] px-3 py-2.5 text-sm font-semibold text-cyan-100 transition hover:border-cyan-200/30 hover:bg-cyan-300/[0.14]" onClick={() => onNew()}>
            <Plus size={16} />
            {ui.newThread}
          </button>
        </div>

        <div data-sidebar-scroll className="mt-2 min-h-0 flex-1 overflow-y-auto px-3 pb-3">
          <section className="sidebar-tree-section" hidden={Boolean(cloudAgentOSGateway)}>
            <div className="flex items-center gap-1 rounded-lg px-1">
              <button
                type="button"
                className="flex min-w-0 flex-1 items-center gap-2 rounded-md px-1.5 py-1 text-left"
                aria-expanded={workspaceSectionOpen}
                onClick={() => setWorkspaceSectionOpen((open) => !open)}
              >
                {workspaceSectionOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
                <span className="sidebar-section-label text-[10px] font-semibold uppercase tracking-[0.16em] text-slate-600">{ui.workspace}</span>
              </button>
              <button
                type="button"
                className="flex h-7 w-7 items-center justify-center rounded-md text-slate-500 hover:bg-transparent hover:text-[var(--text-secondary)] disabled:opacity-40"
                disabled={isRemoteWorkspaceMode}
                title={ui.addWorkspace}
                aria-label={ui.addWorkspace}
                onClick={() => void onAddWorkspace()}
              >
                <Plus size={15} />
              </button>
            </div>
            {workspaceSectionOpen && (
              <div className="space-y-px">
                {activeWorkspaces.map((workspace) => {
                  const workspaceThreads = orderedThreads(workspace.workspaceId);
                  const isCollapsed = collapsedWorkspaceIds.includes(workspace.workspaceId);
                  const showAllWorkspaceChats = expandedWorkspaceChatIds.includes(workspace.workspaceId);
                  const visibleWorkspaceThreads = showAllWorkspaceChats
                    ? workspaceThreads
                    : workspaceThreads.slice(0, 5);
                  const menuId = `workspace:${workspace.workspaceId}`;
                  return (
                    <div
                      key={workspace.workspaceId}
                      className={`relative rounded-lg transition ${dropTarget === workspace.workspaceId ? 'bg-cyan-300/[0.1] ring-1 ring-cyan-300/35' : ''} ${insertionClass('workspace', workspace.workspaceId)}`}
                      data-sidebar-workspace-group={workspace.workspaceId}
                    >
                      <div
                        data-sidebar-workspace-row={workspace.workspaceId}
                        draggable={false}
                        onPointerDown={(event) => {
                          if (sidebarDrag.start(event, { kind: 'workspace', id: workspace.workspaceId })) setOpenMenuId(null);
                        }}
                        className={`group flex items-center gap-1 rounded-lg px-1 py-0.5 ${draggedWorkspaceId === workspace.workspaceId ? 'opacity-45' : ''}`}
                      >
                        <button
                          type="button"
                          className="flex min-w-0 flex-1 items-center gap-2 rounded-md px-1.5 py-1 text-left text-xs text-slate-300"
                          aria-expanded={!isCollapsed}
                          data-sidebar-drag-label
                          onClick={() => toggleWorkspace(workspace.workspaceId)}
                        >
                          {isCollapsed
                            ? <Folder size={14} className="shrink-0 text-slate-500" aria-hidden="true" />
                            : <FolderOpen size={14} className="shrink-0 text-slate-500" aria-hidden="true" />}
                          <span className="workspace-name truncate">{workspace.name}</span>
                        </button>
                        <button
                          type="button"
                          className="flex h-7 w-7 shrink-0 items-center justify-center rounded-md text-slate-500 opacity-0 hover:bg-transparent hover:text-[var(--text-secondary)] focus-visible:opacity-100 group-hover:opacity-100"
                          title={ui.newWorkspaceThread}
                          aria-label={ui.newWorkspaceThread}
                          onClick={() => onNew(workspace.workspaceId)}
                        >
                          <Plus size={14} />
                        </button>
                        <div ref={openMenuId === menuId ? openMenuRef : null} className="relative shrink-0">
                          <button
                            type="button"
                            className="flex h-7 w-7 items-center justify-center rounded-md text-slate-500 opacity-0 hover:bg-transparent hover:text-[var(--text-secondary)] focus-visible:opacity-100 group-hover:opacity-100"
                            aria-label={ui.more}
                            aria-haspopup="menu"
                            aria-expanded={openMenuId === menuId}
                            onClick={(event) => {
                              if (openMenuId === menuId) {
                                setOpenMenuId(null);
                                return;
                              }
                              const rect = event.currentTarget.getBoundingClientRect();
                              const width = Math.min(416, window.innerWidth - 24);
                              setWorkspaceMenuPosition({
                                left: Math.max(12, Math.min(rect.left, window.innerWidth - width - 12)),
                                top: rect.bottom + 6,
                              });
                              setOpenMenuId(menuId);
                            }}
                          >
                            <MoreHorizontal size={14} />
                          </button>
                        </div>
                      </div>
                      {!isCollapsed && (
                        <div className="ml-3 space-y-px border-l border-white/[0.06] pl-2">
                          {visibleWorkspaceThreads.map(renderThread)}
                          {workspaceThreads.length === 0 && (
                            <div className="px-3 py-1.5 text-[10px] text-slate-700">{ui.dropChatHere}</div>
                          )}
                          {!showAllWorkspaceChats && workspaceThreads.length > visibleWorkspaceThreads.length && (
                            <button
                              type="button"
                              className="sidebar-show-more"
                              onClick={() => setExpandedWorkspaceChatIds((current) => current.includes(workspace.workspaceId)
                                ? current
                                : [...current, workspace.workspaceId])}
                            >
                              {ui.showMoreChats}
                            </button>
                          )}
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
            )}
          </section>

          <section
            className={`sidebar-tree-section mt-3 rounded-lg transition ${dropTarget === 'chats' ? 'ring-1 ring-cyan-700/25' : ''}`}
            data-sidebar-chats-group
          >
            <button
              type="button"
              className="flex w-full items-center gap-2 rounded-lg px-2 py-1 text-left hover:bg-transparent"
              aria-expanded={chatsSectionOpen}
              onClick={() => setChatsSectionOpen((open) => !open)}
            >
              {chatsSectionOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
              <span className="sidebar-section-label text-[10px] font-semibold uppercase tracking-[0.16em] text-slate-600">{ui.chats}</span>
            </button>
            {chatsSectionOpen && (
              <div className="space-y-px">
                {chats.map(renderThread)}
                {chats.length === 0 && <div className="px-3 py-2 text-[10px] text-slate-700">{ui.noChats}</div>}
                {draggedThreadId && <div className="px-3 py-2 text-[10px] text-slate-600">{ui.dropChatHere}</div>}
              </div>
            )}
          </section>
        </div>

        <div className="sidebar-footer relative border-t border-white/[0.07] p-3">
          <div className="sidebar-footer-controls flex items-center justify-between gap-2">
            <div className="flex min-w-0 flex-1 items-center gap-1">
              <button
                type="button"
                className="sidebar-settings-button flex min-w-0 items-center gap-1 rounded-lg px-1 py-1 text-xs text-slate-500"
                onClick={onOpenSettings}
                aria-label={ui.openSettings}
              >
                <Settings2 size={14} aria-hidden="true" />
                <span>{ui.settingsTitle}</span>
              </button>
              <HarnessEngineSelector
                engine={harnessEngine}
                locale={locale}
                isSwitching={isSwitchingHarnessEngine}
                options={engineOptions}
                readOnly={engineReadOnly}
                onSelect={onSelectHarnessEngine}
              />
            </div>
            <div className="sidebar-status-indicator shrink-0">
              <AgentOSIndicator
                connection={connection}
                locale={locale}
                onReconnect={onReconnect}
                placement="above"
              />
            </div>
          </div>
        </div>
      </aside>
      {openWorkspaceMenu && createPortal(
        <div
          ref={workspaceMenuPanelRef}
          className="harness-menu composer-draft-menu workspace-menu workspace-menu-portal"
          role="menu"
          aria-label={ui.more}
          style={{ left: workspaceMenuPosition.left, top: workspaceMenuPosition.top }}
        >
          {(openWorkspaceMenu.folderPaths?.length
            ? openWorkspaceMenu.folderPaths
            : openWorkspaceMenu.rootPath ? [openWorkspaceMenu.rootPath] : []
          ).map((folderPath) => (
            <button
              key={folderPath}
              type="button"
              role="menuitem"
              title={folderPath}
              onClick={() => {
                setOpenMenuId(null);
                void onOpenWorkspaceFolder(folderPath);
              }}
            >
              <FolderOpen size={14} aria-hidden="true" />
              <span className="truncate">{workspaceFolderName(folderPath)}</span>
            </button>
          ))}
          <div className="workspace-menu-separator" role="separator" />
          <button type="button" role="menuitem" disabled={isRemoteWorkspaceMode} onClick={() => {
            setOpenMenuId(null);
            onManageWorkspace(openWorkspaceMenu);
          }}>
            <Settings2 size={14} aria-hidden="true" />
            <span>{ui.manageWorkspace}</span>
          </button>
          <button type="button" role="menuitem" className="composer-draft-menu-danger" disabled={isRemoteWorkspaceMode} onClick={() => {
            setOpenMenuId(null);
            void onRemoveWorkspace(openWorkspaceMenu);
          }}>
            <Trash2 size={14} aria-hidden="true" />
            <span>{ui.removeWorkspace}</span>
          </button>
        </div>,
        document.body,
      )}
    </>
  );
}

function LayoutSplitter({
  kind,
  isDragging,
  ariaLabel,
  onPointerDown,
}: {
  kind: SplitterKind;
  isDragging: boolean;
  ariaLabel: string;
  onPointerDown: (event: ReactPointerEvent<HTMLDivElement>) => void;
}) {
  return (
    <div
      className={`layout-splitter layout-splitter--${kind}${isDragging ? ' layout-splitter--dragging' : ''}`}
      role="separator"
      aria-orientation="vertical"
      aria-label={ariaLabel}
      onPointerDown={onPointerDown}
    />
  );
}

function Welcome({ model, locale, onPrompt }: { model: string; locale: UiLocale; onPrompt: (prompt: string) => void }) {
  const ui = uiCopy[locale];
  return (
    <div className="welcome-view flex min-h-[52vh] flex-col items-center justify-center text-center">
      <div className="welcome-mark mb-6 flex h-16 w-16 items-center justify-center overflow-hidden rounded-[1.4rem] border border-cyan-200/15 bg-gradient-to-br from-cyan-300/15 to-violet-400/15 text-cyan-200 shadow-2xl shadow-cyan-400/5">
        <img className="h-full w-full object-cover" src={harnessLogoUrl} alt="AgentOS Harness" />
      </div>
      <p className="welcome-eyebrow mb-3 text-xs font-semibold uppercase tracking-[0.23em] text-cyan-300/70">{ui.welcomeEyebrow}</p>
      <h1 className="welcome-title max-w-xl text-3xl font-semibold tracking-tight text-slate-100 sm:text-4xl">{ui.welcomeTitle}</h1>
      <p className="welcome-description mt-4 max-w-lg text-sm leading-7 text-slate-500">{ui.welcomeDescription}</p>
      <div className="mt-8 flex flex-wrap justify-center gap-2">
        {ui.prompts.map((prompt) => (
          <button key={prompt} className="prompt-chip rounded-full border border-white/[0.09] bg-white/[0.025] px-3.5 py-2 text-xs text-slate-400 transition hover:border-cyan-200/20 hover:bg-cyan-300/[0.06] hover:text-cyan-100" onClick={() => onPrompt(prompt)}>{prompt}</button>
        ))}
      </div>
      <div className="welcome-model mt-8 flex items-center gap-2 text-[11px] text-slate-600"><Bot size={13} /> {ui.currentModel} · <span className="font-mono text-slate-500">{model}</span></div>
    </div>
  );
}

function Avatar({ kind }: { kind: 'user' | 'assistant' | 'system' }) {
  return (
    <div className={`avatar avatar--${kind} flex h-8 w-8 shrink-0 items-center justify-center rounded-xl border ${kind === 'user' ? 'border-violet-300/20 bg-violet-300/10 text-violet-200' : kind === 'system' ? 'border-rose-300/20 bg-rose-300/10 text-rose-200' : 'border-cyan-300/20 bg-cyan-300/10 text-cyan-200'}`}>
      {kind === 'user' ? <span className="text-xs font-bold">U</span> : kind === 'system' ? <AlertCircle size={15} /> : <Bot size={16} />}
    </div>
  );
}

type MarkdownListItem = {
  text: string;
  checked?: boolean;
};

type MarkdownBlock =
  | { kind: 'paragraph'; lines: string[] }
  | { kind: 'heading'; level: number; text: string }
  | { kind: 'list'; ordered: boolean; items: MarkdownListItem[] }
  | { kind: 'blockquote'; lines: string[] }
  | { kind: 'code'; language?: string; value: string }
  | { kind: 'table'; headers: string[]; rows: string[][] }
  | { kind: 'separator' };

function splitMarkdownTableRow(line: string): string[] {
  let value = line.trim();
  if (value.startsWith('|')) value = value.slice(1);
  if (value.endsWith('|') && !value.endsWith('\\|')) value = value.slice(0, -1);
  return value.split('|').map((cell) => cell.trim().replace(/\\\|/g, '|'));
}

function isMarkdownTableDelimiter(line: string | undefined): boolean {
  if (!line || !line.includes('|')) return false;
  const cells = splitMarkdownTableRow(line);
  return cells.length > 0 && cells.every((cell) => /^:?-{3,}:?$/.test(cell));
}

function isMarkdownHorizontalRule(line: string): boolean {
  return /^ {0,3}(?:(?:\*\s*){3,}|(?:-\s*){3,}|(?:_\s*){3,})$/.test(line);
}

function isMarkdownBlockStart(lines: string[], index: number): boolean {
  const line = lines[index] || '';
  return /^ {0,3}(?:\x60{3,}|~{3,})/.test(line)
    || /^ {0,3}#{1,6}\s+/.test(line)
    || isMarkdownHorizontalRule(line)
    || /^ {0,3}>/.test(line)
    || /^ {0,3}(?:[-+*]|\d+[.)])\s+/.test(line)
    || (line.includes('|') && isMarkdownTableDelimiter(lines[index + 1]));
}

function parseMarkdown(source: string): MarkdownBlock[] {
  const lines = source.replace(/\r\n?/g, '\n').split('\n');
  const blocks: MarkdownBlock[] = [];
  let index = 0;

  while (index < lines.length) {
    const line = lines[index];
    if (!line.trim()) {
      index += 1;
      continue;
    }

    const fence = line.match(/^ {0,3}(\x60{3,}|~{3,})\s*(.*)$/);
    if (fence) {
      const marker = fence[1];
      const closing = new RegExp('^ {0,3}' + marker[0] + '{' + marker.length + ',}\\s*$');
      const codeLines: string[] = [];
      index += 1;
      while (index < lines.length && !closing.test(lines[index])) {
        codeLines.push(lines[index]);
        index += 1;
      }
      if (index < lines.length) index += 1;
      blocks.push({
        kind: 'code',
        language: fence[2].trim().split(/\s+/)[0] || undefined,
        value: codeLines.join('\n'),
      });
      continue;
    }

    const heading = line.match(/^ {0,3}(#{1,6})\s+(.+?)\s*#*\s*$/);
    if (heading) {
      blocks.push({ kind: 'heading', level: heading[1].length, text: heading[2] });
      index += 1;
      continue;
    }

    if (isMarkdownHorizontalRule(line)) {
      blocks.push({ kind: 'separator' });
      index += 1;
      continue;
    }

    if (line.includes('|') && isMarkdownTableDelimiter(lines[index + 1])) {
      const headers = splitMarkdownTableRow(line);
      index += 2;
      const rows: string[][] = [];
      while (index < lines.length && lines[index].trim() && lines[index].includes('|')) {
        const row = splitMarkdownTableRow(lines[index]);
        rows.push(headers.map((_, cellIndex) => row[cellIndex] || ''));
        index += 1;
      }
      blocks.push({ kind: 'table', headers, rows });
      continue;
    }

    const quote = line.match(/^ {0,3}> ?(.*)$/);
    if (quote) {
      const quoteLines: string[] = [];
      while (index < lines.length) {
        const nextQuote = lines[index].match(/^ {0,3}> ?(.*)$/);
        if (nextQuote) {
          quoteLines.push(nextQuote[1]);
          index += 1;
        } else if (!lines[index].trim() && lines[index + 1]?.match(/^ {0,3}> ?/)) {
          quoteLines.push('');
          index += 1;
        } else {
          break;
        }
      }
      blocks.push({ kind: 'blockquote', lines: quoteLines });
      continue;
    }

    const firstListItem = line.match(/^ {0,3}([-+*]|\d+[.)])\s+(.*)$/);
    if (firstListItem) {
      const ordered = /^\d/.test(firstListItem[1]);
      const items: MarkdownListItem[] = [];
      while (index < lines.length) {
        const listItem = lines[index].match(/^ {0,3}([-+*]|\d+[.)])\s+(.*)$/);
        if (!listItem || /^\d/.test(listItem[1]) !== ordered) break;
        const task = listItem[2].match(/^\[([ xX])\]\s+(.*)$/);
        items.push(task
          ? { text: task[2], checked: task[1].toLowerCase() === 'x' }
          : { text: listItem[2] });
        index += 1;
        while (
          index < lines.length
          && /^ {2,}\S/.test(lines[index])
          && !/^ {0,3}(?:[-+*]|\d+[.)])\s+/.test(lines[index])
        ) {
          items[items.length - 1].text += '\n' + lines[index].trim();
          index += 1;
        }
      }
      blocks.push({ kind: 'list', ordered, items });
      continue;
    }

    const paragraphLines = [line];
    index += 1;
    while (index < lines.length && lines[index].trim() && !isMarkdownBlockStart(lines, index)) {
      paragraphLines.push(lines[index]);
      index += 1;
    }
    blocks.push({ kind: 'paragraph', lines: paragraphLines });
  }

  return blocks;
}

function safeMarkdownHref(value: string): string | null {
  const href = value.trim();
  return /^(?:https?:\/\/|mailto:|\/|#)/i.test(href) ? href : null;
}

function renderInlineMarkdown(value: string, keyPrefix: string): React.ReactNode[] {
  const nodes: React.ReactNode[] = [];
  const pattern = /(\x60+[^\x60\n]*\x60+)|(\[([^\]]+)\]\(([^)\s]+)(?:\s+["'][^)]*["'])?\))|(\*\*([^\n]+?)\*\*)|(__([^\n]+?)__)|(~~([^\n]+?)~~)|(\*([^*\n]+?)\*)|(_([^_\n]+?)_)|(https?:\/\/[^\s<]+)|(\n)/g;
  let lastIndex = 0;
  let match: RegExpExecArray | null;
  let partIndex = 0;

  while ((match = pattern.exec(value))) {
    if (match.index > lastIndex) nodes.push(value.slice(lastIndex, match.index));
    const key = keyPrefix + '-' + partIndex++;

    if (match[1]) {
      nodes.push(<code key={key}>{match[1].replace(/^\x60+|\x60+$/g, '')}</code>);
    } else if (match[2]) {
      const href = safeMarkdownHref(match[4]);
      if (href) {
        nodes.push(
          <a key={key} href={href} aria-haspopup="menu" target="_blank" rel="noreferrer">
            {renderInlineMarkdown(match[3], key + '-link')}
          </a>,
        );
      } else {
        nodes.push(...renderInlineMarkdown(match[3], key + '-text'));
      }
    } else if (match[5] || match[7]) {
      nodes.push(<strong key={key}>{renderInlineMarkdown(match[6] || match[8], key + '-strong')}</strong>);
    } else if (match[9]) {
      nodes.push(<del key={key}>{renderInlineMarkdown(match[10], key + '-strike')}</del>);
    } else if (match[11] || match[13]) {
      nodes.push(<em key={key}>{renderInlineMarkdown(match[12] || match[14], key + '-em')}</em>);
    } else if (match[15]) {
      const trailing = match[15].match(/[.,!?;:，。！？；：、）》】』]+$/)?.[0] || '';
      const href = trailing ? match[15].slice(0, -trailing.length) : match[15];
      nodes.push(<a key={key} href={href} aria-haspopup="menu" target="_blank" rel="noreferrer">{href}</a>);
      if (trailing) nodes.push(trailing);
    } else if (match[16]) {
      nodes.push(<br key={key} />);
    }

    lastIndex = match.index + match[0].length;
  }

  if (lastIndex < value.length) nodes.push(value.slice(lastIndex));
  return nodes;
}

function MarkdownLinkMenu({ anchor, locale, onClose }: {
  anchor: HTMLAnchorElement; locale: UiLocale; onClose: () => void;
}) {
  const menuRef = useRef<HTMLDivElement>(null);
  const [error, setError] = useState('');
  const [pending, setPending] = useState(false);
  const rect = anchor.getBoundingClientRect();
  const isZh = locale === 'zh';
  useLayoutEffect(() => {
    const menu = menuRef.current;
    if (!menu) return;
    const bounds = menu.getBoundingClientRect();
    menu.style.left = `${Math.max(8, Math.min(rect.left, window.innerWidth - bounds.width - 8))}px`;
    menu.style.top = `${Math.max(8, rect.bottom + bounds.height + 8 <= window.innerHeight
      ? rect.bottom + 4 : rect.top - bounds.height - 4)}px`;
    menu.querySelector<HTMLButtonElement>('button')?.focus();
  }, [anchor, error]);
  useEffect(() => {
    const dismiss = (event: Event) => {
      if (!menuRef.current?.contains(event.target as Node)) onClose();
    };
    const close = () => onClose();
    document.addEventListener('pointerdown', dismiss);
    window.addEventListener('resize', close);
    window.addEventListener('scroll', dismiss, true);
    return () => {
      document.removeEventListener('pointerdown', dismiss);
      window.removeEventListener('resize', close);
      window.removeEventListener('scroll', dismiss, true);
    };
  }, [onClose]);
  const act = async (action: 'open' | 'copy') => {
    setPending(true);
    setError('');
    try {
      if (action === 'open') await openExternalUrl(anchor.href);
      else await copyTextToClipboard(anchor.href);
      onClose();
      anchor.focus();
    } catch {
      setError(isZh ? '操作失败，请重试' : 'Action failed. Please try again.');
    } finally {
      setPending(false);
    }
  };
  return createPortal(
    <div ref={menuRef} className="harness-menu markdown-link-menu" role="menu"
      aria-label={isZh ? '链接操作' : 'Link actions'}
      onKeyDown={(event) => {
        if (event.key === 'Escape' || event.key === 'Tab') {
          onClose();
          if (event.key === 'Escape') { event.preventDefault(); anchor.focus(); }
        }
        if (['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) {
          event.preventDefault();
          const buttons = Array.from(menuRef.current?.querySelectorAll('button') || []);
          const index = buttons.indexOf(document.activeElement as HTMLButtonElement);
          buttons[event.key === 'Home' ? 0 : event.key === 'End' ? buttons.length - 1
            : (index + (event.key === 'ArrowUp' ? -1 : 1) + buttons.length) % buttons.length]?.focus();
        }
      }}>
      <button type="button" role="menuitem" disabled={pending} onClick={() => void act('open')}>
        <ExternalLink size={15} />{isZh ? '默认浏览器打开' : 'Open in default browser'}
      </button>
      <button type="button" role="menuitem" disabled={pending} onClick={() => void act('copy')}>
        <Copy size={15} />{isZh ? '复制链接' : 'Copy link'}
      </button>
      {error && <div className="markdown-link-menu-error" role="alert">{error}</div>}
    </div>, document.body,
  );
}

function MarkdownContent({ content, locale }: { content: string; locale: UiLocale }) {
  const blocks = useMemo(() => parseMarkdown(content), [content]);
  const [linkAnchor, setLinkAnchor] = useState<HTMLAnchorElement | null>(null);
  return (
    <div className="markdown-body" onClick={(event) => {
      const anchor = (event.target as Element).closest<HTMLAnchorElement>('a[href]');
      if (!anchor || !event.currentTarget.contains(anchor)) return;
      event.preventDefault();
      event.stopPropagation();
      setLinkAnchor(anchor);
    }}>
      {linkAnchor && <MarkdownLinkMenu anchor={linkAnchor} locale={locale} onClose={() => setLinkAnchor(null)} />}
      {blocks.map((block, index) => {
        const key = 'markdown-' + index;
        if (block.kind === 'separator') return <hr key={key} />;
        if (block.kind === 'code') {
          return (
            <pre key={key}>
              <code className={block.language ? 'language-' + block.language : undefined}>{block.value}</code>
            </pre>
          );
        }
        if (block.kind === 'heading') {
          const children = renderInlineMarkdown(block.text, key);
          if (block.level === 1) return <h1 key={key}>{children}</h1>;
          if (block.level === 2) return <h2 key={key}>{children}</h2>;
          if (block.level === 3) return <h3 key={key}>{children}</h3>;
          if (block.level === 4) return <h4 key={key}>{children}</h4>;
          if (block.level === 5) return <h5 key={key}>{children}</h5>;
          return <h6 key={key}>{children}</h6>;
        }
        if (block.kind === 'list') {
          const ListTag = block.ordered ? 'ol' : 'ul';
          return (
            <ListTag
              key={key}
              className={block.items.some((item) => item.checked !== undefined) ? 'markdown-task-list' : undefined}
            >
              {block.items.map((item, itemIndex) => (
                <li key={key + '-' + itemIndex}>
                  {item.checked !== undefined && (
                    <span className="markdown-task-box" aria-hidden="true">{item.checked ? '✓' : ''}</span>
                  )}
                  {renderInlineMarkdown(item.text, key + '-' + itemIndex)}
                </li>
              ))}
            </ListTag>
          );
        }
        if (block.kind === 'blockquote') {
          return <blockquote key={key}>{renderInlineMarkdown(block.lines.join('\n'), key)}</blockquote>;
        }
        if (block.kind === 'table') {
          return (
            <div key={key} className="markdown-table-wrap">
              <table>
                <thead>
                  <tr>
                    {block.headers.map((header, headerIndex) => (
                      <th key={key + '-header-' + headerIndex}>
                        {renderInlineMarkdown(header, key + '-header-' + headerIndex)}
                      </th>
                    ))}
                  </tr>
                </thead>
                <tbody>
                  {block.rows.map((row, rowIndex) => (
                    <tr key={key + '-row-' + rowIndex}>
                      {row.map((cell, cellIndex) => (
                        <td key={key + '-cell-' + rowIndex + '-' + cellIndex}>
                          {renderInlineMarkdown(cell, key + '-' + rowIndex + '-' + cellIndex)}
                        </td>
                      ))}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          );
        }
        return <p key={key}>{renderInlineMarkdown(block.lines.join('\n'), key)}</p>;
      })}
    </div>
  );
}

function MessageBubble({ message, locale, onCopy, onBranch, isBranching, onEdit, onOpenTrace, isEditing, editValue, isSavingEdit, onEditValueChange, onSaveEdit, onCancelEdit }: {
  message: ChatMessage;
  locale: UiLocale;
  onCopy?: () => void;
  onBranch?: () => void;
  isBranching?: boolean;
  onEdit?: () => void;
  onOpenTrace?: () => void;
  isEditing?: boolean;
  editValue?: string;
  isSavingEdit?: boolean;
  onEditValueChange?: (value: string) => void;
  onSaveEdit?: () => void;
  onCancelEdit?: () => void;
}) {
  const ui = uiCopy[locale];
  const isUser = message.role === 'user';
  const [isMoreOpen, setIsMoreOpen] = useState(false);
  const moreMenuRef = useRef<HTMLDivElement | null>(null);
  useEffect(() => {
    if (!isMoreOpen) return;
    const closeOnOutsidePointer = (event: PointerEvent) => {
      const target = event.target;
      if (target instanceof Node && moreMenuRef.current?.contains(target)) return;
      setIsMoreOpen(false);
    };
    const closeOnEscape = (event: KeyboardEvent) => {
      if (event.key === 'Escape') setIsMoreOpen(false);
    };
    document.addEventListener('pointerdown', closeOnOutsidePointer);
    document.addEventListener('keydown', closeOnEscape);
    return () => {
      document.removeEventListener('pointerdown', closeOnOutsidePointer);
      document.removeEventListener('keydown', closeOnEscape);
    };
  }, [isMoreOpen]);
  const failed = message.outcome?.status === 'failed';
  const errorDetail = failed
    ? runFailureReason(message.outcome?.errorMessage, locale, message.outcome?.errorCode)
    : '';
  const toolFailures = message.outcome?.toolFailures || [];
  const runErrorCovered = toolFailures.some((failure) =>
    (Boolean(message.outcome?.errorCode) && failure.errorCode === message.outcome?.errorCode) ||
    (Boolean(message.outcome?.errorMessage) && failure.errorMessage === message.outcome?.errorMessage),
  );
  const contentIsError = failed &&
    Boolean(message.outcome?.errorMessage) &&
    message.content.trim() === message.outcome?.errorMessage?.trim();
  return (
    <div
      className={`message-row flex items-start gap-3 ${isUser ? 'message-row--user flex-row-reverse' : 'message-row--assistant'}`}
    >
      <Avatar kind={isUser ? 'user' : 'assistant'} />
      <div className={`message-column max-w-[min(44rem,88%)] ${isUser && isEditing ? 'message-column--editing' : ''} ${isUser ? 'items-end text-right' : ''}`}>
        <div className="message-meta mb-1.5 flex items-center gap-2 text-[10px] font-medium uppercase tracking-[0.14em] text-slate-600">
          <span>{isUser ? ui.you : ui.agent}</span><span>·</span><span>{formatTime(message.createdAt, locale)}</span>
        </div>
        <div className={`message-bubble message-content rounded-2xl px-4 py-3 text-sm leading-7 ${failed ? 'message-bubble--failure' : ''} ${isUser ? 'message-bubble--user rounded-tr-md bg-violet-300/[0.12] text-violet-50' : 'message-bubble--assistant rounded-tl-md border border-white/[0.07] bg-white/[0.035] text-slate-300'}`}>
          {isEditing ? (
            <div className="message-inline-editor">
              <textarea
                autoFocus
                className="message-inline-editor-input"
                value={editValue ?? message.content}
                disabled={isSavingEdit}
                aria-label={ui.editMessage}
                onChange={(event) => onEditValueChange?.(event.target.value)}
                onKeyDown={(event) => {
                  if (event.key === 'Escape') {
                    event.preventDefault();
                    onCancelEdit?.();
                  } else if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
                    event.preventDefault();
                    onSaveEdit?.();
                  }
                }}
              />
              {message.images?.length ? (
                <div className="message-image-list" aria-label={ui.imageAttachment}>
                  {message.images.map((image) => (
                    <img key={image.id} src={image.dataUrl} alt={image.name} className="message-image-preview" />
                  ))}
                </div>
              ) : null}
              <div className="message-inline-editor-actions">
                <button type="button" className="button-secondary" onClick={onCancelEdit} disabled={isSavingEdit}>{ui.cancel}</button>
                <button type="button" className="button-primary" onClick={onSaveEdit} disabled={isSavingEdit || !(editValue ?? message.content).trim() && !message.images?.length}>
                  {isSavingEdit ? <RefreshCw size={13} className="animate-spin" aria-hidden="true" /> : <ArrowUp size={14} aria-hidden="true" />}
                  {ui.send}
                </button>
              </div>
            </div>
          ) : <>
          {failed && (
            <>
              <div className="message-outcome-heading mb-1 flex items-center gap-2 font-semibold">
                <AlertCircle size={15} /> {ui.runFailedTitle}
              </div>
              <p className="message-outcome-summary">{ui.runFailedSummary}</p>
            </>
          )}
          {!contentIsError && message.content.trim() && (
            <div className={failed ? 'message-outcome-partial' : ''}>
              {failed && <div className="message-outcome-label">{ui.partialResult}</div>}
              <MarkdownContent content={message.content} locale={locale} />
            </div>
          )}
          {toolFailures.map((failure, index) => (
            <div key={`${failure.toolId}-${index}`} className="message-outcome-detail">
              <div className="message-outcome-label">
                {ui.failureReason}: {failure.functionName || failure.toolId}
              </div>
              <p>{runFailureReason(failure.errorMessage, locale, failure.errorCode)}</p>
              {failure.sideEffectStatus === 'unknown' && <p>{ui.unknownSideEffect}</p>}
            </div>
          ))}
          {errorDetail && !runErrorCovered && (
            <div className="message-outcome-detail">
              <div className="message-outcome-label">
                {toolFailures.length ? ui.runFailedTitle : ui.failureReason}
              </div>
              <p>{errorDetail}</p>
            </div>
          )}
          {failed && !toolFailures.length && !errorDetail && (
            <div className="message-outcome-detail">
              <div className="message-outcome-label">{ui.failureReason}</div>
              <p>{ui.failureReasonUnavailable}</p>
            </div>
          )}
          {message.steerDelivery && <div className="message-outcome-label" role="status">{message.steerDelivery}</div>}
          {message.images?.length ? (
            <div className="message-image-list" aria-label={ui.imageAttachment}>
              {message.images.map((image) => (
                <img key={image.id} src={image.dataUrl} alt={image.name} className="message-image-preview" />
              ))}
            </div>
          ) : null}
          </>}
        </div>
        {!isEditing && (isUser || onCopy || onBranch || onEdit) && (
          <div
            className={`message-actions ${isUser ? 'message-actions--user' : 'message-actions--assistant'} ${isMoreOpen ? 'message-actions--menu-open' : ''}`}
          >
            {isUser && (
              <time
                className="message-action-time"
                dateTime={message.createdAt}
                title={formatFullDateTime(message.createdAt, locale)}
                aria-label={`${ui.sentAt} ${formatFullDateTime(message.createdAt, locale)}`}
              >
                {formatTime(message.createdAt, locale)}
              </time>
            )}
            {onCopy && <button type="button" className="message-action" onClick={onCopy} aria-label={ui.copyMessage} title={ui.copyMessage}>
              <Copy size={14} aria-hidden="true" />
            </button>}
            {!isUser && onBranch && <button type="button" className="message-action" onClick={onBranch} disabled={isBranching} aria-label={ui.branchMessage} title={ui.branchMessage}>
              <GitBranch size={14} aria-hidden="true" />
            </button>}
            {onEdit && <button type="button" className="message-action" onClick={onEdit} aria-label={ui.editMessage} title={ui.editMessage}>
              <Pencil size={14} aria-hidden="true" />
            </button>}
            {isUser && (
              <div ref={moreMenuRef} className="message-more-root">
                <button
                  type="button"
                  className="message-action"
                  aria-label={ui.more}
                  title={ui.more}
                  aria-haspopup="menu"
                  aria-expanded={isMoreOpen}
                  onClick={() => setIsMoreOpen((open) => !open)}
                >
                  <MoreHorizontal size={14} aria-hidden="true" />
                </button>
                {isMoreOpen && (
                  <div className="harness-menu message-more-menu" role="menu" aria-label={ui.more}>
                    <button
                      type="button"
                      role="menuitem"
                      disabled={!onOpenTrace}
                      onClick={() => {
                        setIsMoreOpen(false);
                        onOpenTrace?.();
                      }}
                    >
                      <Activity size={14} aria-hidden="true" />
                      <span>{ui.openEventLog}</span>
                      {!onOpenTrace && <span className="message-more-empty">{ui.noRunLog}</span>}
                    </button>
                  </div>
                )}
              </div>
            )}
          </div>
        )}
      </div>
    </div>
  );
}

function SkillSelectionEntry({ run, locale, expanded, onToggle }: {
  run: Pick<RunTimeline, 'activeSkills' | 'skillRoutingMode' | 'skillRoutingReason'>;
  locale: UiLocale; expanded: boolean; onToggle: () => void;
}) {
  const isZh = locale === 'zh';
  const modes: Record<string, string> = isZh
    ? { decision_model: '决策模型', semantic: '主模型语义选择', fallback: '关键词与意图规则', disabled: '自动选择已关闭', empty: '无可用自动候选' }
    : { decision_model: 'Decision model', semantic: 'Main model selection', fallback: 'Keyword and intent matching', disabled: 'Automatic selection disabled', empty: 'No eligible automatic candidates' };
  const skills = run.activeSkills || [];
  return (
    <div className="run-execution-entry run-execution-entry--skills">
      <span className="run-execution-entry-marker" aria-hidden="true"><BookOpen size={13} /></span>
      <div className="run-execution-entry-body">
        <button type="button" className="run-execution-entry-button" aria-expanded={expanded} onClick={onToggle}>
          <span className="run-execution-entry-title">{isZh ? '技能选择' : 'Skill selection'}</span>
          <span className="run-execution-entry-excerpt">{skills.length ? skills.map((skill) => skill.skillId).join(' · ') : isZh ? '未激活技能' : 'No active skills'}</span>
          {expanded ? <ChevronDown className="run-execution-chevron" size={13} /> : <ChevronRight className="run-execution-chevron" size={13} />}
        </button>
        <div className={`run-execution-entry-details${expanded ? '' : ' run-execution-entry-details--collapsed'}`} aria-hidden={!expanded} inert={!expanded}>
          <div className="run-execution-entry-details-inner">
            <div className="run-execution-text">
              <div>{isZh ? '自动选择方式：' : 'Automatic selection: '}{modes[run.skillRoutingMode || ''] || (isZh ? '历史记录未提供' : 'Not recorded')}</div>
              {run.skillRoutingReason && <div>{isZh ? '选择理由：' : 'Reason: '}{run.skillRoutingReason}</div>}
              {skills.map((skill) => <div key={skill.skillId}>{skill.skillId}{skill.version ? `@${skill.version}` : ''}</div>)}
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}

function RunActionsMenu({ onStop, isZh }: { onStop: () => void; isZh: boolean }) {
  const [open, setOpen] = useState(false);
  const rootRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    if (!open) return;
    const position = () => {
      const trigger = triggerRef.current;
      const menu = menuRef.current;
      if (!trigger || !menu) return;
      const anchor = trigger.getBoundingClientRect();
      if (anchor.bottom < 0 || anchor.top > window.innerHeight) { setOpen(false); return; }
      const point = anchoredMenuPosition(anchor, menu.getBoundingClientRect(), { width: window.innerWidth, height: window.innerHeight });
      menu.style.left = `${point.left}px`;
      menu.style.top = `${point.top}px`;
    };
    position();
    menuRef.current?.querySelector<HTMLButtonElement>('[role="menuitem"]')?.focus({ preventScroll: true });
    window.addEventListener('scroll', position, true);
    window.addEventListener('resize', position);
    return () => {
      window.removeEventListener('scroll', position, true);
      window.removeEventListener('resize', position);
    };
  }, [open]);
  useEffect(() => {
    if (!open) return;
    const contains = (target: Node | null) => rootRef.current?.contains(target) || menuRef.current?.contains(target);
    const dismiss = (event: Event) => { if (!contains(event.target as Node)) setOpen(false); };
    const dismissScroll = (event: Event) => { if (!menuRef.current?.contains(event.target as Node)) setOpen(false); };
    const escape = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return;
      setOpen(false);
      if (contains(document.activeElement)) triggerRef.current?.focus({ preventScroll: true });
    };
    document.addEventListener('pointerdown', dismiss);
    document.addEventListener('keydown', escape);
    document.addEventListener('wheel', dismissScroll, { passive: true });
    document.addEventListener('touchmove', dismissScroll, { passive: true });
    return () => {
      document.removeEventListener('pointerdown', dismiss);
      document.removeEventListener('keydown', escape);
      document.removeEventListener('wheel', dismissScroll);
      document.removeEventListener('touchmove', dismissScroll);
    };
  }, [open]);
  const label = isZh ? '任务操作' : 'Run actions';
  return <div ref={rootRef} className="run-execution-menu" onKeyDown={(event) => {
    if (event.key === 'Tab') setOpen(false);
    if (['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) {
      event.preventDefault();
      setOpen(true);
      menuRef.current?.querySelector<HTMLButtonElement>('[role="menuitem"]')?.focus({ preventScroll: true });
    }
  }}>
    <button ref={triggerRef} type="button" className="message-action" aria-label={label} title={label}
      aria-haspopup="menu" aria-expanded={open} onClick={() => setOpen((value) => !value)}>
      <MoreHorizontal size={16} />
    </button>
    {open && createPortal(<div ref={menuRef} className="harness-menu run-execution-menu-content" role="menu" aria-label={label}>
      <button type="button" role="menuitem" className="composer-draft-menu-danger" onClick={() => { setOpen(false); onStop(); }}>
        <Square size={14} aria-hidden="true" /><span>{isZh ? '结束任务' : 'End task'}</span>
      </button>
    </div>, document.body)}
  </div>;
}

function RunExecutionView({
  run,
  locale,
  settings,
  models,
  now,
  onRetry,
  onStop,
  onCopyAnswer,
  onBranchAnswer,
  isBranching,
  onToggleTimeline,
  onToggleItem,
  onToggleActivityGroup,
  onDesktopAction,
}: {
  run: RunTimeline;
  locale: UiLocale;
  settings: HarnessSettings;
  models: ModelInfo[];
  now: number;
  onRetry?: () => void;
  onStop?: () => void;
  onCopyAnswer?: () => void;
  onBranchAnswer?: () => void;
  isBranching?: boolean;
  onToggleTimeline: () => void;
  onToggleItem: (itemId: string) => void;
  onToggleActivityGroup: () => void;
  onDesktopAction?: (action: DesktopAction) => void;
}) {
  const isZh = locale === 'zh';
  const ui = uiCopy[locale];
  const durationMs = runDurationMs(run, now);
  const duration = formatRunDuration(durationMs, locale);
  const isActive = run.status === 'queued' || run.status === 'running' || run.status === 'waitingForApproval' || run.status === 'paused';
  const summary = run.historyMessageId
    ? `${isZh ? '之前的执行过程' : 'Earlier activity'} · ${duration}`
    : run.status === 'completed'
    ? `${isZh ? '用时' : 'Worked for'} ${duration}`
    : run.status === 'failed'
      ? `${isZh ? '执行失败 · 用时' : 'Failed after'} ${duration}`
      : run.status === 'cancelled'
        ? `${isZh ? '已停止 · 用时' : 'Stopped after'} ${duration}`
        : run.status === 'waitingForApproval'
          ? `${isZh ? '等待审批' : 'Waiting for approval'} · ${duration}`
        : run.status === 'paused'
          ? `${isZh ? '已暂停 · 用时' : 'Paused'} · ${duration}`
          : run.status === 'queued'
            ? `${isZh ? '排队中' : 'Queued'} · ${duration}`
            : `${isZh ? '执行中' : 'Working for'} ${duration}`;
  const errorItem = [...run.items].reverse().find((item) => item.type === 'error');
  const showFinalAnswer = (run.finalAnswerReady && Boolean(run.answer.trim())) || run.status === 'failed';
  const displayRows = groupRunTimelineItems(run.items);

  return (
    <section className={`run-execution${isActive ? ' run-execution--active' : ''}`} aria-label={isZh ? '执行过程' : 'Execution activity'}>
      <div className="run-execution-header">
        <button
          type="button"
          className="run-execution-summary"
          onClick={onToggleTimeline}
          aria-expanded={!run.collapsed}
        >
          <span className="run-execution-summary-title">{summary}</span>
          {run.collapsed ? <ChevronRight className="run-execution-chevron" size={14} aria-hidden="true" /> : <ChevronDown className="run-execution-chevron" size={14} aria-hidden="true" />}
        </button>
        {isActive && onStop && (
          <RunActionsMenu onStop={onStop} isZh={isZh} />
        )}
      </div>

      {run.status === 'paused' && run.pauseError && (
        <div className="run-execution-preparing" role="status">
          {isZh ? '已暂停：' : 'Paused: '}{runFailureReason(run.pauseError, locale)}
        </div>
      )}
      <div
        className={`run-execution-history${run.collapsed ? ' run-execution-history--collapsed' : ''}`}
        aria-hidden={run.collapsed}
        inert={run.collapsed}
      >
        <div className="run-execution-history-inner">
          <div className="run-execution-list">
            {run.detailsLoading && run.items.length === 0 && !run.answer && (
              <div className="run-execution-preparing">
                {isZh ? '正在恢复执行过程…' : 'Loading run details…'}
              </div>
            )}
            {run.detailsLoadError && (
              <div className="run-execution-preparing" role="status">
                {isZh ? '执行过程暂时无法加载；收起后重新展开可重试。' : 'Run details could not be loaded. Collapse and reopen to retry.'}
              </div>
            )}
            {displayRows.map((row) => {
              if (row.kind === 'progressMessage') {
                return (
                  <div className="run-execution-message" key={row.item.id}>
                    <MarkdownContent content={row.item.content} locale={locale} />
                  </div>
                );
              }
              if (row.kind === 'activityGroup') {
                return (
                  <RunTimelineActivityGroup
                    key={row.id}
                    items={row.items}
                    allItems={run.items}
                    locale={locale}
                    settings={settings}
                    models={models}
                    now={now}
                    onToggleItem={onToggleItem}
                    onToggleGroup={onToggleActivityGroup}
                  />
                );
              }
              return (
                <RunTimelineEntry
                  key={row.item.id}
                  item={row.item}
                  children={run.items.filter((child) => child.parentId === row.item.id)}
                  locale={locale}
                  settings={settings}
                  models={models}
                  now={now}
                  onToggle={() => onToggleItem(row.item.id)}
                />
              );
            })}
            {!run.finalAnswerReady && run.answer.trim() && (
              <div className="run-execution-message run-execution-message--streaming">
                <MarkdownContent content={run.answer} locale={locale} />
              </div>
            )}
            {run.status === 'queued' && run.items.length === 0 && (
              <div className="run-execution-preparing">
                {isZh ? '指令已排队，等待前面的任务完成或停止。' : 'Queued; waiting for the preceding run to finish or stop.'}
              </div>
            )}
            {shouldShowThinkingPlaceholder(run) && (
              <div className="run-execution-preparing">
                {isZh ? '思考中…' : 'Thinking…'}
              </div>
            )}
          </div>
        </div>
      </div>

      {onDesktopAction && !!run.desktopActions?.length && <div className="desktop-run-actions">
        {run.desktopActions.map((action) => <button type="button" key={action.id} className="desktop-run-action"
          title={action.kind === 'file' ? action.path : action.command} onClick={() => onDesktopAction(action)}>
          {action.kind === 'file' ? <Folder size={14} /> : <Terminal size={14} />}
          <span>{action.kind === 'file' ? (isZh ? '在文件管理器中查看' : 'Show in File Manager') : (isZh ? '终端命令草稿' : 'Terminal command draft')}</span>
          <code>{action.kind === 'file' ? action.path : action.command}</code>
        </button>)}
      </div>}

      {showFinalAnswer && (
        <div className={`run-final-answer${run.status === 'failed' ? ' run-final-answer--error' : ''}`}>
          {run.status === 'failed' && (
            <div className="run-final-answer-heading">{isZh ? '执行结果' : 'Run result'}</div>
          )}
          {run.finalAnswerReady && run.answer.trim()
            ? <>
                <MarkdownContent content={run.answer} locale={locale} />
                {(onCopyAnswer || onBranchAnswer) && (
                  <div className="message-actions run-final-answer-actions">
                    {onCopyAnswer && <button type="button" className="message-action" onClick={onCopyAnswer} aria-label={ui.copyMessage} title={ui.copyMessage}>
                      <Copy size={14} aria-hidden="true" />
                    </button>}
                    {onBranchAnswer && <button type="button" className="message-action" onClick={onBranchAnswer} disabled={isBranching} aria-label={ui.branchMessage} title={ui.branchMessage}>
                      <GitBranch size={14} aria-hidden="true" />
                    </button>}
                  </div>
                )}
              </>
            : <>
                <p>{errorItem?.content || run.answer || (isZh ? 'Run 未能完成。' : 'The run did not complete.')}</p>
                {onRetry && <button type="button" className="run-execution-retry" onClick={onRetry}><RefreshCw size={13} />{isZh ? '重试' : 'Retry'}</button>}
              </>}
        </div>
      )}
    </section>
  );
}

function RunTimelineActivityGroup({
  items,
  allItems,
  locale,
  settings,
  models,
  now,
  onToggleItem,
  onToggleGroup,
}: {
  items: RunTimelineItem[];
  allItems: RunTimelineItem[];
  locale: UiLocale;
  settings: HarnessSettings;
  models: ModelInfo[];
  now: number;
  onToggleItem: (itemId: string) => void;
  onToggleGroup: () => void;
}) {
  const [expanded, setExpanded] = useState(false);
  const latestItem = items[items.length - 1];
  const toggleGroup = () => {
    onToggleGroup();
    setExpanded((current) => !current);
  };

  if (!latestItem) return null;
  if (!expanded) {
    return (
      <RunTimelineEntry
        item={latestItem}
        children={allItems.filter((child) => child.parentId === latestItem.id)}
        locale={locale}
        settings={settings}
        models={models}
        now={now}
        onToggle={toggleGroup}
        groupSummary
        groupExpanded={false}
      />
    );
  }

  return (
    <div className="run-execution-activity-group">
      <button
        type="button"
        className="run-execution-activity-group-header"
        onClick={toggleGroup}
        aria-expanded="true"
      >
        <span>{locale === 'zh' ? `执行活动 · ${items.length} 项` : `Execution activity · ${items.length}`}</span>
        <ChevronDown size={13} aria-hidden="true" />
      </button>
      <div className="run-execution-activity-group-items">
        {items.map((item) => (
          <RunTimelineEntry
            key={item.id}
            item={item}
            children={allItems.filter((child) => child.parentId === item.id)}
            locale={locale}
            settings={settings}
            models={models}
            now={now}
            onToggle={() => onToggleItem(item.id)}
          />
        ))}
      </div>
    </div>
  );
}

export function RunTimelineEntry({
  item,
  children,
  locale,
  settings,
  models,
  now,
  onToggle,
  groupSummary = false,
  groupExpanded = false,
}: {
  item: RunTimelineItem;
  children: RunTimelineItem[];
  locale: UiLocale;
  settings: HarnessSettings;
  models: ModelInfo[];
  now: number;
  onToggle: () => void;
  groupSummary?: boolean;
  groupExpanded?: boolean;
}) {
  const isZh = locale === 'zh';
  const isWaitingForApproval = item.status === 'waitingForApproval';
  const isActive = item.status === 'running';
  const subagentSelection = item.functionName === 'harness_delegate_task' ? asObject(item.value) : null;
  if (item.type === 'skillSelection') {
    return <SkillSelectionEntry
      run={(asObject(item.value) || {}) as Pick<RunTimeline, 'activeSkills' | 'skillRoutingMode' | 'skillRoutingReason'>}
      locale={locale} expanded={groupSummary ? groupExpanded : !item.collapsed} onToggle={onToggle}
    />;
  }
  if (item.type === 'reasoning') {
    return (
      <div className={`run-execution-entry run-execution-entry--reasoning${isActive ? ' run-execution-entry--active' : ''}`}>
        <span className="run-execution-entry-marker" aria-hidden="true">
          {isActive
            ? <RefreshCw size={13} className="animate-spin" />
            : <Sparkles size={13} />}
        </span>
        <div className="run-execution-reasoning-content">
          {item.content.trim()
            ? <MarkdownContent content={item.content} locale={locale} />
            : <div className="run-execution-text">
                {isZh
                  ? '主模型正在整理下一步。工具选择、调用和结果会在这里实时显示。'
                  : 'The main model is preparing its next step. Tool selection, calls, and results appear here as they happen.'}
              </div>}
        </div>
      </div>
    );
  }
  const complexityData = item.type === 'systemDecision' && item.content === 'complexity'
    ? asObject(item.value) || {}
    : null;
  const title = item.type === 'toolCall'
    ? `${describeToolCall(item, locale)}${isWaitingForApproval ? (isZh ? ' · 等待审批' : ' · Waiting for approval') : ''}`
    : item.type === 'modelRequest'
      ? (isZh ? '主模型请求' : 'Model request')
      : item.type === 'systemDecision'
        ? item.content === 'verification' ? (item.status === 'running' ? (isZh ? '正在验收结果' : 'Checking the outcome') : verificationLabel(asObject(item.value)?.status, locale)) : item.content === 'complexity' && complexityData?.classifier !== 'system_one'
          ? (isZh ? '启发式评估' : 'Heuristic assessment')
          : (isZh ? '决策模型' : 'Decision model')
      : item.type === 'assistantMessage'
        ? (isZh ? 'Agent 消息' : 'Agent message')
        : item.type === 'error'
          ? (isZh ? '错误' : 'Error')
          : (isZh ? '工具输出' : 'Tool output');
  const elapsed = timelineItemDurationMs(item, now);
  const durationLabel = elapsed === undefined ? '' : item.status === 'running'
    ? `${isZh ? '运行中' : 'Running'} · ${formatToolDuration(elapsed)}`
    : item.status === 'waitingForApproval'
      ? `${isZh ? '等待审批' : 'Waiting for approval'} · ${formatToolDuration(elapsed)}`
      : formatToolDuration(elapsed);
  const assistantSummary = item.type === 'assistantMessage'
    ? truncateSummary(item.content)
    : '';
  const systemDecisionSummary = item.type === 'systemDecision'
    ? item.content === 'verification' ? String(asObject(item.value)?.summary || '') : item.content === 'decisionRecord' ? decisionRecordSummary(asObject(item.value) || {}, locale) : item.content === 'complexity'
      ? complexityTraceSummary(asObject(item.value) || {}, locale)
      : toolSelectionTraceSummary(asObject(item.value) || {}, locale)
    : '';
  const systemDecisionDetails = item.type === 'systemDecision'
    ? systemDecisionDetailRows(item, locale)
    : [];
  const modelTiming = item.type === 'modelRequest' ? asObject(item.value) : null;
  const streamingToolCalls = Array.isArray(modelTiming?.streamingToolCalls) ? modelTiming.streamingToolCalls : [];
  const preparingTools = isActive && streamingToolCalls.length > 0;
  const modelDisplayName = typeof modelTiming?.displayModelName === 'string'
    ? modelTiming.displayModelName
    : modelLogDisplayName(
        typeof modelTiming?.model === 'string' ? modelTiming.model : '',
        settings,
        models,
        locale,
      );
  const modelFirstOutputMs = typeof modelTiming?.timeToFirstVisibleOutputMs === 'number'
    ? modelTiming.timeToFirstVisibleOutputMs
    : undefined;
  const modelRequestSummary = item.type === 'modelRequest'
    ? [
        modelDisplayName,
        modelTiming?.outputRecovery === 'continue_text' ? (isZh ? '自动续写' : 'Continuing the answer')
          : modelTiming?.outputRecovery ? (isZh ? '已自动拆步' : 'Continuing in smaller steps') : '',
        modelFirstOutputMs === undefined ? '' : `${isZh ? '首个输出' : 'first output'} ${formatToolDuration(modelFirstOutputMs)}`,
      ].filter(Boolean).join(' · ')
    : '';
  const preparingToolsSummary = preparingTools
    ? `${isZh ? '正在生成工具调用' : 'Preparing tool call'} · ${streamingToolCalls.map((call) => asObject(call)?.name || (isZh ? '工具' : 'Tool')).join(', ')}`
    : '';
  const modelTimingDetails = modelTiming
    ? [
        [isZh ? '模型' : 'Model', modelDisplayName],
        [isZh ? '请求总耗时' : 'Request duration', typeof modelTiming.durationMs === 'number' ? formatToolDuration(modelTiming.durationMs) : undefined],
        [isZh ? '首个模型输出' : 'First model output', typeof modelTiming.timeToFirstChunkMs === 'number' ? formatToolDuration(modelTiming.timeToFirstChunkMs) : undefined],
        [isZh ? '首个可见回复' : 'First visible output', modelFirstOutputMs === undefined ? undefined : formatToolDuration(modelFirstOutputMs)],
        [isZh ? '首个输出后的生成时间' : 'Generation after first output', typeof modelTiming.generationDurationMs === 'number' ? formatToolDuration(modelTiming.generationDurationMs) : undefined],
        [isZh ? '流式片段数' : 'Stream chunks', modelTiming.streamChunkCount],
        [isZh ? '工具调用数' : 'Tool calls', modelTiming.toolCallCount],
        [isZh ? '输入 tokens' : 'Input tokens', modelTiming.inputTokens],
        [isZh ? '缓存命中 tokens' : 'Cached input tokens', modelTiming.cachedInputTokens],
        [isZh ? '输出 tokens' : 'Output tokens', modelTiming.outputTokens],
        [isZh ? '结束原因' : 'Finish reason', modelTiming.finishReason],
        [
          isZh ? '收尾原因' : 'Finalization reason',
          modelTiming.finalizationReason,
        ],
        [
          isZh ? '被拒绝的工具' : 'Rejected tools',
          Array.isArray(modelTiming.rejectedFunctionNames)
            ? modelTiming.rejectedFunctionNames.join(', ')
            : undefined,
        ],
        [
          isZh ? '最终答复重试' : 'Final response retry',
          modelTiming.finalResponseRetry === true
            ? (isZh ? '是' : 'Yes')
            : undefined,
        ],
        [isZh ? '错误' : 'Error', modelTiming.error],
      ].filter((entry): entry is [string, unknown] => entry[1] !== undefined && entry[1] !== null)
    : [];
  const expandable = item.type !== 'toolResult';
  const isExpanded = groupSummary ? groupExpanded : !item.collapsed;

  return (
    <div className={`run-execution-entry run-execution-entry--${item.type}${isActive ? ' run-execution-entry--active' : ''}${item.status === 'error' ? ' run-execution-entry--error' : ''}`}>
      <span className="run-execution-entry-marker" aria-hidden="true">
        {isActive ? <RefreshCw size={13} className="animate-spin" /> : item.status === 'error' ? <AlertCircle size={13} /> : item.type === 'toolCall' && item.status === 'success' ? <Check size={13} /> : item.type === 'modelRequest' || item.type === 'systemDecision' ? <Sparkles size={13} /> : item.type === 'toolCall' ? <Wrench size={13} /> : item.type === 'assistantMessage' ? <MessageSquare size={13} /> : <AlertCircle size={13} />}
      </span>
      <div className="run-execution-entry-body">
        <button
          type="button"
          className="run-execution-entry-button"
          onClick={onToggle}
          aria-expanded={isExpanded}
          disabled={!expandable}
        >
          <span className="run-execution-entry-title">{title}</span>
          {item.type === 'toolCall' && <ToolProgressView progress={item.progress} locale={locale} compact />}
          {assistantSummary && (groupSummary || item.collapsed) && <span className="run-execution-entry-excerpt">{assistantSummary}</span>}
          {systemDecisionSummary && (groupSummary || item.collapsed) && <span className="run-execution-entry-excerpt">{systemDecisionSummary}</span>}
          {Boolean(subagentSelection?.modelName) && <span className="run-execution-entry-excerpt">{String(subagentSelection?.modelName)}</span>}
          {(preparingToolsSummary || modelRequestSummary) && (groupSummary || item.collapsed) && <span className="run-execution-entry-excerpt">{preparingToolsSummary || modelRequestSummary}</span>}
          {item.type === 'toolCall' && item.status === 'success' && elapsed !== undefined && <span className="run-execution-entry-duration">· {formatToolDuration(elapsed)}</span>}
          {item.type !== 'toolCall' && durationLabel && <span className="run-execution-entry-duration">{durationLabel}</span>}
          {item.type === 'modelRequest' && item.status === 'cancelled' && <span className="run-execution-entry-duration">{isZh ? '已停止' : 'Stopped'}</span>}
          {item.type === 'toolCall' && item.status === 'error' && <span className="run-execution-entry-status">{isZh ? '失败' : 'Failed'}{elapsed === undefined ? '' : ` · ${formatToolDuration(elapsed)}`}</span>}
          {item.type === 'toolCall' && item.status === 'cancelled' && <span className="run-execution-entry-status">{isZh ? '已停止' : 'Stopped'}{elapsed === undefined ? '' : ` · ${formatToolDuration(elapsed)}`}</span>}
          {item.type === 'toolCall' && isActive && <span className="run-execution-running-status">{isZh ? '运行中' : 'Running'}{elapsed === undefined ? '' : ` · ${formatRoundedRunDuration(elapsed, locale)}`}</span>}
          {item.type === 'toolCall' && isWaitingForApproval && <span className="run-execution-entry-status">{isZh ? '等待审批' : 'Waiting for approval'}{elapsed === undefined ? '' : ` · ${formatRoundedRunDuration(elapsed, locale)}`}</span>}
          {expandable && (isExpanded
            ? <ChevronDown className="run-execution-chevron" size={13} aria-hidden="true" />
            : <ChevronRight className="run-execution-chevron" size={13} aria-hidden="true" />)}
        </button>

        {!groupSummary && <div className={`run-execution-entry-details${item.collapsed ? ' run-execution-entry-details--collapsed' : ''}`} aria-hidden={item.collapsed} inert={item.collapsed}>
          <div className="run-execution-entry-details-inner">
            {item.type === 'assistantMessage' && <MarkdownContent content={item.content} locale={locale} />}
            {item.type === 'modelRequest' && (
              <>
              <div className="run-execution-model-metrics">
                {modelTimingDetails.map(([label, value]) => (
                  <div className="run-execution-model-metric" key={label}>
                    <span>{label}</span>
                    <strong>{String(value)}</strong>
                  </div>
                ))}
              </div>
              {streamingToolCalls.length > 0 && <pre className="run-execution-text">{JSON.stringify(streamingToolCalls, null, 2)}</pre>}
              </>
            )}
            {item.type === 'systemDecision' && item.content === 'verification' && <VerificationView value={item.value} locale={locale} />}
            {item.type === 'systemDecision' && item.content !== 'verification' && (
              <div className="run-execution-model-metrics">
                {systemDecisionDetails.map(([label, value]) => (
                  <div className="run-execution-model-metric" key={label}>
                    <span>{label}</span>
                    <strong>{typeof value === 'string' ? value : JSON.stringify(value)}</strong>
                  </div>
                ))}
              </div>
            )}
            {item.type === 'error' && (
              <div className="run-execution-error-text">
                <p>{runFailureReason(item.content, locale)}</p>
                {businessErrorMessage(item.content, locale) && (
                  <details>
                    <summary>{isZh ? '技术详情' : 'Technical details'}</summary>
                    <pre className="whitespace-pre-wrap break-words">{item.content}</pre>
                  </details>
                )}
              </div>
            )}
            {item.type === 'toolCall' && (
              <div className="run-execution-tool-details">
                <ToolProgressView progress={item.progress} locale={locale} />
                {subagentSelection ? <div className="run-execution-model-metrics">
                  <div className="run-execution-model-metric"><span>{isZh ? '模型' : 'Model'}</span><strong>{String(subagentSelection.modelName || subagentSelection.modelId || '')}</strong></div>
                  <div className="run-execution-model-metric"><span>{isZh ? '选择理由' : 'Selection reason'}</span><strong>{String(subagentSelection.reason || '')}</strong></div>
                  <div className="run-execution-model-metric"><span>{isZh ? '子任务' : 'Task'}</span><strong>{String(subagentSelection.task || '')}</strong></div>
                </div> : <StructuredValue label={isZh ? '参数' : 'Arguments'} value={item.arguments} emptyText={isZh ? '没有提供参数' : 'No arguments provided'} />}
                {children.filter((child) => child.type === 'toolResult').map((result) => (
                  <StructuredValue
                    key={result.id}
                    label={result.status === 'running' ? (isZh ? '执行输出' : 'Process output') : (isZh ? '工具结果' : 'Tool result')}
                    value={result.value ?? result.content}
                    emptyText={isZh ? '暂无输出' : 'No output yet'}
                    isError={result.status === 'error'}
                  />
                ))}
                {children.length === 0 && isWaitingForApproval && <div className="run-execution-tool-pending">{isZh ? '等待你确认这次工具调用。' : 'Waiting for your approval of this tool call.'}</div>}
                {children.length === 0 && isActive && <div className="run-execution-tool-pending">{isZh ? '工具正在执行…' : 'Tool is running…'}</div>}
              </div>
            )}
          </div>
        </div>}
      </div>
    </div>
  );
}

function decisionRecordSummary(data: Record<string, unknown>, locale: UiLocale): string {
  const names: Record<string, [string, string]> = {complexity: ['任务复杂度', 'Complexity'], toolRanking: ['工具选择', 'Tool selection'], authorization: ['操作审核', 'Authorization'], skillRouting: ['技能选择', 'Skill selection'], steering: ['消息调度', 'Message dispatch'], progress: ['进展判断', 'Progress check']};
  const purpose = names[String(data.purpose)]?.[locale === 'zh' ? 0 : 1] || String(data.purpose || '');
  return `${purpose} · ${locale === 'zh' ? '建议' : 'Recommendation'}: ${String(data.outcome || '')}${data.fallbackReason ? ` · ${locale === 'zh' ? '已回退' : 'Fallback'}` : ''}`;
}

function systemDecisionDetailRows(
  item: RunTimelineItem,
  locale: UiLocale,
): [string, unknown][] {
  const isZh = locale === 'zh';
  const data = asObject(item.value) || {};
  if (item.content === 'decisionRecord') return [
    [isZh ? '用途与建议' : 'Purpose and recommendation', decisionRecordSummary(data, locale)],
    [isZh ? '模型' : 'Model', data.modelId],
    [isZh ? '策略版本' : 'Policy version', data.policyVersion],
    [isZh ? '回退原因' : 'Fallback reason', data.fallbackReason],
    [isZh ? '输入 / 输出 token' : 'Input / output tokens', `${data.inputTokens ?? '—'} / ${data.outputTokens ?? '—'}`],
  ].filter(([, value]) => value !== undefined && value !== '') as [string, unknown][];
  if (item.content === 'verification') return [];
  if (item.content === 'complexity') {
    const complexityNames: Record<string, { zh: string; en: string }> = {
      simple: { zh: '简单', en: 'Simple' },
      standard: { zh: '标准', en: 'Standard' },
      complex: { zh: '复杂', en: 'Complex' },
    };
    const complexity = typeof data.complexity === 'string' ? data.complexity : '';
    const confidence = typeof data.systemOneConfidence === 'number'
      ? `${Math.round(data.systemOneConfidence * 100)}%`
      : undefined;
    const fallbackReason = typeof data.fallbackReason === 'string'
      ? data.fallbackReason
      : '';
    const reasonLabel = fallbackReason === 'model_not_selected'
      ? (isZh ? '未选择（使用启发式规则）' : 'Not selected (using heuristic rules)')
      : fallbackReason === 'timeout'
        ? (isZh ? '请求超时，已回退到启发式规则' : 'Timed out; using heuristic rules')
        : fallbackReason === 'request_failed'
          ? (isZh ? '请求失败，已回退到启发式规则' : 'Request failed; using heuristic rules')
          : fallbackReason === 'invalid_answer'
            ? (isZh ? '结果无效，已回退到启发式规则' : 'Invalid result; using heuristic rules')
            : fallbackReason === 'unknown_complexity'
              ? (isZh ? '分类未知，已回退到启发式规则' : 'Unknown tier; using heuristic rules')
              : fallbackReason === 'low_confidence'
                ? (isZh ? '置信度不足，已回退到启发式规则' : 'Low confidence; using heuristic rules')
                : fallbackReason || undefined;
    const rows: [string, unknown][] = [
      [isZh ? '复杂度' : 'Complexity', complexityNames[complexity]?.[locale] || complexity],
      [isZh ? '判定方式' : 'Classifier', data.classifier === 'system_one' ? (isZh ? 'AgentOS 决策模型' : 'AgentOS decision model') : (isZh ? '启发式规则' : 'Heuristic rules')],
      [isZh ? '置信度' : 'Confidence', confidence],
      [isZh ? '判断摘要' : 'Rationale', data.rationale],
      [fallbackReason === 'model_not_selected' ? (isZh ? '决策模型状态' : 'Decision model') : (isZh ? '回退原因' : 'Fallback reason'), reasonLabel],
    ];
    return rows.filter(([, value]) => value !== undefined && value !== '');
  }

  const selection = asObject(data.toolSelection) || {};
  const selectedTools = Array.isArray(data.functionNames)
    ? data.functionNames
    : Array.isArray(data.toolIds)
      ? data.toolIds
      : undefined;
  const rows: [string, unknown][] = [
    [isZh ? '已选工具' : 'Selected tools', selectedTools?.join(', ')],
    [isZh ? '可用函数数' : 'Available functions', selection.availableFunctionCount],
    [isZh ? '候选函数数' : 'Candidate functions', selection.candidateCount],
    [isZh ? '已评分函数数' : 'Scored functions', selection.scoredFunctionCount ?? (selection.used === true ? selection.candidateCount : undefined)],
    [isZh ? '已加载函数数' : 'Loaded functions', selection.selectedFunctionCount],
    [isZh ? '排序方式' : 'Ranking', selection.method],
    [isZh ? '回退原因' : 'Fallback reason', selection.fallbackReason],
    [isZh ? '用户指定的函数' : 'User-requested functions',
      Array.isArray(selection.requestedFunctions)
        ? selection.requestedFunctions.join(', ') || (isZh ? '未匹配到用户指定的函数' : 'No requested function matched')
        : undefined],
    [isZh ? '超出预算的指定函数' : 'Requested functions omitted by budget',
      Array.isArray(selection.requestedFunctionsOmitted) ? selection.requestedFunctionsOmitted.join(', ') : undefined],
    [isZh ? '相关工具评分' : 'Tool relevance scores', selection.scores],
  ];
  return rows.filter(([, value]) => value !== undefined && value !== '');
}

function StructuredValue({
  label,
  value,
  emptyText,
  isError = false,
}: {
  label: string;
  value: unknown;
  emptyText: string;
  isError?: boolean;
}) {
  const content = value === undefined ? '' : typeof value === 'string' ? value : JSON.stringify(value, null, 2);
  return (
    <div className={`run-execution-structured-value${isError ? ' run-execution-structured-value--error' : ''}`}>
      <div className="run-execution-structured-label">{label}</div>
      <pre>{content || emptyText}</pre>
    </div>
  );
}

function describeToolCall(item: RunTimelineItem, locale: UiLocale): string {
  const isZh = locale === 'zh';
  if (item.functionName === 'harness_delegate_task') return isZh ? '子任务' : 'Subagent';
  const rawName = (item.functionName || (isZh ? '工具调用' : 'Tool call')).split('.').pop() || '';
  const name = rawName.replace(/[_-]+/g, ' ').trim();
  const normalized = name.toLowerCase();
  const args = item.arguments && typeof item.arguments === 'object' && !Array.isArray(item.arguments)
    ? item.arguments as Record<string, unknown>
    : {};
  const query = [args.query, args.search, args.pattern, args.text].find((value) => typeof value === 'string') as string | undefined;
  const path = [args.path, args.filePath, args.file_path, args.filename, args.uri].find((value) => typeof value === 'string') as string | undefined;
  const command = [args.command, args.cmd, args.script].find((value) => typeof value === 'string') as string | undefined;
  const file = path ? path.split(/[\\/]/).filter(Boolean).pop() : undefined;

  if (/search|grep|find|query/.test(normalized) && query) return `${isZh ? '搜索' : 'Search'} “${truncateSummary(query)}”`;
  if (/^(pwd|working directory|current directory)$/.test(normalized)) return isZh ? '查看当前目录' : 'Show current directory';
  if (/^(ls|tree|readdir)$|list.*(file|dir)|directory/.test(normalized)) {
    const target = path ? truncateSummary(path) : (isZh ? '当前目录' : 'current directory');
    return isZh ? `列出目录 · ${target}` : `List directory · ${target}`;
  }
  if (/read|open|view|file/.test(normalized) && file) return `${isZh ? '读取' : 'Read'} ${file}`;
  if (/edit|write|patch|apply/.test(normalized) && file) return `${isZh ? '编辑' : 'Edit'} ${file}`;
  if (/exec|terminal|shell|command|test|run/.test(normalized) && command) {
    const commandText = command.toLowerCase().includes('test')
      ? (isZh ? '运行测试' : 'Run tests')
      : (isZh ? '执行命令' : 'Run command');
    return `${commandText} · ${truncateSummary(command)}`;
  }
  const label = name.replace(/\b\w/g, (letter) => letter.toUpperCase()) || (isZh ? '工具调用' : 'Tool call');
  return path && /read|open|view/.test(normalized)
    ? `${isZh ? '读取' : 'Read'} ${file || path}`
    : label;
}

function truncateSummary(value: string): string {
  const compact = value.replace(/\s+/g, ' ').trim();
  return compact.length > 92 ? `${compact.slice(0, 89)}…` : compact;
}

function formatRunDuration(milliseconds: number, locale: UiLocale): string {
  const seconds = Math.floor(milliseconds / 1000);
  if (seconds < 60) return locale === 'zh' ? `${seconds} 秒` : `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  const remainder = seconds % 60;
  return locale === 'zh' ? `${minutes} 分 ${remainder} 秒` : `${minutes}m ${remainder}s`;
}

function formatRoundedRunDuration(milliseconds: number, locale: UiLocale): string {
  const seconds = Math.max(0, Math.round(milliseconds / 1000));
  if (seconds < 60) return locale === 'zh' ? `${seconds} 秒` : `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  const remainder = seconds % 60;
  return locale === 'zh' ? `${minutes} 分 ${remainder} 秒` : `${minutes}m ${remainder}s`;
}

function formatToolDuration(milliseconds: number): string {
  return `${(milliseconds / 1000).toFixed(1)}s`;
}

function WorkspaceManagerDialog({
  locale,
  name,
  folders,
  isSaving,
  onNameChange,
  onAddFolder,
  onRemoveFolder,
  onCancel,
  onSave,
}: {
  locale: UiLocale;
  name: string;
  folders: string[];
  isSaving: boolean;
  onNameChange: (name: string) => void;
  onAddFolder: () => void;
  onRemoveFolder: (folderPath: string) => void;
  onCancel: () => void;
  onSave: () => void;
}) {
  const ui = uiCopy[locale];
  const titleId = useId();
  const nameRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    nameRef.current?.focus();
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !isSaving) {
        event.preventDefault();
        onCancel();
      }
    };
    document.addEventListener('keydown', handleKeyDown);
    return () => document.removeEventListener('keydown', handleKeyDown);
  }, [isSaving, onCancel]);

  return (
    <div
      className="web-dialog-overlay fixed inset-0 z-[90] flex items-center justify-center p-4"
      onMouseDown={(event) => {
        if (event.target === event.currentTarget && !isSaving) onCancel();
      }}
    >
      <form
        className="web-dialog workspace-manager-dialog w-full max-w-xl rounded-2xl border p-5 shadow-2xl"
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        onSubmit={(event) => {
          event.preventDefault();
          if (folders.length > 0 && !isSaving) onSave();
        }}
      >
        <h2 id={titleId} className="web-dialog-title text-sm font-semibold">{ui.manageWorkspace}</h2>
        <label className="mt-4 block text-xs font-medium text-slate-400" htmlFor={`${titleId}-name`}>{ui.workspaceName}</label>
        <input
          id={`${titleId}-name`}
          ref={nameRef}
          className="field mt-1"
          value={name}
          maxLength={120}
          onChange={(event) => onNameChange(event.target.value)}
        />
        <div className="mt-5 flex items-center justify-between gap-3">
          <div className="text-xs font-medium text-slate-400">{ui.workspaceFolders}</div>
          <button type="button" className="workspace-add-folder" onClick={onAddFolder} disabled={isSaving}>
            <Plus size={14} aria-hidden="true" />{ui.addFolder}
          </button>
        </div>
        <div className="workspace-manager-folders mt-2" aria-label={ui.workspaceFolders}>
          {folders.length === 0
            ? <div className="workspace-manager-empty">{ui.workspaceNeedsFolder}</div>
            : folders.map((folderPath) => (
                <div key={folderPath} className="workspace-manager-folder">
                  <FolderOpen size={15} className="shrink-0" aria-hidden="true" />
                  <span className="min-w-0 flex-1 truncate" title={folderPath}>{folderPath}</span>
                  <button
                    type="button"
                    className="workspace-remove-folder"
                    title={ui.removeFolder}
                    aria-label={`${ui.removeFolder}: ${folderPath}`}
                    onClick={() => onRemoveFolder(folderPath)}
                    disabled={isSaving}
                  >
                    <X size={14} aria-hidden="true" />
                  </button>
                </div>
              ))}
        </div>
        <div className="web-dialog-actions mt-5 flex justify-end gap-2">
          <button type="button" className="web-dialog-cancel rounded-lg border px-3 py-2 text-xs font-semibold" onClick={onCancel} disabled={isSaving}>
            {ui.cancel}
          </button>
          <button type="submit" className="web-dialog-confirm rounded-lg px-3 py-2 text-xs font-semibold" disabled={folders.length === 0 || isSaving}>
            {isSaving ? <RefreshCw size={14} className="mr-1 inline animate-spin" aria-hidden="true" /> : null}
            {isSaving ? ui.branchCreating : ui.saveWorkspace}
          </button>
        </div>
      </form>
    </div>
  );
}

function ThreadRenameDialog({
  locale,
  initialTitle,
  dialogTitle,
  inputPlaceholder,
  isSubmitting = false,
  onConfirm,
  onCancel,
}: {
  locale: UiLocale;
  initialTitle: string;
  dialogTitle?: string;
  inputPlaceholder?: string;
  isSubmitting?: boolean;
  onConfirm: (title: string) => void;
  onCancel: () => void;
}) {
  const ui = uiCopy[locale];
  const titleId = useId();
  const inputRef = useRef<HTMLInputElement | null>(null);
  const [value, setValue] = useState(initialTitle);

  useEffect(() => {
    inputRef.current?.focus();
    inputRef.current?.select();
  }, []);

  useEffect(() => {
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !isSubmitting) {
        event.preventDefault();
        onCancel();
      }
    };
    document.addEventListener('keydown', handleKeyDown);
    return () => document.removeEventListener('keydown', handleKeyDown);
  }, [isSubmitting, onCancel]);

  const normalizedValue = value.trim();

  return (
    <div
      className="web-dialog-overlay fixed inset-0 z-[90] flex items-center justify-center p-4"
      onMouseDown={(event) => {
        if (event.target === event.currentTarget && !isSubmitting) onCancel();
      }}
    >
      <form
        className="web-dialog w-full max-w-md rounded-2xl border p-5 shadow-2xl"
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        onSubmit={(event) => {
          event.preventDefault();
          if (normalizedValue && !isSubmitting) onConfirm(normalizedValue);
        }}
      >
        <h2 id={titleId} className="web-dialog-title text-sm font-semibold">
          {dialogTitle || ui.renameSessionTitle}
        </h2>
        <input
          ref={inputRef}
          className="field mt-4"
          value={value}
          maxLength={120}
          placeholder={inputPlaceholder || ui.renameSessionPlaceholder}
          onChange={(event) => setValue(event.target.value)}
        />
        <div className="web-dialog-actions mt-5 flex justify-end gap-2">
          <button type="button" className="web-dialog-cancel rounded-lg border px-3 py-2 text-xs font-semibold" onClick={onCancel} disabled={isSubmitting}>
            {ui.cancel}
          </button>
          <button
            type="submit"
            className="web-dialog-confirm rounded-lg px-3 py-2 text-xs font-semibold"
            disabled={!normalizedValue || isSubmitting}
          >
            {isSubmitting ? <RefreshCw size={14} className="mr-1 inline animate-spin" aria-hidden="true" /> : null}
            {isSubmitting ? ui.branchCreating : ui.confirm}
          </button>
        </div>
      </form>
    </div>
  );
}

function WebConfirmDialog({
  title,
  message,
  confirmLabel,
  cancelLabel,
  tone = 'default',
  onConfirm,
  onCancel,
}: {
  title: string;
  message: string;
  confirmLabel: string;
  cancelLabel: string;
  tone?: 'default' | 'danger';
  onConfirm: () => void;
  onCancel: () => void;
}) {
  const titleId = useId();
  const messageId = useId();
  const confirmButtonRef = useRef<HTMLButtonElement | null>(null);

  useEffect(() => {
    confirmButtonRef.current?.focus();
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault();
        onCancel();
      } else if (event.key === 'Enter') {
        event.preventDefault();
        onConfirm();
      }
    };
    document.addEventListener('keydown', handleKeyDown);
    return () => document.removeEventListener('keydown', handleKeyDown);
  }, [onCancel, onConfirm]);

  return (
    <div
      className="web-dialog-overlay fixed inset-0 z-[90] flex items-center justify-center p-4"
      onMouseDown={(event) => {
        if (event.target === event.currentTarget) onCancel();
      }}
    >
      <div
        className="web-dialog w-full max-w-md rounded-2xl border p-5 shadow-2xl"
        role="alertdialog"
        aria-modal="true"
        aria-labelledby={titleId}
        aria-describedby={messageId}
      >
        <div className="flex items-start gap-3">
          <div className="web-dialog-icon flex h-9 w-9 shrink-0 items-center justify-center rounded-xl">
            <AlertCircle size={18} aria-hidden="true" />
          </div>
          <div className="min-w-0">
            <h2 id={titleId} className="web-dialog-title text-sm font-semibold">{title}</h2>
            <p id={messageId} className="web-dialog-message mt-2 text-xs leading-5">{message}</p>
          </div>
        </div>
        <div className="web-dialog-actions mt-5 flex justify-end gap-2">
          <button type="button" className="web-dialog-cancel rounded-lg border px-3 py-2 text-xs font-semibold" onClick={onCancel}>
            {cancelLabel}
          </button>
          <button
            ref={confirmButtonRef}
            type="button"
            className={`web-dialog-confirm rounded-lg px-3 py-2 text-xs font-semibold${tone === 'danger' ? ' web-dialog-confirm--danger' : ''}`}
            onClick={onConfirm}
          >
            {confirmLabel}
          </button>
        </div>
      </div>
    </div>
  );
}

export function ApprovalCard({ approval, locale, onResolve, submitting, error, now = Date.now(), onRefresh }: { approval: ApprovalRequest; locale: UiLocale; onResolve: (approved: boolean, rememberForThread?: boolean) => void; submitting: boolean; error: string | null; now?: number; onRefresh?: () => void }) {
  const ui = uiCopy[locale];
  const [remember, setRemember] = useState(false);
  const expired = Boolean(approval.expiresAt && Date.parse(approval.expiresAt) <= now);
  const callArguments = approval.functionCall?.arguments || {};
  const argumentEntries = Object.entries(callArguments);
  const schemaProperties = asObject(approval.inputSchema?.properties) || {};
  return (
    <div className="approval-area px-4 sm:px-8 lg:px-14">
      <div className="approval-card mx-auto flex flex-nowrap items-end justify-between gap-4 rounded-xl border p-3">
        <div className="approval-content min-w-0 flex-1">
          <div className="approval-title truncate font-semibold">{approval.functionName}</div>
          <p>{remember ? (locale === 'zh' ? '本会话内相同操作和参数的授权有效期为 1 小时，可从聊天菜单撤销。' : 'Remember this exact operation and arguments in this chat for one hour. Revoke it from the chat menu.') : (locale === 'zh' ? '仅允许本次操作。' : 'Applies to this operation only.')}</p>
          <ApprovalPreview approval={approval} locale={locale} />
          {approval.bindingHash && approval.authorizationScopeHash && <label className="my-2 flex items-start gap-2 text-xs"><input type="checkbox" checked={remember} disabled={submitting || expired} onChange={event => setRemember(event.target.checked)} />{locale === 'zh' ? '在此会话记住相同操作（1 小时）' : 'Remember this exact operation for one hour'}</label>}
          {error && <p role="alert">{error}</p>}
          {approval.reason && <p>{approval.reason}</p>}
          {expired && <p role="status">{locale === 'zh' ? '审批已过期，请刷新任务状态。' : 'Approval expired. Refresh the task state.'}</p>}
          {onRefresh && <button type="button" disabled={submitting} onClick={onRefresh}>{locale === 'zh' ? '刷新状态' : 'Refresh status'}</button>}
          {submitting && <p role="status">{locale === 'zh' ? '正在确认处理结果…' : 'Confirming decision…'}</p>}
          <div className="approval-arguments">
            <div className="approval-arguments-title">{ui.approvalCallDetails}</div>
            {argumentEntries.length === 0
              ? <div className="approval-arguments-empty">{ui.approvalNoArguments}</div>
              : <div className="approval-arguments-list">
                  {argumentEntries.map(([name, value]) => {
                    const schema = asObject(schemaProperties[name]) || {};
                    const title = approvalSchemaText(schema, 'title', locale);
                    const description = approvalSchemaText(schema, 'description', locale);
                    return (
                      <div className="approval-argument" key={name}>
                        <div className="approval-argument-label">
                          <code>{name}</code>
                          {title && title !== name && <span>{title}</span>}
                          {description && <span className="approval-argument-description">{description}</span>}
                        </div>
                        <pre className="approval-argument-value">{approvalArgumentValue(value)}</pre>
                      </div>
                    );
                  })}
                </div>}
          </div>
        </div>
        <div className="approval-actions flex shrink-0 flex-nowrap items-end gap-2 whitespace-nowrap">
          <button type="button" className="whitespace-nowrap rounded-lg border px-3 py-2 text-xs font-semibold" disabled={submitting || expired} onClick={() => onResolve(false)}><X size={14} className="mr-1.5 inline" />{ui.deny}</button>
          <button type="button" className="whitespace-nowrap rounded-lg px-3 py-2 text-xs font-semibold" disabled={submitting || expired} onClick={() => onResolve(true, remember)}><Check size={14} className="mr-1.5 inline" />{ui.allow}</button>
        </div>
      </div>
    </div>
  );
}

function DraftDecisionTooltip({label, detail}: {label: string; detail: string}) {
  const tooltipId = useId();
  const anchor = useRef<HTMLSpanElement>(null);
  const [position, setPosition] = useState<{bottom: number; right: number} | null>(null);

  const show = () => {
    const bounds = anchor.current?.getBoundingClientRect();
    if (bounds) setPosition({
      bottom: window.innerHeight - bounds.top + 6,
      right: Math.max(8, window.innerWidth - bounds.right),
    });
  };

  return (
    <span
      ref={anchor}
      tabIndex={0}
      className="composer-draft-actions shrink-0 cursor-help text-slate-400"
      aria-label={label}
      aria-describedby={position ? tooltipId : undefined}
      onMouseEnter={show}
      onMouseLeave={() => { if (document.activeElement !== anchor.current) setPosition(null); }}
      onFocus={show}
      onBlur={() => setPosition(null)}
      onKeyDown={(event) => { if (event.key === 'Escape') setPosition(null); }}
    >
      ⓘ
      {position && createPortal(
        <span id={tooltipId} role="tooltip" className="draft-decision-tooltip" style={position}>{detail}</span>,
        document.body,
      )}
    </span>
  );
}

export function Composer({
  skillToken = '',
  threadId,
  commandHistory,
  value,
  onChange,
  onSend,
  images,
  canAttachImages,
  onAddImages,
  onRemoveImage,
  onStop,
  onResume,
  restartWithSelectedModel = false,
  onPause,
  isControlPending,
  pendingControl,
  isInputPending,
  runStatus,
  canSend,
  canUseSelectedLlm,
  modelLabel,
  llmOptionGroups,
  activeLlmOption,
  activeLlmId,
  isRefreshingModels,
  onOpenLlmMenu,
  onSelectLlm,
  showPermissionSelector,
  permissionMode,
  reviewAvailable,
  onSelectPermissionMode,
  permissionPending = false,
  ui,
  queuedDrafts,
  decidingDrafts,
  onSteerDraft,
  onSendNext,
  queueDeliveryPending,
  onReorderDrafts,
  onRemoveDraft,
  onEditDraft,
}: {
  skillToken?: string;
  threadId: string;
  commandHistory: string[];
  value: string;
  onChange: (value: string) => void;
  onSend: () => void;
  images: ChatImageAttachment[];
  canAttachImages: boolean;
  onAddImages: (files: File[]) => void;
  onRemoveImage: (imageId: string) => void;
  onStop: () => void;
  onResume: () => void;
  restartWithSelectedModel?: boolean;
  onPause: () => void;
  isControlPending: boolean;
  pendingControl: 'pause_run' | 'resume_run' | 'stop_turn' | null;
  isInputPending: boolean;
  runStatus: RunStatus;
  canSend: boolean;
  canUseSelectedLlm: boolean;
  modelLabel: string;
  llmOptionGroups: ComposerLlmGroup[];
  activeLlmOption?: ComposerLlmOption;
  activeLlmId: string;
  isRefreshingModels: boolean;
  onOpenLlmMenu: () => void;
  onSelectLlm: (llmId: string) => void;
  showPermissionSelector: boolean;
  permissionMode: PermissionMode;
  reviewAvailable: boolean;
  onSelectPermissionMode: (mode: PermissionMode) => void;
  permissionPending?: boolean;
  ui: (typeof uiCopy)[UiLocale];
  queuedDrafts: QueuedDraft[];
  decidingDrafts: ReadonlyMap<string, AbortController>;
  onSteerDraft: (draftId: string) => void;
  onSendNext: () => void;
  queueDeliveryPending: boolean;
  onReorderDrafts: (draftId: string, targetDraftId: string, placeAfter: boolean) => void;
  onRemoveDraft: (draftId: string) => void;
  onEditDraft: (draft: QueuedDraft) => void;
}) {
  const skillPicker = useSkillPicker(value, onChange, skillToken, ui === uiCopy.zh);
  const [isPermissionMenuOpen, setIsPermissionMenuOpen] = useState(false);
  const [draggingDraftId, setDraggingDraftId] = useState<string | null>(null);
  const [dragOverDraftId, setDragOverDraftId] = useState<string | null>(null);
  const draftDragSessionRef = useRef<{
    draftId: string;
    pointerId: number;
    startX: number;
    startY: number;
    active: boolean;
  } | null>(null);
  const suppressQueuedDraftClickUntilRef = useRef(0);
  const reorderDraftsRef = useRef(onReorderDrafts);
  reorderDraftsRef.current = onReorderDrafts;
  const permissionMenuRef = useRef<HTMLDivElement | null>(null);
  const imageInputRef = useRef<HTMLInputElement | null>(null);
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const commandHistoryCursorRef = useRef<{ threadId: string; index: number; draft: string } | null>(null);
  const isComposingRef = useRef(false);
  const hasContent = hasComposerContent(value, images.length) || isInputPending;
  const action = resolveComposerAction(runStatus, hasContent);
  const actionIcon = resolveComposerIcon(action, pendingControl);
  const actionLabel = pendingControl === 'stop_turn' ? ui.stopping
    : pendingControl === 'pause_run' ? ui.pausing
    : pendingControl === 'resume_run' ? ui.resuming
    : action === 'pause' ? ui.pause
    : action === 'stop' ? (ui === uiCopy.zh ? '取消排队' : 'Cancel queued instruction')
    : action === 'resume' ? (restartWithSelectedModel
      ? (ui === uiCopy.zh ? '用所选模型重新发送' : 'Resend with selected model')
      : ui.resume)
    : action === 'enqueue' ? (ui === uiCopy.zh ? '加入草稿队列' : 'Add to queue')
    : ui.send;
  const actionDisabled = isControlPending || isInputPending || ((action === 'send' || action === 'enqueue') && !canSend);

  useEffect(() => {
    if (commandHistoryCursorRef.current?.threadId !== threadId) {
      commandHistoryCursorRef.current = null;
    }
  }, [threadId]);

  useEffect(() => {
    const queuedDraftAtPoint = (event: PointerEvent) => {
      const hit = document.elementFromPoint(event.clientX, event.clientY);
      return hit instanceof Element
        ? hit.closest<HTMLElement>('[data-queued-draft-id]')
        : null;
    };
    const clearDraftDrag = () => {
      draftDragSessionRef.current = null;
      setDraggingDraftId(null);
      setDragOverDraftId(null);
    };
    const handlePointerMove = (event: PointerEvent) => {
      const session = draftDragSessionRef.current;
      if (!session || event.pointerId !== session.pointerId) return;
      if (
        !session.active &&
        Math.hypot(event.clientX - session.startX, event.clientY - session.startY) < 5
      ) return;
      if (!session.active) {
        session.active = true;
        setDraggingDraftId(session.draftId);
      }
      const targetId = queuedDraftAtPoint(event)?.dataset.queuedDraftId ?? null;
      setDragOverDraftId(targetId && targetId !== session.draftId ? targetId : null);
      event.preventDefault();
    };
    const handlePointerUp = (event: PointerEvent) => {
      const session = draftDragSessionRef.current;
      if (!session || event.pointerId !== session.pointerId) return;
      if (session.active) {
        const target = queuedDraftAtPoint(event);
        const targetId = target?.dataset.queuedDraftId;
        if (target && targetId && targetId !== session.draftId) {
          const bounds = target.getBoundingClientRect();
          reorderDraftsRef.current(
            session.draftId,
            targetId,
            event.clientY > bounds.top + bounds.height / 2,
          );
        }
        suppressQueuedDraftClickUntilRef.current = Date.now() + 500;
      }
      clearDraftDrag();
    };
    const handlePointerCancel = (event: PointerEvent) => {
      if (draftDragSessionRef.current?.pointerId === event.pointerId) {
        clearDraftDrag();
      }
    };

    window.addEventListener('pointermove', handlePointerMove, { capture: true, passive: false });
    window.addEventListener('pointerup', handlePointerUp, true);
    window.addEventListener('pointercancel', handlePointerCancel, true);
    return () => {
      window.removeEventListener('pointermove', handlePointerMove, true);
      window.removeEventListener('pointerup', handlePointerUp, true);
      window.removeEventListener('pointercancel', handlePointerCancel, true);
    };
  }, []);
  const handlePrimaryAction = () => {
    if (actionDisabled) return;
    if (action === 'pause') onPause();
    else if (action === 'stop') onStop();
    else if (action === 'resume') onResume();
    else {
      commandHistoryCursorRef.current = null;
      onSend();
    }
  };

  useEffect(() => {
    if (!isPermissionMenuOpen) return;

    const handlePointerDown = (event: PointerEvent) => {
      if (!permissionMenuRef.current?.contains(event.target as Node)) setIsPermissionMenuOpen(false);
    };
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        setIsPermissionMenuOpen(false);
      }
    };

    document.addEventListener('pointerdown', handlePointerDown);
    document.addEventListener('keydown', handleKeyDown);
    return () => {
      document.removeEventListener('pointerdown', handlePointerDown);
      document.removeEventListener('keydown', handleKeyDown);
    };
  }, [isPermissionMenuOpen]);

  return (
    <div className="composer-area border-t border-white/[0.07] px-4 pb-4 pt-3 sm:px-8 lg:px-14">
      <div className="mx-auto max-w-3xl">
        {restartWithSelectedModel && (
          <div className="chat-queue-status" role="status">
            <span>{ui === uiCopy.zh
              ? '已暂停的任务仍绑定原模型。使用所选模型发送时，会停止旧任务并开始新一轮。'
              : 'The paused task is bound to its original model. Sending with the selected model stops that task and starts a new turn.'}</span>
          </div>
        )}
        {queuedDrafts.length > 0 && (queueDeliveryPending || queuedDrafts[0].deliveryError || queuedDrafts[0].automaticSteerTargetRunId ||
          Boolean(queuedDrafts[0].images?.length && activeLlmOption?.supportsImageInput !== true) ||
          ['failed', 'cancelled'].includes(runStatus)) && (
          <div className="chat-queue-status" role="status">
            {queueDeliveryPending ? <span>{ui === uiCopy.zh ? '正在发送…' : 'Sending…'}</span>
              : queuedDrafts[0].deliveryError ? <span>{ui === uiCopy.zh ? '发送未确认，草稿已保留。' : 'Delivery unconfirmed. Draft retained.'} {queuedDrafts[0].deliveryError}</span>
              : queuedDrafts[0].images?.length && activeLlmOption?.supportsImageInput !== true ? <span>{ui.modelDoesNotSupportImages}</span>
              : ['failed', 'cancelled'].includes(runStatus) ? <span>{ui === uiCopy.zh ? '上一任务未完成，请决定是否发送下一条。' : 'Previous task did not finish. Choose whether to send the next draft.'}</span>
              : null}
            {(queuedDrafts[0].automaticSteerTargetRunId || (!queuedDrafts[0].manualSteerTargetRunId && ['idle', 'completed', 'failed', 'cancelled'].includes(runStatus))) && <button type="button" onClick={onSendNext} disabled={queueDeliveryPending || isControlPending || !canUseSelectedLlm || Boolean(queuedDrafts[0].images?.length && activeLlmOption?.supportsImageInput !== true)}>{queuedDrafts[0].automaticSteerTargetRunId ? (ui === uiCopy.zh ? '确认发送结果' : 'Check delivery') : (ui === uiCopy.zh ? '发送下一条' : 'Send next')}</button>}
          </div>
        )}
        {queuedDrafts.length > 0 && (
          <div
            className="composer-queue max-h-28 space-y-1 overflow-y-auto overscroll-contain"
            aria-label={ui.queuedDraft}
            onClickCapture={(event) => {
              if (Date.now() < suppressQueuedDraftClickUntilRef.current) {
                suppressQueuedDraftClickUntilRef.current = 0;
                event.preventDefault();
                event.stopPropagation();
              }
            }}
          >
            {queuedDrafts.map((draft) => (
              <div
                key={draft.id}
                data-queued-draft-id={draft.id}
                className={`composer-queue-item flex items-center gap-1.5 rounded-lg border border-white/[0.08] bg-white/[0.035] px-2.5 py-1.5 text-xs text-slate-300 shadow-lg shadow-black/10${dragOverDraftId === draft.id ? ' composer-queue-item--drag-over' : ''}${draggingDraftId === draft.id ? ' composer-queue-item--dragging' : ''}`}
                onPointerDown={(event) => {
                  const target = event.target instanceof Element ? event.target : null;
                  if (
                    queueDeliveryPending || event.button !== 0 ||
                    event.isPrimary === false ||
                    target?.closest('.composer-draft-actions') ||
                    (event.pointerType === 'touch' && !target?.closest('.composer-draft-drag-handle'))
                  ) return;
                  draftDragSessionRef.current = {
                    draftId: draft.id,
                    pointerId: event.pointerId,
                    startX: event.clientX,
                    startY: event.clientY,
                    active: false,
                  };
                }}
              >
                <button
                  type="button"
                  className="composer-draft-drag-handle"
                  disabled={queueDeliveryPending}
                  aria-label={ui.dragDraft}
                  title={ui.dragDraft}
                  aria-keyshortcuts="ArrowUp ArrowDown"
                  onKeyDown={(event) => {
                    if (event.key !== 'ArrowUp' && event.key !== 'ArrowDown') return;
                    const draftIndex = queuedDrafts.findIndex((item) => item.id === draft.id);
                    const target = queuedDrafts[draftIndex + (event.key === 'ArrowUp' ? -1 : 1)];
                    if (!target) return;
                    event.preventDefault();
                    onReorderDrafts(draft.id, target.id, event.key === 'ArrowDown');
                  }}
                >
                  <GripVertical size={15} aria-hidden="true" />
                </button>
                <MessageSquare size={14} className="shrink-0 text-cyan-300/70" />
                <button type="button" className="min-w-0 flex-1 truncate text-left hover:text-slate-100" disabled={queueDeliveryPending || Boolean(draft.manualSteerTargetRunId)} onClick={() => onEditDraft(draft)} title={draft.content}>
                  {draft.content}
                </button>
                {!draft.manualSteerTargetRunId && !draft.automaticSteerTargetRunId && (
                  decidingDrafts?.has(draft.id)
                    ? <span role="status">{ui === uiCopy.zh ? '正在判断是否立即发送…' : 'Checking whether to send now…'}</span>
                    : draft.dispatchDecision
                      ? <DraftDecisionTooltip
                          label={ui === uiCopy.zh ? '查看排队原因' : 'Why this draft is queued'}
                          detail={steerDecisionDetail(draft.dispatchDecision.reason, ui === uiCopy.zh)}
                        />
                      : null
                )}
                <div className="composer-draft-actions relative flex shrink-0 items-center gap-1">
                  <button type="button" className="composer-draft-steer" onClick={() => onSteerDraft(draft.id)} title={draft.manualSteerTargetRunId ? (ui === uiCopy.zh ? '确认发送结果' : 'Check delivery') : runStatus === 'paused' ? ui.send : ui.steer} disabled={queueDeliveryPending || (!draft.manualSteerTargetRunId && !canSteerDraft(runStatus)) || isControlPending}>
                    <CornerDownLeft size={14} aria-hidden="true" />
                    <span>{draft.manualSteerTargetRunId ? (ui === uiCopy.zh ? '确认发送结果' : 'Check delivery') : runStatus === 'paused' ? ui.send : ui.steer}</span>
                  </button>
                  <button type="button" className="composer-draft-action" disabled={queueDeliveryPending} onClick={() => onRemoveDraft(draft.id)} aria-label={ui.removeDraft} title={ui.removeDraft}>
                    <Trash2 size={14} aria-hidden="true" />
                  </button>

                </div>
              </div>
            ))}
          </div>
        )}
        <div className="composer-box rounded-2xl border border-white/[0.1] bg-[#14161b] shadow-2xl shadow-black/20">
          {skillPicker.view}
          <textarea
            ref={textareaRef}
            aria-autocomplete="list"
            aria-controls={skillPicker.listId}
            aria-activedescendant={skillPicker.activeId}
            onFocus={skillPicker.onFocus}
            value={value}
            onChange={(event) => {
              commandHistoryCursorRef.current = null;
              onChange(event.target.value);
            }}
            onBlur={() => {
              skillPicker.onBlur();
              commandHistoryCursorRef.current = null;
            }}
            onCompositionStart={() => {
              isComposingRef.current = true;
            }}
            onCompositionEnd={() => {
              isComposingRef.current = false;
            }}
            onKeyDown={(event) => {
              if (skillPicker.onKeyDown(event)) return;
              const currentHistory = commandHistoryCursorRef.current?.threadId === threadId
                ? commandHistoryCursorRef.current
                : null;
              const historyKeysAllowed = !event.shiftKey && !event.altKey && !event.ctrlKey && !event.metaKey &&
                !isComposingRef.current && !event.nativeEvent.isComposing && event.nativeEvent.keyCode !== 229;
              if (historyKeysAllowed && event.key === 'ArrowUp' && commandHistory.length > 0 &&
                (currentHistory !== null || (value.trim().length === 0 && images.length === 0 && !isInputPending))) {
                event.preventDefault();
                const startIndex = currentHistory?.index ?? commandHistory.length;
                const index = Math.max(0, startIndex - 1);
                commandHistoryCursorRef.current = {
                  threadId,
                  index,
                  draft: currentHistory?.draft ?? value,
                };
                const previousCommand = commandHistory[index];
                onChange(previousCommand);
                requestAnimationFrame(() => {
                  const textarea = textareaRef.current;
                  if (!textarea) return;
                  textarea.setSelectionRange(previousCommand.length, previousCommand.length);
                });
                return;
              }
              if (historyKeysAllowed && event.key === 'ArrowDown' && currentHistory !== null) {
                event.preventDefault();
                const nextIndex = currentHistory.index + 1;
                if (nextIndex >= commandHistory.length) {
                  commandHistoryCursorRef.current = null;
                  onChange(currentHistory.draft);
                  requestAnimationFrame(() => {
                    const textarea = textareaRef.current;
                    if (!textarea) return;
                    textarea.setSelectionRange(currentHistory.draft.length, currentHistory.draft.length);
                  });
                } else {
                  commandHistoryCursorRef.current = { ...currentHistory, index: nextIndex };
                  const nextCommand = commandHistory[nextIndex];
                  onChange(nextCommand);
                  requestAnimationFrame(() => {
                    const textarea = textareaRef.current;
                    if (!textarea) return;
                    textarea.setSelectionRange(nextCommand.length, nextCommand.length);
                  });
                }
                return;
              }
              if (event.key !== 'Enter' || event.shiftKey) return;

              // Let IMEs consume Enter to confirm the current candidate. Some
              // browsers clear `isComposing` before this keydown, so retain
              // the composition state and keep the legacy 229 fallback too.
              if (
                isComposingRef.current ||
                event.nativeEvent.isComposing ||
                event.nativeEvent.keyCode === 229
              ) return;

              event.preventDefault();
              if (hasContent && !actionDisabled) {
                commandHistoryCursorRef.current = null;
                onSend();
              }
            }}
            rows={2}
            placeholder={ui.composerPlaceholder}
            className="composer-input block max-h-40 min-h-[5.2rem] w-full resize-none border-0 bg-transparent px-4 py-3 text-sm leading-6 outline-none"
          />
          {images.length > 0 && (
            <div className="composer-image-previews" aria-label={ui.imageAttachment}>
              {images.map((image) => (
                <div className="composer-image-preview-item" key={image.id}>
                  <img src={image.dataUrl} alt={image.name} className="composer-image-preview" />
                  <button
                    type="button"
                    className="composer-image-remove"
                    aria-label={`${ui.removeImage}: ${image.name}`}
                    title={ui.removeImage}
                    onClick={() => onRemoveImage(image.id)}
                  >
                    <X size={13} aria-hidden="true" />
                  </button>
                </div>
              ))}
            </div>
          )}
          <div className="composer-toolbar flex items-center justify-between border-t border-white/[0.06] px-3 py-2">
            <div className="composer-meta flex min-w-0 items-center text-[11px] text-slate-600">
              {canAttachImages && (
                <>
                  <input
                    ref={imageInputRef}
                    className="sr-only"
                    type="file"
                    accept="image/png,image/jpeg,image/webp,image/gif"
                    multiple
                    onChange={(event) => {
                      onAddImages(Array.from(event.currentTarget.files || []));
                      event.currentTarget.value = '';
                    }}
                    tabIndex={-1}
                    aria-hidden="true"
                  />
                  <button
                    type="button"
                    className="composer-image-button"
                    aria-label={ui.addImage}
                    title={ui.addImage}
                    onClick={() => imageInputRef.current?.click()}
                  >
                    <Plus size={16} aria-hidden="true" />
                  </button>
                </>
              )}
              <ComposerModelPicker
                groups={llmOptionGroups}
                activeLlmId={activeLlmId}
                activeLlmOption={activeLlmOption}
                modelLabel={modelLabel}
                loading={isRefreshingModels}
                labels={ui}
                onOpen={onOpenLlmMenu}
                onSelect={onSelectLlm}
              />
              {showPermissionSelector && (
                <div ref={permissionMenuRef} className="relative shrink-0">
                  <button
                    type="button"
                    className="composer-permission-selector"
                    aria-haspopup="menu"
                    aria-expanded={isPermissionMenuOpen}
                    aria-label={ui.permissionMode}
                    title={permissionMode === 'review' && !reviewAvailable
                      ? ui.reviewNeedsDecisionModel
                      : `${ui.permissionMode}: ${permissionMode === 'trust' ? ui.trustPermission : ui.reviewPermission}`}
                    onClick={() => setIsPermissionMenuOpen((open) => !open)}
                  >
                    {permissionMode === 'trust'
                      ? <ShieldCheck size={13} className="shrink-0" aria-hidden="true" />
                      : <Shield size={13} className="shrink-0" aria-hidden="true" />}
                    <span>{permissionMode === 'trust' ? ui.trustPermission : ui.reviewPermission}</span>
                    {permissionPending && <LoaderCircle size={12} className="animate-spin" aria-label={ui === uiCopy.zh ? '正在应用权限' : 'Applying permissions'} />}
                    <ChevronUp size={13} aria-hidden="true" />
                  </button>
                  {isPermissionMenuOpen && (
                    <div className="composer-permission-menu" role="menu" aria-label={ui.permissionMode}>
                      {(['trust', 'review'] as const).map((mode) => {
                        const disabled = permissionPending || (mode === 'review' && !reviewAvailable);
                        const active = mode === permissionMode;
                        return (
                          <button
                            key={mode}
                            type="button"
                            role="menuitemradio"
                            aria-checked={active}
                            aria-disabled={disabled}
                            disabled={disabled}
                            title={disabled ? ui.reviewNeedsDecisionModel : undefined}
                            className={`composer-permission-option${active ? ' composer-permission-option--active' : ''}`}
                            onClick={() => {
                              onSelectPermissionMode(mode);
                              setIsPermissionMenuOpen(false);
                            }}
                          >
                            {mode === 'trust'
                              ? <ShieldCheck size={14} aria-hidden="true" />
                              : <Shield size={14} aria-hidden="true" />}
                            <span>{mode === 'trust' ? ui.trustPermission : ui.reviewPermission}</span>
                            {active && <Check size={14} className="ml-auto" aria-hidden="true" />}
                          </button>
                        );
                      })}
                    </div>
                  )}
                </div>
              )}
            </div>
            <div className="flex items-center gap-2">
              <button
                type="button"
                aria-label={actionLabel}
                title={(action === 'send' || action === 'enqueue') && !canUseSelectedLlm ? ui.selectModelBeforeSend : actionLabel}
                aria-busy={isControlPending}
                className="composer-send flex items-center gap-2 rounded-lg bg-cyan-200 px-3 py-2 text-xs font-bold text-[#091015] transition hover:bg-cyan-100 disabled:cursor-not-allowed disabled:opacity-30"
                onClick={handlePrimaryAction}
                disabled={actionDisabled}
              >
                {actionIcon === 'pending' ? <LoaderCircle size={15} className="animate-spin" aria-hidden="true" />
                  : actionIcon === 'square' ? <Square size={14} fill="currentColor" strokeWidth={0} aria-hidden="true" />
                  : actionIcon === 'play' ? <Play size={15} fill="currentColor" strokeWidth={0} aria-hidden="true" />
                  : <ArrowUp size={15} aria-hidden="true" />}
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}

function TracePanel({
  selection,
  events,
  runStatus,
  isLoading,
  error,
  locale,
  expandedEvents,
  width,
  onToggleEvent,
  onClose,
  onRetry,
  onStop,
  canStop,
}: {
  selection: TraceSelection;
  events: HarnessEvent[];
  runStatus: RunStatus;
  isLoading: boolean;
  error: string | null;
  locale: UiLocale;
  expandedEvents: Record<string, boolean>;
  width: number;
  onToggleEvent: (id: string) => void;
  onClose: () => void;
  onRetry: () => void;
  onStop: () => void;
  canStop: boolean;
}) {
  const ui = uiCopy[locale];
  const traceItems = useMemo(() => compactTraceEvents(events), [events]);
  const traceScrollRef = useRef<HTMLDivElement | null>(null);
  const traceFollowRef = useRef(true);
  const tokenTotal = events.reduce((total, event) => {
    const usage = event.data.usage as { totalTokens?: number } | undefined;
    return total || usage?.totalTokens || 0;
  }, 0);

  const handleTraceScroll = () => {
    const element = traceScrollRef.current;
    if (!element) return;
    traceFollowRef.current = element.scrollHeight - element.scrollTop - element.clientHeight < 80;
  };

  useEffect(() => {
    const element = traceScrollRef.current;
    if (!element || !traceFollowRef.current) return;
    element.scrollTop = element.scrollHeight;
  }, [traceItems]);

  useEffect(() => {
    traceFollowRef.current = true;
  }, [selection.runId]);

  return (
    <aside
      className="trace-panel hidden min-h-0 min-w-0 flex-col border-l border-white/[0.07] bg-[#101115] lg:flex"
      style={{ width, flex: `0 0 ${width}px` }}
    >
      <div className="trace-header flex min-h-14 shrink-0 items-center justify-between gap-3 border-b border-white/[0.07] px-4 py-2">
        <div className="trace-title flex min-w-0 items-center gap-2 text-xs font-semibold text-slate-200"><Activity size={15} className="shrink-0 text-cyan-300" /> {ui.traceTitle}</div>
        <div className="flex shrink-0 items-center gap-2">
          <span className={`trace-status rounded-full px-2 py-1 text-[10px] font-semibold ring-1 ${statusTone(runStatus)}`}>{statusLabel(runStatus, locale)}</span>
          <button type="button" className="trace-close" onClick={onClose} aria-label={ui.close} title={ui.close}><X size={15} aria-hidden="true" /></button>
        </div>
      </div>
      <div className="trace-summary shrink-0 border-b border-white/[0.07] p-4">
        <div className="trace-selection-context">
          <div className="trace-selection-prompt" title={selection.prompt}>{selection.prompt}</div>
          <div className="trace-selection-meta">
            <span className="trace-selection-thread" title={selection.threadTitle}>{selection.threadTitle}</span>
            <span aria-hidden="true">·</span>
            <time dateTime={selection.createdAt} title={formatFullDateTime(selection.createdAt, locale)}>{formatTime(selection.createdAt, locale)}</time>
          </div>
        </div>
        <div className="trace-metrics grid grid-cols-2 gap-2">
          <Metric icon={<Gauge size={13} />} label={ui.events} value={String(events.length)} />
          <Metric icon={<Terminal size={13} />} label={ui.tokens} value={tokenTotal ? tokenTotal.toLocaleString() : '—'} />
          <Metric icon={<Clock3 size={13} />} label={ui.run} value={compactId(selection.runId)} />
          <Metric icon={<Bot size={13} />} label={ui.status} value={statusLabel(runStatus, locale)} />
        </div>
        {canStop && (
          <div className="mt-3 flex gap-2">
            <button className="flex flex-1 items-center justify-center gap-1.5 rounded-lg border border-rose-200/10 py-2 text-[11px] font-semibold text-rose-200/80 hover:bg-rose-300/10" onClick={onStop}><Square size={13} fill="currentColor" strokeWidth={0} aria-hidden="true" />{locale === 'zh' ? '结束任务' : 'End task'}</button>
          </div>
        )}
      </div>
      <div ref={traceScrollRef} onScroll={handleTraceScroll} className="trace-scroll min-h-0 flex-1 overflow-y-auto overscroll-contain p-3">
        {error && (
          <div className="trace-load-error" role="alert">
            <span>{error}</span>
            <button type="button" onClick={onRetry}>{ui.retry}</button>
          </div>
        )}
        {traceItems.length === 0 ? (
          <div className="trace-empty flex h-full flex-col items-center justify-center px-5 text-center text-slate-600" role={isLoading ? 'status' : undefined}>
            {isLoading ? <RefreshCw size={20} className="mb-3 animate-spin opacity-60" aria-hidden="true" /> : <Activity size={24} className="mb-3 opacity-50" />}
            <p className="text-xs leading-5">{error ? '' : isLoading ? ui.loadingEventLog : ui.emptyTrace}</p>
          </div>
        ) : (
          <div className="trace-list relative space-y-1 before:absolute before:bottom-3 before:left-[0.7rem] before:top-3 before:w-px before:bg-white/[0.08]">
            {traceItems.map(({ event, eventCount }) => {
              const open = expandedEvents[event.eventId];
              const summary = eventText(event, locale);
              const authorizationRequestBodyRaw =
                typeof event.data.authorizationRequestBodyRaw === 'string'
                  ? event.data.authorizationRequestBodyRaw
                  : null;
              const authorizationResponseBody = event.data.authorizationResponseBody;
              const eventDetails = { ...event.data };
              delete eventDetails.authorizationRequestBodyRaw;
              delete eventDetails.authorizationRequestBody;
              delete eventDetails.authorizationResponseBody;
              return (
                <div key={event.eventId} className="trace-event relative pl-7">
                  <div className={`trace-dot absolute left-[0.43rem] top-3 h-2.5 w-2.5 rounded-full border-2 border-[#101115] ${event.lifecycle === 'failed' ? 'bg-rose-400' : event.type.startsWith('tool.') ? 'bg-amber-300' : event.type.startsWith('agent.') ? 'bg-cyan-300' : 'bg-slate-500'}`} />
                  <button className="trace-event-button w-full rounded-lg px-2.5 py-2 text-left hover:bg-white/[0.045]" onClick={() => onToggleEvent(event.eventId)}>
                    <div className="flex items-center gap-2">
                      {open ? <ChevronDown size={12} className="shrink-0 text-slate-600" /> : <ChevronRight size={12} className="shrink-0 text-slate-600" />}
                      <span className="trace-event-label min-w-0 flex-1 truncate text-xs font-medium text-slate-300">{prettyEvent(event, locale)}</span>
                      {eventCount > 1 && <span className="trace-event-count shrink-0 rounded bg-cyan-300/[0.08] px-1.5 py-0.5 text-[9px] text-cyan-200/70">{eventCount} chunks</span>}
                      <span className="trace-event-time shrink-0 font-mono text-[10px] text-slate-700">{formatTime(event.timestamp, locale)}</span>
                    </div>
                    {summary && !open && <div className="trace-event-summary mt-1 truncate pl-5 text-[10px] text-slate-600">{summary}</div>}
                  </button>
                  {open && (
                    <div className="trace-event-detail space-y-2 px-2 pb-2 pl-5">
                      {authorizationRequestBodyRaw && (
                        <section>
                          <div className="mb-1 text-[10px] font-semibold text-slate-400">
                            {locale === 'en' ? 'Decision model request body (raw)' : '决策模型请求体原文'}
                          </div>
                          <pre className="trace-event-request-body rounded-md bg-black/20 p-2 font-mono text-[10px] leading-5 text-slate-500">
                            {authorizationRequestBodyRaw}
                          </pre>
                        </section>
                      )}
                      {authorizationResponseBody != null && (
                        <section>
                          <div className="mb-1 text-[10px] font-semibold text-slate-400">
                            {locale === 'en' ? 'Decision model response' : '决策模型返回内容'}
                          </div>
                          <pre className="max-h-48 overflow-auto rounded-md bg-black/20 p-2 font-mono text-[10px] leading-5 text-slate-500">
                            {JSON.stringify(authorizationResponseBody, null, 2)}
                          </pre>
                        </section>
                      )}
                      <div className="mb-1 text-[10px] font-semibold text-slate-400">
                        {event.type === 'tool.authorization_decided' ? (locale === 'en' ? 'Harness decision' : 'Harness 最终判定') : (locale === 'en' ? 'Event details' : '事件详情')}
                      </div>
                      <pre className="max-h-48 overflow-auto rounded-md bg-black/20 p-2 font-mono text-[10px] leading-5 text-slate-500">
                        {JSON.stringify(eventDetails, null, 2)}
                      </pre>
                    </div>
                  )}
                </div>
              );
            })}
            <div aria-hidden="true" />
          </div>
        )}
      </div>
    </aside>
  );
}

function Metric({ icon, label, value }: { icon: React.ReactNode; label: string; value: string }) {
  return <div className="trace-metric rounded-lg border border-white/[0.06] bg-white/[0.025] px-2.5 py-2"><div className="trace-metric-label flex items-center gap-1.5 text-[10px] text-slate-600">{icon}{label}</div><div className="trace-metric-value mt-1 truncate font-mono text-[11px] text-slate-300">{value}</div></div>;
}

function SettingsModal({
  harnessToken,
  cloudAppearanceState,
  cloudToolSettingsState,
  cloudRuntimeState,
  settings,
  hostLocale,
  agentos,
  harnessEngine,
  onReconnect,
  onRefreshCatalog,
  onRefreshModels,
  isRefreshingModels,
  onClose,
  onSetToolEnabled,
  onSave,
}: {
  harnessToken: string;
  cloudAppearanceState: 'loading' | 'ready' | 'error';
  cloudToolSettingsState: 'loading' | 'ready' | 'error';
  cloudRuntimeState: 'loading' | 'ready' | 'error';
  settings: HarnessSettings;
  hostLocale: UiLocale | null;
  agentos: AgentOSConnectionSnapshot;
  harnessEngine: HarnessEngineId;
  onReconnect: () => void | Promise<void>;
  onRefreshCatalog: () => void | Promise<void>;
  onRefreshModels: () => void | Promise<void>;
  isRefreshingModels: boolean;
  onClose: () => void;
  onSetToolEnabled: (tool: AgentOSConnectionSnapshot['tools'][number], enabled: boolean, disabledToolIds: string[]) => Promise<void>;
  onSave: (settings: HarnessSettings) => void | Promise<void>;
}) {
  const [draft, setDraft] = useState(() => normalizeSettings(settings));
  useEffect(() => {
    if (cloudAgentOSGateway) {
      setDraft((current) => ({...current, appearance: settings.appearance}));
    }
  }, [settings.appearance.language, settings.appearance.theme]);
  const [activeTab, setActiveTab] = useState<'appearance' | 'llm' | 'tools' | 'connection' | 'decision-model' | 'vision-model' | 'runtime' | 'skills'>('appearance');
  const [editingLlmId, setEditingLlmId] = useState<string | null>(() =>
    draft.llms.find((profile) => profile.id === draft.activeLlmId)?.source === 'manual' ? draft.activeLlmId : null,
  );
  const [pendingDeleteLlmId, setPendingDeleteLlmId] = useState<string | null>(null);
  const [catalogRefreshing, setCatalogRefreshing] = useState(false);
  const [settingsSaving, setSettingsSaving] = useState(false);
  const [settingsSaveError, setSettingsSaveError] = useState<string | null>(null);
  const [toolPreferenceSaving, setToolPreferenceSaving] = useState(false);
  const [remoteMode, setRemoteMode] = useState<boolean | null>(null);
  useEffect(() => {
    setDraft((current) => ({
      ...current,
      disabledToolIds: settings.disabledToolIds,
    }));
  }, [settings.disabledToolIds]);
  useEffect(() => {
    void getHarnessAccessMode().then((mode) => setRemoteMode(mode === 'remote')).catch(() => {});
  }, []);
  useEffect(() => {
    if (cloudAgentOSGateway) {
      const {approvalMode, decisionModelId, systemOneToolSelectionEnabled, visionMode, visionModelId} = settings;
      setDraft((current) => ({...current, approvalMode, decisionModelId, systemOneToolSelectionEnabled, visionMode, visionModelId}));
    }
  }, [settings.approvalMode, settings.decisionModelId, settings.systemOneToolSelectionEnabled, settings.visionMode, settings.visionModelId]);
  const [approvalPolicyOpen, setApprovalPolicyOpen] = useState(false);
  const approvalPolicyMenuRef = useRef<HTMLDivElement>(null);
  const approvalPolicyButtonRef = useRef<HTMLButtonElement>(null);
  const locale = resolveLocale(draft.appearance.language, hostLocale);
  const ui = uiCopy[locale];
  const selectedLlm = activeLlm(draft);
  const hasSelectedLlm = isSelectedLlm(selectedLlm);
  const decisionModelAvailable = harnessEngine === 'agentos';
  const systemOneDescription = decisionModelAvailable
    ? ui.systemOneDescription
    : ui.systemOneInactiveEngine(harnessEngineLabel(harnessEngine, locale));
  const approvalPolicyOptions = [
    { value: 'onRisk', label: ui.onRisk },
    { value: 'ask', label: ui.ask },
    ...(!cloudAgentOSGateway ? [{ value: 'fullAccess', label: ui.fullAccess } as const] : []),
  ] as const;
  const selectedApprovalPolicy = approvalPolicyOptions.find((option) => option.value === draft.approvalMode) ?? approvalPolicyOptions[0];
  const agentosModelEndpoint = agentOSModelExecutionEndpoint(agentos.gatewayUrl);
  const selectedDecisionModel = agentos.decisionModels.find((model) => model.id === draft.decisionModelId);
  const engineModels = orderedChatModels(agentos.models.filter((model) => supportsEngineProtocol(model, harnessEngine)));
  const visionModels = agentos.models.filter((model) => supportsEngineProtocol(model) && supportsImageInput(model) && model.output.includes('text') && draft.llms.some((profile) => profile.enabled && matchesAgentOSModel(profile, model.id)));
  const visionModelUnavailable = draft.visionMode === 'model' ? !visionModels.some((model) => model.id === draft.visionModelId) : visionModels.length === 0;
  const agentosModelGroups = modelOrigins
    .map((origin) => ({
      origin,
      label: modelOriginLabel(origin, ui),
      models: engineModels.filter((model) => agentOSModelOrigin(model) === origin),
    }))
    .filter((group) => group.models.length > 0);
  const decisionModelIds = new Set(agentos.decisionModels.map((model) => model.id));
  const unavailableAgentOSProfiles = draft.llms.filter((profile) =>
    profile.source === 'agentos' &&
    !decisionModelIds.has(profile.agentosModelId || profile.model) &&
    !agentos.models.some((model) => matchesAgentOSModel(profile, model.id)),
  );

  useEffect(() => {
    if (!approvalPolicyOpen) return;
    const closeOnOutsideClick = (event: PointerEvent) => {
      if (!approvalPolicyMenuRef.current?.contains(event.target as Node)) {
        setApprovalPolicyOpen(false);
      }
    };
    window.addEventListener('pointerdown', closeOnOutsideClick);
    return () => window.removeEventListener('pointerdown', closeOnOutsideClick);
  }, [approvalPolicyOpen]);

  const updateLlm = (llmId: string, patch: Partial<LlmProfile>) => {
    setDraft((current) => ({
      ...current,
      llms: current.llms.map((profile) => profile.id === llmId ? { ...profile, ...patch } : profile),
    }));
  };

  const addLlm = () => {
    const profile: LlmProfile = {
      ...defaultLlmProfile,
      id: id('llm'),
      name: `${ui.llm} ${draft.llms.length + 1}`,
      endpoint: 'http://127.0.0.1:1234/v1',
      model: 'local-model',
    };
    setDraft((current) => ({ ...current, llms: [...current.llms, profile], activeLlmId: profile.id }));
    setEditingLlmId(profile.id);
    setActiveTab('llm');
  };

  const addAgentOSModel = (model: AgentOSConnectionSnapshot['models'][number]) => {
    const existing = draft.llms.find((profile) => profile.source === 'agentos' && profile.agentosModelId === model.id);
    if (existing) {
      setDraft((current) => ({ ...current, activeLlmId: existing.id }));
      setEditingLlmId(null);
      return;
    }
    const profile = profileForAgentOSModel(model, agentosModelEndpoint);
    setDraft((current) => ({ ...current, llms: [...current.llms, profile], activeLlmId: profile.id }));
    setEditingLlmId(null);
  };

  const setAgentOSToolEnabled = async (
    tool: AgentOSConnectionSnapshot['tools'][number],
    enabled: boolean,
  ) => {
    const preferenceId = agentOSToolPreferenceId(tool);
    const previousIds = draft.disabledToolIds;
    const nextIds = enabled
      ? previousIds.filter((item) => item !== preferenceId && item !== tool.id)
      : [...new Set([...previousIds.filter((item) => item !== tool.id), preferenceId])];
    setDraft((current) => ({ ...current, disabledToolIds: nextIds }));
    setSettingsSaveError(null);
    setToolPreferenceSaving(true);
    try {
      await onSetToolEnabled(tool, enabled, nextIds);
    } catch (cause) {
      setDraft((current) => ({ ...current, disabledToolIds: previousIds }));
      setSettingsSaveError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setToolPreferenceSaving(false);
    }
  };

  const refreshToolCatalog = async () => {
    if (catalogRefreshing) return;
    setCatalogRefreshing(true);
    try {
      await onRefreshCatalog();
    } finally {
      setCatalogRefreshing(false);
    }
  };

  const saveSettings = async () => {
    if (settingsSaving) return;
    setSettingsSaving(true);
    setSettingsSaveError(null);
    try {
      await onSave(normalizeSettings(draft));
    } catch (cause) {
      setSettingsSaveError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setSettingsSaving(false);
    }
  };

  const setAgentOSModelEnabled = (model: AgentOSConnectionSnapshot['models'][number], enabled: boolean) => {
    setDraft((current) => {
      const existing = current.llms.find((profile) => matchesAgentOSModel(profile, model.id));
      if (!existing && !enabled) return current;
      const nextProfile: LlmProfile = existing
        ? {
            ...existing,
            name: agentOSModelAlias(model),
            source: 'agentos',
            agentosModelId: model.id,
            endpoint: agentosModelEndpoint,
            model: model.id,
            enabled,
            contextWindowSize: model.contextWindowSize || existing.contextWindowSize,
            stream: model.capabilities.stream,
            reasoning: model.capabilities.reasoning,
          }
        : { ...profileForAgentOSModel(model, agentosModelEndpoint), enabled };
      const llms = existing
        ? current.llms.map((profile) => profile.id === existing.id ? nextProfile : profile)
        : [...current.llms, nextProfile];
      const activeLlmId = current.activeLlmId === nextProfile.id && !enabled
        ? llms.find((profile) => profile.enabled)?.id || ''
        : current.activeLlmId;
      return normalizeSettings({ ...current, llms, activeLlmId });
    });
  };

  const setLlmEnabled = (llmId: string, enabled: boolean) => {
    setDraft((current) => {
      const llms = current.llms.map((profile) => profile.id === llmId ? { ...profile, enabled } : profile);
      const activeLlmId = current.activeLlmId === llmId && !enabled
        ? llms.find((profile) => profile.enabled)?.id || ''
        : current.activeLlmId;
      return normalizeSettings({ ...current, llms, activeLlmId });
    });
  };

  const removeLlm = (llmId: string) => {
    if (draft.llms.length <= 1) return;
    setPendingDeleteLlmId(llmId);
  };

  const confirmRemoveLlm = () => {
    const llmId = pendingDeleteLlmId;
    if (!llmId) return;
    const remaining = draft.llms.filter((profile) => profile.id !== llmId);
    if (!remaining.length) return;
    const nextActiveId = draft.activeLlmId === llmId ? remaining[0].id : draft.activeLlmId;
    setDraft((current) => ({ ...current, llms: remaining, activeLlmId: nextActiveId }));
    if (editingLlmId === llmId) setEditingLlmId(null);
    setPendingDeleteLlmId(null);
  };

  const tabs = [
    { id: 'appearance' as const, label: ui.appearance, description: ui.appearanceDescription, icon: <Palette size={15} /> },
    { id: 'llm' as const, label: ui.llm, description: ui.llmDescription, icon: <Cpu size={15} /> },
    { id: 'decision-model' as const, label: ui.systemOne, description: ui.systemOneDescription, icon: <Sparkles size={15} /> },
    { id: 'vision-model' as const, label: ui.visionModel, description: ui.visionDescription, icon: <ImageIcon size={15} /> },
    { id: 'skills' as const, label: locale === 'zh' ? '技能' : 'Skills', description: locale === 'zh' ? '目录、选择与自动匹配' : 'Library and selection', icon: <BookOpen size={15} /> },
    { id: 'tools' as const, label: ui.tools, description: ui.toolsDescription, icon: <Wrench size={15} /> },
    { id: 'connection' as const, label: ui.connection, description: ui.connectionDescription, icon: <RefreshCw size={15} /> },
    { id: 'runtime' as const, label: ui.runtime, description: ui.runtimeDescription, icon: <SlidersHorizontal size={15} /> },
  ];

  return (
    <div className="settings-overlay fixed inset-0 z-50 flex items-center justify-center bg-black/70 p-2 backdrop-blur-sm sm:p-6" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}>
      <div className="settings-dialog flex h-[min(672px,calc(100dvh-1rem))] w-full max-w-4xl flex-col overflow-hidden rounded-2xl border border-white/[0.1] bg-[#14161b] shadow-2xl sm:aspect-[4/3] sm:h-auto sm:max-h-[calc(100dvh-3rem)]">
        <div className="settings-header flex shrink-0 items-start justify-between border-b border-white/[0.07] px-5 py-4 sm:px-7">
          <div>
            <h2 className="text-base font-semibold text-slate-100">{ui.settingsTitle}</h2>
            <p className="mt-1 text-xs text-slate-500">{ui.settingsDescription}</p>
          </div>
          <button className="rounded-lg p-2 text-slate-500 hover:bg-white/[0.06] hover:text-slate-100" onClick={onClose} aria-label={ui.close}><X size={17} /></button>
        </div>

        <div className="grid min-h-0 flex-1 grid-rows-[auto_minmax(0,1fr)] overflow-hidden md:grid-rows-1 md:grid-cols-[13rem_minmax(0,1fr)]">
          <nav className="settings-nav min-h-0 flex gap-1 overflow-x-auto overflow-y-hidden border-b border-white/[0.07] p-3 md:flex-col md:overflow-x-hidden md:overflow-y-auto md:border-b-0 md:border-r md:p-4">
            {tabs.map((tab) => (
              <button
                key={tab.id}
                className={`settings-tab flex min-w-max items-center gap-2.5 rounded-xl px-3 py-2.5 text-left transition md:items-start ${activeTab === tab.id ? 'settings-tab--active bg-cyan-300/[0.1] text-cyan-100' : 'text-slate-400 hover:bg-white/[0.05] hover:text-slate-200'}`}
                onClick={() => setActiveTab(tab.id)}
                title={tab.description}
                aria-label={`${tab.label} · ${tab.description}`}
              >
                <span className="mt-0.5">{tab.icon}</span>
                <span>
                  <span className="block text-xs font-semibold">{tab.label}</span>
                </span>
              </button>
            ))}
          </nav>

          <div className="min-h-0 overflow-y-auto px-5 py-4 sm:px-7 sm:py-5">
            {activeTab === 'skills' && <SkillLibraryPanel token={harnessToken} zh={locale === 'zh'} />}
            {activeTab === 'appearance' && (
              <div>
                {cloudAppearanceState !== 'ready' && (
                  <p role={cloudAppearanceState === 'error' ? 'alert' : 'status'} className="mb-3 text-xs text-slate-400">
                    {cloudAppearanceState === 'error'
                      ? locale === 'zh' ? '读取账号外观设置失败，请刷新页面重试。' : 'Could not load your appearance settings. Refresh to retry.'
                      : locale === 'zh' ? '正在读取账号外观设置…' : 'Loading your appearance settings…'}
                  </p>
                )}
                <div className="mb-5 flex items-center gap-3">
                  <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-violet-300/10 text-violet-200"><Palette size={19} /></div>
                  <div><h3 className="text-sm font-semibold text-slate-100">{ui.appearance}</h3><p className="mt-1 text-xs text-slate-500">{ui.appearanceDescription}</p></div>
                </div>
                <SettingRow label={ui.language} description={ui.languageDescription} className="md:grid-cols-[minmax(13rem,0.8fr)_minmax(20rem,1.2fr)] lg:grid-cols-[minmax(14rem,0.8fr)_minmax(22rem,1.2fr)]">
                  <div className="grid min-w-0 grid-cols-3 gap-2">
                    {([
                      { value: 'system' as const, label: ui.followSystem, icon: <Laptop size={14} /> },
                      { value: 'en' as const, label: ui.english, icon: <Globe2 size={14} /> },
                      { value: 'zh' as const, label: ui.chinese, icon: <Globe2 size={14} /> },
                    ] satisfies Array<{ value: LanguagePreference; label: string; icon: React.ReactNode }>).map((option) => (
                      <button key={option.value} disabled={cloudAppearanceState !== 'ready'} className={`flex min-w-0 items-center justify-center gap-1.5 whitespace-nowrap rounded-lg border px-2 py-2 text-xs transition ${draft.appearance.language === option.value ? 'border-cyan-300/35 bg-cyan-300/10 text-cyan-100' : 'border-white/[0.08] text-slate-500 hover:bg-white/[0.05] hover:text-slate-300'}`} onClick={() => setDraft((current) => ({ ...current, appearance: { ...current.appearance, language: option.value } }))}>
                        {option.icon}{option.label}
                      </button>
                    ))}
                  </div>
                </SettingRow>
                <SettingRow label={ui.theme} description={ui.themeDescription} className="md:grid-cols-[minmax(13rem,0.8fr)_minmax(20rem,1.2fr)] lg:grid-cols-[minmax(14rem,0.8fr)_minmax(22rem,1.2fr)]">
                  <div className="grid min-w-0 grid-cols-3 gap-2">
                    {([
                      { value: 'system' as const, label: ui.followSystem, icon: <Laptop size={14} /> },
                      { value: 'light' as const, label: ui.light, icon: <Sun size={14} /> },
                      { value: 'dark' as const, label: ui.dark, icon: <Moon size={14} /> },
                    ] satisfies Array<{ value: ThemePreference; label: string; icon: React.ReactNode }>).map((option) => (
                      <button key={option.value} disabled={cloudAppearanceState !== 'ready'} className={`flex min-w-0 items-center justify-center gap-1.5 whitespace-nowrap rounded-lg border px-2 py-2 text-xs transition ${draft.appearance.theme === option.value ? 'border-cyan-300/35 bg-cyan-300/10 text-cyan-100' : 'border-white/[0.08] text-slate-500 hover:bg-white/[0.05] hover:text-slate-300'}`} onClick={() => setDraft((current) => ({ ...current, appearance: { ...current.appearance, theme: option.value } }))}>
                        {option.icon}{option.label}
                      </button>
                    ))}
                  </div>
                </SettingRow>
              </div>
            )}

            {activeTab === 'llm' && (
              <div>
                <div className="mb-5 flex items-start justify-between gap-4">
                  <div className="flex items-center gap-3">
                    <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-cyan-300/10 text-cyan-200"><Cpu size={19} /></div>
                    <div><h3 className="text-sm font-semibold text-slate-100">{ui.llm}</h3><p className="mt-1 text-xs text-slate-500">{ui.llmDescription}</p></div>
                  </div>
                  <div className="flex shrink-0 items-center gap-2">
                    <button
                      type="button"
                      className="button-secondary settings-refresh-button"
                      onClick={() => void onRefreshModels()}
                      disabled={isRefreshingModels}
                      aria-label={ui.refreshCatalog}
                      title={ui.refreshCatalog}
                    >
                      <RefreshCw size={15} className={isRefreshingModels ? 'animate-spin' : undefined} />
                    </button>
                  </div>
                </div>
                <section className="mb-5">
                  <div className="mb-3 flex items-start justify-between gap-3">
                    <div>
                      <h4 className="text-xs font-semibold text-slate-300">{ui.modelPool}</h4>
                      <p className="mt-1 text-[10px] leading-4 text-slate-500">{agentos.status === 'connected' ? ui.agentosModelsHint : ui.noAgentOSModels}</p>
                    </div>
                    <span className={`rounded-full px-2 py-1 text-[10px] ${agentos.status === 'connected' ? 'bg-emerald-300/10 text-emerald-200' : 'bg-amber-300/10 text-amber-200'}`}>{agentOSStatusLabel(agentos.status, locale)}</span>
                  </div>
                  {engineModels.length === 0 ? (
                    <div className="rounded-lg border border-dashed border-white/[0.08] px-3 py-4 text-center text-[11px] text-slate-600">{agentos.status === 'connected' ? ui.noAvailableModels : ui.noAgentOSModels}</div>
                  ) : (
                    <div className="space-y-4">
                      {agentosModelGroups.map((group) => (
                        <section key={group.origin} aria-label={group.label}>
                          <h5 className="model-origin-group-title mb-2 px-0.5">{group.label}</h5>
                          <div className="divide-y divide-white/[0.06] rounded-xl border border-white/[0.07]">
                            {group.models.map((model) => {
                              const configured = draft.llms.find((profile) => matchesAgentOSModel(profile, model.id));
                              const isEnabled = configured?.enabled ?? false;
                              const alias = agentOSModelAlias(model);
                              const modelName = agentOSModelName(model);
                              const badge = agentOSModelBadge(model, ui);
                              return (
                                <div key={model.id} className="flex items-center justify-between gap-4 px-3 py-3 first:rounded-t-xl last:rounded-b-xl">
                                  <div className="min-w-0 flex-1">
                                    <div className="flex min-w-0 items-center gap-2">
                                      <span className="truncate text-xs font-semibold text-slate-200">{alias}</span>
                                      {modelEndpointForEngine(model, harnessEngine) === '/v1/responses' && (
                                        <ModelCatalogBadge badge={{ label: 'Responses' }} />
                                      )}
                                      {badge && <ModelCatalogBadge badge={badge} />}
                                      {configured?.id === draft.activeLlmId && <span className="shrink-0 rounded-full bg-cyan-300/10 px-1.5 py-0.5 text-[9px] font-medium text-cyan-200">{ui.active}</span>}
                                    </div>
                                    {modelName && <div className="mt-1 truncate text-[10px] text-slate-500">{modelName}</div>}
                                    <div className="mt-2 flex flex-wrap gap-1.5 text-[9px] text-slate-500">
                                      {model.contextWindowSize && <span className="rounded bg-white/[0.05] px-1.5 py-1">{model.contextWindowSize.toLocaleString()} ctx</span>}
                                      {model.capabilities.stream && <span className="rounded bg-white/[0.05] px-1.5 py-1">stream</span>}
                                      {model.capabilities.tool_call && <span className="rounded bg-white/[0.05] px-1.5 py-1">tools</span>}
                                      {model.capabilities.reasoning && <span className="rounded bg-violet-300/10 px-1.5 py-1 text-violet-200">reasoning</span>}
                                      <span className="rounded bg-white/[0.05] px-1.5 py-1">{ui.modelInputModalities}: {formatModelModalities(model.capabilities.vision ? [...model.input, 'image'] : model.input, locale)}</span>
                                      <span className="rounded bg-white/[0.05] px-1.5 py-1">{ui.modelOutputModalities}: {formatModelModalities(model.output, locale)}</span>
                                    </div>
                                  </div>
                                  <input
                                    type="checkbox"
                                    role="switch"
                                    className="settings-switch shrink-0"
                                    checked={isEnabled}
                                    aria-label={ui.toggleModel(alias)}
                                    onChange={(event) => setAgentOSModelEnabled(model, event.target.checked)}
                                  />
                                </div>
                              );
                            })}
                          </div>
                        </section>
                      ))}
                    </div>
                  )}
                </section>

                {unavailableAgentOSProfiles.length > 0 && (
                  <section className="mb-5">
                    <h4 className="model-origin-group-title mb-2 px-0.5">{ui.notInCatalog}</h4>
                    <div className="divide-y divide-white/[0.06] rounded-xl border border-white/[0.07]">
                      {unavailableAgentOSProfiles.map((profile) => (
                        <div key={profile.id} className="flex items-center justify-between gap-4 px-3 py-3 first:rounded-t-xl last:rounded-b-xl">
                          <div className="min-w-0 flex-1">
                            <div className="truncate text-xs font-semibold text-slate-400">{profile.name}</div>
                            <div className="mt-1 truncate text-[10px] text-amber-200/70">{profile.model}</div>
                          </div>
                          <input
                            type="checkbox"
                            role="switch"
                            className="settings-switch shrink-0"
                            checked={profile.enabled}
                            aria-label={ui.toggleModel(profile.name)}
                            onChange={(event) => setLlmEnabled(profile.id, event.target.checked)}
                          />
                        </div>
                      ))}
                    </div>
                  </section>
                )}

                {!cloudAgentOSGateway && draft.llms.some((profile) => profile.source === 'manual') && (
                  <section>
                    <h4 className="model-origin-group-title mb-2 px-0.5">{ui.manualModels}</h4>
                    <div className="divide-y divide-white/[0.06] rounded-xl border border-white/[0.07]">
                      {draft.llms.filter((profile) => profile.source === 'manual').map((profile) => (
                        <div key={profile.id} className="border-white/[0.06] first:rounded-t-xl last:rounded-b-xl">
                          <div className="flex items-center gap-3 px-3 py-3">
                            <div className="min-w-0 flex-1">
                              <div className="flex min-w-0 items-center gap-2">
                                <span className="truncate text-xs font-semibold text-slate-200">{profile.name}</span>
                                {draft.activeLlmId === profile.id && <span className="shrink-0 rounded-full bg-cyan-300/10 px-1.5 py-0.5 text-[9px] font-medium text-cyan-200">{ui.active}</span>}
                              </div>
                              <div className="mt-1 truncate text-[10px] text-slate-500">{profile.model} · {profile.endpoint}</div>
                              <div className="mt-2 flex flex-wrap gap-1.5 text-[9px] text-slate-500">
                                {profile.contextWindowSize && <span className="rounded bg-white/[0.05] px-1.5 py-1">{profile.contextWindowSize.toLocaleString()} ctx</span>}
                                {profile.stream && <span className="rounded bg-white/[0.05] px-1.5 py-1">stream</span>}
                                {profile.reasoning && <span className="rounded bg-violet-300/10 px-1.5 py-1 text-violet-200">reasoning</span>}
                              </div>
                            </div>
                            <div className="flex shrink-0 items-center gap-1">
                              <button className="rounded-lg p-2 text-slate-500 hover:bg-white/[0.06] hover:text-slate-200" onClick={() => setEditingLlmId(editingLlmId === profile.id ? null : profile.id)} aria-label={`${ui.edit} ${profile.name}`} title={ui.edit}><Pencil size={14} /></button>
                              {draft.llms.length > 1 && <button className="rounded-lg p-2 text-slate-500 hover:bg-rose-300/10 hover:text-rose-200" onClick={() => removeLlm(profile.id)} aria-label={`${ui.delete} ${profile.name}`} title={ui.delete}><Trash2 size={14} /></button>}
                              <input
                                type="checkbox"
                                role="switch"
                                className="settings-switch ml-1"
                                checked={profile.enabled}
                                aria-label={ui.toggleModel(profile.name)}
                                onChange={(event) => setLlmEnabled(profile.id, event.target.checked)}
                              />
                            </div>
                          </div>
                          {editingLlmId === profile.id && (
                            <div className="grid gap-4 border-t border-white/[0.07] px-3 pb-4 pt-3 sm:grid-cols-2">
                              <label className="sm:col-span-2"><span className="label">{ui.llmName}</span><input className="field mt-2" value={profile.name} onChange={(event) => updateLlm(profile.id, { name: event.target.value })} placeholder={ui.llmNamePlaceholder} /></label>
                              <label className="sm:col-span-2"><span className="label">{ui.endpoint}</span><input className="field mt-2" value={profile.endpoint} onChange={(event) => updateLlm(profile.id, { endpoint: event.target.value })} placeholder="https://api.deepseek.com/v1" /></label>
                              <label className="sm:col-span-2"><span className="label">{ui.modelName}</span><input className="field mt-2" value={profile.model} onChange={(event) => updateLlm(profile.id, { model: event.target.value })} placeholder="deepseek-chat" /></label>
                              <label><span className="label">{ui.maxTokens}</span><input className="field mt-2" type="number" min="128" value={profile.maxTokens} onChange={(event) => updateLlm(profile.id, { maxTokens: Number(event.target.value) })} /></label>
                              <label><span className="label">{ui.contextWindow}</span><input className="field mt-2" type="number" min="1024" value={profile.contextWindowSize} onChange={(event) => updateLlm(profile.id, { contextWindowSize: Number(event.target.value) })} /></label>
                              <label><span className="label">{ui.temperature}</span><input className="field mt-2" type="number" min="0" max="2" step="0.1" value={profile.temperature} onChange={(event) => updateLlm(profile.id, { temperature: Number(event.target.value) })} /></label>
                              <label><span className="label">{ui.topP}</span><input className="field mt-2" type="number" min="0" max="1" step="0.05" value={profile.topP} onChange={(event) => updateLlm(profile.id, { topP: Number(event.target.value) })} /></label>
                              <label className="flex items-center gap-2 text-xs text-slate-400"><input type="checkbox" className="h-4 w-4 accent-cyan-300" checked={profile.stream} onChange={(event) => updateLlm(profile.id, { stream: event.target.checked })} />{ui.streaming}</label>
                              <label className="flex items-center gap-2 text-xs text-slate-400"><input type="checkbox" className="h-4 w-4 accent-cyan-300" checked={profile.reasoning} onChange={(event) => updateLlm(profile.id, { reasoning: event.target.checked })} />{ui.reasoning}</label>
                            </div>
                          )}
                        </div>
                      ))}
                    </div>
                  </section>
                )}
                {engineModels.length === 0 && !draft.llms.some((profile) => profile.source === 'manual') && (
                  <div className="rounded-xl border border-dashed border-white/10 px-4 py-8 text-center text-xs text-slate-600">{ui.noLlm}</div>
                )}
              </div>
            )}

            {activeTab === 'tools' && (
              <div>
                <div className="mb-5 flex items-start justify-between gap-4">
                  <div className="flex items-center gap-3">
                    <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-amber-300/10 text-amber-200"><Wrench size={19} /></div>
                    <div><h3 className="text-sm font-semibold text-slate-100">{ui.tools}</h3><p className="mt-1 text-xs text-slate-500">{ui.toolsDescription}</p></div>
                  </div>
                  <button
                    type="button"
                    className="button-secondary settings-refresh-button"
                    onClick={() => void refreshToolCatalog()}
                    disabled={catalogRefreshing}
                    aria-label={ui.refreshCatalog}
                    title={ui.refreshCatalog}
                  ><RefreshCw size={15} className={catalogRefreshing ? 'animate-spin' : ''} aria-hidden="true" /></button>
                </div>

                {remoteMode && <p className="mb-5 rounded-xl border border-cyan-300/10 bg-cyan-300/[0.04] p-3 text-xs text-cyan-100">{ui.remoteToolsDescription}</p>}
                {agentos.toolCatalogError && <p role="alert" className="mb-4 text-xs text-rose-300">{agentos.toolCatalogError}</p>}
                {cloudToolSettingsState === 'error' && <p role="alert" className="mb-4 text-xs text-rose-300">{locale === 'zh' ? '读取工具开关失败，请刷新页面重试。' : 'Could not load your tool preferences. Refresh the page to retry.'}</p>}
                {cloudAgentOSGateway || remoteMode === false ? (
                  <>
                    <div className="mb-3 flex items-center justify-between gap-3">
                      <div className="text-xs font-semibold text-slate-300">{ui.selected} ({agentos.tools.filter((tool) => !draft.disabledToolIds.includes(agentOSToolPreferenceId(tool)) && !draft.disabledToolIds.includes(tool.id)).length})</div>
                      <span className={`rounded-full px-2 py-1 text-[10px] ${agentos.status === 'connected' ? 'bg-emerald-300/10 text-emerald-200' : 'bg-amber-300/10 text-amber-200'}`}>{agentOSStatusLabel(agentos.status, locale)}</span>
                    </div>
                    {agentos.tools.length === 0 ? (
                      <div className="rounded-xl border border-dashed border-white/[0.08] px-4 py-8 text-center text-xs text-slate-600">{ui.noAgentOSTools}</div>
                    ) : (
                      <div className="divide-y divide-white/[0.06] rounded-xl border border-white/[0.07]">
                        {agentos.tools.map((tool) => {
                          const name = tool.server?.name || tool.alias || ui.openTool;
                          const description = typeof tool.description === 'string' ? tool.description : undefined;
                          const isEnabled = !draft.disabledToolIds.includes(agentOSToolPreferenceId(tool)) && !draft.disabledToolIds.includes(tool.id);
                          return (
                            <div key={tool.id} className="flex items-center justify-between gap-4 px-3 py-3 first:rounded-t-xl last:rounded-b-xl">
                              <div className="min-w-0 flex-1">
                                <div className="truncate text-xs font-semibold text-slate-200">{name}</div>
                                {description && <div className="mt-1 truncate text-[10px] text-slate-500">{description}</div>}
                                <div className="mt-1 truncate font-mono text-[10px] text-slate-600">{tool.id}{tool.status ? ` · ${tool.status}` : ''}</div>
                              </div>
                              <input
                                type="checkbox"
                                role="switch"
                                className="settings-switch shrink-0"
                                checked={isEnabled}
                                aria-label={ui.toggleTool(name)}
                                disabled={toolPreferenceSaving || cloudToolSettingsState !== 'ready'}
                                onChange={(event) => void setAgentOSToolEnabled(tool, event.target.checked)}
                              />
                            </div>
                          );
                        })}
                      </div>
                    )}
                  </>
                ) : (
                  <>
                    <div className="mb-3 flex items-center justify-between gap-3">
                      <div className="text-xs font-semibold text-slate-300">{ui.openTool}</div>
                      <div className="flex items-center gap-2">
                        <span className="text-[10px] text-slate-600">{agentos.tools.length}</span>
                        <span className={`rounded-full px-2 py-1 text-[10px] ${agentos.status === 'connected' ? 'bg-emerald-300/10 text-emerald-200' : 'bg-amber-300/10 text-amber-200'}`}>{agentOSStatusLabel(agentos.status, locale)}</span>
                      </div>
                    </div>
                    {agentos.tools.length === 0 ? (
                      <div className="rounded-xl border border-dashed border-white/[0.08] px-4 py-8 text-center text-xs text-slate-600">{ui.noAgentOSTools}</div>
                    ) : (
                      <div className="space-y-2">
                        {agentos.tools.map((tool) => {
                          const preferenceId = agentOSToolPreferenceId(tool);
                          const isEnabled = !draft.disabledToolIds.includes(preferenceId) && !draft.disabledToolIds.includes(tool.id);
                          const name = tool.server?.name || tool.alias || ui.openTool;
                          return (
                            <div key={tool.id} className="flex items-center justify-between gap-3 rounded-xl border border-white/[0.08] bg-white/[0.02] p-3">
                              <div className="min-w-0">
                                <div className="truncate text-xs font-semibold text-slate-200">{name}</div>
                                <div className="mt-1 truncate font-mono text-[10px] text-slate-600">{tool.id}{tool.status ? ` · ${tool.status}` : ''}</div>
                              </div>
                              <button
                                type="button"
                                role="switch"
                                aria-checked={isEnabled}
                                aria-label={`${isEnabled ? ui.disableTool : ui.enableTool}: ${name}`}
                                title={isEnabled ? ui.toolEnabled : ui.toolDisabled}
                                disabled={toolPreferenceSaving}
                                onClick={() => void setAgentOSToolEnabled(tool, !isEnabled)}
                                className={`relative h-6 w-11 shrink-0 rounded-full transition ${isEnabled ? 'bg-slate-900' : 'bg-slate-600'}`}
                              >
                                <span className={`absolute top-0.5 h-5 w-5 rounded-full bg-white transition-all ${isEnabled ? 'left-[22px]' : 'left-0.5'}`} />
                              </button>
                            </div>
                          );
                        })}
                      </div>
                    )}
                  </>
                )}
              </div>
            )}

            {activeTab === 'connection' && (
              <div>
                <div className="mb-5 flex items-center gap-3">
                  <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-emerald-300/10 text-emerald-200"><RefreshCw size={19} /></div>
                  <div><h3 className="text-sm font-semibold text-slate-100">{ui.connection}</h3><p className="mt-1 text-xs text-slate-500">{ui.connectionDescription}</p></div>
                </div>
                <div className="rounded-xl border border-white/[0.08] bg-white/[0.025] p-4">
                  <div className="flex items-center justify-between gap-3">
                    <div className="flex items-center gap-2 text-sm font-semibold text-slate-100"><span className={`h-2.5 w-2.5 rounded-full ${agentos.status === 'connected' ? 'bg-emerald-300' : agentos.status === 'connecting' ? 'bg-amber-300 animate-pulse' : 'bg-rose-300'}`} />{agentOSStatusLabel(agentos.status, locale)}</div>
                    <button className="button-secondary flex items-center gap-1.5" onClick={() => void onReconnect()}><RefreshCw size={13} />{ui.reconnectAgentOS}</button>
                  </div>
                  <div className="mt-4 space-y-3 border-t border-white/[0.07] pt-4 text-xs">
                    <div className="flex items-center justify-between gap-4"><span className="text-slate-500">{ui.agentosModels}</span><span className="font-mono text-slate-300">{agentos.models.length}</span></div>
                    <div className="flex items-center justify-between gap-4"><span className="text-slate-500">{ui.tools}</span><span className="font-mono text-slate-300">{agentos.tools.length}</span></div>
                    {agentos.nextRetryAt && <div className="flex items-center justify-between gap-4"><span className="text-slate-500">{ui.nextRetry}</span><span className="font-mono text-amber-200">{new Intl.DateTimeFormat(locale === 'zh' ? 'zh-CN' : 'en-US', { hour: '2-digit', minute: '2-digit', second: '2-digit' }).format(agentos.nextRetryAt)}</span></div>}
                  </div>
                  {agentos.error && <div className="mt-4 rounded-lg border border-rose-300/10 bg-rose-300/[0.06] p-3 text-xs leading-5 text-rose-200/80">{agentos.error}</div>}
                </div>
              </div>
            )}

            {cloudRuntimeState === 'error' && (activeTab === 'decision-model' || activeTab === 'runtime' || activeTab === 'vision-model') && (
              <p role="alert" className="mb-4 text-xs text-rose-300">
                {locale === 'zh' ? '读取运行设置失败，请刷新页面重试。' : 'Failed to load run settings. Refresh the page to retry.'}
              </p>
            )}

            {activeTab === 'vision-model' && (
              <section>
                <h3 className="text-sm font-semibold text-slate-100">{ui.visionModel}</h3>
                <p className="mt-2 text-xs leading-5 text-slate-500">
                  {cloudAgentOSGateway
                    ? locale === 'zh' ? '用视觉模型分析工具返回的图片。' : 'Analyze images returned by tools with a vision model.'
                    : ui.visionDescription}
                </p>
                <VisionModelSelect
                  disabled={cloudRuntimeState !== 'ready'}
                  value={draft.visionMode === 'model' ? `model:${draft.visionModelId}` : draft.visionMode}
                  label={ui.visionChoose}
                  options={[
                    { value: 'auto', label: 'Auto' },
                    ...(draft.visionMode === 'model' && !visionModels.some((model) => model.id === draft.visionModelId)
                      ? [{ value: `model:${draft.visionModelId}`, label: draft.visionModelId ? ui.decisionModelUnavailable(draft.visionModelId) : ui.visionChoose, disabled: true }] : []),
                    ...visionModels.map((model) => ({
                      value: `model:${model.id}`,
                      label: agentOSModelAlias(model),
                      modelName: model.name.trim() !== agentOSModelAlias(model) ? model.name.trim() : undefined,
                      capabilities: [
                        ...(model.capabilities.stream ? ['stream'] : []),
                        ...(model.capabilities.tool_call ? ['tools'] : []),
                        ...(model.capabilities.reasoning ? ['reasoning'] : []),
                      ],
                      inputSummary: `${ui.modelInputModalities}: ${formatModelModalities(model.capabilities.vision ? [...model.input, 'image'] : model.input, locale)}`,
                      outputSummary: `${ui.modelOutputModalities}: ${formatModelModalities(model.output, locale)}`,
                      contextWindowSize: model.contextWindowSize,
                    })),
                    { value: 'off', label: ui.visionOff },
                  ]}
                  onChange={(value) => setDraft((current) => value.startsWith('model:')
                    ? { ...current, visionMode: 'model', visionModelId: value.slice(6) }
                    : { ...current, visionMode: value === 'off' ? 'off' : 'auto' })}
                />
                <p className="mt-3 text-xs leading-5 text-slate-500">
                  {draft.visionMode === 'auto' ? ui.visionAutoHint
                    : draft.visionMode === 'off' ? ui.visionOffHint
                    : cloudAgentOSGateway
                      ? locale === 'zh' ? '使用所选模型分析工具返回的图片。' : 'Use the selected model to inspect images returned by tools.'
                      : ui.visionFixedHint}
                </p>
                {draft.visionMode !== 'off' && visionModelUnavailable && <p className="mt-4 text-xs text-amber-200">{ui.visionUnavailable}</p>}
                {(harnessEngine !== 'agentos' || selectedLlm.source !== 'agentos') && <p className="mt-4 text-xs text-amber-200">{ui.visionBackendHint}</p>}
              </section>
            )}

            {activeTab === 'decision-model' && (
              <div>
                <div className="mb-5 flex items-center justify-between gap-4">
                  <div className="flex min-w-0 items-center gap-3">
                    <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-violet-300/10 text-violet-200"><Sparkles size={19} /></div>
                    <div><h3 className="text-sm font-semibold text-slate-100">{ui.systemOne}</h3><p className="mt-1 text-xs text-slate-500">{systemOneDescription}</p></div>
                  </div>
                  <button
                    type="button"
                    className="button-secondary settings-refresh-button"
                    onClick={() => void onRefreshModels()}
                    disabled={isRefreshingModels}
                    aria-label={ui.refreshCatalog}
                    title={ui.refreshCatalog}
                  >
                    <RefreshCw size={15} className={isRefreshingModels ? 'animate-spin' : undefined} />
                  </button>
                </div>
                <div className="mb-2 text-xs font-semibold text-slate-300">{ui.systemOne}</div>
                {agentos.decisionModels.length > 0 && (
                  <div className="divide-y divide-white/[0.06] rounded-xl border border-white/[0.07]">
                    {agentos.decisionModels.map((model) => {
                      const name = model.alias || model.name || model.id;
                      const isEnabled = draft.decisionModelId === model.id;
                      return (
                        <div key={model.id} className="flex items-center justify-between gap-4 px-3 py-3 first:rounded-t-xl last:rounded-b-xl">
                          <div className="min-w-0 flex-1">
                            <div className="flex min-w-0 items-center gap-2">
                              <span className="truncate text-xs font-semibold text-slate-200">{name}</span>
                              {isEnabled && <span className="shrink-0 rounded-full bg-violet-300/10 px-1.5 py-0.5 text-[9px] font-medium text-violet-200">{ui.active}</span>}
                            </div>
                            {model.description && <div className="mt-1 text-[10px] leading-4 text-slate-500">{model.description}</div>}
                            <div className="mt-1 text-[10px] text-slate-500">{ui.contextWindow}: {model.contextWindowSize?.toLocaleString() ?? (locale === 'zh' ? '未知' : 'Unknown')} tokens</div>
                          </div>
                          <input
                            type="checkbox"
                            role="switch"
                            className="settings-switch shrink-0"
                            checked={isEnabled}
                            disabled={!decisionModelAvailable || cloudRuntimeState !== 'ready'}
                            aria-label={ui.toggleDecisionModel(name)}
                            onChange={(event) => setDraft((current) => ({
                              ...current,
                              decisionModelId: event.target.checked
                                ? model.id
                                : current.decisionModelId === model.id ? '' : current.decisionModelId,
                            }))}
                          />
                        </div>
                      );
                    })}
                  </div>
                )}
                {draft.decisionModelId && !selectedDecisionModel && (
                  <div className="mt-2 flex items-center justify-between gap-4 rounded-xl border border-amber-300/10 bg-amber-300/[0.035] px-3 py-3">
                    <span className="min-w-0 truncate text-xs text-amber-100">{ui.decisionModelUnavailable(draft.decisionModelId)}</span>
                    <input
                      type="checkbox"
                      role="switch"
                      className="settings-switch shrink-0"
                      checked
                      disabled={!decisionModelAvailable || cloudRuntimeState !== 'ready'}
                      aria-label={ui.toggleDecisionModel(draft.decisionModelId)}
                      onChange={() => setDraft((current) => ({ ...current, decisionModelId: '' }))}
                    />
                  </div>
                )}
                {agentos.decisionModels.length === 0 && !draft.decisionModelId && (
                  <div className="rounded-lg border border-dashed border-white/[0.08] px-3 py-4 text-center text-[11px] text-slate-600">
                    {ui.noDecisionModels}
                  </div>
                )}
                <SettingRow
                  label={ui.systemOneToolSelection}
                  description={ui.systemOneToolSelectionDescription}
                  className="settings-decision-model-row"
                >
                  <input
                    aria-label={ui.systemOneToolSelection}
                    className="settings-switch justify-self-end"
                    role="switch"
                    type="checkbox"
                    checked={draft.systemOneToolSelectionEnabled}
                    disabled={!decisionModelAvailable || !selectedDecisionModel || cloudRuntimeState !== 'ready'}
                    onChange={(event) => setDraft((current) => ({
                      ...current,
                      systemOneToolSelectionEnabled: event.target.checked,
                    }))}
                  />
                </SettingRow>
              </div>
            )}

            {activeTab === 'runtime' && (
              <div>
                <div className="mb-5 flex items-center gap-3">
                  <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-amber-300/10 text-amber-200"><SlidersHorizontal size={19} /></div>
                  <div><h3 className="text-sm font-semibold text-slate-100">{ui.runtime}</h3><p className="mt-1 text-xs text-slate-500">{ui.runtimeDescription}</p></div>
                </div>
                <div className="mb-4 rounded-xl border border-white/[0.07] bg-white/[0.025] p-3">
                  <div className="flex items-center gap-2 text-xs font-semibold text-slate-200"><Bot size={14} className="text-cyan-300" />{hasSelectedLlm ? selectedLlm.name : ui.selectModelPrompt}</div>
                  <div className="mt-1 font-mono text-[10px] text-slate-600">{hasSelectedLlm ? `${selectedLlm.model} · ${selectedLlm.endpoint}` : ui.selectModelBeforeSend}</div>
                </div>
                {!cloudAgentOSGateway && remoteMode && <p className="text-xs text-slate-400">{locale === 'zh' ? '远程聊天使用完整工具权限，工具调用不弹出审批。' : 'Remote chats use full tool access without per-call approval.'}</p>}
                {cloudAgentOSGateway && <p className="text-xs text-slate-400">{locale === 'zh' ? '由 AgentOS 登录账号鉴权。会话引擎在聊天侧栏切换。' : 'Requests use your AgentOS account. Switch the chat engine from the sidebar.'}</p>}
                {!cloudAgentOSGateway && remoteMode === false && (
                  <SettingRow label={ui.bearerToken} description={ui.bearerTokenDescription}><input className="field" type="password" value={draft.bearerToken} onChange={(event) => setDraft({ ...draft, bearerToken: event.target.value })} placeholder="Optional: HARNESS_BEARER_TOKEN" /></SettingRow>
                )}
                {(cloudAgentOSGateway || remoteMode === false) && (
                <div className="grid gap-2 border-b border-white/[0.06] py-4 sm:grid-cols-[12rem_1fr] sm:items-center">
                  <div>
                    <div id="approval-policy-label" className="text-sm font-medium text-slate-200">{ui.approvalPolicy}</div>
                    <div className="mt-1 text-xs leading-5 text-slate-500">{ui.approvalPolicyDescription}</div>
                  </div>
                  <div ref={approvalPolicyMenuRef} className="relative w-full">
                    <button
                      ref={approvalPolicyButtonRef}
                      type="button"
                      className="field flex items-center justify-between gap-3 text-left"
                      disabled={cloudRuntimeState !== 'ready'}
                      aria-labelledby="approval-policy-label approval-policy-value"
                      aria-haspopup="menu"
                      aria-expanded={approvalPolicyOpen}
                      onClick={() => setApprovalPolicyOpen((open) => !open)}
                      onKeyDown={(event) => {
                        if (event.key === 'Escape' && approvalPolicyOpen) {
                          event.preventDefault();
                          setApprovalPolicyOpen(false);
                        }
                      }}
                    >
                      <span id="approval-policy-value">{selectedApprovalPolicy.label}</span>
                      <ChevronDown size={15} className={`shrink-0 transition-transform ${approvalPolicyOpen ? 'rotate-180' : ''}`} />
                    </button>
                    {approvalPolicyOpen && (
                      <div
                        role="menu"
                        aria-labelledby="approval-policy-label"
                        className="approval-policy-menu"
                        onKeyDown={(event) => {
                          if (event.key === 'Escape') {
                            event.preventDefault();
                            setApprovalPolicyOpen(false);
                            approvalPolicyButtonRef.current?.focus();
                          }
                        }}
                      >
                        {approvalPolicyOptions.map((option) => (
                          <button
                            key={option.value}
                            type="button"
                            role="menuitemradio"
                            aria-checked={draft.approvalMode === option.value}
                            className="approval-policy-option"
                            onClick={() => {
                              setDraft((current) => ({ ...current, approvalMode: option.value }));
                              setApprovalPolicyOpen(false);
                              approvalPolicyButtonRef.current?.focus();
                            }}
                          >
                            <span>{option.label}</span>
                            {draft.approvalMode === option.value && <Check size={15} className="shrink-0" />}
                          </button>
                        ))}
                      </div>
                    )}
                  </div>
                </div>
                )}
              </div>
            )}
          </div>
        </div>

        <div className="settings-footer flex shrink-0 items-center justify-between gap-3 border-t border-white/[0.07] px-5 py-4 sm:px-7">
          {settingsSaveError && <p role="alert" className="min-w-0 truncate text-xs text-rose-300">{settingsSaveError}</p>}
          <div className="ml-auto flex shrink-0 gap-2"><button className="button-secondary" onClick={onClose} disabled={settingsSaving}>{ui.cancel}</button><button className="button-primary" onClick={() => void saveSettings()} disabled={settingsSaving}>{settingsSaving ? ui.saving : ui.save}</button></div>
        </div>
      </div>
      {pendingDeleteLlmId && (
        <WebConfirmDialog
          title={ui.confirmDeleteTitle}
          message={ui.deleteConfirm}
          confirmLabel={ui.delete}
          cancelLabel={ui.cancel}
          tone="danger"
          onCancel={() => setPendingDeleteLlmId(null)}
          onConfirm={confirmRemoveLlm}
        />
      )}
      <style>{`.field{width:100%;border:1px solid rgba(255,255,255,.1);border-radius:.65rem;background:rgba(255,255,255,.035);padding:.65rem .75rem;color:#e2e8f0;outline:none;font-size:.8rem}.field:focus{border-color:rgba(103,232,249,.35);box-shadow:0 0 0 3px rgba(103,232,249,.06)}.label{display:block;font-size:.75rem;color:#94a3b8}.button-primary{border-radius:.65rem;background:#a5f3fc;padding:.65rem 1rem;font-size:.75rem;font-weight:700;color:#091015}.button-secondary{border:1px solid rgba(255,255,255,.1);border-radius:.65rem;padding:.65rem 1rem;font-size:.75rem;font-weight:600;color:#94a3b8}`}</style>
    </div>
  );
}

export default App;

export function HumanInputCard({request, locale, now, onSubmit}: {
  request: HumanInputRequest; locale: UiLocale; now: number;
  onSubmit: (request: HumanInputRequest, value: string) => Promise<void>;
}) {
  const [value, setValue] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const locked = useRef(false);
  const expired = Boolean(request.expiresAt && Date.parse(request.expiresAt) <= now);
  return <form className="approval-area px-4 sm:px-8 lg:px-14" onSubmit={async (event) => {
    event.preventDefault();
    if (locked.current || expired || !value.trim()) return;
    locked.current = true; setSubmitting(true); setError(null);
    try { await onSubmit(request, value); }
    catch (cause) { setError(cause instanceof Error ? cause.message : String(cause)); }
    finally { locked.current = false; setSubmitting(false); }
  }}>
    <div className="approval-card mx-auto max-w-3xl p-3">
      <label className="block">{locale === 'zh' ? '任务正在等待你的回答：' : 'The task needs your answer:'} {request.prompt}
        <textarea className="composer-input block w-full" value={value} disabled={submitting || expired} onChange={(event) => setValue(event.target.value)} />
      </label>
      {error && <p role="alert">{error}</p>}
      {expired && <p role="status">{locale === 'zh' ? '问题已过期，请刷新任务状态；可结束任务或继续以重新请求输入。' : 'This request expired. Refresh the task state or continue to request input again.'}</p>}
      <button className="chat-secondary-action" type="submit" disabled={submitting || expired || !value.trim()}>{submitting ? (locale === 'zh' ? '正在确认…' : 'Confirming…') : (locale === 'zh' ? '提交回答' : 'Submit answer')}</button>
    </div>
  </form>;
}
