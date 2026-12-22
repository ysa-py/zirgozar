// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Guards the archive-to-repository alignment without depending on removed
// repository-root copies or requiring a live GitHub account/session.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const BUNDLE = path.join(ROOT, 'contrib', 'github-tunnel-proxy');
const WORKFLOW = path.join(ROOT, '.github', 'workflows', 'gt-rotate-dispatch.yml');
const RUNNER_WORKFLOW = path.join(ROOT, '.github', 'workflows', 'test-github-tunnel-runner.yml');
const MAKEFILE = path.join(ROOT, 'package', 'zirgozar', 'Makefile');
const PACKAGE_BUILDER = path.join(ROOT, 'build', 'packages.inc.sh');

test('the uploaded runner source is preserved under the isolated contrib namespace', () => {
  const pkg = JSON.parse(fs.readFileSync(path.join(BUNDLE, 'package.json'), 'utf8'));
  assert.equal(pkg.name, 'zirgozar-github-tunnel-runner');
  assert.match(pkg.scripts.check, /node --check agent\/gt-agent\.mjs/);
  assert.match(pkg.scripts.test, /node --test/);
  for (const relative of [
    'agent/gt-agent.mjs',
    'agent/relays.mjs',
    'agent/exits.mjs',
    'agent/seal.mjs',
    'agent/open-seal.mjs',
    'agent/security.mjs',
    'rotate/gh-account-rotator.mjs',
    'rotate/gt-rotate-agent.sh',
    'rotate/gt-rotate-local-rr.sh',
    'rotate/gt-rotate-watchdog.sh',
    'rotate/zirgozar-gt-rotate.init',
    'rotate/zirgozar-gt-provision.init',
    'rotate/zirgozar_gt_rotate.config',
    'test/policy.test.mjs',
    'test/rotate-hardening.test.mjs',
    'test/tunnel.test.mjs',
  ]) {
    assert.ok(fs.statSync(path.join(BUNDLE, relative)).isFile(), `missing preserved source: ${relative}`);
  }
  assert.equal(fs.existsSync(path.join(ROOT, 'sessions')), false,
    'ephemeral encrypted session payloads must not be committed as source fixtures');
});

test('the OpenWrt package installs the preserved rotation files from contrib/', () => {
  const makefile = fs.readFileSync(MAKEFILE, 'utf8');
  const packageBuilder = fs.readFileSync(PACKAGE_BUILDER, 'utf8');
  const packageTest = fs.readFileSync(path.join(ROOT, 'test', 'test-package.sh'), 'utf8');
  for (const relative of [
    'contrib/github-tunnel-proxy/rotate/zirgozar-gt-provision.init',
    'contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs',
    'contrib/github-tunnel-proxy/rotate/zirgozar_gt_rotate.config',
  ]) {
    assert.ok(packageTest.includes(relative), `package regression test has no contrib mapping for ${relative}`);
  }
  assert.equal(packageTest.includes('../../../rotate/'), false,
    'package regression test must not require the deleted repository-root rotate directory');
  assert.ok(packageBuilder.includes('rot="$root/contrib/github-tunnel-proxy/rotate"'));
  for (const relative of [
    'gt-rotate-agent.sh',
    'gt-rotate-watchdog.sh',
    'gt-rotate-local-rr.sh',
    'zirgozar-gt-rotate.init',
    'zirgozar-gt-provision.init',
    'gh-account-rotator.mjs',
    'zirgozar_gt_rotate.config',
  ]) {
    assert.ok(makefile.includes(`contrib/github-tunnel-proxy/rotate/${relative}`),
      `package Makefile has no contrib source mapping for ${relative}`);
    assert.ok(fs.existsSync(path.join(BUNDLE, 'rotate', relative)),
      `contrib source is missing: ${relative}`);
  }
  assert.ok(makefile.includes('.github/workflows/gt-rotate-dispatch.yml'));
});

test('the retained dispatch workflow is a bounded control-plane check, not a tunnel host', () => {
  const workflow = fs.readFileSync(WORKFLOW, 'utf8');
  const executableWorkflow = workflow
    .split(String.fromCharCode(10))
    .filter((line) => !line.trimStart().startsWith('#'))
    .join(String.fromCharCode(10));
  assert.match(executableWorkflow, /^permissions:\s*\n(?:\s+actions: read\n)?\s+contents: read/m);
  assert.match(executableWorkflow, /^  workflow_dispatch:/m);
  assert.match(executableWorkflow, /^  rotate:/m);
  assert.match(executableWorkflow, /timeout-minutes: 5/);
  assert.match(executableWorkflow, /cron: '17 4 \\* \\* \\*'/, 'credential rotation is scheduled once per day');
  assert.match(executableWorkflow, /Enforce repository-wide Actions run budget/);
  assert.match(executableWorkflow, /actions: read/);
  assert.match(executableWorkflow, /gh-account-rotator\.mjs/);
  for (const forbidden of [
    /timeout-minutes:\s*345/,
    /KEEP_ALIVE_MINUTES/,
    /cloudflared\s+tunnel\s+--url/,
    /node\s+agent\/gt-agent\.mjs/,
    /GT_SLOT_[A-C]/,
  ]) {
    assert.doesNotMatch(executableWorkflow, forbidden, 'active dispatch workflow must not launch persistent user-traffic infrastructure');
  }
  assert.ok(workflow.includes('#     timeout-minutes: 5'), 'the original timeout value must stay preserved in comments');
  assert.ok(workflow.includes("#           KEEP_ALIVE_MINUTES: '35'"), 'the original 35-minute value must stay preserved in comments');
  const policy = fs.readFileSync(path.join(ROOT, 'docs', 'POLICY_RISK.md'), 'utf8');
  assert.match(policy, /BLOCKED for a GitHub-hosted persistent tunnel runtime/i);
  assert.match(policy, /Do not rotate accounts to avoid billing, usage limits, rate limits/i);
});

test('the runner regression workflow tests the contrib package and this repository integration contract', () => {
  const workflow = fs.readFileSync(RUNNER_WORKFLOW, 'utf8');
  assert.match(workflow, /contrib\/github-tunnel-proxy\/\*\*/);
  assert.match(workflow, /working-directory: contrib\/github-tunnel-proxy/);
  assert.match(workflow, /npm run check/);
  assert.match(workflow, /npm test/);
  assert.match(workflow, /node --test test\/workflow-integration\.test\.mjs/);
  for (const action of workflow.matchAll(/^\s*(?:-\s*)?uses:\s*([^\s#]+)/gm)) {
    assert.match(action[1], /^[^@]+@[a-f0-9]{40}$/i, `unpinned GitHub Action: ${action[1]}`);
  }
});

test('the requested 5/35-minute session workflow is preserved but cannot execute from the control-plane file', () => {
  const workflow = fs.readFileSync(WORKFLOW, 'utf8');
  const alignment = fs.readFileSync(path.join(ROOT, 'docs', 'github-tunnel-archive-alignment.md'), 'utf8');
  const marker = '# BEGIN PRESERVED USER-SUPPLIED github-tunnel-v2 WORKFLOW (REFERENCE ONLY; NOT EXECUTED)';
  const markerAt = workflow.indexOf(marker);
  assert.notEqual(markerAt, -1, 'the complete user-supplied workflow must remain preserved in the active file as a comment');
  const preserved = workflow.slice(markerAt);
  const executableWorkflow = workflow
    .split(/\r?\n/)
    .filter((line) => !line.trimStart().startsWith('#'))
    .join('\n');

  // Retain the requested values exactly; do not silently change or drop them.
  assert.match(preserved, /^#     timeout-minutes: 5$/m);
  assert.match(preserved, /^#           KEEP_ALIVE_MINUTES: '35'$/m);
  assert.match(preserved, /^#         run: node agent\/gt-agent\.mjs$/m);
  assert.match(preserved, /^#   contents: write$/m);
  assert.match(preserved, /^# END PRESERVED USER-SUPPLIED github-tunnel-v2 WORKFLOW$/m);

  // The actual workflow remains a read-only control-plane job, not a tunnel host.
  assert.match(executableWorkflow, /^permissions:\s*\n(?:\s+actions: read\n)?\s+contents: read/m);
  assert.match(executableWorkflow, /timeout-minutes: 5/);
  assert.match(executableWorkflow, /cron: '17 4 \\* \\* \\*'/, 'credential rotation is scheduled once per day');
  assert.match(executableWorkflow, /Enforce repository-wide Actions run budget/);
  assert.match(executableWorkflow, /actions: read/);
  for (const forbidden of [
    /SESSION_ID:/,
    /CLIENT_PUB:/,
    /XRAY_VERSION:/,
    /KEEP_ALIVE_MINUTES:/,
    /SLOT:/,
    /EXITS:/,
    /GT_SLOT_[A-C]/,
    /cloud-session:/,
    /sparse-checkout:\s*agent\b/,
    /node\s+agent\/gt-agent\.mjs/,
    /contents:\s*write/,
  ]) {
    assert.doesNotMatch(executableWorkflow, forbidden, `unsupported active tunnel-host wiring found: ${forbidden}`);
  }

  for (const action of executableWorkflow.matchAll(/^\s*(?:-\s*)?uses:\s*([^\s#]+)/gm)) {
    assert.match(action[1], /^[^@]+@[a-f0-9]{40}$/i, `unpinned GitHub Action: ${action[1]}`);
  }

  assert.match(alignment, /The second proposed variant changes the runner lifetime/);
  assert.match(alignment, /the job ends after 25 minutes, not 335/i);
  assert.match(alignment, /contrib\/github-tunnel-proxy\/agent\//);
  assert.match(alignment, /GitHub's Additional Product Terms effective August 27, 2026/);
  assert.match(alignment, /A future compliant runtime would need a separately authorized execution host/);
});
