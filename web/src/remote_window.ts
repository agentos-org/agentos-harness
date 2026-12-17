export type RemoteWindowMode = 'webshell' | 'cli' | 'harness';

declare global {
  interface Window {
    agentosSandbox?: { readonly mode: RemoteWindowMode };
  }
}

// The trusted parent injects the admitted mode into the sandbox runtime.
export function remoteWindowMode(): RemoteWindowMode | null {
  return window.agentosSandbox?.mode ?? null;
}
