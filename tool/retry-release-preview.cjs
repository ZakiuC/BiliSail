/// Decides whether a failed Release preview run is safe to retry.
///
/// GitHub-hosted macOS arm64 runners occasionally stay unacquired: the job is
/// cancelled after the queue timeout with an empty `steps` list and no
/// `runner_name`. Every other job has already succeeded in that case. Only
/// retry when the run's sole problem is such a never-started job; a real build
/// failure must never be retried automatically.
function planReleaseRetry(jobs) {
  if (!Array.isArray(jobs)) throw new TypeError('Expected a job list.');
  const neverStarted = jobs.filter(
    (job) => job.conclusion === 'cancelled' && (job.steps?.length ?? 0) === 0,
  );
  if (neverStarted.length === 0) {
    return { retry: false, reason: 'no cancelled job without steps' };
  }
  const blocking = jobs.filter(
    (job) =>
      job.conclusion !== 'success' &&
      job.conclusion !== 'skipped' &&
      !neverStarted.includes(job),
  );
  if (blocking.length > 0) {
    const names = blocking.map((job) => `${job.name} (${job.conclusion})`).join(', ');
    return { retry: false, reason: `other jobs failed or were cancelled: ${names}` };
  }
  const names = neverStarted.map((job) => job.name).join(', ');
  return { retry: true, reason: `runner not acquired for ${names}` };
}

module.exports = { planReleaseRetry };
