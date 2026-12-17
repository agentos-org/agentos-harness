export interface ShellResumeMessage {
  type: 'shell:resume-session';
  sessionId: string;
}

export function isHarnessDesktopRuntime(): boolean {
  return typeof window !== 'undefined' &&
    typeof (window as Window & {
      __TAURI_INTERNALS__?: { invoke?: unknown };
    }).__TAURI_INTERNALS__?.invoke === 'function';
}

/** Open a web link with the system browser rather than a WebView popup. */
export async function openExternalUrl(href: string): Promise<void> {
  const url = new URL(href);
  if (!['http:', 'https:', 'mailto:'].includes(url.protocol)) {
    throw new Error('Unsupported external link');
  }
  const internals = (window as Window & {
    __TAURI_INTERNALS__?: {
      invoke?: (command: string, args: Record<string, unknown>) => Promise<unknown>;
    };
  }).__TAURI_INTERNALS__;
  if (typeof internals?.invoke === 'function') {
    await internals.invoke('open_external_url', { url: url.href });
    return;
  }
  window.open(url.href, '_blank', 'noopener,noreferrer');
}

type ServerDirectoryPickerResult = {
  ok: boolean;
  canceled: boolean;
  directoryPath?: string;
};

type ServerDirectoryPicker = (options?: { timeoutMs?: number }) => Promise<ServerDirectoryPickerResult>;

/**
 * Opens a directory chooser for the machine running the Harness backend.
 * Tauri desktop packages keep their native chooser; WebShell and AgentOS Shell
 * use the shared Fenn Files picker so the returned path belongs to the server.
 */
export async function pickWorkspaceDirectory(): Promise<string | null> {
  if (typeof window === 'undefined') return null;
  const internals = (window as Window & {
    __TAURI_INTERNALS__?: {
      invoke?: (command: string, args?: Record<string, unknown>) => Promise<unknown>;
    };
  }).__TAURI_INTERNALS__;

  if (typeof internals?.invoke === 'function') {
    const result = await internals.invoke('pick_workspace_directory');
    if (result === null || result === undefined) return null;
    if (typeof result !== 'string') {
      throw new Error('系统文件夹选择器返回了无效路径');
    }
    return result;
  }

  // This shared resource is served by WebShell at /apps/shared and by the
  // AgentOS app scheme at agentos-app://<bundle-id>/apps/shared. Keep it a
  // runtime import so the standalone Tauri build does not need this file.
  const sdkUrl = new URL('/apps/shared/plugin-sdk.js', window.location.href).href;
  const sdk = await import(/* @vite-ignore */ sdkUrl) as {
    openServerDirectoryPicker: ServerDirectoryPicker;
  };
  const result = await sdk.openServerDirectoryPicker();
  if (result.canceled) return null;
  const path = result.directoryPath?.trim();
  if (!result.ok || !path) {
    throw new Error('服务器文件夹选择器没有返回有效目录');
  }
  return path;
}

/** Opens a registered workspace folder in the operating system's file manager. */
export async function openWorkspaceDirectory(path: string): Promise<boolean> {
  if (typeof window === 'undefined') return false;
  const internals = (window as Window & {
    __TAURI_INTERNALS__?: {
      invoke?: (command: string, args?: Record<string, unknown>) => Promise<unknown>;
    };
  }).__TAURI_INTERNALS__;
  if (typeof internals?.invoke !== 'function') return false;
  await internals.invoke('open_workspace_directory', { path });
  return true;
}

/** Send a Harness action to the AgentOS Shell from CEF or an embedded WebApp. */
export function postHarnessHostMessage(message: Record<string, unknown>): void {
  if (typeof window === 'undefined') return;

  if (window.location.protocol === 'agentos-app:') {
    const body = JSON.stringify(message);
    if (!body || body.length > 64 * 1024) return;
    void fetch(new URL('/host/action', window.location.href), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      credentials: 'omit',
      cache: 'no-store',
      keepalive: true,
      body,
    }).catch(() => undefined);
    return;
  }

  if (window.parent !== window) {
    window.parent.postMessage(message, '*');
  }
}

export function isShellResumeMessage(value: unknown): value is ShellResumeMessage {
  if (!value || typeof value !== 'object') return false;
  const message = value as Record<string, unknown>;
  return message.type === 'shell:resume-session' &&
    typeof message.sessionId === 'string' &&
    message.sessionId.length > 0 &&
    message.sessionId.length <= 256;
}

/** Diagnostic logging must never delay or fail message dispatch. */
export function logSteeringDecision(entry: Record<string, unknown>): void {
  const serialized = JSON.stringify({timestamp: new Date().toISOString(), ...entry});
  const internals = typeof window === 'undefined' ? undefined : (window as unknown as {
    __TAURI_INTERNALS__?: {
      invoke: (command: string, args: Record<string, unknown>) => Promise<unknown>;
    };
  }).__TAURI_INTERNALS__;
  if (internals) {
    void internals.invoke('log_steering_decision', {entry: serialized})
      .catch(error => console.warn('Could not write steering log', error));
  } else {
    console.info('[steering-decision]', serialized);
  }
}
