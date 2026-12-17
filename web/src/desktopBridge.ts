import { invoke } from '@tauri-apps/api/core';

export interface DesktopFileEntry {
  path: string;
  name: string;
  directory: boolean;
  size: number;
}

export interface DesktopDirectory {
  path: string;
  parent: string | null;
  entries: DesktopFileEntry[];
}

export type DesktopPreview =
  | { kind: 'text'; content: string; truncated: boolean }
  | { kind: 'media'; mime: string; base64: string }
  | { kind: 'unsupported'; size: number };

export type DesktopFileOperation =
  | { action: 'copy' | 'move'; paths: string[]; directory: string }
  | { action: 'create'; directory: string; name: string; folder: boolean }
  | { action: 'rename'; path: string; name: string }
  | { action: 'trash'; paths: string[] }
  | { action: 'undo' };

export function revealDesktopPath(path: string, roots: string[], allowAbsolute = false) {
  return invoke<{ path: string; directory: boolean; parent: string | null }>('desktop_reveal_path', { path, roots, allowAbsolute });
}

export function desktopHome() { return invoke<string>('desktop_home'); }

export function listDesktopFiles(path: string, hidden: boolean) {
  return invoke<DesktopDirectory>('desktop_list_files', { path, hidden });
}

export function previewDesktopFile(path: string) {
  return invoke<DesktopPreview>('desktop_preview_file', { path });
}

export function openDesktopFile(path: string) { return invoke<void>('desktop_open_file', { path }); }

export function mutateDesktopFiles(operation: DesktopFileOperation) {
  return invoke<{ paths: string[]; errors: string[]; failedSources: string[]; canUndo: boolean }>('desktop_mutate_files', { operation });
}

export function desktopPathName(path: string): string {
  return path.split(/[/\\]+/).filter(Boolean).at(-1) || path;
}

export function desktopError(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
