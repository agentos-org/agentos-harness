/** Retry failed startup requests without overlapping them or reloading successes. */
export function retryUntilSuccess(load: () => Promise<void>): () => Promise<void> {
  let completed = false;
  let inFlight = false;
  return async () => {
    if (completed || inFlight) return;
    inFlight = true;
    try {
      await load();
      completed = true;
    } catch {
      // The next successful health check will retry this request.
    } finally {
      inFlight = false;
    }
  };
}
