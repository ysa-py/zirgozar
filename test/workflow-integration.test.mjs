// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Integration contract for the root-level Tunnel layout and the single
// dispatch workflow. These checks catch path drift such as the historical
// move from contrib/github-tunnel-proxy/ to agent/, rotate/ and test/.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const WORKFLOW = path.join(ROOT, '.github', 'workflows', 'gt-rotate-dispatch.yml');
const AGENT = path.join(ROOT, 'agent', 'gt-agent.mjs');
const ROTATOR = path.join(ROOT, 'rotate', 'gh-account-rotator.mjs');

test('dispatch workflow wires both rotation and manual cloud-session jobs', () => {
  const workflow = fs.readFileSync(WORKFLOW, 'utf8');
  assert.match(workflow, /^  workflow_dispatch:/m);
  assert.match(workflow, /^  schedule:/m);
  assert.match(workflow, /^  rotate:/m);
  assert.match(workflow, /^  cloud-session:/m);
  assert.match(workflow, /if: \$\{\{ github\.event_name == 'workflow_dispatch' && inputs\.session_id != '' && inputs\.client_pub != '' \}\}/);
  assert.match(workflow, /sparse-checkout: agent/);
  assert.match(workflow, /run: node agent\/gt-agent\.mjs/);
  assert.match(workflow, /^\s+node rotate\/gh-account-rotator\.mjs peek$/m);
  assert.match(workflow, /^\s+node rotate\/gh-account-rotator\.mjs next$/m);
  for (const key of ['session_id', 'client_pub', 'xray_version', 'slot', 'exits']) {
    assert.match(workflow, new RegExp(`^      ${key}:$`, 'm'), `workflow secret input missing: ${key}`);
  }
  for (const key of ['SESSION_ID', 'CLIENT_PUB', 'XRAY_VERSION', 'KEEP_ALIVE_MINUTES', 'SLOT', 'EXITS']) {
    assert.match(workflow, new RegExp(`^          ${key}:`, 'm'), `cloud-session env missing: ${key}`);
  }
  assert.match(workflow, /GT_SLOT_A: \$\{\{ secrets\.GT_SLOT_A \}\}/);
  assert.match(workflow, /GT_SLOT_B: \$\{\{ secrets\.GT_SLOT_B \}\}/);
  assert.match(workflow, /GT_SLOT_C: \$\{\{ secrets\.GT_SLOT_C \}\}/);
  assert.doesNotMatch(workflow, /contrib\/github-tunnel-proxy/);
});

test('router provisioner pushes the rotator helper where the workflow executes it', () => {
  const provision = fs.readFileSync(path.join(ROOT, 'tools', 'gtcrypto', 'provision.go'), 'utf8');
  assert.match(provision, /const helperPath = "rotate\/gh-account-rotator\.mjs"/);
  assert.match(provision, /const legacyHelperPath = "contrib\/github-tunnel-proxy\/rotate\/gh-account-rotator\.mjs"/);
  const workflow = fs.readFileSync(WORKFLOW, 'utf8');
  assert.match(workflow, /node rotate\/gh-account-rotator\.mjs peek/);
  assert.match(workflow, /node rotate\/gh-account-rotator\.mjs next/);
});

test('router verification dispatch runs every rotation step without manual input', () => {
  const provision = fs.readFileSync(path.join(ROOT, 'tools', 'gtcrypto', 'provision.go'), 'utf8');
  assert.match(provision, /"dry_run": "false"/, 'router verification must not be a skipped dry run');
  assert.match(provision, /"confirm": "rotate"/, 'router verification must pass the confirm guard automatically');
  assert.match(provision, /Pick the next account \(round-robin, persisted cursor\)/, 'router verification must require the real pick step');
  const workflow = fs.readFileSync(WORKFLOW, 'utf8');
  assert.match(workflow, /steps\.pool\.outputs\.mode == 'github-app' \|\| steps\.pool\.outputs\.configured == 'true'/, 'the control-plane check must also run for PAT pools');
  const previewAt = workflow.indexOf('id: preview');
  assert.notEqual(previewAt, -1);
  assert.match(workflow.slice(previewAt, previewAt + 400), /if: \$\{\{ steps\.pool\.outputs\.configured == 'true' \}\}/, 'the preview must run before real picks too');
  const pickAt = workflow.indexOf('id: pick');
  assert.notEqual(pickAt, -1);
  assert.match(workflow.slice(pickAt, pickAt + 400), /if: \$\{\{ steps\.pool\.outputs\.configured == 'true' && inputs\.dry_run != true \}\}/, 'a confirmed dispatch must pick the account');
  for (const step of ['Verify the selected account credential', 'Report the real credential outcome', 'Save the rotation cursor']) {
    assert.ok(workflow.includes(step), `missing real rotation step: ${step}`);
  }
});

test('router verification never forces a label that a preserved pool secret may not hold', () => {
  const provision = fs.readFileSync(path.join(ROOT, 'tools', 'gtcrypto', 'provision.go'), 'utf8');
  assert.match(provision, /job\.SecretState == "existing_unmodified"/, 'preserved secret state must be detected before dispatch');
  assert.match(provision, /accountInput = ""/, 'a preserved pool secret must not force the job label');
  for (const step of ['Verify the selected account credential', 'Report the real credential outcome']) {
    assert.ok(provision.includes(`"${step}"`), `PAT verification must require the completed step: ${step}`);
  }
});

test('workflow start command runs and validates the real agent entry point', () => {
  const result = spawnSync(process.execPath, [AGENT], {
    cwd: ROOT,
    env: { PATH: process.env.PATH },
    encoding: 'utf8',
    timeout: 15_000,
  });
  assert.notEqual(result.status, 0, 'the agent must refuse a dispatch with missing session inputs');
  assert.match(result.stderr, /bad SESSION_ID/);
});

test('package check and workflow point at existing root runner files', () => {
  const pkg = JSON.parse(fs.readFileSync(path.join(ROOT, 'package.json'), 'utf8'));
  assert.equal(pkg.type, undefined, 'browser/LuCI .js views must stay CommonJS-compatible for node --check');
  assert.equal(pkg.scripts.test, 'node --test --test-concurrency=1 test/*.test.mjs');
  const checked = [...pkg.scripts.check.matchAll(/node --check ([^\s&]+)/g)].map((match) => match[1]);
  const agentFiles = fs.readdirSync(path.join(ROOT, 'agent')).filter((name) => name.endsWith('.mjs')).map((name) => `agent/${name}`);
  for (const file of agentFiles) {
    assert.ok(checked.includes(file), `agent file is missing from npm run check: ${file}`);
    assert.ok(fs.existsSync(path.join(ROOT, file)), `agent file does not exist: ${file}`);
  }
  assert.ok(checked.includes('rotate/gh-account-rotator.mjs'));
  assert.ok(fs.existsSync(ROTATOR));
  assert.ok(fs.existsSync(AGENT));
});
