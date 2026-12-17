/** Display known provider failures without exposing transport exception syntax. */
export function businessErrorMessage(message: string | null | undefined, locale: 'zh' | 'en', code?: string): string | undefined {
  const text = `${code || ''} ${message || ''}`.toLowerCase();
  if (text.includes('no_progress') || text.includes('still producing the same outcome after a strategy')) {
    return locale === 'zh'
      ? '多次尝试仍未取得新进展，任务已暂停。请补充信息或调整要求后继续。'
      : 'Repeated attempts produced no new progress, so the task is paused. Add information or adjust the request to continue.';
  }
  if (/verification_unknown|completion could not be verified/.test(text)) return locale === 'zh' ? '现有证据不足以确认任务完成。请查看验收项，补充信息或调整要求后继续。' : 'There is not enough evidence to confirm completion. Review the checks and add information or adjust the request.';
  if (/verification_fail|task acceptance fail/.test(text)) return locale === 'zh' ? '部分验收项未通过，任务已暂停。请查看检查结果后继续。' : 'Some acceptance checks failed. Review the results before continuing.';
  if (text.includes('run_token_budget_exceeded')) {
    return locale === 'zh' ? '本次任务的 Token 总预算已用尽。请调整预算后重试。' : 'The run has exhausted its token budget. Adjust the budget before retrying.';
  }
  if (text.includes('run_total_timeout')) {
    return locale === 'zh' ? '本次任务已用完总执行时间。请调整时间预算后重试。' : 'The run has exhausted its time budget. Adjust the time budget before retrying.';
  }
  if (text.includes('tool arguments were still incomplete')) {
    return locale === 'zh' ? '自动拆步后，模型仍未生成完整的工具参数。这次调用没有执行，任务已暂停。' : 'The model still could not finish the tool arguments after splitting the work. The incomplete call was skipped and the task is paused.';
  }
  if (text.includes('output_recovery_stalled') || text.includes('after automatic output recovery')) {
    return locale === 'zh' ? '模型输出达到上限，自动拆步后仍无进展。任务已暂停，请调整要求或模型设置后继续。' : 'The output limit was reached and smaller steps produced no further progress. The task is paused. Adjust the request or model settings to continue.';
  }
  if (text.includes('model_output_limit') || text.includes('the model reached its output limit')) {
    return locale === 'zh' ? '模型输出达到上限，任务已暂停。可调整要求或模型设置后继续。' : 'The model reached its output limit and the task is paused. Adjust the request or model settings to continue.';
  }
  if (/model_empty_response|without a visible answer|returned no visible answer/.test(text)) {
    return locale === 'zh' ? '模型没有返回可显示的回复，已暂停任务。点击继续可重试。' : 'The model did not provide a visible reply. Continue to retry.';
  }
  const hints: [RegExp, string, string][] = [
    [/run_lease_lost|run ownership was lost/, '执行已中断，进度已保留。点击继续以恢复。', 'Execution was interrupted and progress was saved. Continue to resume.'],
    [/billingrequired|insufficient[_ ](?:credits|balance)|余额不足|payment required/, '模型账户余额不足，请充值或切换模型后继续。', 'The model account has insufficient balance. Add funds or switch models, then continue.'],
    [/quotaexhausted|insufficient_quota|额度不足|配额已用尽/, '模型账户额度已用尽，请检查账户额度或切换模型后继续。', 'The model account quota is exhausted. Check your quota or switch models, then continue.'],
    [/authenticationfailed|invalid_api_key|unauthorized|认证失败/, '模型服务认证失败，请检查凭据或切换模型后继续。', 'Model authentication failed. Check your credentials or switch models, then continue.'],
    [/ratelimited|rate.limit|too many requests|请求过于频繁/, '模型服务请求过于频繁，请稍后继续或切换模型。', 'The model service is rate limited. Continue later or switch models.'],
    [/modelunavailable|model_not_found/, '当前模型不可用，请检查模型配置或切换模型后继续。', 'This model is unavailable. Check its configuration or switch models, then continue.'],
    [/contextrejected|context.length|context.window|too many tokens/, '聊天内容超出模型上下文限制，请切换容量更大的模型或新建聊天。', 'This chat exceeds the model context limit. Switch to a model with a larger context or start a new chat.'],
    [/model_provider_transient|failed host lookup|connection refused|connection closed|socketexception/, '暂时无法连接模型服务，请检查网络或服务状态后继续。', 'The model service could not be reached. Check your network or service status, then continue.'],
  ];
  const hint = hints.find(([pattern]) => pattern.test(text));
  return hint?.[locale === 'zh' ? 1 : 2];
}
