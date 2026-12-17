import {
  AgentOSEventHandler,
  AgentOSSDK,
  AgentOSSubscribeConnectionStatus,
  ApiClient,
  ToolKitClient,
  ModelTask,
  type AppEvent,
  type ModelInfo,
  type ToolDto,
  type Welcome,
} from 'agentos-sdk-ts';
import { useCallback, useEffect, useRef, useState } from 'react';
import { cloudAgentOSGateway, cloudUserToken, getHarnessAccessMode } from './api';
import { declaredToolCallSupport, loadModelKitCatalog, type CatalogModel, type DecisionModelOption } from './modelCatalog';
import { redactHarnessError } from './remote_revision';
import { remoteWindowMode } from './remote_window';

function catalogModalities(values: string[] | undefined): ModelInfo['input'] {
  const allowed = new Set<ModelInfo['input'][number]>(['text', 'image', 'audio', 'video']);
  const known = (values ?? []).filter((item): item is ModelInfo['input'][number] =>
    allowed.has(item as ModelInfo['input'][number]),
  );
  return known.length > 0 ? known : ['text'];
}

export const AGENTOS_BUNDLE_ID = 'com.litevar.agentosHarness';
export const DEFAULT_AGENTOS_URL = resolveAgentOSGatewayUrl();

export type AgentOSConnectionStatus = 'connected' | 'connecting' | 'disconnected';
export type AgentOSModelCatalogStatus = 'loading' | 'ready' | 'error';

export interface AgentOSConnectionSnapshot {
  status: AgentOSConnectionStatus;
  modelsStatus: AgentOSModelCatalogStatus;
  gatewayUrl: string;
  bundleId: string;
  models: CatalogModel[];
  decisionModels: DecisionModelOption[];
  tools: ToolDto[];
  toolCatalogError: string | null;
  attempt: number;
  nextRetryAt: number | null;
  error: string | null;
}

const initialSnapshot: AgentOSConnectionSnapshot = {
  status: 'disconnected',
  modelsStatus: 'loading',
  gatewayUrl: DEFAULT_AGENTOS_URL,
  bundleId: AGENTOS_BUNDLE_ID,
  models: [],
  decisionModels: [],
  tools: [],
  toolCatalogError: null,
  attempt: 0,
  nextRetryAt: null,
  error: null,
};

/** Resolve the AgentOS gateway injected by WebShell/CEF, with a local-dev fallback. */
export function resolveAgentOSGatewayUrl(search = window.location.search): string {
  if (cloudAgentOSGateway) return cloudAgentOSGateway;
  const remoteMode = remoteWindowMode();
  if (remoteMode === 'webshell') return `${window.location.origin}/api/agentos-gateway`;
  if (remoteMode === 'harness') return window.location.origin;
  if (remoteMode === 'cli') throw new Error('CLI 远程窗口不能启动 Harness');

  const configured = (import.meta.env.VITE_AGENTOS_API_URL || '').trim();
  if (configured) return configured.replace(/\/+$/, '');

  const params = new URLSearchParams(search);
  const injected = params.get('agentosBase') || params.get('gatewayBase');
  if (injected?.trim()) return injected.trim().replace(/\/+$/, '');

  const current = new URL(window.location.href);
  if (current.protocol === 'http:' || current.protocol === 'https:') {
    return `${current.protocol}//${current.hostname}:8888`;
  }
  return 'http://127.0.0.1:8888';
}

function errorMessage(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error || 'Unknown AgentOS Error');
  return redactHarnessError(message);
}

class ConnectionEventHandler extends AgentOSEventHandler {
  constructor(
    private readonly onErrorEvent: (error: Error) => void,
    private readonly onDoneEvent: () => void,
    private readonly onToolCatalogEvent: () => void,
  ) {
    super();
  }

  async onWelcome(_welcome: Welcome): Promise<void> {
    // The SDK connection event is the source of truth for the status indicator.
  }

  async onAppEvent(event: AppEvent): Promise<void> {
    if (event.source === 'toolkit' && event.type.startsWith('toolkit.tool.')) {
      this.onToolCatalogEvent();
    }
  }

  async onDone(): Promise<void> {
    this.onDoneEvent();
  }

  async onError(error: Error): Promise<void> {
    this.onErrorEvent(error);
  }
}

class AgentOSConnectionManager {
  private static readonly stableConnectionMs = 30_000;

  private sdk: AgentOSSDK | null = null;
  private token: string | null = null;
  private eventUnsubscribe: (() => void) | null = null;
  private reconnectTimer: number | null = null;
  private stableConnectionTimer: number | null = null;
  private toolCatalogRefreshTimer: number | null = null;
  private connectTask: Promise<void> | null = null;
  private stopped = true;
  private reconnectAttempt = 0;
  private snapshotValue: AgentOSConnectionSnapshot = initialSnapshot;
  private readonly listeners = new Set<(snapshot: AgentOSConnectionSnapshot) => void>();

  constructor(private readonly gatewayUrl: string = DEFAULT_AGENTOS_URL) {
    this.snapshotValue = { ...initialSnapshot, gatewayUrl };
  }

  get snapshot(): AgentOSConnectionSnapshot {
    return this.snapshotValue;
  }

  getBearerToken(): string | null {
    return cloudAgentOSGateway ? cloudUserToken() : this.token;
  }

  subscribe(listener: (snapshot: AgentOSConnectionSnapshot) => void): () => void {
    this.listeners.add(listener);
    listener(this.snapshotValue);
    return () => this.listeners.delete(listener);
  }

  async start(): Promise<void> {
    this.stopped = false;
    await this.connect();
  }

  async reconnect(): Promise<void> {
    this.stopped = false;
    this.reconnectAttempt = 0;
    this.clearReconnectTimer();
    this.clearStableConnectionTimer();
    await this.disposeSdk();
    // A manual reconnect must not reuse an in-flight register/subscribe call.
    // Let the old attempt observe the disposed SDK, then start a fresh
    // register + subscribe cycle with a new SDK instance.
    await this.connectTask?.catch(() => undefined);
    await this.connect();
  }

  async refreshModels(): Promise<void> {
    if (this.stopped) return;
    if (cloudAgentOSGateway) {
      await this.connect();
      return;
    }
    this.publish({ modelsStatus: 'loading', error: null });
    let accessMode: Awaited<ReturnType<typeof getHarnessAccessMode>>;
    try {
      accessMode = await getHarnessAccessMode();
    } catch (error) {
      if (!this.stopped) {
        this.publish({ modelsStatus: 'error', error: errorMessage(error) });
      }
      return;
    }
    if (accessMode === 'remote') {
      await this.connect();
      return;
    }

    // An in-flight connection already loads the catalog.
    if (this.connectTask) return this.connectTask;
    if (!this.sdk) return this.connect();

    const sdk = this.sdk;
    const token = this.token;
    if (!token || this.stopped) return;
    try {
      const catalog = await loadModelKitCatalog(this.gatewayUrl, token);
      if (!this.stopped && this.sdk === sdk) this.publish({ ...catalog, modelsStatus: 'ready', error: null });
    } catch (error) {
      if (!this.stopped && this.sdk === sdk) this.publish({ modelsStatus: 'error', error: errorMessage(error) });
    }
  }

  async refreshToolCatalog(): Promise<void> {
    if (this.stopped) return;
    this.clearToolCatalogRefreshTimer();
    try {
      if ((await getHarnessAccessMode()) === 'remote') {
        const response = await fetch('/v1/catalog');
        const payload = await response.json() as {
          tools?: ToolDto[];
          error?: string | { message?: string };
        };
        if (!response.ok) {
          const reason = typeof payload.error === 'string' ? payload.error : payload.error?.message;
          throw new Error(reason || `Tool catalog request failed (${response.status})`);
        }
        this.publish({ tools: payload.tools || [], toolCatalogError: null });
        return;
      }
      if (this.connectTask) await this.connectTask.catch(() => undefined);
      const sdk = this.sdk;
      const token = cloudUserToken();
      if (!sdk && !token) return;
      const current = () => !this.stopped && this.sdk === sdk && cloudUserToken() === token;
      try {
        const tools = await this.loadToolCatalog(sdk, token);
        if (current()) this.publish({ tools, toolCatalogError: null });
      } catch (error) {
        if (current()) this.publish({ toolCatalogError: errorMessage(error) });
      }
    } catch (error) {
      if (!this.stopped) this.publish({ toolCatalogError: errorMessage(error) });
    }
  }

  private loadToolCatalog(sdk: AgentOSSDK | null, userToken: string | null): Promise<ToolDto[]> {
    const toolkit = sdk?.toolKit ?? new ToolKitClient(new ApiClient({
      baseUrl: this.gatewayUrl,
      connectTimeout: 10_000,
      receiveTimeout: 10_000,
    }));
    const list = (token: string) => toolkit.listTool('1', token);
    if (sdk) return sdk.withAppAuthRetry(list);
    if (!userToken) throw new Error('请先登录 AgentOS');
    return list(userToken);
  }

  async dispose(): Promise<void> {
    this.stopped = true;
    this.clearReconnectTimer();
    this.clearStableConnectionTimer();
    await this.disposeSdk();
    this.publish({ status: 'disconnected', nextRetryAt: null });
  }

  private publish(patch: Partial<AgentOSConnectionSnapshot>): void {
    this.snapshotValue = { ...this.snapshotValue, ...patch };
    for (const listener of this.listeners) listener(this.snapshotValue);
  }

  private async connect(): Promise<void> {
    if (this.connectTask) return this.connectTask;
    this.connectTask = this.connectInternal().finally(() => {
      this.connectTask = null;
    });
    return this.connectTask;
  }

  private async connectInternal(): Promise<void> {
    this.publish({
      status: 'connecting',
      modelsStatus: 'loading',
      models: [],
      attempt: this.reconnectAttempt,
      nextRetryAt: null,
      error: null,
    });

    if (cloudAgentOSGateway) {
      try {
        const token = cloudUserToken();
        if (!token) throw new Error('请先登录 AgentOS');
        const tools = this.loadToolCatalog(null, token).then(
          (tools) => {
            if (!this.stopped && cloudUserToken() === token) {
              this.publish({ tools, toolCatalogError: null });
            }
          },
          (error: unknown) => {
            if (!this.stopped && cloudUserToken() === token) {
              this.publish({ toolCatalogError: errorMessage(error) });
            }
          },
        );
        const catalog = await loadModelKitCatalog(this.gatewayUrl, token);
        if (this.stopped) return;
        if (cloudUserToken() !== token) throw new Error('请先登录 AgentOS');
        this.reconnectAttempt = 0;
        this.publish({ ...catalog, status: 'connected', modelsStatus: 'ready', error: null });
        await tools;
      } catch (error) {
        if (this.stopped) return;
        const message = errorMessage(error);
        this.publish({ status: 'disconnected', modelsStatus: 'error', error: message });
        this.scheduleReconnect(message);
      }
      return;
    }

    if ((await getHarnessAccessMode()) === 'remote') {
      this.publish({ gatewayUrl: window.location.origin });
      try {
        const response = await fetch('/v1/catalog');
        const payload = await response.json() as {
          models?: Array<{
            modelId: string; name: string; task: string; contextWindowSize: number; maxOutputTokens?: number;
            modelEndpoints?: ModelInfo['modelEndpoints'];
            endpointProtocol?: string;
            source?: ModelInfo['source']; isRemote?: boolean; isCustom?: boolean;
            input?: string[]; output?: string[];
            capabilities?: { stream?: boolean; tool_call?: boolean; reasoning?: boolean; vision?: boolean };
          }>;
          tools?: ToolDto[]; error?: string | { message?: string };
        };
        if (!response.ok) {
          const reason = typeof payload.error === 'string' ? payload.error : payload.error?.message;
          throw new Error(reason || `目录不可用（${response.status}）`);
        }
        const models = (payload.models || [])
          .filter((model) => model.task === ModelTask.chat)
          .map((model): CatalogModel => ({
            id: model.modelId,
            name: model.name,
            alias: model.name,
            task: ModelTask.chat,
            modelEndpoints: model.modelEndpoints ??
              (model.endpointProtocol ? [model.endpointProtocol] : undefined),
            source: model.source ?? (model.isCustom ? 'custom' : model.isRemote ? 'platform' : 'local'),
            isRemote: model.isRemote,
            isCustom: model.isCustom,
            contextWindowSize: model.contextWindowSize,
            maxOutputTokens: model.maxOutputTokens,
            input: catalogModalities(model.input),
            output: catalogModalities(model.output),
            declaredToolCallSupport: declaredToolCallSupport(model.capabilities),
            capabilities: {
              stream: model.capabilities?.stream === true,
              tool_call: model.capabilities?.tool_call === true,
              reasoning: model.capabilities?.reasoning === true,
              vision: model.capabilities?.vision === true,
            },
          }));
        this.publish({
          status: 'connected', modelsStatus: 'ready', models, tools: payload.tools || [],
          error: null, nextRetryAt: null,
        });
      } catch (error) {
        this.publish({ status: 'disconnected', modelsStatus: 'error', models: [], error: errorMessage(error) });
        this.scheduleReconnect(errorMessage(error));
      }
      return;
    }

    await this.disposeSdk();
    const sdk = new AgentOSSDK({
      baseUrl: this.gatewayUrl,
      connectTimeout: 10_000,
      receiveTimeout: 0,
    });
    this.sdk = sdk;
    const handler = new ConnectionEventHandler(
      (error) => this.publish({ error: error.message }),
      () => this.publish({ status: 'disconnected' }),
      () => this.scheduleToolCatalogRefresh(),
    );
    this.eventUnsubscribe = sdk.agentos.connectionEvents.subscribe((event) => {
      this.handleSdkConnectionEvent(event.status, event.attempt, event.error);
    });

    try {
      const registration = await sdk.agentos.registerBundle({ bundleId: AGENTOS_BUNDLE_ID });
      if (this.stopped || this.sdk !== sdk) return;
      this.token = registration.token;
      await sdk.agentos.subscribe(handler, {
        autoReconnect: false,
        toolEvents: { scope: 'all' },
      });
      if (this.stopped || this.sdk !== sdk) return;

      this.publish({
        status: 'connected',
        attempt: this.reconnectAttempt,
        error: null,
        nextRetryAt: null,
      });
      await this.refreshCatalog(sdk);
    } catch (error) {
      if (this.stopped || this.sdk !== sdk) return;
      const message = errorMessage(error);
      this.publish({ status: 'disconnected', modelsStatus: 'error', models: [], error: message });
      this.scheduleReconnect(message);
    }
  }

  private async refreshCatalog(sdk: AgentOSSDK): Promise<void> {
    const token = this.token;
    if (!token) return;
    const [catalogResult, toolsResult] = await Promise.allSettled([
      loadModelKitCatalog(this.gatewayUrl, token),
      this.loadToolCatalog(sdk, null),
    ]);
    if (this.stopped || this.sdk !== sdk) return;

    const catalog = catalogResult.status === 'fulfilled' ? catalogResult.value : null;
    const tools = toolsResult.status === 'fulfilled' ? toolsResult.value : this.snapshotValue.tools;
    this.publish({
      ...catalog,
      modelsStatus: catalog ? 'ready' : 'error',
      tools,
      toolCatalogError: toolsResult.status === 'rejected' ? errorMessage(toolsResult.reason) : null,
      error: catalogResult.status === 'rejected' ? errorMessage(catalogResult.reason) : null,
    });
  }

  private handleSdkConnectionEvent(
    status: AgentOSSubscribeConnectionStatus,
    attempt: number,
    error?: Error,
  ): void {
    if (this.stopped) return;
    if (status === AgentOSSubscribeConnectionStatus.connected || status === AgentOSSubscribeConnectionStatus.reconnected) {
      const sdk = this.sdk;
      if (sdk) this.scheduleStableConnectionReset(sdk);
      this.publish({
        status: 'connected',
        attempt: this.reconnectAttempt,
        error: null,
        nextRetryAt: null,
      });
      if (status === AgentOSSubscribeConnectionStatus.reconnected && this.sdk) {
        const sdk = this.sdk;
        this.publish({ modelsStatus: 'loading', models: [] });
        void this.refreshCatalog(sdk);
      }
      return;
    }
    this.clearStableConnectionTimer();
    if (status === AgentOSSubscribeConnectionStatus.reconnecting) {
      this.publish({
        status: 'connecting',
        modelsStatus: 'loading',
        models: [],
        attempt,
        error: error?.message || null,
      });
      return;
    }
    const message = error?.message || this.snapshotValue.error || 'AgentOS Subscription Closed';
    this.publish({ status: 'disconnected', modelsStatus: 'error', models: [], attempt, error: message });
    this.scheduleReconnect(message);
  }

  private scheduleReconnect(message: string): void {
    if (this.stopped || this.reconnectTimer !== null) return;
    this.clearStableConnectionTimer();
    this.reconnectAttempt += 1;
    const delay = Math.min(1_000 * 2 ** Math.min(this.reconnectAttempt - 1, 5), 30_000);
    this.publish({
      status: 'disconnected',
      attempt: this.reconnectAttempt,
      error: message,
      nextRetryAt: Date.now() + delay,
    });
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = null;
      void this.connect();
    }, delay);
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer !== null) window.clearTimeout(this.reconnectTimer);
    this.reconnectTimer = null;
  }

  private scheduleStableConnectionReset(sdk: AgentOSSDK): void {
    this.clearStableConnectionTimer();
    this.stableConnectionTimer = window.setTimeout(() => {
      this.stableConnectionTimer = null;
      if (
        this.stopped ||
        this.sdk !== sdk ||
        this.snapshotValue.status !== 'connected'
      ) return;
      this.reconnectAttempt = 0;
      this.publish({ attempt: 0 });
    }, AgentOSConnectionManager.stableConnectionMs);
  }

  private clearStableConnectionTimer(): void {
    if (this.stableConnectionTimer !== null) {
      window.clearTimeout(this.stableConnectionTimer);
    }
    this.stableConnectionTimer = null;
  }

  private scheduleToolCatalogRefresh(): void {
    if (this.stopped || this.toolCatalogRefreshTimer !== null) return;
    this.toolCatalogRefreshTimer = window.setTimeout(() => {
      this.toolCatalogRefreshTimer = null;
      void this.refreshToolCatalog();
    }, 80);
  }

  private clearToolCatalogRefreshTimer(): void {
    if (this.toolCatalogRefreshTimer !== null) {
      window.clearTimeout(this.toolCatalogRefreshTimer);
    }
    this.toolCatalogRefreshTimer = null;
  }

  private async disposeSdk(): Promise<void> {
    this.clearStableConnectionTimer();
    this.clearToolCatalogRefreshTimer();
    this.eventUnsubscribe?.();
    this.eventUnsubscribe = null;
    const sdk = this.sdk;
    this.sdk = null;
    this.token = null;
    if (sdk) await sdk.dispose();
  }
}

export function useAgentOSConnection() {
  const managerRef = useRef<AgentOSConnectionManager | null>(null);
  if (!managerRef.current) managerRef.current = new AgentOSConnectionManager();
  const manager = managerRef.current;
  const [snapshot, setSnapshot] = useState<AgentOSConnectionSnapshot>(manager.snapshot);

  useEffect(() => {
    const unsubscribe = manager.subscribe(setSnapshot);
    void manager.start();
    return () => {
      unsubscribe();
      void manager.dispose();
    };
  }, [manager]);

  const reconnect = useCallback(() => manager.reconnect(), [manager]);
  const refreshModels = useCallback(() => manager.refreshModels(), [manager]);
  const refreshToolCatalog = useCallback(() => manager.refreshToolCatalog(), [manager]);
  const getBearerToken = useCallback(() => manager.getBearerToken(), [manager]);

  return { ...snapshot, reconnect, refreshModels, refreshToolCatalog, getBearerToken };
}
