// SPDX-License-Identifier: AGPL-3.0-or-later
import test from 'node:test';
import assert from 'node:assert/strict';
import { isRateLimited, retryDelay } from '../agent/github-retry.mjs';

const headers = (items = {}) => new Headers(items);

test('permission denials are not mistaken for quota limits or retried through another account', () => {
  assert.equal(isRateLimited(403, headers(), 'Resource not accessible by integration'), false);
  assert.equal(isRateLimited(403, headers(), 'You have exceeded a secondary rate limit'), true);
  assert.equal(isRateLimited(403, headers({ 'x-ratelimit-remaining': '0' })), true);
  assert.equal(isRateLimited(429, headers()), true);
  assert.equal(isRateLimited(503, headers(), 'unavailable'), false);
});

test('Retry-After is honored even when it exceeds the former five-minute cap', () => {
  assert.equal(retryDelay(headers({ 'retry-after': '3600' }), 0, false, 1_000_000, () => 0), 3_600_000);
});

test('primary reset and unannotated secondary limits use provider-safe waits', () => {
  const now = 1_000_000;
  assert.equal(retryDelay(headers({ 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': String((now + 120_000) / 1000) }), 0, false, now, () => 0), 120_000);
  assert.equal(retryDelay(headers(), 0, true, now, () => 0), 60_000);
});

test('ordinary transient errors retain bounded exponential backoff with jitter', () => {
  assert.equal(retryDelay(null, 0, false, 1_000_000, () => 0), 750);
  assert.equal(retryDelay(null, 16, false, 1_000_000, () => 0.5), 300_000);
  assert.throws(() => retryDelay(null, -1), /invalid retry backoff input/);
  assert.throws(() => retryDelay(null, 0, false, 1_000_000, () => 1), /invalid retry jitter source/);
});

test('malformed provider deadlines fail closed instead of retrying early', () => {
  const now = 1_000_000;
  assert.equal(retryDelay(headers({ 'retry-after': 'not-a-date' }), 0, false, now, () => 0), Infinity);
  assert.equal(retryDelay(headers({ 'x-ratelimit-remaining': '0' }), 0, false, now, () => 0), Infinity);
});
