const secretPattern = /\b[0-9a-fA-F]{64,}\b/g;

export function redactHarnessError(message: string): string {
  return message.replace(secretPattern, '[redacted]');
}

/** A reload must use the revision returned by the device, including 0. */
export function remoteExpectedRevision(revision: number | undefined): number {
  if (typeof revision !== 'number' || !Number.isInteger(revision) || revision < 0) {
    throw new Error('远程任务版本尚未从设备恢复');
  }
  return revision;
}
