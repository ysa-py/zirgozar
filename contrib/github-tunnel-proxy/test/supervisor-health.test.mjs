import test from 'node:test';
import assert from 'node:assert/strict';
import { recordHealth } from '../agent/supervisor-health.mjs';

test('health state quarantines an advertised path on the configured consecutive miss and recovers it', () => {
  const path = { ok: true, misses: 0 };
  assert.deepEqual(recordHealth(path, false, 2), { changed: false, recovered: false, quarantine: false });
  assert.deepEqual(path, { ok: true, misses: 1 });
  assert.deepEqual(recordHealth(path, false, 2), { changed: true, recovered: false, quarantine: true });
  assert.deepEqual(path, { ok: false, misses: 2 });
  assert.deepEqual(recordHealth(path, false, 2), { changed: false, recovered: false, quarantine: true });
  assert.deepEqual(recordHealth(path, true, 2), { changed: true, recovered: true, quarantine: false });
  assert.deepEqual(path, { ok: true, misses: 0 });
});

test('a single failed probe between healthy checks resets the miss streak', () => {
  const path = { ok: true, misses: 0 };
  recordHealth(path, false, 2);
  assert.equal(recordHealth(path, true, 2).changed, false);
  assert.deepEqual(path, { ok: true, misses: 0 });
});

test('health transitions reject malformed thresholds and state inputs', () => {
  assert.throws(() => recordHealth(null, true), /invalid health transition/);
  assert.throws(() => recordHealth({}, false, 0), /invalid health transition/);
  assert.throws(() => recordHealth({}, 1), /invalid health transition/);
});
