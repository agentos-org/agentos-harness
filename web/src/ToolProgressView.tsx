import { toolProgressLabel, type ToolExecutionProgress } from './runTimeline';

/** Displays only counters and messages explicitly supplied by the tool. */
export function ToolProgressView({progress, locale, compact = false}: {
  progress?: ToolExecutionProgress;
  locale: 'zh' | 'en';
  compact?: boolean;
}) {
  const label = toolProgressLabel(progress, locale);
  if (!progress || !label) return null;
  if (compact) return <span className="run-execution-entry-excerpt" title={label}>{label}</span>;
  return <div className="run-execution-tool-progress" role="status" aria-live="polite">
    <div>{label}</div>
    {progress.completed !== undefined && progress.total !== undefined &&
      <progress value={progress.completed} max={progress.total} aria-label={label} style={{width: '100%'}} />}
  </div>;
}
