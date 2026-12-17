export interface VerificationResultView {
  status: 'pass' | 'fail' | 'unknown';
  summary?: string;
  checks: Array<{id: string; description: string; status: 'pass' | 'fail' | 'unknown'; evidenceRefs: string[]; detail?: string}>;
}

export function verificationLabel(status: unknown, locale: 'zh' | 'en') {
  return status === 'pass' ? (locale === 'zh' ? '验收通过' : 'Checks passed')
    : status === 'fail' ? (locale === 'zh' ? '验收未通过' : 'Checks failed')
    : (locale === 'zh' ? '证据不足，待确认' : 'More evidence needed');
}

export function VerificationView({value, locale}: {value: unknown; locale: 'zh' | 'en'}) {
  const result = value as VerificationResultView | undefined;
  if (!result || !Array.isArray(result.checks)) return null;
  return <div className="verification-result" role="status">
    <strong>{verificationLabel(result.status, locale)}</strong>
    {result.summary && <p>{result.summary}</p>}
    <ul className="mt-2 space-y-2">
      {result.checks.map(check => <li key={check.id}>
        <span>{check.status === 'pass' ? '✓' : check.status === 'fail' ? '✗' : '?'} {check.description}</span>
        {check.detail && <p className="text-xs opacity-75">{check.detail}</p>}
        {Array.isArray(check.evidenceRefs) && check.evidenceRefs.length > 0 &&
          <p className="text-xs break-words">{locale === 'zh' ? '证据：' : 'Evidence: '}{check.evidenceRefs.join(', ')}</p>}
      </li>)}
    </ul>
  </div>;
}
