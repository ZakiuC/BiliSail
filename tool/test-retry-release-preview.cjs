const assert = require('node:assert/strict');
const { test } = require('node:test');
const { planReleaseRetry } = require('./retry-release-preview.cjs');

function job(name, conclusion, steps = 1) {
  return {
    name,
    conclusion,
    steps: Array.from({ length: steps }, (_, index) => ({
      name: `step ${index}`,
      conclusion: 'success',
    })),
  };
}

test('retries only when a runner was never acquired and everything else passed', () => {
  const plan = planReleaseRetry([
    job('Resolve release build source', 'success'),
    job('build / Build macos-arm64', 'cancelled', 0),
    job('build / Build android-arm64', 'success'),
    job('Create release draft', 'skipped', 0),
    job('Bump source branch version', 'skipped', 0),
  ]);
  assert.equal(plan.retry, true);
  assert.match(plan.reason, /runner not acquired for build \/ Build macos-arm64/);
});

test('does not retry a real build failure', () => {
  const plan = planReleaseRetry([
    job('build / Build macos-arm64', 'cancelled', 0),
    job('build / Build windows-x64', 'failure', 10),
  ]);
  assert.equal(plan.retry, false);
  assert.match(plan.reason, /windows-x64 \(failure\)/);
});

test('does not retry a cancellation after steps started', () => {
  const plan = planReleaseRetry([
    job('build / Build macos-arm64', 'cancelled', 3),
    job('Create release draft', 'skipped', 0),
  ]);
  assert.equal(plan.retry, false);
});

test('does not retry when the job list is clean', () => {
  const plan = planReleaseRetry([
    job('build / Format and analyze', 'success'),
    job('Create release draft', 'skipped', 0),
  ]);
  assert.equal(plan.retry, false);
});
