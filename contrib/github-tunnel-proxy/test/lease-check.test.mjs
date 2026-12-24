// SPDX-License-Identifier: AGPL-3.0-or-later
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const SCRIPT = path.join(ROOT, 'contrib', 'github-tunnel-proxy', 'rotate', 'gt-lease-check.sh');

function fixture(overrides = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gt-lease-'));
  const state = {
    version: 1,
    cursor: 'alpha',
    accounts: [{ label: 'alpha' }, { label: 'beta' }],
    uses: {},
    cooldowns: {},
    failureStreak: {},
    lastError: {},
    ...overrides.state,
  };
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify(state, null, 2));
  if (overrides.heartbeat !== null) {
    const heartbeat = overrides.heartbeat ?? Math.floor(Date.now() / 1000);
    fs.writeFileSync(path.join(dir, 'heartbeat'), `${heartbeat}\n`);
  }
  if (overrides.rawState !== undefined) {
    fs.writeFileSync(path.join(dir, 'state.json'), overrides.rawState);
  }
  return dir;
}

function run(dir, ...extra) {
  return spawnSync('sh', [SCRIPT, dir, ...extra], { encoding: 'utf8' });
}

function stage(result) {
  const line = result.stdout.trim().split('\n').pop() ?? '';
  return JSON.parse(line).stage;
}

test('a fresh heartbeat over a well-formed state verifies', () => {
  const result = run(fixture());
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const payload = JSON.parse(result.stdout.trim());
  assert.equal(payload.ok, true);
  assert.equal(payload.stage, 'verified');
  assert.ok(payload.age >= 0 && payload.age <= 5);
});

test('a heartbeat older than the TTL fails the handoff as stale', () => {
  const result = run(fixture({ heartbeat: Math.floor(Date.now() / 1000) - 1000 }), '900');
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'heartbeat_stale');
});

test('a missing heartbeat fails instead of passing on state alone', () => {
  const result = run(fixture({ heartbeat: null }));
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'heartbeat_missing');
});

test('a heartbeat from the future fails the handoff', () => {
  const result = run(fixture({ heartbeat: Math.floor(Date.now() / 1000) + 3600 }));
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'heartbeat_from_future');
});

test('a non-numeric heartbeat fails the handoff', () => {
  const dir = fixture({ heartbeat: null });
  fs.writeFileSync(path.join(dir, 'heartbeat'), 'yesterday\n');
  const result = run(dir);
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'heartbeat_malformed');
});

test('a corrupt state file fails closed', () => {
  const result = run(fixture({ rawState: '{not json' }));
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'state_malformed');
});

test('two accounts behind one cursor is a duplicate identity, not a pool', () => {
  const result = run(fixture({
    state: { accounts: [{ label: 'alpha' }, { label: 'alpha' }] },
  }));
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'duplicate_identity');
});

test('a cursor pointing outside the pool fails the handoff', () => {
  const result = run(fixture({ state: { cursor: 'ghost' } }));
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'cursor_not_in_pool');
});

test('a missing state directory fails the handoff', () => {
  const result = run(path.join(os.tmpdir(), 'gt-lease-absent-does-not-exist'));
  assert.equal(result.status, 1);
  assert.equal(stage(result), 'state_missing');
});

test('a non-numeric TTL is a usage error, not a passing check', () => {
  const result = run(fixture(), 'soon');
  assert.equal(result.status, 2);
  assert.equal(stage(result), 'bad_ttl');
});
