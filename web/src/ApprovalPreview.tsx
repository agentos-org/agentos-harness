import type { ApprovalRequest } from './types';

/** The host adapter supplies previews; tool descriptions are never parsed into facts. */
export function ApprovalPreview({approval, locale}: {approval: ApprovalRequest; locale: 'zh' | 'en'}) {
  const preview = approval.operationPreview;
  const zh = locale === 'zh';
  const authorization = approval.authorization;
  return <div className="approval-preview my-2 space-y-2 text-xs">
    {preview && <>
      <p className="font-medium">{preview.summary}</p>
      {preview.affectedResources?.length ? <div><span>{zh ? '影响对象：' : 'Affected resources: '}</span>
        <ul>{preview.affectedResources.map((resource, i) => <li className="break-all" key={i}>{resource}</li>)}</ul>
      </div> : null}
      {preview.change && <p>{zh ? '预计改动：' : 'Planned change: '}{preview.change}</p>}
      <p>{zh ? '可撤销性：' : 'Reversibility: '}{preview.reversible === true
        ? (zh ? '工具支持撤销' : 'The tool supports undo') : preview.reversible === false
          ? (zh ? '不可撤销' : 'Cannot be undone') : (zh ? '工具未说明' : 'Not specified by the tool')}</p>
      {preview.diff && <details><summary>{zh ? '查看改动' : 'Review changes'}</summary>
        <pre className="max-h-72 overflow-auto whitespace-pre-wrap break-words">{preview.diff}</pre></details>}
    </>}
    {!preview && <p>{zh ? '工具未提供操作预览，请查看下方的具体参数。' : 'The tool has not provided a preview. Review the exact arguments below.'}</p>}
    {authorization && <details><summary>{zh ? '为什么需要确认' : 'Why approval is needed'}</summary>
      <p>{approval.reason || (zh ? '当前授权策略要求你确认这次操作。' : 'The current policy requires approval for this operation.')}</p>
      {authorization.modelId && <p>{zh ? '审核模型：' : 'Review model: '}{authorization.modelId}</p>}
      {authorization.confidence !== undefined && <p>{zh ? '模型自报置信度：' : 'Model-reported confidence: '}{Math.round(authorization.confidence * 100)}%</p>}
    </details>}
  </div>;
}
