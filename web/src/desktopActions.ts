import type { HarnessEvent } from './types';

export type DesktopAction =
  | { id: string; timestamp: string; kind: 'file'; path: string }
  | { id: string; timestamp: string; kind: 'terminal'; command: string; directory?: string };

function bounded(value: unknown, limit: number): value is string {
  return typeof value === 'string' && value.length <= limit && !!value.trim() && !value.includes('\0');
}

export function desktopActionFromEvent(event: HarnessEvent): DesktopAction | undefined {
  const { data } = event;
  if (data?.toolId !== 'harness.desktop.panels' ||
      (event.type !== 'tool.completed' && !(event.type === 'tool.data' && event.lifecycle === 'completed'))) return;
  let result: unknown = data.result;
  if (typeof result === 'string') {
    if (result.length > 128 * 1024) return;
    try { result = JSON.parse(result); } catch { return; }
  }
  if (!result || typeof result !== 'object' || Array.isArray(result)) return;
  const action = result as Record<string, unknown>;
  if (action.status !== 'requested') return;
  const id = `${event.runId}:${event.callId || event.eventId}`;
  const timestamp = event.timestamp;
  if (data.functionName === 'harness_show_file' && action.desktopPanel === 'file' && bounded(action.path, 4096)) {
    return { id, timestamp, kind: 'file', path: action.path };
  }
  if (data.functionName === 'harness_draft_terminal_command' && action.desktopPanel === 'terminal' &&
      bounded(action.command, 16384) && (action.directory === undefined || bounded(action.directory, 4096))) {
    return { id, timestamp, kind: 'terminal', command: action.command, directory: action.directory };
  }
}
